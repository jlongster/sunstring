/*
 * bow v11 — Visual Node-Based MSL 3.2 Material / Shader-Graph Editor (`ed_shader_graph.m`)
 */

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <fcntl.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "ed_shader_graph.h"

/* -------------------------------------------------------------------------- */
/* 1. Palette (Obsidian-Slate + SUNSTRING Golden-Hour; ZERO neon-blue)        */
/* -------------------------------------------------------------------------- */

#define SG_COL_CANVAS_BG     0xFF0E1015u
#define SG_COL_GRID_MINOR    0x10FFFFFFu
#define SG_COL_GRID_MAJOR    0x20F0B24Cu
#define SG_COL_NODE_BG       0xF2171A21u
#define SG_COL_NODE_BORDER   0x2BFFFFFFu
#define SG_COL_NODE_SEL      0xFFF0B24Cu
#define SG_COL_HDR_INPUT     0xFF5C472Eu
#define SG_COL_HDR_MATH      0xFF3A3C44u
#define SG_COL_HDR_PROC      0xFF6B3A24u
#define SG_COL_HDR_OUTPUT    0xFF7D2D1Cu
#define SG_COL_SLIDER_BG     0xFF0C0E12u
#define SG_COL_SLIDER_FILL   0x88C98A3Au
#define SG_COL_SLIDER_HOV    0xB8F0B24Cu
#define SG_COL_WIRE_HOV      0xFFFFD88Au
#define SG_COL_WIRE_BAD      0xFFF87171u
#define SG_COL_DRAWER_BG     0xF5111318u
#define SG_COL_POPUP_BG      0xFA171A21u

#define SG_COL_TYPE_F1       0xFFD4CFC4u /* warm parchment */
#define SG_COL_TYPE_F2       0xFF7EC07Bu /* sage moss      */
#define SG_COL_TYPE_F3       0xFFF0B24Cu /* orrery gold    */
#define SG_COL_TYPE_F4       0xFFE06C5Au /* terracotta     */

#define SG_NODE_HDR_H        22.0f
#define SG_NODE_ROW_H        19.0f
#define SG_NODE_PAD_Y        5.0f
#define SG_PIN_RAD           4.5f
#define SG_PIN_HIT_PT        9.0f
#define SG_TOOLBAR_H         28.0f
#define SG_STATUS_H          20.0f
#define SG_PI                3.14159265358979323846f

/* -------------------------------------------------------------------------- */
/* 2. Optional Metal GPU Swatch Holder                                        */
/* -------------------------------------------------------------------------- */

@interface EdSgGpuHolder : NSObject
@property (nonatomic, strong) id<MTLTexture> tex;
@end

@implementation EdSgGpuHolder
@end

/* -------------------------------------------------------------------------- */
/* 3. Small Math, String & Color Helpers                                      */
/* -------------------------------------------------------------------------- */

typedef struct SgV4 { float x, y, z, w; } SgV4;

static inline float sg_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float sg_satf(float v) {
    return sg_clampf(v, 0.0f, 1.0f);
}

static inline float sg_minf(float a, float b) { return a < b ? a : b; }
static inline float sg_maxf(float a, float b) { return a > b ? a : b; }
static inline float sg_lerpf(float a, float b, float t) { return a + (b - a) * t; }
static inline float sg_fractf(float x) { return x - floorf(x); }

static inline float sg_safe_f(float v) {
    if (!isfinite(v)) return 0.0f;
    return (fabsf(v) < 1e-7f) ? 0.0f : v;
}

static void sg_copy(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static inline float sg_lin_to_srgb(float c) {
    c = sg_satf(c);
    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * powf(c, 1.0f / 2.4f) - 0.055f);
}

static inline uint32_t sg_pack_argb_lin(float r, float g, float b, float a) {
    uint32_t ur = (uint32_t)lroundf(sg_lin_to_srgb(r) * 255.0f);
    uint32_t ug = (uint32_t)lroundf(sg_lin_to_srgb(g) * 255.0f);
    uint32_t ub = (uint32_t)lroundf(sg_lin_to_srgb(b) * 255.0f);
    uint32_t ua = (uint32_t)lroundf(sg_satf(a) * 255.0f);
    return (ua << 24u) | (ur << 16u) | (ug << 8u) | ub;
}

static inline uint32_t sg_pack_rgba8_srgb(float r, float g, float b, float a) {
    uint32_t ur = (uint32_t)lroundf(sg_lin_to_srgb(r) * 255.0f);
    uint32_t ug = (uint32_t)lroundf(sg_lin_to_srgb(g) * 255.0f);
    uint32_t ub = (uint32_t)lroundf(sg_lin_to_srgb(b) * 255.0f);
    uint32_t ua = (uint32_t)lroundf(sg_satf(a) * 255.0f);
    return ur | (ug << 8u) | (ub << 16u) | (ua << 24u);
}

static inline float sg_aces_film(float x) {
    x = sg_maxf(x, 0.0f);
    const float a = 2.51f, b = 0.03f, c = 2.43f, d = 0.59f, e = 0.14f;
    return sg_satf((x * (a * x + b)) / (x * (c * x + d) + e));
}

static inline EdMatOverride sg_clamp_override(EdMatOverride ov) {
    ov.tint_r       = sg_clampf(ov.tint_r, 0.0f, 2.0f);
    ov.tint_g       = sg_clampf(ov.tint_g, 0.0f, 2.0f);
    ov.tint_b       = sg_clampf(ov.tint_b, 0.0f, 2.0f);
    ov.uv_scale     = sg_clampf(ov.uv_scale, 0.125f, 8.0f);
    ov.normal_str   = sg_clampf(ov.normal_str, 0.0f, 3.0f);
    ov.rough_bias   = sg_clampf(ov.rough_bias, -0.8f, 0.8f);
    ov.ao_str       = sg_clampf(ov.ao_str, 0.0f, 2.0f);
    ov.parallax_str = sg_clampf(ov.parallax_str, 0.0f, 3.0f);
    return ov;
}

static inline void sg_fmt_f(char buf[32], float v) {
    snprintf(buf, 32u, "%.5ff", (double)sg_safe_f(v));
}

/* -------------------------------------------------------------------------- */
/* 4. Node Catalog (20 Functional + 1 Singleton PBR Surface Output)           */
/* -------------------------------------------------------------------------- */

#define PIN_F(nm, d, mn, mx) \
    { (nm), ED_SG_TYPE_FLOAT, false, false, 0u, { (d), (d), (d), (d) }, (mn), (mx) }
#define PIN_F2(nm, x, y, sem) \
    { (nm), ED_SG_TYPE_FLOAT2, false, (sem), 0u, { (x), (y), 0.0f, 0.0f }, -10.0f, 10.0f }
#define PIN_F3(nm, x, y, z, col, sem) \
    { (nm), ED_SG_TYPE_FLOAT3, (col), (sem), 0u, { (x), (y), (z), 1.0f }, 0.0f, 2.0f }
#define PIN_OUT(nm, tp) \
    { (nm), (tp), false, false, 0u, { 0.0f, 0.0f, 0.0f, 0.0f }, 0.0f, 1.0f }

static const EdSgNodeInfo kSgNodeInfo[ED_SG_NODE_COUNT] = {
    [ED_SG_NODE_UV] = {
        .type = ED_SG_NODE_UV, .category = ED_SG_CAT_INPUT,
        .in_count = 0u, .out_count = 3u,
        .slug = "uv", .title = "UV", .header_col = SG_COL_HDR_INPUT, .width = 112.0f,
        .outputs = { PIN_OUT("UV", ED_SG_TYPE_FLOAT2), PIN_OUT("U", ED_SG_TYPE_FLOAT), PIN_OUT("V", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_WORLD_POS] = {
        .type = ED_SG_NODE_WORLD_POS, .category = ED_SG_CAT_INPUT,
        .in_count = 0u, .out_count = 3u,
        .slug = "world_pos", .title = "WorldPos", .header_col = SG_COL_HDR_INPUT, .width = 122.0f,
        .outputs = { PIN_OUT("XYZ", ED_SG_TYPE_FLOAT3), PIN_OUT("XZ", ED_SG_TYPE_FLOAT2), PIN_OUT("Y", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_NORMAL] = {
        .type = ED_SG_NODE_NORMAL, .category = ED_SG_CAT_INPUT,
        .in_count = 0u, .out_count = 2u,
        .slug = "normal", .title = "Normal", .header_col = SG_COL_HDR_INPUT, .width = 116.0f,
        .outputs = { PIN_OUT("XYZ", ED_SG_TYPE_FLOAT3), PIN_OUT("Y", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_VIEW_DIR] = {
        .type = ED_SG_NODE_VIEW_DIR, .category = ED_SG_CAT_INPUT,
        .in_count = 0u, .out_count = 1u,
        .slug = "view_dir", .title = "ViewDir", .header_col = SG_COL_HDR_INPUT, .width = 116.0f,
        .outputs = { PIN_OUT("XYZ", ED_SG_TYPE_FLOAT3) }
    },
    [ED_SG_NODE_TIME] = {
        .type = ED_SG_NODE_TIME, .category = ED_SG_CAT_INPUT,
        .in_count = 1u, .out_count = 2u,
        .slug = "time", .title = "Time", .header_col = SG_COL_HDR_INPUT, .width = 148.0f,
        .inputs  = { PIN_F("Speed", 1.0f, 0.0f, 8.0f) },
        .outputs = { PIN_OUT("T", ED_SG_TYPE_FLOAT), PIN_OUT("SinT", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_FLOAT] = {
        .type = ED_SG_NODE_FLOAT, .category = ED_SG_CAT_INPUT,
        .in_count = 1u, .out_count = 1u,
        .slug = "float", .title = "Float", .header_col = SG_COL_HDR_INPUT, .width = 148.0f,
        .inputs  = { PIN_F("Val", 0.5f, 0.0f, 4.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_COLOR] = {
        .type = ED_SG_NODE_COLOR, .category = ED_SG_CAT_INPUT,
        .in_count = 1u, .out_count = 2u,
        .slug = "color", .title = "Color (RGB)", .header_col = SG_COL_HDR_INPUT, .width = 148.0f,
        .inputs  = { PIN_F3("RGB", 0.85f, 0.72f, 0.52f, true, false) },
        .outputs = { PIN_OUT("RGB", ED_SG_TYPE_FLOAT3), PIN_OUT("RGBA", ED_SG_TYPE_FLOAT4) }
    },
    [ED_SG_NODE_VERTEX_COLOR] = {
        .type = ED_SG_NODE_VERTEX_COLOR, .category = ED_SG_CAT_INPUT,
        .in_count = 0u, .out_count = 3u,
        .slug = "vertex_color", .title = "VertexColor", .header_col = SG_COL_HDR_INPUT, .width = 126.0f,
        .outputs = { PIN_OUT("RGBA", ED_SG_TYPE_FLOAT4), PIN_OUT("RGB", ED_SG_TYPE_FLOAT3), PIN_OUT("A", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_ADD] = {
        .type = ED_SG_NODE_ADD, .category = ED_SG_CAT_MATH,
        .in_count = 2u, .out_count = 1u,
        .slug = "add", .title = "Add", .header_col = SG_COL_HDR_MATH, .width = 144.0f,
        .inputs  = { PIN_F("A", 0.0f, -2.0f, 2.0f), PIN_F("B", 0.0f, -2.0f, 2.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_MULTIPLY] = {
        .type = ED_SG_NODE_MULTIPLY, .category = ED_SG_CAT_MATH,
        .in_count = 2u, .out_count = 1u,
        .slug = "multiply", .title = "Multiply", .header_col = SG_COL_HDR_MATH, .width = 144.0f,
        .inputs  = { PIN_F("A", 1.0f, 0.0f, 4.0f), PIN_F("B", 1.0f, 0.0f, 4.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_MIX] = {
        .type = ED_SG_NODE_MIX, .category = ED_SG_CAT_MATH,
        .in_count = 3u, .out_count = 1u,
        .slug = "mix", .title = "Mix / Lerp", .header_col = SG_COL_HDR_MATH, .width = 152.0f,
        .inputs  = { PIN_F("A", 0.0f, 0.0f, 1.0f), PIN_F("B", 1.0f, 0.0f, 1.0f), PIN_F("T", 0.5f, 0.0f, 1.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_REMAP] = {
        .type = ED_SG_NODE_REMAP, .category = ED_SG_CAT_MATH,
        .in_count = 5u, .out_count = 1u,
        .slug = "remap", .title = "Remap", .header_col = SG_COL_HDR_MATH, .width = 158.0f,
        .inputs  = {
            PIN_F("In", 0.5f, -2.0f, 2.0f),
            PIN_F("InMin", 0.0f, -2.0f, 2.0f),
            PIN_F("InMax", 1.0f, -2.0f, 2.0f),
            PIN_F("OutMin", 0.0f, -2.0f, 4.0f),
            PIN_F("OutMax", 1.0f, -2.0f, 4.0f)
        },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_CLAMP] = {
        .type = ED_SG_NODE_CLAMP, .category = ED_SG_CAT_MATH,
        .in_count = 3u, .out_count = 1u,
        .slug = "clamp", .title = "Clamp / Sat", .header_col = SG_COL_HDR_MATH, .width = 150.0f,
        .inputs  = { PIN_F("In", 0.5f, -2.0f, 2.0f), PIN_F("Min", 0.0f, -2.0f, 2.0f), PIN_F("Max", 1.0f, -2.0f, 4.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_SINE] = {
        .type = ED_SG_NODE_SINE, .category = ED_SG_CAT_MATH,
        .in_count = 3u, .out_count = 2u,
        .slug = "sine", .title = "Sine", .header_col = SG_COL_HDR_MATH, .width = 150.0f,
        .inputs  = { PIN_F("In", 0.0f, -6.28f, 6.28f), PIN_F("Freq", 1.0f, 0.0f, 16.0f), PIN_F("Phase", 0.0f, -6.28f, 6.28f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT), PIN_OUT("0..1", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_POWER] = {
        .type = ED_SG_NODE_POWER, .category = ED_SG_CAT_MATH,
        .in_count = 2u, .out_count = 1u,
        .slug = "power", .title = "Power", .header_col = SG_COL_HDR_MATH, .width = 148.0f,
        .inputs  = { PIN_F("Base", 0.5f, 0.0f, 2.0f), PIN_F("Exp", 2.0f, 0.05f, 8.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_SMOOTHSTEP] = {
        .type = ED_SG_NODE_SMOOTHSTEP, .category = ED_SG_CAT_MATH,
        .in_count = 3u, .out_count = 1u,
        .slug = "smoothstep", .title = "Smoothstep", .header_col = SG_COL_HDR_MATH, .width = 156.0f,
        .inputs  = { PIN_F("Edge0", 0.0f, -1.0f, 1.0f), PIN_F("Edge1", 1.0f, -1.0f, 1.0f), PIN_F("X", 0.5f, -1.0f, 1.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_ONE_MINUS] = {
        .type = ED_SG_NODE_ONE_MINUS, .category = ED_SG_CAT_MATH,
        .in_count = 1u, .out_count = 1u,
        .slug = "one_minus", .title = "OneMinus", .header_col = SG_COL_HDR_MATH, .width = 140.0f,
        .inputs  = { PIN_F("In", 0.5f, 0.0f, 1.0f) },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_FBM_NOISE] = {
        .type = ED_SG_NODE_FBM_NOISE, .category = ED_SG_CAT_PROCEDURAL,
        .in_count = 4u, .out_count = 1u,
        .slug = "fbm_noise", .title = "FBM Noise", .header_col = SG_COL_HDR_PROC, .width = 160.0f,
        .inputs  = {
            PIN_F2("Coord", 0.0f, 0.0f, true),
            PIN_F("Scale", 4.0f, 0.25f, 24.0f),
            PIN_F("Detail", 4.0f, 1.0f, 6.0f),
            PIN_F2("Offset", 0.0f, 0.0f, false)
        },
        .outputs = { PIN_OUT("Val", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_VORONOI] = {
        .type = ED_SG_NODE_VORONOI, .category = ED_SG_CAT_PROCEDURAL,
        .in_count = 3u, .out_count = 3u,
        .slug = "voronoi", .title = "Voronoi / Cracks", .header_col = SG_COL_HDR_PROC, .width = 166.0f,
        .inputs  = {
            PIN_F2("Coord", 0.0f, 0.0f, true),
            PIN_F("Scale", 5.0f, 0.5f, 24.0f),
            PIN_F("Jitter", 0.85f, 0.0f, 1.0f)
        },
        .outputs = {
            PIN_OUT("Edge", ED_SG_TYPE_FLOAT),
            PIN_OUT("Cell", ED_SG_TYPE_FLOAT),
            PIN_OUT("ID", ED_SG_TYPE_FLOAT)
        }
    },
    [ED_SG_NODE_FRESNEL] = {
        .type = ED_SG_NODE_FRESNEL, .category = ED_SG_CAT_PROCEDURAL,
        .in_count = 4u, .out_count = 1u,
        .slug = "fresnel", .title = "Fresnel", .header_col = SG_COL_HDR_PROC, .width = 156.0f,
        .inputs  = {
            PIN_F3("Normal", 0.0f, 1.0f, 0.0f, false, true),
            PIN_F3("ViewDir", 0.0f, 0.0f, 1.0f, false, true),
            PIN_F("Power", 3.0f, 0.1f, 8.0f),
            PIN_F("Bias", 0.0f, 0.0f, 1.0f)
        },
        .outputs = { PIN_OUT("Out", ED_SG_TYPE_FLOAT) }
    },
    [ED_SG_NODE_PBR_OUTPUT] = {
        .type = ED_SG_NODE_PBR_OUTPUT, .category = ED_SG_CAT_OUTPUT,
        .in_count = 6u, .out_count = 0u,
        .slug = "pbr_surface", .title = "PBR Surface", .header_col = SG_COL_HDR_OUTPUT, .width = 176.0f,
        .inputs  = {
            PIN_F3("BaseColor", 0.72f, 0.66f, 0.56f, true, false),
            PIN_F("Metallic", 0.0f, 0.0f, 1.0f),
            PIN_F("Roughness", 0.5f, 0.04f, 1.0f),
            PIN_F("NormalStr", 1.0f, 0.0f, 3.0f),
            PIN_F3("Emissive", 0.0f, 0.0f, 0.0f, true, false),
            PIN_F("AO", 1.0f, 0.0f, 1.0f)
        }
    }
};

#undef PIN_F
#undef PIN_F2
#undef PIN_F3
#undef PIN_OUT

const EdSgNodeInfo *ed_shader_graph_node_info(EdSgNodeType type) {
    if ((uint32_t)type >= ED_SG_NODE_COUNT) return &kSgNodeInfo[ED_SG_NODE_FLOAT];
    return &kSgNodeInfo[type];
}

const char *ed_shader_graph_type_name(EdSgType type) {
    switch (type) {
        case ED_SG_TYPE_FLOAT:  return "float";
        case ED_SG_TYPE_FLOAT2: return "float2";
        case ED_SG_TYPE_FLOAT3: return "float3";
        case ED_SG_TYPE_FLOAT4: return "float4";
        case ED_SG_TYPE_COUNT:  break;
    }
    return "float";
}

uint32_t ed_shader_graph_type_color(EdSgType type) {
    switch (type) {
        case ED_SG_TYPE_FLOAT:  return SG_COL_TYPE_F1;
        case ED_SG_TYPE_FLOAT2: return SG_COL_TYPE_F2;
        case ED_SG_TYPE_FLOAT3: return SG_COL_TYPE_F3;
        case ED_SG_TYPE_FLOAT4: return SG_COL_TYPE_F4;
        case ED_SG_TYPE_COUNT:  break;
    }
    return SG_COL_TYPE_F1;
}

const char *ed_shader_graph_preset_name(EdSgPreset preset) {
    switch (preset) {
        case ED_SG_PRESET_MOLTEN_OBSIDIAN:  return "Molten Obsidian";
        case ED_SG_PRESET_GILDED_ALABASTER: return "Gilded Alabaster";
        case ED_SG_PRESET_ECLIPSE_CORONA:   return "Eclipse Corona";
        case ED_SG_PRESET_MOSSY_LIMESTONE:  return "Mossy Limestone";
        case ED_SG_PRESET_COUNT:            break;
    }
    return "Custom";
}

const char *ed_shader_graph_category_name(EdSgCategory cat) {
    switch (cat) {
        case ED_SG_CAT_INPUT:      return "Inputs";
        case ED_SG_CAT_MATH:       return "Math";
        case ED_SG_CAT_PROCEDURAL: return "Procedural";
        case ED_SG_CAT_OUTPUT:     return "Output";
        case ED_SG_CAT_COUNT:      break;
    }
    return "Other";
}

static int32_t sg_find_node_type_by_slug(const char *slug) {
    if (!slug) return -1;
    for (uint32_t i = 0u; i < ED_SG_NODE_COUNT; ++i) {
        if (strcmp(kSgNodeInfo[i].slug, slug) == 0) return (int32_t)i;
    }
    return -1;
}

/* -------------------------------------------------------------------------- */
/* 5. Node Geometry & Lookup Helpers                                          */
/* -------------------------------------------------------------------------- */

static int32_t sg_find_node_idx(const EdShaderGraph *g, uint32_t id) {
    if (!g || id == ED_SG_ID_NONE) return -1;
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        if (g->nodes[i].id == id) return (int32_t)i;
    }
    return -1;
}

static int32_t sg_find_input_link_idx(const EdShaderGraph *g, uint32_t to_node, uint8_t to_pin) {
    if (!g) return -1;
    for (uint32_t i = 0u; i < g->link_count; ++i) {
        if (g->links[i].to_node == to_node && g->links[i].to_pin == to_pin) return (int32_t)i;
    }
    return -1;
}

static inline EdVec2 sg_node_size(EdSgNodeType type) {
    const EdSgNodeInfo *info = ed_shader_graph_node_info(type);
    uint8_t rows = info->in_count > info->out_count ? info->in_count : info->out_count;
    if (rows == 0u) rows = 1u;
    /* Stack outputs above inputs only when both exist and node has inline sliders,
     * keeping rows crisp and never colliding input slider with output label. */
    uint8_t total_rows = (info->in_count > 0u && info->out_count > 0u)
                         ? (uint8_t)(info->out_count + info->in_count)
                         : rows;
    float h = SG_NODE_HDR_H + SG_NODE_PAD_Y * 2.0f + (float)total_rows * SG_NODE_ROW_H;
    return (EdVec2){ info->width, h };
}

static inline EdVec2 sg_out_pin_data(const EdSgNode *n, uint8_t pin) {
    const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
    float y = n->pos.y + SG_NODE_HDR_H + SG_NODE_PAD_Y + ((float)pin + 0.5f) * SG_NODE_ROW_H;
    return (EdVec2){ n->pos.x + info->width, y };
}

static inline EdVec2 sg_in_pin_data(const EdSgNode *n, uint8_t pin) {
    const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
    uint8_t row = (info->out_count > 0u) ? (uint8_t)(info->out_count + pin) : pin;
    float y = n->pos.y + SG_NODE_HDR_H + SG_NODE_PAD_Y + ((float)row + 0.5f) * SG_NODE_ROW_H;
    return (EdVec2){ n->pos.x, y };
}

static inline void sg_mark_dirty(EdShaderGraph *g) {
    g->dirty = true;
    g->swatch_dirty = true;
    g->graph_gen++;
}

static void sg_set_in_f(EdShaderGraph *g, uint32_t id, uint8_t pin, float v) {
    EdSgNode *n = ed_shader_graph_find_node(g, id);
    if (!n || pin >= ED_SG_MAX_INPUTS) return;
    n->in_val[pin][0] = v;
    n->in_val[pin][1] = v;
    n->in_val[pin][2] = v;
    n->in_val[pin][3] = v;
}

static void sg_set_in_rgb(EdShaderGraph *g, uint32_t id, uint8_t pin, float r, float gr, float b) {
    EdSgNode *n = ed_shader_graph_find_node(g, id);
    if (!n || pin >= ED_SG_MAX_INPUTS) return;
    n->in_val[pin][0] = r;
    n->in_val[pin][1] = gr;
    n->in_val[pin][2] = b;
    n->in_val[pin][3] = 1.0f;
}

/* -------------------------------------------------------------------------- */
/* 6. Graph Editing, Cycle-Safe Topo Sort & Type Resolution                   */
/* -------------------------------------------------------------------------- */

EdSgNode *ed_shader_graph_find_node(EdShaderGraph *g, uint32_t node_id) {
    int32_t idx = sg_find_node_idx(g, node_id);
    return (idx >= 0) ? &g->nodes[idx] : NULL;
}

const EdSgNode *ed_shader_graph_find_node_const(const EdShaderGraph *g, uint32_t node_id) {
    int32_t idx = sg_find_node_idx(g, node_id);
    return (idx >= 0) ? &g->nodes[idx] : NULL;
}

bool ed_shader_graph_uses_time(const EdShaderGraph *g) {
    if (!g) return false;
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        if (g->nodes[i].type == ED_SG_NODE_TIME) return true;
    }
    return false;
}

uint32_t ed_shader_graph_add_node(EdShaderGraph *g, EdSgNodeType type, EdVec2 pos) {
    if (!g || (uint32_t)type >= ED_SG_NODE_COUNT) return ED_SG_ID_NONE;
    if (type == ED_SG_NODE_PBR_OUTPUT && sg_find_node_idx(g, g->output_node_id) >= 0) {
        return g->output_node_id; /* singleton */
    }
    if (g->node_count >= ED_SG_MAX_NODES) return ED_SG_ID_NONE;

    const EdSgNodeInfo *info = ed_shader_graph_node_info(type);
    EdSgNode *n = &g->nodes[g->node_count++];
    memset(n, 0, sizeof(*n));
    if (g->next_node_id == 0u || g->next_node_id == ED_SG_ID_NONE) g->next_node_id = 1u;
    n->id   = g->next_node_id++;
    n->type = type;
    n->pos  = pos;
    for (uint8_t p = 0u; p < info->in_count; ++p) {
        memcpy(n->in_val[p], info->inputs[p].def, sizeof(float) * 4u);
    }
    if (type == ED_SG_NODE_PBR_OUTPUT) g->output_node_id = n->id;
    sg_mark_dirty(g);
    return n->id;
}

bool ed_shader_graph_remove_node(EdShaderGraph *g, uint32_t node_id) {
    int32_t idx = sg_find_node_idx(g, node_id);
    if (idx < 0) return false;
    if (g->nodes[idx].type == ED_SG_NODE_PBR_OUTPUT) return false;

    /* Remove incident links */
    uint32_t w = 0u;
    for (uint32_t i = 0u; i < g->link_count; ++i) {
        if (g->links[i].from_node != node_id && g->links[i].to_node != node_id) {
            g->links[w++] = g->links[i];
        }
    }
    g->link_count = w;

    /* Compact node array */
    for (uint32_t i = (uint32_t)idx + 1u; i < g->node_count; ++i) {
        g->nodes[i - 1u] = g->nodes[i];
    }
    g->node_count--;

    if (g->selected_id == node_id) g->selected_id = ED_SG_ID_NONE;
    if (g->hovered_node_id == node_id) g->hovered_node_id = ED_SG_ID_NONE;
    if (g->edit_node_id == node_id) { g->edit_node_id = ED_SG_ID_NONE; g->color_pop_open = false; }
    if (g->drag_node_id == node_id) { g->drag_node_id = ED_SG_ID_NONE; g->drag_mode = ED_SG_DRAG_NONE; }
    sg_mark_dirty(g);
    return true;
}

bool ed_shader_graph_would_cycle(const EdShaderGraph *g, uint32_t from_node, uint32_t to_node) {
    if (!g) return true;
    if (from_node == to_node) return true;
    int32_t start = sg_find_node_idx(g, to_node);
    int32_t goal  = sg_find_node_idx(g, from_node);
    if (start < 0 || goal < 0) return false;

    /* BFS forward from `to_node`; if we can reach `from_node`, adding from->to cycles. */
    bool visited[ED_SG_MAX_NODES];
    uint32_t queue[ED_SG_MAX_NODES];
    memset(visited, 0, sizeof(visited));
    uint32_t qh = 0u, qt = 0u;
    visited[start] = true;
    queue[qt++] = (uint32_t)start;

    while (qh < qt) {
        uint32_t cur_id = g->nodes[queue[qh++]].id;
        for (uint32_t i = 0u; i < g->link_count; ++i) {
            if (g->links[i].from_node != cur_id) continue;
            int32_t nxt = sg_find_node_idx(g, g->links[i].to_node);
            if (nxt < 0) continue;
            if (nxt == goal) return true;
            if (!visited[nxt]) {
                visited[nxt] = true;
                queue[qt++] = (uint32_t)nxt;
            }
        }
    }
    return false;
}

bool ed_shader_graph_remove_link(EdShaderGraph *g, uint32_t link_id) {
    if (!g || link_id == ED_SG_ID_NONE) return false;
    for (uint32_t i = 0u; i < g->link_count; ++i) {
        if (g->links[i].id == link_id) {
            for (uint32_t j = i + 1u; j < g->link_count; ++j) g->links[j - 1u] = g->links[j];
            g->link_count--;
            if (g->hovered_link_id == link_id) g->hovered_link_id = ED_SG_ID_NONE;
            sg_mark_dirty(g);
            return true;
        }
    }
    return false;
}

bool ed_shader_graph_disconnect_input(EdShaderGraph *g, uint32_t to_node, uint8_t to_pin) {
    int32_t li = sg_find_input_link_idx(g, to_node, to_pin);
    if (li < 0) return false;
    return ed_shader_graph_remove_link(g, g->links[li].id);
}

uint32_t ed_shader_graph_add_link(EdShaderGraph *g,
                                  uint32_t from_node, uint8_t from_pin,
                                  uint32_t to_node, uint8_t to_pin) {
    if (!g) return ED_SG_ID_NONE;
    int32_t fi = sg_find_node_idx(g, from_node);
    int32_t ti = sg_find_node_idx(g, to_node);
    if (fi < 0 || ti < 0 || fi == ti) return ED_SG_ID_NONE;

    const EdSgNodeInfo *finfo = ed_shader_graph_node_info(g->nodes[fi].type);
    const EdSgNodeInfo *tinfo = ed_shader_graph_node_info(g->nodes[ti].type);
    if (from_pin >= finfo->out_count || to_pin >= tinfo->in_count) return ED_SG_ID_NONE;
    if (ed_shader_graph_would_cycle(g, from_node, to_node)) return ED_SG_ID_NONE;

    /* Replace existing link on the destination input pin */
    int32_t existing = sg_find_input_link_idx(g, to_node, to_pin);
    if (existing >= 0) {
        if (g->links[existing].from_node == from_node && g->links[existing].from_pin == from_pin) {
            return g->links[existing].id;
        }
        g->links[existing].from_node = from_node;
        g->links[existing].from_pin  = from_pin;
        sg_mark_dirty(g);
        return g->links[existing].id;
    }

    if (g->link_count >= ED_SG_MAX_LINKS) return ED_SG_ID_NONE;
    if (g->next_link_id == 0u || g->next_link_id == ED_SG_ID_NONE) g->next_link_id = 1u;
    EdSgLink *l = &g->links[g->link_count++];
    memset(l, 0, sizeof(*l));
    l->id        = g->next_link_id++;
    l->from_node = from_node;
    l->from_pin  = from_pin;
    l->to_node   = to_node;
    l->to_pin    = to_pin;
    sg_mark_dirty(g);
    return l->id;
}

bool ed_shader_graph_topo_sort(const EdShaderGraph *g,
                               uint32_t out_order[ED_SG_MAX_NODES],
                               uint32_t *out_count) {
    if (out_count) *out_count = 0u;
    if (!g) return false;
    uint32_t n = g->node_count;
    if (n > ED_SG_MAX_NODES) n = ED_SG_MAX_NODES;

    uint32_t indeg[ED_SG_MAX_NODES];
    memset(indeg, 0, sizeof(indeg));
    for (uint32_t i = 0u; i < g->link_count; ++i) {
        int32_t fi = sg_find_node_idx(g, g->links[i].from_node);
        int32_t ti = sg_find_node_idx(g, g->links[i].to_node);
        if (fi >= 0 && ti >= 0) indeg[ti]++;
    }

    uint32_t queue[ED_SG_MAX_NODES];
    uint32_t qh = 0u, qt = 0u;
    for (uint32_t i = 0u; i < n; ++i) {
        if (indeg[i] == 0u) queue[qt++] = i;
    }

    uint32_t cnt = 0u;
    while (qh < qt) {
        uint32_t u = queue[qh++];
        if (out_order) out_order[cnt] = u;
        cnt++;
        uint32_t uid = g->nodes[u].id;
        for (uint32_t i = 0u; i < g->link_count; ++i) {
            if (g->links[i].from_node != uid) continue;
            int32_t vi = sg_find_node_idx(g, g->links[i].to_node);
            if (vi >= 0 && indeg[vi] > 0u) {
                indeg[vi]--;
                if (indeg[vi] == 0u) queue[qt++] = (uint32_t)vi;
            }
        }
    }
    if (out_count) *out_count = cnt;
    return cnt == n;
}

typedef struct SgPlan {
    uint32_t order[ED_SG_MAX_NODES];
    uint32_t order_count;
    int32_t  out_idx;
    bool     acyclic;
    bool     reachable[ED_SG_MAX_NODES];
    bool     out_used[ED_SG_MAX_NODES][ED_SG_MAX_OUTPUTS];
    int8_t   src_node[ED_SG_MAX_NODES][ED_SG_MAX_INPUTS];
    uint8_t  src_pin[ED_SG_MAX_NODES][ED_SG_MAX_INPUTS];
    EdSgType out_type[ED_SG_MAX_NODES][ED_SG_MAX_OUTPUTS];
} SgPlan;

static inline EdSgType sg_in_eff_type(const EdShaderGraph *g, const SgPlan *pl,
                                      uint32_t ni, uint8_t pin) {
    int8_t sn = pl->src_node[ni][pin];
    if (sn >= 0) return pl->out_type[sn][pl->src_pin[ni][pin]];
    return ed_shader_graph_node_info(g->nodes[ni].type)->inputs[pin].type;
}

static inline EdSgType sg_promote(EdSgType a, EdSgType b) {
    return ((uint8_t)a >= (uint8_t)b) ? a : b;
}

static void sg_build_plan(const EdShaderGraph *g, SgPlan *pl) {
    memset(pl, 0, sizeof(*pl));
    for (uint32_t i = 0u; i < ED_SG_MAX_NODES; ++i) {
        for (uint32_t p = 0u; p < ED_SG_MAX_INPUTS; ++p) pl->src_node[i][p] = -1;
    }
    pl->out_idx = sg_find_node_idx(g, g->output_node_id);
    if (pl->out_idx < 0) {
        for (uint32_t i = 0u; i < g->node_count; ++i) {
            if (g->nodes[i].type == ED_SG_NODE_PBR_OUTPUT) { pl->out_idx = (int32_t)i; break; }
        }
    }

    for (uint32_t i = 0u; i < g->link_count; ++i) {
        int32_t fi = sg_find_node_idx(g, g->links[i].from_node);
        int32_t ti = sg_find_node_idx(g, g->links[i].to_node);
        if (fi < 0 || ti < 0) continue;
        uint8_t fp = g->links[i].from_pin;
        uint8_t tp = g->links[i].to_pin;
        if (fp >= ed_shader_graph_node_info(g->nodes[fi].type)->out_count) continue;
        if (tp >= ed_shader_graph_node_info(g->nodes[ti].type)->in_count) continue;
        pl->src_node[ti][tp] = (int8_t)fi;
        pl->src_pin[ti][tp]  = fp;
    }

    pl->acyclic = ed_shader_graph_topo_sort(g, pl->order, &pl->order_count);

    /* Default output types first (safe fallback if cyclic) */
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        const EdSgNodeInfo *info = ed_shader_graph_node_info(g->nodes[i].type);
        for (uint8_t p = 0u; p < info->out_count; ++p) pl->out_type[i][p] = info->outputs[p].type;
    }

    /* Forward polymorphic type resolution in topo order */
    for (uint32_t k = 0u; k < pl->order_count; ++k) {
        uint32_t ni = pl->order[k];
        switch (g->nodes[ni].type) {
            case ED_SG_NODE_ADD:
            case ED_SG_NODE_MULTIPLY:
            case ED_SG_NODE_MIX:
                pl->out_type[ni][0] = sg_promote(sg_in_eff_type(g, pl, ni, 0u),
                                                 sg_in_eff_type(g, pl, ni, 1u));
                break;
            case ED_SG_NODE_REMAP:
            case ED_SG_NODE_CLAMP:
            case ED_SG_NODE_POWER:
            case ED_SG_NODE_ONE_MINUS:
                pl->out_type[ni][0] = sg_in_eff_type(g, pl, ni, 0u);
                break;
            case ED_SG_NODE_SINE: {
                EdSgType t = sg_in_eff_type(g, pl, ni, 0u);
                pl->out_type[ni][0] = t;
                pl->out_type[ni][1] = t;
                break;
            }
            case ED_SG_NODE_SMOOTHSTEP:
                pl->out_type[ni][0] = sg_in_eff_type(g, pl, ni, 2u);
                break;
            default:
                break;
        }
    }

    /* Backward reachability from PBR Surface output (prunes dead nodes & unused pins) */
    if (pl->out_idx >= 0) {
        uint32_t stack[ED_SG_MAX_NODES];
        uint32_t sp = 0u;
        pl->reachable[pl->out_idx] = true;
        stack[sp++] = (uint32_t)pl->out_idx;
        while (sp > 0u) {
            uint32_t cur = stack[--sp];
            const EdSgNodeInfo *info = ed_shader_graph_node_info(g->nodes[cur].type);
            for (uint8_t p = 0u; p < info->in_count; ++p) {
                int8_t sn = pl->src_node[cur][p];
                if (sn < 0) continue;
                pl->out_used[sn][pl->src_pin[cur][p]] = true;
                if (!pl->reachable[sn]) {
                    pl->reachable[sn] = true;
                    stack[sp++] = (uint32_t)sn;
                }
            }
        }
    }
}

void ed_shader_graph_resolve_types(const EdShaderGraph *g,
                                   EdSgType out_types[ED_SG_MAX_NODES][ED_SG_MAX_OUTPUTS]) {
    if (!g || !out_types) return;
    SgPlan pl;
    sg_build_plan(g, &pl);
    memcpy(out_types, pl.out_type, sizeof(pl.out_type));
}

/* -------------------------------------------------------------------------- */
/* 7. Standalone MSL 3.2 Emitter                                              */
/* -------------------------------------------------------------------------- */

typedef struct SgBuf {
    char  *data;
    size_t cap;
    size_t len;
    bool   overflow;
} SgBuf;

static void sg_buf_fmt(SgBuf *b, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void sg_buf_fmt(SgBuf *b, const char *fmt, ...) {
    if (b->overflow || b->len >= b->cap) { b->overflow = true; return; }
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(b->data + b->len, b->cap - b->len, fmt, ap);
    va_end(ap);
    if (n < 0 || (size_t)n >= b->cap - b->len) {
        b->overflow = true;
        b->len = b->cap - 1u;
        b->data[b->len] = '\0';
        return;
    }
    b->len += (size_t)n;
}

static void sg_coerce_expr(char dst[160], const char *expr, EdSgType src, EdSgType target) {
    if (src == target) {
        snprintf(dst, 160u, "%s", expr);
        return;
    }
    switch (target) {
        case ED_SG_TYPE_FLOAT:
            if (src == ED_SG_TYPE_FLOAT2)
                snprintf(dst, 160u, "(%s).x", expr);
            else if (src == ED_SG_TYPE_FLOAT3)
                snprintf(dst, 160u, "dot((%s), float3(0.2126f, 0.7152f, 0.0722f))", expr);
            else
                snprintf(dst, 160u, "dot((%s).xyz, float3(0.2126f, 0.7152f, 0.0722f))", expr);
            break;
        case ED_SG_TYPE_FLOAT2:
            if (src == ED_SG_TYPE_FLOAT)
                snprintf(dst, 160u, "float2(%s)", expr);
            else
                snprintf(dst, 160u, "(%s).xy", expr);
            break;
        case ED_SG_TYPE_FLOAT3:
            if (src == ED_SG_TYPE_FLOAT)
                snprintf(dst, 160u, "float3(%s)", expr);
            else if (src == ED_SG_TYPE_FLOAT2)
                snprintf(dst, 160u, "float3((%s), 0.0f)", expr);
            else
                snprintf(dst, 160u, "(%s).xyz", expr);
            break;
        case ED_SG_TYPE_FLOAT4:
            if (src == ED_SG_TYPE_FLOAT)
                snprintf(dst, 160u, "float4(%s)", expr);
            else if (src == ED_SG_TYPE_FLOAT2)
                snprintf(dst, 160u, "float4((%s), 0.0f, 1.0f)", expr);
            else
                snprintf(dst, 160u, "float4((%s), 1.0f)", expr);
            break;
        case ED_SG_TYPE_COUNT:
            snprintf(dst, 160u, "%s", expr);
            break;
    }
}

static void sg_input_expr(const EdShaderGraph *g, const SgPlan *pl,
                          uint32_t ni, uint8_t pin, EdSgType want, char dst[160]) {
    int8_t sn = pl->src_node[ni][pin];
    if (sn >= 0) {
        uint8_t sp = pl->src_pin[ni][pin];
        char raw[48];
        snprintf(raw, sizeof(raw), "n%u_o%u", g->nodes[sn].id, (unsigned)sp);
        sg_coerce_expr(dst, raw, pl->out_type[sn][sp], want);
        return;
    }
    const EdSgNode *n = &g->nodes[ni];
    const EdSgPinDesc *pd = &ed_shader_graph_node_info(n->type)->inputs[pin];
    char raw[128];
    if (pd->uses_semantic) {
        if (n->type == ED_SG_NODE_FBM_NOISE || n->type == ED_SG_NODE_VORONOI) {
            snprintf(raw, sizeof(raw), "uv");
        } else if (n->type == ED_SG_NODE_FRESNEL && pin == 0u) {
            snprintf(raw, sizeof(raw), "normal");
        } else {
            snprintf(raw, sizeof(raw), "view_dir");
        }
        sg_coerce_expr(dst, raw, pd->type, want);
        return;
    }
    char fx[32], fy[32], fz[32], fw[32];
    sg_fmt_f(fx, n->in_val[pin][0]);
    sg_fmt_f(fy, n->in_val[pin][1]);
    sg_fmt_f(fz, n->in_val[pin][2]);
    sg_fmt_f(fw, n->in_val[pin][3]);
    switch (pd->type) {
        case ED_SG_TYPE_FLOAT:  snprintf(raw, sizeof(raw), "%s", fx); break;
        case ED_SG_TYPE_FLOAT2: snprintf(raw, sizeof(raw), "float2(%s, %s)", fx, fy); break;
        case ED_SG_TYPE_FLOAT3: snprintf(raw, sizeof(raw), "float3(%s, %s, %s)", fx, fy, fz); break;
        case ED_SG_TYPE_FLOAT4: snprintf(raw, sizeof(raw), "float4(%s, %s, %s, %s)", fx, fy, fz, fw); break;
        case ED_SG_TYPE_COUNT:  snprintf(raw, sizeof(raw), "%s", fx); break;
    }
    sg_coerce_expr(dst, raw, pd->type, want);
}

bool ed_shader_graph_emit_msl(const EdShaderGraph *g,
                              char *out_buf, size_t cap, size_t *out_len) {
    if (out_len) *out_len = 0u;
    if (!g || !out_buf || cap < 256u) return false;
    out_buf[0] = '\0';

    SgPlan pl;
    sg_build_plan(g, &pl);
    if (!pl.acyclic || pl.out_idx < 0) return false;

    bool need_fbm = false, need_vor = false;
    uint32_t active_nodes = 0u;
    for (uint32_t k = 0u; k < pl.order_count; ++k) {
        uint32_t ni = pl.order[k];
        if (!pl.reachable[ni]) continue;
        active_nodes++;
        if (g->nodes[ni].type == ED_SG_NODE_FBM_NOISE) need_fbm = true;
        if (g->nodes[ni].type == ED_SG_NODE_VORONOI)   need_vor = true;
    }

    SgBuf b = { out_buf, cap, 0u, false };
    sg_buf_fmt(&b,
        "// Auto-generated by bow Shader Graph (MSL 3.2) — %s\n"
        "// Active nodes: %u / %u | Links: %u\n"
        "#include <metal_stdlib>\n"
        "using namespace metal;\n\n"
        "struct EdSgSurface {\n"
        "    float3 base_color;\n"
        "    float  metallic;\n"
        "    float  roughness;\n"
        "    float  normal_str;\n"
        "    float3 emissive;\n"
        "    float  ao;\n"
        "};\n\n"
        "inline float3 sg_safe_norm(float3 v) {\n"
        "    float l2 = dot(v, v);\n"
        "    return (l2 > 1e-10f) ? (v * rsqrt(l2)) : float3(0.0f, 1.0f, 0.0f);\n"
        "}\n\n",
        g->name[0] ? g->name : "Untitled", active_nodes, g->node_count, g->link_count);

    if (need_fbm) {
        sg_buf_fmt(&b,
            "inline float sg_hash21(float2 p) {\n"
            "    p = fract(p * float2(123.34f, 456.21f));\n"
            "    p += dot(p, p + 45.32f);\n"
            "    return fract(p.x * p.y);\n"
            "}\n\n"
            "inline float sg_vnoise(float2 p) {\n"
            "    float2 i = floor(p);\n"
            "    float2 f = fract(p);\n"
            "    float2 u = f * f * (3.0f - 2.0f * f);\n"
            "    float a = sg_hash21(i);\n"
            "    float bv = sg_hash21(i + float2(1.0f, 0.0f));\n"
            "    float c = sg_hash21(i + float2(0.0f, 1.0f));\n"
            "    float d = sg_hash21(i + float2(1.0f, 1.0f));\n"
            "    return mix(mix(a, bv, u.x), mix(c, d, u.x), u.y);\n"
            "}\n\n"
            "inline float sg_fbm(float2 p, float detail) {\n"
            "    float oct = clamp(detail, 1.0f, 6.0f);\n"
            "    float sum = 0.0f;\n"
            "    float amp = 0.5f;\n"
            "    float norm = 0.0f;\n"
            "    for (int i = 0; i < 6; ++i) {\n"
            "        float w = saturate(oct - float(i));\n"
            "        if (w <= 0.0f) break;\n"
            "        sum += sg_vnoise(p) * amp * w;\n"
            "        norm += amp * w;\n"
            "        p = float2(p.x * 1.6f - p.y * 1.2f, p.x * 1.2f + p.y * 1.6f) + float2(17.1f, 31.7f);\n"
            "        amp *= 0.5f;\n"
            "    }\n"
            "    return (norm > 1e-5f) ? saturate(sum / norm) : 0.0f;\n"
            "}\n\n");
    }

    if (need_vor) {
        sg_buf_fmt(&b,
            "inline float2 sg_hash22(float2 p) {\n"
            "    float3 p3 = fract(float3(p.x, p.y, p.x) * float3(0.1031f, 0.1030f, 0.0973f));\n"
            "    p3 += dot(p3, p3.yzx + 33.33f);\n"
            "    return fract((p3.xx + p3.yz) * p3.zy);\n"
            "}\n\n"
            "// Returns float3(edge_f2_minus_f1, cell_f1, cell_id)\n"
            "inline float3 sg_voronoi(float2 p, float jitter) {\n"
            "    float2 n = floor(p);\n"
            "    float2 f = fract(p);\n"
            "    float j = saturate(jitter);\n"
            "    float f1 = 8.0f;\n"
            "    float f2 = 8.0f;\n"
            "    float cid = 0.0f;\n"
            "    for (int y = -1; y <= 1; ++y) {\n"
            "        for (int x = -1; x <= 1; ++x) {\n"
            "            float2 g = float2(float(x), float(y));\n"
            "            float2 o = sg_hash22(n + g);\n"
            "            float2 r = g + mix(float2(0.5f), o, j) - f;\n"
            "            float d = length(r);\n"
            "            if (d < f1) { f2 = f1; f1 = d; cid = o.x; }\n"
            "            else if (d < f2) { f2 = d; }\n"
            "        }\n"
            "    }\n"
            "    return float3(saturate(f2 - f1), saturate(f1), cid);\n"
            "}\n\n");
    }

    sg_buf_fmt(&b,
        "inline EdSgSurface eval_user_surface_pbr(\n"
        "    float2 uv,\n"
        "    float3 world_pos,\n"
        "    float3 normal,\n"
        "    float3 view_dir,\n"
        "    float4 vertex_color,\n"
        "    float  time_s)\n"
        "{\n"
        "    (void)uv; (void)world_pos; (void)normal;\n"
        "    (void)view_dir; (void)vertex_color; (void)time_s;\n");

    char e0[160], e1[160], e2[160], e3[160], e4[160], e5[160];
    for (uint32_t k = 0u; k < pl.order_count; ++k) {
        uint32_t ni = pl.order[k];
        if (!pl.reachable[ni]) continue;
        const EdSgNode *n = &g->nodes[ni];
        const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
        uint32_t id = n->id;
        EdSgType ot = pl.out_type[ni][0];
        const char *tn = ed_shader_graph_type_name(ot);

        sg_buf_fmt(&b, "    // [%u] %s\n", id, info->title);
        switch (n->type) {
            case ED_SG_NODE_UV:
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float2 n%u_o0 = uv;\n", id);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float  n%u_o1 = uv.x;\n", id);
                if (pl.out_used[ni][2]) sg_buf_fmt(&b, "    const float  n%u_o2 = uv.y;\n", id);
                break;
            case ED_SG_NODE_WORLD_POS:
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float3 n%u_o0 = world_pos;\n", id);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float2 n%u_o1 = world_pos.xz;\n", id);
                if (pl.out_used[ni][2]) sg_buf_fmt(&b, "    const float  n%u_o2 = world_pos.y;\n", id);
                break;
            case ED_SG_NODE_NORMAL:
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float3 n%u_o0 = sg_safe_norm(normal);\n", id);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float  n%u_o1 = sg_safe_norm(normal).y;\n", id);
                break;
            case ED_SG_NODE_VIEW_DIR:
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float3 n%u_o0 = sg_safe_norm(view_dir);\n", id);
                break;
            case ED_SG_NODE_TIME:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT, e0);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float n%u_o0 = time_s * (%s);\n", id, e0);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float n%u_o1 = sin(time_s * (%s));\n", id, e0);
                break;
            case ED_SG_NODE_FLOAT:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT, e0);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float n%u_o0 = %s;\n", id, e0);
                break;
            case ED_SG_NODE_COLOR:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT3, e0);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float3 n%u_o0 = %s;\n", id, e0);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float4 n%u_o1 = float4((%s), 1.0f);\n", id, e0);
                break;
            case ED_SG_NODE_VERTEX_COLOR:
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float4 n%u_o0 = vertex_color;\n", id);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float3 n%u_o1 = vertex_color.xyz;\n", id);
                if (pl.out_used[ni][2]) sg_buf_fmt(&b, "    const float  n%u_o2 = vertex_color.w;\n", id);
                break;
            case ED_SG_NODE_ADD:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ot, e1);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const %s n%u_o0 = (%s) + (%s);\n", tn, id, e0, e1);
                break;
            case ED_SG_NODE_MULTIPLY:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ot, e1);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const %s n%u_o0 = (%s) * (%s);\n", tn, id, e0, e1);
                break;
            case ED_SG_NODE_MIX:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ot, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                if (pl.out_used[ni][0])
                    sg_buf_fmt(&b, "    const %s n%u_o0 = mix((%s), (%s), saturate(%s));\n", tn, id, e0, e1, e2);
                break;
            case ED_SG_NODE_REMAP:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                sg_input_expr(g, &pl, ni, 3u, ED_SG_TYPE_FLOAT, e3);
                sg_input_expr(g, &pl, ni, 4u, ED_SG_TYPE_FLOAT, e4);
                if (pl.out_used[ni][0]) {
                    sg_buf_fmt(&b,
                        "    const float n%u_i0 = %s, n%u_i1 = %s;\n"
                        "    const float n%u_d  = (fabs(n%u_i1 - n%u_i0) > 1e-5f) ? (n%u_i1 - n%u_i0) : 1e-5f;\n"
                        "    const %s n%u_o0 = %s(%s) + ((%s) - %s(n%u_i0)) * %s(((%s) - (%s)) / n%u_d);\n",
                        id, e1, id, e2, id, id, id, id, id,
                        tn, id, tn, e3, e0, tn, id, tn, e4, e3, id);
                }
                break;
            case ED_SG_NODE_CLAMP:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                if (pl.out_used[ni][0]) {
                    sg_buf_fmt(&b,
                        "    const float n%u_lo = min((%s), (%s)), n%u_hi = max((%s), (%s));\n"
                        "    const %s n%u_o0 = clamp((%s), %s(n%u_lo), %s(n%u_hi));\n",
                        id, e1, e2, id, e1, e2, tn, id, e0, tn, id, tn, id);
                }
                break;
            case ED_SG_NODE_SINE:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                sg_buf_fmt(&b, "    const %s n%u_s = sin((%s) * %s(%s) + %s(%s));\n",
                           tn, id, e0, tn, e1, tn, e2);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const %s n%u_o0 = n%u_s;\n", tn, id, id);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const %s n%u_o1 = n%u_s * 0.5f + %s(0.5f);\n", tn, id, id, tn);
                break;
            case ED_SG_NODE_POWER:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                if (pl.out_used[ni][0]) {
                    sg_buf_fmt(&b, "    const %s n%u_o0 = pow(max((%s), %s(0.0f)), %s(max((%s), 0.0001f)));\n",
                               tn, id, e0, tn, tn, e1);
                }
                break;
            case ED_SG_NODE_SMOOTHSTEP:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ot, e2);
                if (pl.out_used[ni][0]) {
                    sg_buf_fmt(&b,
                        "    const float n%u_e0 = %s, n%u_e1 = %s;\n"
                        "    const float n%u_sd = (fabs(n%u_e1 - n%u_e0) > 1e-5f) ? (n%u_e1 - n%u_e0) : 1e-5f;\n"
                        "    const %s n%u_st = clamp(((%s) - %s(n%u_e0)) / %s(n%u_sd), %s(0.0f), %s(1.0f));\n"
                        "    const %s n%u_o0 = n%u_st * n%u_st * (%s(3.0f) - %s(2.0f) * n%u_st);\n",
                        id, e0, id, e1, id, id, id, id, id,
                        tn, id, e2, tn, id, tn, id, tn, tn,
                        tn, id, id, id, tn, tn, id);
                }
                break;
            case ED_SG_NODE_ONE_MINUS:
                sg_input_expr(g, &pl, ni, 0u, ot, e0);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const %s n%u_o0 = %s(1.0f) - (%s);\n", tn, id, tn, e0);
                break;
            case ED_SG_NODE_FBM_NOISE:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT2, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                sg_input_expr(g, &pl, ni, 3u, ED_SG_TYPE_FLOAT2, e3);
                if (pl.out_used[ni][0]) {
                    sg_buf_fmt(&b, "    const float n%u_o0 = sg_fbm((%s) * (%s) + (%s), (%s));\n",
                               id, e0, e1, e3, e2);
                }
                break;
            case ED_SG_NODE_VORONOI:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT2, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                sg_buf_fmt(&b, "    const float3 n%u_vor = sg_voronoi((%s) * (%s), (%s));\n",
                           id, e0, e1, e2);
                if (pl.out_used[ni][0]) sg_buf_fmt(&b, "    const float n%u_o0 = n%u_vor.x;\n", id, id);
                if (pl.out_used[ni][1]) sg_buf_fmt(&b, "    const float n%u_o1 = n%u_vor.y;\n", id, id);
                if (pl.out_used[ni][2]) sg_buf_fmt(&b, "    const float n%u_o2 = n%u_vor.z;\n", id, id);
                break;
            case ED_SG_NODE_FRESNEL:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT3, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT3, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                sg_input_expr(g, &pl, ni, 3u, ED_SG_TYPE_FLOAT, e3);
                if (pl.out_used[ni][0]) {
                    sg_buf_fmt(&b,
                        "    const float n%u_ndv = saturate(dot(sg_safe_norm(%s), sg_safe_norm(%s)));\n"
                        "    const float n%u_fb  = saturate(%s);\n"
                        "    const float n%u_o0  = saturate(n%u_fb + (1.0f - n%u_fb) * pow(max(1.0f - n%u_ndv, 0.0f), max((%s), 0.001f)));\n",
                        id, e0, e1, id, e3, id, id, id, id, e2);
                }
                break;
            case ED_SG_NODE_PBR_OUTPUT:
                sg_input_expr(g, &pl, ni, 0u, ED_SG_TYPE_FLOAT3, e0);
                sg_input_expr(g, &pl, ni, 1u, ED_SG_TYPE_FLOAT, e1);
                sg_input_expr(g, &pl, ni, 2u, ED_SG_TYPE_FLOAT, e2);
                sg_input_expr(g, &pl, ni, 3u, ED_SG_TYPE_FLOAT, e3);
                sg_input_expr(g, &pl, ni, 4u, ED_SG_TYPE_FLOAT3, e4);
                sg_input_expr(g, &pl, ni, 5u, ED_SG_TYPE_FLOAT, e5);
                sg_buf_fmt(&b,
                    "    EdSgSurface surf;\n"
                    "    surf.base_color = clamp((%s), float3(0.0f), float3(2.0f));\n"
                    "    surf.metallic   = saturate(%s);\n"
                    "    surf.roughness  = clamp((%s), 0.04f, 1.0f);\n"
                    "    surf.normal_str = clamp((%s), 0.0f, 3.0f);\n"
                    "    surf.emissive   = max((%s), float3(0.0f));\n"
                    "    surf.ao         = saturate(%s);\n"
                    "    return surf;\n",
                    e0, e1, e2, e3, e4, e5);
                break;
            case ED_SG_NODE_COUNT:
                break;
        }
    }

    sg_buf_fmt(&b,
        "}\n\n"
        "// Standalone golden-hour GGX-lit linear RGBA wrapper\n"
        "inline float4 eval_user_surface(\n"
        "    float2 uv,\n"
        "    float3 world_pos,\n"
        "    float3 normal,\n"
        "    float3 view_dir,\n"
        "    float4 vertex_color,\n"
        "    float  time_s)\n"
        "{\n"
        "    const EdSgSurface s = eval_user_surface_pbr(uv, world_pos, normal, view_dir, vertex_color, time_s);\n"
        "    const float3 N = sg_safe_norm(normal);\n"
        "    const float3 V = sg_safe_norm(view_dir);\n"
        "    const float3 L = sg_safe_norm(float3(0.58f, 0.64f, 0.50f));\n"
        "    const float3 H = sg_safe_norm(L + V);\n"
        "    const float ndl = saturate(dot(N, L));\n"
        "    const float ndv = max(saturate(dot(N, V)), 1e-4f);\n"
        "    const float ndh = saturate(dot(N, H));\n"
        "    const float vdh = saturate(dot(V, H));\n"
        "    const float a  = s.roughness * s.roughness;\n"
        "    const float a2 = a * a;\n"
        "    const float denom = ndh * ndh * (a2 - 1.0f) + 1.0f;\n"
        "    const float D = a2 / max(3.14159265f * denom * denom, 1e-5f);\n"
        "    const float k = (s.roughness + 1.0f) * (s.roughness + 1.0f) * 0.125f;\n"
        "    const float G = (ndv / (ndv * (1.0f - k) + k)) * (ndl / max(ndl * (1.0f - k) + k, 1e-4f));\n"
        "    const float3 F0 = mix(float3(0.04f), s.base_color, s.metallic);\n"
        "    const float3 F  = F0 + (float3(1.0f) - F0) * pow(max(1.0f - vdh, 0.0f), 5.0f);\n"
        "    const float3 kd = (float3(1.0f) - F) * (1.0f - s.metallic);\n"
        "    const float3 sun = float3(2.85f, 2.25f, 1.48f);\n"
        "    const float3 diff = kd * s.base_color * 0.31830989f;\n"
        "    const float3 spec = (D * G * F) / max(4.0f * ndv * ndl, 1e-4f);\n"
        "    const float3 hemi = mix(float3(0.11f, 0.08f, 0.06f), float3(0.32f, 0.25f, 0.19f), N.y * 0.5f + 0.5f);\n"
        "    const float3 amb  = (kd * s.base_color + F0 * 0.35f) * hemi * s.ao;\n"
        "    const float3 lit  = amb + (diff + spec) * sun * ndl * mix(0.45f, 1.0f, s.ao) + s.emissive;\n"
        "    return float4(lit, 1.0f);\n"
        "}\n");

    if (b.overflow) return false;
    if (out_len) *out_len = b.len;
    return true;
}

/* -------------------------------------------------------------------------- */
/* 8. Syntax Check, Clipboard & Atomic Persistence                            */
/* -------------------------------------------------------------------------- */

static bool sg_write_atomic(const char *path, const void *bytes, size_t len) {
    if (!path || !path[0] || !bytes) return false;
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        if (!nsPath) return false;
        NSString *dir = [nsPath stringByDeletingLastPathComponent];
        if (dir.length > 0) {
            NSError *err = nil;
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:&err];
            if (err) return false;
        }
        char tmp_path[ED_SG_PATH_CAP + 32u];
        snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d", path, (int)getpid());
        int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) return false;
        const uint8_t *p = (const uint8_t *)bytes;
        size_t rem = len;
        bool ok = true;
        while (rem > 0u) {
            ssize_t w = write(fd, p, rem);
            if (w <= 0) { ok = false; break; }
            p += (size_t)w;
            rem -= (size_t)w;
        }
        if (ok) {
#ifdef F_FULLFSYNC
            if (fcntl(fd, F_FULLFSYNC) != 0) (void)fsync(fd);
#else
            (void)fsync(fd);
#endif
        }
        if (close(fd) != 0) ok = false;
        if (ok && rename(tmp_path, path) != 0) ok = false;
        if (!ok) (void)unlink(tmp_path);
        return ok;
    }
}

bool ed_shader_graph_check_msl_syntax(const char *msl_src,
                                      char *out_diag, size_t diag_cap) {
    if (out_diag && diag_cap > 0u) out_diag[0] = '\0';
    if (!msl_src || !msl_src[0]) {
        sg_copy(out_diag, diag_cap, "Empty MSL source.");
        return false;
    }
    @autoreleasepool {
        NSString *tmp = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSString stringWithFormat:@"bow_sg_%d_%u.metal",
                                            (int)getpid(), arc4random()]];
        NSData *data = [NSData dataWithBytes:msl_src length:strlen(msl_src)];
        if (![data writeToFile:tmp atomically:YES]) {
            sg_copy(out_diag, diag_cap, "Failed to write temp .metal file.");
            return false;
        }

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/xcrun"];
        task.arguments = @[ @"metal", @"-std=metal3.2", @"-Wall", @"-Wextra",
                            @"-Werror", @"-fsyntax-only", tmp ];
        NSMutableDictionary<NSString *, NSString *> *env =
            [[[NSProcessInfo processInfo] environment] mutableCopy];
        NSString *xcodeDev = @"/Applications/Xcode.app/Contents/Developer";
        if (!env[@"DEVELOPER_DIR"] &&
            [[NSFileManager defaultManager] fileExistsAtPath:xcodeDev]) {
            env[@"DEVELOPER_DIR"] = xcodeDev;
        }
        task.environment = env;

        NSPipe *pipe = [NSPipe pipe];
        task.standardError  = pipe;
        task.standardOutput = pipe;

        NSError *err = nil;
        bool ok = false;
        if ([task launchAndReturnError:&err]) {
            NSData *outData = [[pipe fileHandleForReading] readDataToEndOfFile];
            [task waitUntilExit];
            ok = (task.terminationStatus == 0);
            NSString *msg = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
            if (ok) {
                sg_copy(out_diag, diag_cap, "xcrun metal -std=metal3.2: OK (0 warnings)");
            } else {
                sg_copy(out_diag, diag_cap, msg.length ? msg.UTF8String : "metal syntax check failed.");
            }
        } else {
            sg_copy(out_diag, diag_cap, err.localizedDescription.UTF8String ?: "Failed to launch xcrun.");
        }
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
        return ok;
    }
}

bool ed_shader_graph_compile_msl(EdShaderGraph *g, bool run_metal_check) {
    if (!g) return false;
    size_t len = 0u;
    bool ok = ed_shader_graph_emit_msl(g, g->msl_buf, sizeof(g->msl_buf), &len);
    g->msl_len = (uint32_t)len;
    g->syntax_checked = false;
    if (!ok) {
        g->compile_ok = false;
        sg_copy(g->diag_buf, sizeof(g->diag_buf),
                "MSL emission failed (cycle, missing PBR Surface, or buffer overflow).");
    } else if (run_metal_check) {
        ok = ed_shader_graph_check_msl_syntax(g->msl_buf, g->diag_buf, sizeof(g->diag_buf));
        g->compile_ok = ok;
        g->syntax_checked = true;
    } else {
        g->compile_ok = true;
        snprintf(g->diag_buf, sizeof(g->diag_buf), "Emitted %u B MSL 3.2", g->msl_len);
    }
    if (ok) g->dirty = false;
    g->compile_gen++;
    if (g->on_compiled) g->on_compiled(g->user, g->msl_buf, len, ok);
    return ok;
}

bool ed_shader_graph_copy_msl(EdShaderGraph *g) {
    if (!g) return false;
    if (g->msl_len == 0u || g->dirty) {
        if (!ed_shader_graph_compile_msl(g, false)) return false;
    }
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:g->msl_buf
                                               length:g->msl_len
                                             encoding:NSUTF8StringEncoding];
        if (!s) return false;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb setString:s forType:NSPasteboardTypeString];
    }
}

bool ed_shader_graph_save_metal(EdShaderGraph *g, const char *path_or_null) {
    if (!g) return false;
    if (g->msl_len == 0u || g->dirty) {
        if (!ed_shader_graph_compile_msl(g, false)) return false;
    }
    const char *path = (path_or_null && path_or_null[0]) ? path_or_null : g->metal_path;
    return sg_write_atomic(path, g->msl_buf, g->msl_len);
}

bool ed_shader_graph_save_json(EdShaderGraph *g, const char *path_or_null) {
    if (!g) return false;
    const char *path = (path_or_null && path_or_null[0]) ? path_or_null : g->graph_path;
    @autoreleasepool {
        NSMutableArray *jNodes = [NSMutableArray arrayWithCapacity:g->node_count];
        for (uint32_t i = 0u; i < g->node_count; ++i) {
            const EdSgNode *n = &g->nodes[i];
            const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
            NSMutableArray *jVals = [NSMutableArray arrayWithCapacity:info->in_count];
            for (uint8_t p = 0u; p < info->in_count; ++p) {
                [jVals addObject:@[
                    @(sg_safe_f(n->in_val[p][0])),
                    @(sg_safe_f(n->in_val[p][1])),
                    @(sg_safe_f(n->in_val[p][2])),
                    @(sg_safe_f(n->in_val[p][3]))
                ]];
            }
            [jNodes addObject:@{
                @"id": @(n->id),
                @"type": [NSString stringWithUTF8String:info->slug],
                @"x": @(sg_safe_f(n->pos.x)),
                @"y": @(sg_safe_f(n->pos.y)),
                @"inputs": jVals
            }];
        }
        NSMutableArray *jLinks = [NSMutableArray arrayWithCapacity:g->link_count];
        for (uint32_t i = 0u; i < g->link_count; ++i) {
            const EdSgLink *l = &g->links[i];
            [jLinks addObject:@{
                @"from": @(l->from_node),
                @"from_pin": @(l->from_pin),
                @"to": @(l->to_node),
                @"to_pin": @(l->to_pin)
            }];
        }
        NSDictionary *root = @{
            @"schema": @(ED_SG_SCHEMA),
            @"name": [NSString stringWithUTF8String:(g->name[0] ? g->name : "Untitled")],
            @"nodes": jNodes,
            @"links": jLinks
        };
        NSError *err = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:&err];
        if (!data || err) return false;
        return sg_write_atomic(path, data.bytes, data.length);
    }
}

bool ed_shader_graph_load_json(EdShaderGraph *g, const char *path_or_null) {
    if (!g) return false;
    const char *path = (path_or_null && path_or_null[0]) ? path_or_null : g->graph_path;
    @autoreleasepool {
        NSString *nsPath = [NSString stringWithUTF8String:path];
        NSData *data = nsPath ? [NSData dataWithContentsOfFile:nsPath] : nil;
        if (!data) return false;
        NSError *err = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (err || ![obj isKindOfClass:[NSDictionary class]]) return false;
        NSDictionary *root = (NSDictionary *)obj;
        NSArray *jNodes = [root[@"nodes"] isKindOfClass:[NSArray class]] ? root[@"nodes"] : nil;
        NSArray *jLinks = [root[@"links"] isKindOfClass:[NSArray class]] ? root[@"links"] : nil;
        if (!jNodes) return false;

        g->node_count     = 0u;
        g->link_count     = 0u;
        g->next_node_id   = 1u;
        g->next_link_id   = 1u;
        g->output_node_id = ED_SG_ID_NONE;
        g->selected_id    = ED_SG_ID_NONE;
        g->active_preset  = -1;
        g->color_pop_open = false;
        g->add_menu_open  = false;
        g->drag_mode      = ED_SG_DRAG_NONE;

        NSString *nm = [root[@"name"] isKindOfClass:[NSString class]] ? root[@"name"] : @"Loaded Graph";
        sg_copy(g->name, sizeof(g->name), nm.UTF8String);

        for (id item in jNodes) {
            if (g->node_count >= ED_SG_MAX_NODES) break;
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *dn = (NSDictionary *)item;
            NSString *slug = [dn[@"type"] isKindOfClass:[NSString class]] ? dn[@"type"] : nil;
            int32_t ti = sg_find_node_type_by_slug(slug.UTF8String);
            if (ti < 0) continue;
            EdSgNodeType nt = (EdSgNodeType)ti;
            if (nt == ED_SG_NODE_PBR_OUTPUT && g->output_node_id != ED_SG_ID_NONE) continue;

            uint32_t nid = [dn[@"id"] respondsToSelector:@selector(unsignedIntValue)]
                           ? [dn[@"id"] unsignedIntValue] : g->next_node_id;
            if (nid == 0u || nid == ED_SG_ID_NONE || sg_find_node_idx(g, nid) >= 0) {
                nid = g->next_node_id;
            }
            if (nid >= g->next_node_id) g->next_node_id = nid + 1u;

            const EdSgNodeInfo *info = ed_shader_graph_node_info(nt);
            EdSgNode *n = &g->nodes[g->node_count++];
            memset(n, 0, sizeof(*n));
            n->id    = nid;
            n->type  = nt;
            n->pos.x = [dn[@"x"] respondsToSelector:@selector(floatValue)] ? sg_safe_f([dn[@"x"] floatValue]) : 0.0f;
            n->pos.y = [dn[@"y"] respondsToSelector:@selector(floatValue)] ? sg_safe_f([dn[@"y"] floatValue]) : 0.0f;
            for (uint8_t p = 0u; p < info->in_count; ++p) {
                memcpy(n->in_val[p], info->inputs[p].def, sizeof(float) * 4u);
            }
            NSArray *jVals = [dn[@"inputs"] isKindOfClass:[NSArray class]] ? dn[@"inputs"] : nil;
            if (jVals) {
                for (uint8_t p = 0u; p < info->in_count && p < jVals.count; ++p) {
                    id row = jVals[p];
                    if ([row isKindOfClass:[NSArray class]]) {
                        NSArray *arr = (NSArray *)row;
                        for (uint8_t c = 0u; c < 4u && c < arr.count; ++c) {
                            if ([arr[c] respondsToSelector:@selector(floatValue)]) {
                                n->in_val[p][c] = sg_safe_f([arr[c] floatValue]);
                            }
                        }
                    }
                }
            }
            if (nt == ED_SG_NODE_PBR_OUTPUT) g->output_node_id = nid;
        }

        if (g->output_node_id == ED_SG_ID_NONE) {
            if (g->node_count >= ED_SG_MAX_NODES) g->node_count = ED_SG_MAX_NODES - 1u;
            (void)ed_shader_graph_add_node(g, ED_SG_NODE_PBR_OUTPUT, (EdVec2){ 420.0f, 0.0f });
        }

        if (jLinks) {
            for (id item in jLinks) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *dl = (NSDictionary *)item;
                uint32_t fn = [dl[@"from"] unsignedIntValue];
                uint8_t  fp = (uint8_t)[dl[@"from_pin"] unsignedIntValue];
                uint32_t tn = [dl[@"to"] unsignedIntValue];
                uint8_t  tp = (uint8_t)[dl[@"to_pin"] unsignedIntValue];
                (void)ed_shader_graph_add_link(g, fn, fp, tn, tp);
            }
        }

        g->needs_fit = true;
        (void)ed_shader_graph_compile_msl(g, false);
        ed_shader_graph_refresh_swatch(g, g->time_s);
        return true;
    }
}

/* -------------------------------------------------------------------------- */
/* 9. CPU Evaluation, 64x64 Preview Swatch & EdMatOverride Bridge             */
/* -------------------------------------------------------------------------- */

static inline SgV4 sg_v4_norm3(SgV4 v) {
    float l2 = v.x * v.x + v.y * v.y + v.z * v.z;
    if (l2 > 1e-10f) {
        float inv = 1.0f / sqrtf(l2);
        return (SgV4){ v.x * inv, v.y * inv, v.z * inv, 0.0f };
    }
    return (SgV4){ 0.0f, 1.0f, 0.0f, 0.0f };
}

static inline float sg_cpu_hash21(float px, float py) {
    px = sg_fractf(px * 123.34f);
    py = sg_fractf(py * 456.21f);
    float d = px * (px + 45.32f) + py * (py + 45.32f);
    px += d; py += d;
    return sg_fractf(px * py);
}

static inline float sg_cpu_vnoise(float px, float py) {
    float ix = floorf(px), iy = floorf(py);
    float fx = px - ix,    fy = py - iy;
    float ux = fx * fx * (3.0f - 2.0f * fx);
    float uy = fy * fy * (3.0f - 2.0f * fy);
    float a = sg_cpu_hash21(ix, iy);
    float b = sg_cpu_hash21(ix + 1.0f, iy);
    float c = sg_cpu_hash21(ix, iy + 1.0f);
    float d = sg_cpu_hash21(ix + 1.0f, iy + 1.0f);
    return sg_lerpf(sg_lerpf(a, b, ux), sg_lerpf(c, d, ux), uy);
}

static float sg_cpu_fbm(float px, float py, float detail) {
    float oct = sg_clampf(detail, 1.0f, 6.0f);
    float sum = 0.0f, amp = 0.5f, norm = 0.0f;
    for (int i = 0; i < 6; ++i) {
        float w = sg_satf(oct - (float)i);
        if (w <= 0.0f) break;
        sum  += sg_cpu_vnoise(px, py) * amp * w;
        norm += amp * w;
        float nx = px * 1.6f - py * 1.2f + 17.1f;
        float ny = px * 1.2f + py * 1.6f + 31.7f;
        px = nx; py = ny;
        amp *= 0.5f;
    }
    return (norm > 1e-5f) ? sg_satf(sum / norm) : 0.0f;
}

static inline void sg_cpu_hash22(float px, float py, float *ox, float *oy) {
    float p0 = sg_fractf(px * 0.1031f);
    float p1 = sg_fractf(py * 0.1030f);
    float p2 = sg_fractf(px * 0.0973f);
    float d  = p0 * (p1 + 33.33f) + p1 * (p2 + 33.33f) + p2 * (p0 + 33.33f);
    p0 += d; p1 += d; p2 += d;
    *ox = sg_fractf((p0 + p1) * p2);
    *oy = sg_fractf((p0 + p2) * p1);
}

static SgV4 sg_cpu_voronoi(float px, float py, float jitter) {
    float nx = floorf(px), ny = floorf(py);
    float fx = px - nx,    fy = py - ny;
    float j  = sg_satf(jitter);
    float f1 = 8.0f, f2 = 8.0f, cid = 0.0f;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float ox, oy;
            sg_cpu_hash22(nx + (float)x, ny + (float)y, &ox, &oy);
            float rx = (float)x + sg_lerpf(0.5f, ox, j) - fx;
            float ry = (float)y + sg_lerpf(0.5f, oy, j) - fy;
            float d  = sqrtf(rx * rx + ry * ry);
            if (d < f1) { f2 = f1; f1 = d; cid = ox; }
            else if (d < f2) { f2 = d; }
        }
    }
    return (SgV4){ sg_satf(f2 - f1), sg_satf(f1), cid, 0.0f };
}

static inline SgV4 sg_cpu_coerce(SgV4 v, EdSgType src, EdSgType dst) {
    if (src == dst) return v;
    switch (dst) {
        case ED_SG_TYPE_FLOAT: {
            float s = (src == ED_SG_TYPE_FLOAT2)
                      ? v.x
                      : (v.x * 0.2126f + v.y * 0.7152f + v.z * 0.0722f);
            return (SgV4){ s, s, s, s };
        }
        case ED_SG_TYPE_FLOAT2:
            return (src == ED_SG_TYPE_FLOAT) ? (SgV4){ v.x, v.x, 0.0f, 0.0f }
                                             : (SgV4){ v.x, v.y, 0.0f, 0.0f };
        case ED_SG_TYPE_FLOAT3:
            if (src == ED_SG_TYPE_FLOAT)  return (SgV4){ v.x, v.x, v.x, 0.0f };
            if (src == ED_SG_TYPE_FLOAT2) return (SgV4){ v.x, v.y, 0.0f, 0.0f };
            return (SgV4){ v.x, v.y, v.z, 0.0f };
        case ED_SG_TYPE_FLOAT4:
            if (src == ED_SG_TYPE_FLOAT)  return (SgV4){ v.x, v.x, v.x, v.x };
            if (src == ED_SG_TYPE_FLOAT2) return (SgV4){ v.x, v.y, 0.0f, 1.0f };
            return (SgV4){ v.x, v.y, v.z, 1.0f };
        case ED_SG_TYPE_COUNT:
            break;
    }
    return v;
}

static inline SgV4 sg_cpu_in(const EdShaderGraph *g, const SgPlan *pl,
                             const SgV4 regs[ED_SG_MAX_NODES][ED_SG_MAX_OUTPUTS],
                             const EdSgEvalInput *in,
                             uint32_t ni, uint8_t pin, EdSgType want) {
    int8_t sn = pl->src_node[ni][pin];
    if (sn >= 0) {
        uint8_t sp = pl->src_pin[ni][pin];
        return sg_cpu_coerce(regs[sn][sp], pl->out_type[sn][sp], want);
    }
    const EdSgNode *n = &g->nodes[ni];
    const EdSgPinDesc *pd = &ed_shader_graph_node_info(n->type)->inputs[pin];
    SgV4 raw;
    if (pd->uses_semantic) {
        if (n->type == ED_SG_NODE_FBM_NOISE || n->type == ED_SG_NODE_VORONOI) {
            raw = (SgV4){ in->uv[0], in->uv[1], 0.0f, 0.0f };
        } else if (n->type == ED_SG_NODE_FRESNEL && pin == 0u) {
            raw = (SgV4){ in->normal[0], in->normal[1], in->normal[2], 0.0f };
        } else {
            raw = (SgV4){ in->view_dir[0], in->view_dir[1], in->view_dir[2], 0.0f };
        }
    } else {
        raw = (SgV4){ n->in_val[pin][0], n->in_val[pin][1], n->in_val[pin][2], n->in_val[pin][3] };
    }
    return sg_cpu_coerce(raw, pd->type, want);
}

static void sg_eval_with_plan(const EdShaderGraph *g, const SgPlan *pl,
                              const EdSgEvalInput *in, EdSgSurfaceOut *out) {
    memset(out, 0, sizeof(*out));
    out->base_color[0] = 0.72f; out->base_color[1] = 0.66f;
    out->base_color[2] = 0.56f; out->base_color[3] = 1.0f;
    out->roughness = 0.5f; out->normal_str = 1.0f; out->ao = 1.0f;
    if (pl->out_idx < 0) return;

    SgV4 regs[ED_SG_MAX_NODES][ED_SG_MAX_OUTPUTS];
    for (uint32_t k = 0u; k < pl->order_count; ++k) {
        uint32_t ni = pl->order[k];
        if (!pl->reachable[ni]) continue;
        const EdSgNode *n = &g->nodes[ni];
        EdSgType ot = pl->out_type[ni][0];
        switch (n->type) {
            case ED_SG_NODE_UV:
                regs[ni][0] = (SgV4){ in->uv[0], in->uv[1], 0.0f, 0.0f };
                regs[ni][1] = (SgV4){ in->uv[0], in->uv[0], in->uv[0], in->uv[0] };
                regs[ni][2] = (SgV4){ in->uv[1], in->uv[1], in->uv[1], in->uv[1] };
                break;
            case ED_SG_NODE_WORLD_POS:
                regs[ni][0] = (SgV4){ in->world_pos[0], in->world_pos[1], in->world_pos[2], 0.0f };
                regs[ni][1] = (SgV4){ in->world_pos[0], in->world_pos[2], 0.0f, 0.0f };
                regs[ni][2] = (SgV4){ in->world_pos[1], in->world_pos[1], in->world_pos[1], in->world_pos[1] };
                break;
            case ED_SG_NODE_NORMAL: {
                SgV4 nn = sg_v4_norm3((SgV4){ in->normal[0], in->normal[1], in->normal[2], 0.0f });
                regs[ni][0] = nn;
                regs[ni][1] = (SgV4){ nn.y, nn.y, nn.y, nn.y };
                break;
            }
            case ED_SG_NODE_VIEW_DIR:
                regs[ni][0] = sg_v4_norm3((SgV4){ in->view_dir[0], in->view_dir[1], in->view_dir[2], 0.0f });
                break;
            case ED_SG_NODE_TIME: {
                float t = in->time_s * sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT).x;
                float s = sinf(t);
                regs[ni][0] = (SgV4){ t, t, t, t };
                regs[ni][1] = (SgV4){ s, s, s, s };
                break;
            }
            case ED_SG_NODE_FLOAT: {
                float v = sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT).x;
                regs[ni][0] = (SgV4){ v, v, v, v };
                break;
            }
            case ED_SG_NODE_COLOR: {
                SgV4 c = sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT3);
                regs[ni][0] = c;
                regs[ni][1] = (SgV4){ c.x, c.y, c.z, 1.0f };
                break;
            }
            case ED_SG_NODE_VERTEX_COLOR: {
                SgV4 c = { in->vertex_color[0], in->vertex_color[1], in->vertex_color[2], in->vertex_color[3] };
                regs[ni][0] = c;
                regs[ni][1] = (SgV4){ c.x, c.y, c.z, 0.0f };
                regs[ni][2] = (SgV4){ c.w, c.w, c.w, c.w };
                break;
            }
            case ED_SG_NODE_ADD: {
                SgV4 a = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                SgV4 b = sg_cpu_in(g, pl, regs, in, ni, 1u, ot);
                regs[ni][0] = (SgV4){ a.x + b.x, a.y + b.y, a.z + b.z, a.w + b.w };
                break;
            }
            case ED_SG_NODE_MULTIPLY: {
                SgV4 a = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                SgV4 b = sg_cpu_in(g, pl, regs, in, ni, 1u, ot);
                regs[ni][0] = (SgV4){ a.x * b.x, a.y * b.y, a.z * b.z, a.w * b.w };
                break;
            }
            case ED_SG_NODE_MIX: {
                SgV4 a = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                SgV4 b = sg_cpu_in(g, pl, regs, in, ni, 1u, ot);
                float t = sg_satf(sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x);
                regs[ni][0] = (SgV4){
                    sg_lerpf(a.x, b.x, t), sg_lerpf(a.y, b.y, t),
                    sg_lerpf(a.z, b.z, t), sg_lerpf(a.w, b.w, t)
                };
                break;
            }
            case ED_SG_NODE_REMAP: {
                SgV4 x   = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                float i0 = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                float i1 = sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x;
                float o0 = sg_cpu_in(g, pl, regs, in, ni, 3u, ED_SG_TYPE_FLOAT).x;
                float o1 = sg_cpu_in(g, pl, regs, in, ni, 4u, ED_SG_TYPE_FLOAT).x;
                float d  = (fabsf(i1 - i0) > 1e-5f) ? (i1 - i0) : 1e-5f;
                float sc = (o1 - o0) / d;
                regs[ni][0] = (SgV4){
                    o0 + (x.x - i0) * sc, o0 + (x.y - i0) * sc,
                    o0 + (x.z - i0) * sc, o0 + (x.w - i0) * sc
                };
                break;
            }
            case ED_SG_NODE_CLAMP: {
                SgV4 x   = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                float a  = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                float b  = sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x;
                float lo = sg_minf(a, b), hi = sg_maxf(a, b);
                regs[ni][0] = (SgV4){
                    sg_clampf(x.x, lo, hi), sg_clampf(x.y, lo, hi),
                    sg_clampf(x.z, lo, hi), sg_clampf(x.w, lo, hi)
                };
                break;
            }
            case ED_SG_NODE_SINE: {
                SgV4 x   = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                float fr = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                float ph = sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x;
                SgV4 s = { sinf(x.x * fr + ph), sinf(x.y * fr + ph),
                           sinf(x.z * fr + ph), sinf(x.w * fr + ph) };
                regs[ni][0] = s;
                regs[ni][1] = (SgV4){ s.x * 0.5f + 0.5f, s.y * 0.5f + 0.5f,
                                      s.z * 0.5f + 0.5f, s.w * 0.5f + 0.5f };
                break;
            }
            case ED_SG_NODE_POWER: {
                SgV4 x  = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                float e = sg_maxf(sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x, 0.0001f);
                regs[ni][0] = (SgV4){
                    powf(sg_maxf(x.x, 0.0f), e), powf(sg_maxf(x.y, 0.0f), e),
                    powf(sg_maxf(x.z, 0.0f), e), powf(sg_maxf(x.w, 0.0f), e)
                };
                break;
            }
            case ED_SG_NODE_SMOOTHSTEP: {
                float e0 = sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT).x;
                float e1 = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                SgV4 x   = sg_cpu_in(g, pl, regs, in, ni, 2u, ot);
                float d  = (fabsf(e1 - e0) > 1e-5f) ? (e1 - e0) : 1e-5f;
                float tx = sg_satf((x.x - e0) / d), ty = sg_satf((x.y - e0) / d);
                float tz = sg_satf((x.z - e0) / d), tw = sg_satf((x.w - e0) / d);
                regs[ni][0] = (SgV4){
                    tx * tx * (3.0f - 2.0f * tx), ty * ty * (3.0f - 2.0f * ty),
                    tz * tz * (3.0f - 2.0f * tz), tw * tw * (3.0f - 2.0f * tw)
                };
                break;
            }
            case ED_SG_NODE_ONE_MINUS: {
                SgV4 x = sg_cpu_in(g, pl, regs, in, ni, 0u, ot);
                regs[ni][0] = (SgV4){ 1.0f - x.x, 1.0f - x.y, 1.0f - x.z, 1.0f - x.w };
                break;
            }
            case ED_SG_NODE_FBM_NOISE: {
                SgV4 c   = sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT2);
                float sc = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                float dt = sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x;
                SgV4 of  = sg_cpu_in(g, pl, regs, in, ni, 3u, ED_SG_TYPE_FLOAT2);
                float v  = sg_cpu_fbm(c.x * sc + of.x, c.y * sc + of.y, dt);
                regs[ni][0] = (SgV4){ v, v, v, v };
                break;
            }
            case ED_SG_NODE_VORONOI: {
                SgV4 c   = sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT2);
                float sc = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                float jt = sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x;
                SgV4 vr  = sg_cpu_voronoi(c.x * sc, c.y * sc, jt);
                regs[ni][0] = (SgV4){ vr.x, vr.x, vr.x, vr.x };
                regs[ni][1] = (SgV4){ vr.y, vr.y, vr.y, vr.y };
                regs[ni][2] = (SgV4){ vr.z, vr.z, vr.z, vr.z };
                break;
            }
            case ED_SG_NODE_FRESNEL: {
                SgV4 nn  = sg_v4_norm3(sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT3));
                SgV4 vv  = sg_v4_norm3(sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT3));
                float pw = sg_maxf(sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x, 0.001f);
                float bs = sg_satf(sg_cpu_in(g, pl, regs, in, ni, 3u, ED_SG_TYPE_FLOAT).x);
                float ndv = sg_satf(nn.x * vv.x + nn.y * vv.y + nn.z * vv.z);
                float f = sg_satf(bs + (1.0f - bs) * powf(sg_maxf(1.0f - ndv, 0.0f), pw));
                regs[ni][0] = (SgV4){ f, f, f, f };
                break;
            }
            case ED_SG_NODE_PBR_OUTPUT: {
                SgV4 bc = sg_cpu_in(g, pl, regs, in, ni, 0u, ED_SG_TYPE_FLOAT3);
                float m = sg_cpu_in(g, pl, regs, in, ni, 1u, ED_SG_TYPE_FLOAT).x;
                float r = sg_cpu_in(g, pl, regs, in, ni, 2u, ED_SG_TYPE_FLOAT).x;
                float ns = sg_cpu_in(g, pl, regs, in, ni, 3u, ED_SG_TYPE_FLOAT).x;
                SgV4 em = sg_cpu_in(g, pl, regs, in, ni, 4u, ED_SG_TYPE_FLOAT3);
                float ao = sg_cpu_in(g, pl, regs, in, ni, 5u, ED_SG_TYPE_FLOAT).x;
                out->base_color[0] = sg_clampf(bc.x, 0.0f, 2.0f);
                out->base_color[1] = sg_clampf(bc.y, 0.0f, 2.0f);
                out->base_color[2] = sg_clampf(bc.z, 0.0f, 2.0f);
                out->base_color[3] = 1.0f;
                out->metallic      = sg_satf(m);
                out->roughness     = sg_clampf(r, 0.04f, 1.0f);
                out->normal_str    = sg_clampf(ns, 0.0f, 3.0f);
                out->emissive[0]   = sg_maxf(sg_safe_f(em.x), 0.0f);
                out->emissive[1]   = sg_maxf(sg_safe_f(em.y), 0.0f);
                out->emissive[2]   = sg_maxf(sg_safe_f(em.z), 0.0f);
                out->emissive[3]   = 0.0f;
                out->ao            = sg_satf(ao);
                break;
            }
            case ED_SG_NODE_COUNT:
                break;
        }
    }
}

void ed_shader_graph_eval_surface(const EdShaderGraph *g,
                                  const EdSgEvalInput *in,
                                  EdSgSurfaceOut *out) {
    if (!g || !in || !out) return;
    SgPlan pl;
    sg_build_plan(g, &pl);
    sg_eval_with_plan(g, &pl, in, out);
}

void ed_shader_graph_preview_swatch(const EdShaderGraph *g,
                                    float time_s,
                                    uint32_t out_rgba8[ED_SG_SWATCH_PIXELS]) {
    if (!g || !out_rgba8) return;
    SgPlan pl;
    sg_build_plan(g, &pl);

    const SgV4 L = sg_v4_norm3((SgV4){ 0.58f, 0.64f, 0.50f, 0.0f });
    const float sun_r = 2.85f, sun_g = 2.25f, sun_b = 1.48f;
    const float inv_dim = 1.0f / (float)ED_SG_SWATCH_DIM;
    const float rad = 0.86f;

    for (uint32_t py = 0u; py < ED_SG_SWATCH_DIM; ++py) {
        float sy = 1.0f - 2.0f * (((float)py + 0.5f) * inv_dim);
        for (uint32_t px = 0u; px < ED_SG_SWATCH_DIM; ++px) {
            float sx = 2.0f * (((float)px + 0.5f) * inv_dim) - 1.0f;
            float r2 = (sx * sx + sy * sy) / (rad * rad);

            /* Warm obsidian studio backdrop */
            float bg_t = sg_satf(0.5f + 0.5f * sy);
            float bg_r = sg_lerpf(0.012f, 0.032f, bg_t);
            float bg_g = sg_lerpf(0.010f, 0.024f, bg_t);
            float bg_b = sg_lerpf(0.009f, 0.019f, bg_t);

            if (r2 >= 1.0f) {
                out_rgba8[py * ED_SG_SWATCH_DIM + px] = sg_pack_rgba8_srgb(bg_r, bg_g, bg_b, 1.0f);
                continue;
            }

            float nx = sx / rad;
            float ny = sy / rad;
            float nz = sqrtf(sg_maxf(1.0f - r2, 0.0f));
            float u  = 0.5f + atan2f(nx, nz) / (2.0f * SG_PI);
            float v  = 0.5f - asinf(sg_clampf(ny, -1.0f, 1.0f)) / SG_PI;

            EdSgEvalInput ev = {
                .uv           = { u * 1.5f, v * 1.5f },
                .time_s       = time_s,
                .pad0         = 0.0f,
                .world_pos    = { nx * 1.5f, ny * 1.5f, nz * 1.5f, 1.0f },
                .normal       = { nx, ny, nz, 0.0f },
                .view_dir     = { 0.0f, 0.0f, 1.0f, 0.0f },
                .vertex_color = { 1.0f, 1.0f, 1.0f, 1.0f }
            };
            EdSgSurfaceOut s;
            sg_eval_with_plan(g, &pl, &ev, &s);

            SgV4 H = sg_v4_norm3((SgV4){ L.x, L.y, L.z + 1.0f, 0.0f });
            float ndl = sg_satf(nx * L.x + ny * L.y + nz * L.z);
            float ndv = sg_maxf(nz, 1e-4f);
            float ndh = sg_satf(nx * H.x + ny * H.y + nz * H.z);
            float vdh = sg_satf(H.z);

            float a = s.roughness * s.roughness;
            float a2 = a * a;
            float dn = ndh * ndh * (a2 - 1.0f) + 1.0f;
            float D = a2 / sg_maxf(SG_PI * dn * dn, 1e-5f);
            float k = (s.roughness + 1.0f) * (s.roughness + 1.0f) * 0.125f;
            float G = (ndv / (ndv * (1.0f - k) + k)) * (ndl / sg_maxf(ndl * (1.0f - k) + k, 1e-4f));
            float fc = powf(sg_maxf(1.0f - vdh, 0.0f), 5.0f);
            float f0r = sg_lerpf(0.04f, s.base_color[0], s.metallic);
            float f0g = sg_lerpf(0.04f, s.base_color[1], s.metallic);
            float f0b = sg_lerpf(0.04f, s.base_color[2], s.metallic);
            float fr = f0r + (1.0f - f0r) * fc;
            float fg = f0g + (1.0f - f0g) * fc;
            float fb = f0b + (1.0f - f0b) * fc;
            float kdr = (1.0f - fr) * (1.0f - s.metallic);
            float kdg = (1.0f - fg) * (1.0f - s.metallic);
            float kdb = (1.0f - fb) * (1.0f - s.metallic);
            float sp_k = (D * G) / sg_maxf(4.0f * ndv * ndl, 1e-4f);
            float ao_d = sg_lerpf(0.45f, 1.0f, s.ao);
            float ht = ny * 0.5f + 0.5f;
            float hr = sg_lerpf(0.11f, 0.32f, ht);
            float hg = sg_lerpf(0.08f, 0.25f, ht);
            float hb = sg_lerpf(0.06f, 0.19f, ht);

            float lr = (kdr * s.base_color[0] + f0r * 0.35f) * hr * s.ao
                     + (kdr * s.base_color[0] * 0.31830989f + sp_k * fr) * sun_r * ndl * ao_d
                     + s.emissive[0];
            float lg = (kdg * s.base_color[1] + f0g * 0.35f) * hg * s.ao
                     + (kdg * s.base_color[1] * 0.31830989f + sp_k * fg) * sun_g * ndl * ao_d
                     + s.emissive[1];
            float lb = (kdb * s.base_color[2] + f0b * 0.35f) * hb * s.ao
                     + (kdb * s.base_color[2] * 0.31830989f + sp_k * fb) * sun_b * ndl * ao_d
                     + s.emissive[2];

            lr = sg_aces_film(lr * 0.92f);
            lg = sg_aces_film(lg * 0.92f);
            lb = sg_aces_film(lb * 0.92f);

            /* Soft 1-px AA edge on sphere silhouette */
            float edge = sg_satf((1.0f - sqrtf(r2)) * ((float)ED_SG_SWATCH_DIM * 0.45f));
            lr = sg_lerpf(bg_r, lr, edge);
            lg = sg_lerpf(bg_g, lg, edge);
            lb = sg_lerpf(bg_b, lb, edge);
            out_rgba8[py * ED_SG_SWATCH_DIM + px] = sg_pack_rgba8_srgb(lr, lg, lb, 1.0f);
        }
    }
}

void ed_shader_graph_refresh_swatch(EdShaderGraph *g, float time_s) {
    if (!g) return;
    ed_shader_graph_preview_swatch(g, time_s, g->swatch_rgba8);
    g->swatch_dirty = false;
    g->swatch_gen++;
    if (g->gpu_opaque) ed_shader_graph_upload_swatch(g);
}

void ed_shader_graph_to_mat_override(const EdShaderGraph *g,
                                     float time_s,
                                     EdMatOverride *out_ov) {
    if (!out_ov) return;
    EdMatOverride ov = ed_mat_override_default();
    if (!g) { *out_ov = ov; return; }

    SgPlan pl;
    sg_build_plan(g, &pl);
    float sr = 0.0f, sg_c = 0.0f, sb = 0.0f, srough = 0.0f, snrm = 0.0f, sao = 0.0f;
    static const float kPts[3] = { -0.45f, 0.0f, 0.45f };
    for (int iy = 0; iy < 3; ++iy) {
        for (int ix = 0; ix < 3; ++ix) {
            float nx = kPts[ix], ny = kPts[iy];
            float nz = sqrtf(sg_maxf(1.0f - nx * nx - ny * ny, 0.01f));
            EdSgEvalInput ev = {
                .uv           = { 0.5f + nx * 0.5f, 0.5f - ny * 0.5f },
                .time_s       = time_s,
                .pad0         = 0.0f,
                .world_pos    = { nx, ny, nz, 1.0f },
                .normal       = { nx, ny, nz, 0.0f },
                .view_dir     = { 0.0f, 0.0f, 1.0f, 0.0f },
                .vertex_color = { 1.0f, 1.0f, 1.0f, 1.0f }
            };
            EdSgSurfaceOut s;
            sg_eval_with_plan(g, &pl, &ev, &s);
            sr     += s.base_color[0] + s.emissive[0] * 0.25f;
            sg_c   += s.base_color[1] + s.emissive[1] * 0.25f;
            sb     += s.base_color[2] + s.emissive[2] * 0.25f;
            srough += s.roughness;
            snrm   += s.normal_str;
            sao    += s.ao;
        }
    }
    const float inv = 1.0f / 9.0f;
    ov.tint_r     = sr * inv * 1.4f;
    ov.tint_g     = sg_c * inv * 1.4f;
    ov.tint_b     = sb * inv * 1.4f;
    ov.normal_str = snrm * inv;
    ov.rough_bias = (srough * inv) - 0.5f;
    ov.ao_str     = 1.0f + (1.0f - sao * inv);
    *out_ov = sg_clamp_override(ov);
}

bool ed_shader_graph_apply_to_mat_studio(const EdShaderGraph *g,
                                         EdMatStudio *studio,
                                         uint32_t mat_idx,
                                         float time_s) {
    if (!g || !studio || mat_idx >= ED_MAT_OVERRIDE_COUNT) return false;
    EdMatOverride ov;
    ed_shader_graph_to_mat_override(g, time_s, &ov);
    studio->overrides[mat_idx] = ov;
    studio->override_gen++;
    studio->dirty = true;
    if (studio->callbacks.on_override_changed) {
        studio->callbacks.on_override_changed(studio->callbacks.user, mat_idx, &ov);
    }
    return true;
}

/* -------------------------------------------------------------------------- */
/* 10. Lifecycle & 4 Built-In SUNSTRING Presets (ZERO neon-blue)              */
/* -------------------------------------------------------------------------- */

void ed_shader_graph_clear(EdShaderGraph *g) {
    if (!g) return;
    g->node_count       = 0u;
    g->link_count       = 0u;
    g->next_node_id     = 1u;
    g->next_link_id     = 1u;
    g->output_node_id   = ED_SG_ID_NONE;
    g->selected_id      = ED_SG_ID_NONE;
    g->hovered_node_id  = ED_SG_ID_NONE;
    g->hovered_link_id  = ED_SG_ID_NONE;
    g->drag_node_id     = ED_SG_ID_NONE;
    g->wire_node_id     = ED_SG_ID_NONE;
    g->edit_node_id     = ED_SG_ID_NONE;
    g->drag_mode        = ED_SG_DRAG_NONE;
    g->add_menu_open    = false;
    g->preset_menu_open = false;
    g->color_pop_open   = false;
    g->active_preset    = -1;
    sg_copy(g->name, sizeof(g->name), "Untitled Surface");
    (void)ed_shader_graph_add_node(g, ED_SG_NODE_PBR_OUTPUT, (EdVec2){ 560.0f, 80.0f });
    g->needs_fit = true;
}

void ed_shader_graph_load_preset(EdShaderGraph *g, EdSgPreset preset) {
    if (!g) return;
    if ((uint32_t)preset >= ED_SG_PRESET_COUNT) preset = ED_SG_PRESET_MOLTEN_OBSIDIAN;
    ed_shader_graph_clear(g);
    uint32_t out = g->output_node_id;
    EdSgNode *out_n = ed_shader_graph_find_node(g, out);
    sg_copy(g->name, sizeof(g->name), ed_shader_graph_preset_name(preset));
    g->active_preset = (int32_t)preset;

    switch (preset) {
        case ED_SG_PRESET_MOLTEN_OBSIDIAN: {
            if (out_n) out_n->pos = (EdVec2){ 1224.0f,  96.0f };
            sg_set_in_f(g, out, 1u, 0.18f); /* Metallic */
            sg_set_in_f(g, out, 3u, 1.65f); /* NormalStr */

            uint32_t uv   = ed_shader_graph_add_node(g, ED_SG_NODE_UV,         (EdVec2){    0.0f,  68.0f });
            uint32_t vor  = ed_shader_graph_add_node(g, ED_SG_NODE_VORONOI,    (EdVec2){  168.0f,  44.0f });
            sg_set_in_f(g, vor, 1u, 5.5f);
            sg_set_in_f(g, vor, 2u, 0.90f);

            uint32_t ss   = ed_shader_graph_add_node(g, ED_SG_NODE_SMOOTHSTEP, (EdVec2){  356.0f,  82.0f });
            sg_set_in_f(g, ss, 0u, 0.02f);
            sg_set_in_f(g, ss, 1u, 0.15f);
            uint32_t inv  = ed_shader_graph_add_node(g, ED_SG_NODE_ONE_MINUS,  (EdVec2){  534.0f,  82.0f });
            uint32_t core = ed_shader_graph_add_node(g, ED_SG_NODE_POWER,      (EdVec2){  702.0f,  82.0f });
            sg_set_in_f(g, core, 1u, 2.2f);

            uint32_t c_obs = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){  356.0f,   0.0f });
            sg_set_in_rgb(g, c_obs, 0u, 0.045f, 0.036f, 0.032f);
            uint32_t c_bas = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){  534.0f,   0.0f });
            sg_set_in_rgb(g, c_bas, 0u, 0.14f, 0.085f, 0.062f);
            uint32_t m_alb = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,       (EdVec2){  874.0f,   0.0f });

            uint32_t m_rgh = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,       (EdVec2){ 1052.0f,  46.0f });
            sg_set_in_f(g, m_rgh, 0u, 0.26f);
            sg_set_in_f(g, m_rgh, 1u, 0.88f);

            uint32_t c_crm = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){  534.0f, 166.0f });
            sg_set_in_rgb(g, c_crm, 0u, 0.88f, 0.11f, 0.02f);
            uint32_t c_amb = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){  534.0f, 248.0f });
            sg_set_in_rgb(g, c_amb, 0u, 1.00f, 0.56f, 0.08f);
            uint32_t m_mag = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,       (EdVec2){  702.0f, 186.0f });

            uint32_t tm    = ed_shader_graph_add_node(g, ED_SG_NODE_TIME,      (EdVec2){    0.0f, 210.0f });
            sg_set_in_f(g, tm, 0u, 2.2f);
            uint32_t sn    = ed_shader_graph_add_node(g, ED_SG_NODE_SINE,      (EdVec2){  168.0f, 210.0f });
            uint32_t pls   = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,     (EdVec2){  356.0f, 202.0f });
            sg_set_in_f(g, pls, 3u, 1.8f);
            sg_set_in_f(g, pls, 4u, 3.8f);

            uint32_t em1   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,  (EdVec2){  874.0f, 120.0f });
            uint32_t em2   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,  (EdVec2){ 1052.0f, 168.0f });

            uint32_t ao_r  = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,     (EdVec2){  874.0f, 220.0f });
            sg_set_in_f(g, ao_r, 2u, 0.25f);
            sg_set_in_f(g, ao_r, 3u, 0.35f);
            sg_set_in_f(g, ao_r, 4u, 1.00f);
            uint32_t ao_c  = ed_shader_graph_add_node(g, ED_SG_NODE_CLAMP,     (EdVec2){ 1052.0f, 270.0f });

            ed_shader_graph_add_link(g, uv, 0u, vor, 0u);
            ed_shader_graph_add_link(g, vor, 0u, ss, 2u);
            ed_shader_graph_add_link(g, ss, 0u, inv, 0u);
            ed_shader_graph_add_link(g, inv, 0u, core, 0u);
            ed_shader_graph_add_link(g, c_obs, 0u, m_alb, 0u);
            ed_shader_graph_add_link(g, c_bas, 0u, m_alb, 1u);
            ed_shader_graph_add_link(g, vor, 2u, m_alb, 2u);
            ed_shader_graph_add_link(g, m_alb, 0u, out, 0u);
            ed_shader_graph_add_link(g, inv, 0u, m_rgh, 2u);
            ed_shader_graph_add_link(g, m_rgh, 0u, out, 2u);
            ed_shader_graph_add_link(g, c_crm, 0u, m_mag, 0u);
            ed_shader_graph_add_link(g, c_amb, 0u, m_mag, 1u);
            ed_shader_graph_add_link(g, core, 0u, m_mag, 2u);
            ed_shader_graph_add_link(g, tm, 0u, sn, 0u);
            ed_shader_graph_add_link(g, sn, 1u, pls, 0u);
            ed_shader_graph_add_link(g, m_mag, 0u, em1, 0u);
            ed_shader_graph_add_link(g, inv, 0u, em1, 1u);
            ed_shader_graph_add_link(g, em1, 0u, em2, 0u);
            ed_shader_graph_add_link(g, pls, 0u, em2, 1u);
            ed_shader_graph_add_link(g, em2, 0u, out, 4u);
            ed_shader_graph_add_link(g, vor, 0u, ao_r, 0u);
            ed_shader_graph_add_link(g, ao_r, 0u, ao_c, 0u);
            ed_shader_graph_add_link(g, ao_c, 0u, out, 5u);
            break;
        }
        case ED_SG_PRESET_GILDED_ALABASTER: {
            if (out_n) out_n->pos = (EdVec2){ 800.0f, 110.0f };
            sg_set_in_f(g, out, 3u, 0.75f);

            uint32_t uv    = ed_shader_graph_add_node(g, ED_SG_NODE_UV,         (EdVec2){ -20.0f, 40.0f });
            uint32_t fbm   = ed_shader_graph_add_node(g, ED_SG_NODE_FBM_NOISE,  (EdVec2){ 140.0f, 20.0f });
            sg_set_in_f(g, fbm, 1u, 3.5f);
            sg_set_in_f(g, fbm, 2u, 4.0f);

            uint32_t c_ala = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 140.0f, -150.0f });
            sg_set_in_rgb(g, c_ala, 0u, 0.88f, 0.82f, 0.71f);
            uint32_t c_vn  = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 140.0f, -60.0f });
            sg_set_in_rgb(g, c_vn, 0u, 0.69f, 0.57f, 0.42f);
            uint32_t m_stn = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 360.0f, -70.0f });

            uint32_t fr    = ed_shader_graph_add_node(g, ED_SG_NODE_FRESNEL,    (EdVec2){ 140.0f, 180.0f });
            sg_set_in_f(g, fr, 2u, 2.5f);
            sg_set_in_f(g, fr, 3u, 0.04f);
            uint32_t rim   = ed_shader_graph_add_node(g, ED_SG_NODE_SMOOTHSTEP, (EdVec2){ 350.0f, 180.0f });
            sg_set_in_f(g, rim, 0u, 0.16f);
            sg_set_in_f(g, rim, 1u, 0.78f);

            uint32_t c_gld = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 350.0f, 60.0f });
            sg_set_in_rgb(g, c_gld, 0u, 0.95f, 0.72f, 0.28f);

            uint32_t m_alb = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 570.0f, -30.0f });
            uint32_t m_met = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 570.0f, 90.0f });
            sg_set_in_f(g, m_met, 0u, 0.04f);
            sg_set_in_f(g, m_met, 1u, 0.92f);
            uint32_t m_rgh = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 570.0f, 200.0f });
            sg_set_in_f(g, m_rgh, 0u, 0.42f);
            sg_set_in_f(g, m_rgh, 1u, 0.18f);

            uint32_t em1   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,   (EdVec2){ 570.0f, 310.0f });
            uint32_t em2   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,   (EdVec2){ 740.0f, 310.0f });
            sg_set_in_f(g, em2, 1u, 0.42f);

            uint32_t ao_r  = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,      (EdVec2){ 350.0f, 320.0f });
            sg_set_in_f(g, ao_r, 3u, 0.76f);
            sg_set_in_f(g, ao_r, 4u, 1.00f);

            ed_shader_graph_add_link(g, uv, 0u, fbm, 0u);
            ed_shader_graph_add_link(g, c_ala, 0u, m_stn, 0u);
            ed_shader_graph_add_link(g, c_vn, 0u, m_stn, 1u);
            ed_shader_graph_add_link(g, fbm, 0u, m_stn, 2u);
            ed_shader_graph_add_link(g, fr, 0u, rim, 2u);
            ed_shader_graph_add_link(g, m_stn, 0u, m_alb, 0u);
            ed_shader_graph_add_link(g, c_gld, 0u, m_alb, 1u);
            ed_shader_graph_add_link(g, rim, 0u, m_alb, 2u);
            ed_shader_graph_add_link(g, m_alb, 0u, out, 0u);
            ed_shader_graph_add_link(g, rim, 0u, m_met, 2u);
            ed_shader_graph_add_link(g, m_met, 0u, out, 1u);
            ed_shader_graph_add_link(g, rim, 0u, m_rgh, 2u);
            ed_shader_graph_add_link(g, m_rgh, 0u, out, 2u);
            ed_shader_graph_add_link(g, c_gld, 0u, em1, 0u);
            ed_shader_graph_add_link(g, rim, 0u, em1, 1u);
            ed_shader_graph_add_link(g, em1, 0u, em2, 0u);
            ed_shader_graph_add_link(g, em2, 0u, out, 4u);
            ed_shader_graph_add_link(g, fbm, 0u, ao_r, 0u);
            ed_shader_graph_add_link(g, ao_r, 0u, out, 5u);
            break;
        }
        case ED_SG_PRESET_ECLIPSE_CORONA: {
            if (out_n) out_n->pos = (EdVec2){ 880.0f, 100.0f };
            sg_set_in_f(g, out, 1u, 0.35f);
            sg_set_in_f(g, out, 2u, 0.62f);
            sg_set_in_f(g, out, 3u, 1.10f);

            uint32_t uv    = ed_shader_graph_add_node(g, ED_SG_NODE_UV,        (EdVec2){ -40.0f, 20.0f });
            uint32_t tm    = ed_shader_graph_add_node(g, ED_SG_NODE_TIME,      (EdVec2){ -40.0f, 140.0f });
            sg_set_in_f(g, tm, 0u, 0.35f);
            uint32_t add   = ed_shader_graph_add_node(g, ED_SG_NODE_ADD,       (EdVec2){ 140.0f, 60.0f });
            uint32_t fbm   = ed_shader_graph_add_node(g, ED_SG_NODE_FBM_NOISE, (EdVec2){ 320.0f, 40.0f });
            sg_set_in_f(g, fbm, 1u, 4.8f);
            sg_set_in_f(g, fbm, 2u, 5.0f);
            uint32_t rmp   = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,     (EdVec2){ 510.0f, 20.0f });
            sg_set_in_f(g, rmp, 3u, 0.35f);
            sg_set_in_f(g, rmp, 4u, 1.45f);

            uint32_t fr    = ed_shader_graph_add_node(g, ED_SG_NODE_FRESNEL,   (EdVec2){ 320.0f, 210.0f });
            sg_set_in_f(g, fr, 2u, 2.0f);
            sg_set_in_f(g, fr, 3u, 0.02f);

            uint32_t mul   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,  (EdVec2){ 510.0f, 200.0f });
            uint32_t clp   = ed_shader_graph_add_node(g, ED_SG_NODE_CLAMP,     (EdVec2){ 510.0f, 300.0f });
            uint32_t flr   = ed_shader_graph_add_node(g, ED_SG_NODE_POWER,     (EdVec2){ 510.0f, 410.0f });
            sg_set_in_f(g, flr, 1u, 2.2f);

            uint32_t c_umb = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){ 680.0f, -60.0f });
            sg_set_in_rgb(g, c_umb, 0u, 0.022f, 0.015f, 0.013f);
            uint32_t c_emb = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){ 320.0f, 360.0f });
            sg_set_in_rgb(g, c_emb, 0u, 0.82f, 0.14f, 0.03f);
            uint32_t c_sol = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,     (EdVec2){ 320.0f, 450.0f });
            sg_set_in_rgb(g, c_sol, 0u, 1.00f, 0.78f, 0.30f);

            uint32_t m_cor = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,       (EdVec2){ 690.0f, 180.0f });
            uint32_t em1   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,  (EdVec2){ 690.0f, 300.0f });
            uint32_t em2   = ed_shader_graph_add_node(g, ED_SG_NODE_MULTIPLY,  (EdVec2){ 690.0f, 400.0f });
            sg_set_in_f(g, em2, 1u, 3.4f);

            uint32_t ao_r  = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,     (EdVec2){ 690.0f, 30.0f });
            sg_set_in_f(g, ao_r, 3u, 0.55f);
            sg_set_in_f(g, ao_r, 4u, 1.00f);

            ed_shader_graph_add_link(g, uv, 0u, add, 0u);
            ed_shader_graph_add_link(g, tm, 0u, add, 1u);
            ed_shader_graph_add_link(g, add, 0u, fbm, 0u);
            ed_shader_graph_add_link(g, fbm, 0u, rmp, 0u);
            ed_shader_graph_add_link(g, fr, 0u, mul, 0u);
            ed_shader_graph_add_link(g, rmp, 0u, mul, 1u);
            ed_shader_graph_add_link(g, mul, 0u, clp, 0u);
            ed_shader_graph_add_link(g, clp, 0u, flr, 0u);
            ed_shader_graph_add_link(g, c_umb, 0u, out, 0u);
            ed_shader_graph_add_link(g, c_emb, 0u, m_cor, 0u);
            ed_shader_graph_add_link(g, c_sol, 0u, m_cor, 1u);
            ed_shader_graph_add_link(g, flr, 0u, m_cor, 2u);
            ed_shader_graph_add_link(g, m_cor, 0u, em1, 0u);
            ed_shader_graph_add_link(g, clp, 0u, em1, 1u);
            ed_shader_graph_add_link(g, em1, 0u, em2, 0u);
            ed_shader_graph_add_link(g, em2, 0u, out, 4u);
            ed_shader_graph_add_link(g, fr, 0u, ao_r, 0u);
            ed_shader_graph_add_link(g, ao_r, 0u, out, 5u);
            break;
        }
        case ED_SG_PRESET_MOSSY_LIMESTONE: {
            if (out_n) out_n->pos = (EdVec2){ 840.0f, 110.0f };
            sg_set_in_f(g, out, 1u, 0.0f);
            sg_set_in_f(g, out, 3u, 1.35f);

            uint32_t wp    = ed_shader_graph_add_node(g, ED_SG_NODE_WORLD_POS,  (EdVec2){ -40.0f, 80.0f });
            uint32_t nrm   = ed_shader_graph_add_node(g, ED_SG_NODE_NORMAL,     (EdVec2){ -40.0f, 220.0f });
            uint32_t fbm   = ed_shader_graph_add_node(g, ED_SG_NODE_FBM_NOISE,  (EdVec2){ 140.0f, 60.0f });
            sg_set_in_f(g, fbm, 1u, 2.8f);
            sg_set_in_f(g, fbm, 2u, 4.0f);

            uint32_t rmp   = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,      (EdVec2){ 340.0f, 170.0f });
            sg_set_in_f(g, rmp, 3u, -0.32f);
            sg_set_in_f(g, rmp, 4u,  0.32f);
            uint32_t add   = ed_shader_graph_add_node(g, ED_SG_NODE_ADD,        (EdVec2){ 520.0f, 190.0f });
            uint32_t msk   = ed_shader_graph_add_node(g, ED_SG_NODE_SMOOTHSTEP, (EdVec2){ 520.0f, 300.0f });
            sg_set_in_f(g, msk, 0u, 0.25f);
            sg_set_in_f(g, msk, 1u, 0.58f);

            uint32_t c_l1  = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 140.0f, -150.0f });
            sg_set_in_rgb(g, c_l1, 0u, 0.69f, 0.61f, 0.48f);
            uint32_t c_l2  = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 140.0f, -60.0f });
            sg_set_in_rgb(g, c_l2, 0u, 0.46f, 0.40f, 0.31f);
            uint32_t m_rck = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 360.0f, -90.0f });

            uint32_t c_m1  = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 140.0f, 320.0f });
            sg_set_in_rgb(g, c_m1, 0u, 0.20f, 0.33f, 0.11f);
            uint32_t c_m2  = ed_shader_graph_add_node(g, ED_SG_NODE_COLOR,      (EdVec2){ 140.0f, 410.0f });
            sg_set_in_rgb(g, c_m2, 0u, 0.36f, 0.45f, 0.15f);
            uint32_t m_mos = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 360.0f, 30.0f });

            uint32_t m_alb = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 620.0f, -20.0f });
            uint32_t m_rgh = ed_shader_graph_add_node(g, ED_SG_NODE_MIX,        (EdVec2){ 660.0f, 120.0f });
            sg_set_in_f(g, m_rgh, 0u, 0.72f);
            sg_set_in_f(g, m_rgh, 1u, 0.92f);

            uint32_t ao_r  = ed_shader_graph_add_node(g, ED_SG_NODE_REMAP,      (EdVec2){ 340.0f, 350.0f });
            sg_set_in_f(g, ao_r, 3u, 0.58f);
            sg_set_in_f(g, ao_r, 4u, 1.00f);

            ed_shader_graph_add_link(g, wp, 1u, fbm, 0u);
            ed_shader_graph_add_link(g, fbm, 0u, rmp, 0u);
            ed_shader_graph_add_link(g, nrm, 1u, add, 0u);
            ed_shader_graph_add_link(g, rmp, 0u, add, 1u);
            ed_shader_graph_add_link(g, add, 0u, msk, 2u);
            ed_shader_graph_add_link(g, c_l1, 0u, m_rck, 0u);
            ed_shader_graph_add_link(g, c_l2, 0u, m_rck, 1u);
            ed_shader_graph_add_link(g, fbm, 0u, m_rck, 2u);
            ed_shader_graph_add_link(g, c_m1, 0u, m_mos, 0u);
            ed_shader_graph_add_link(g, c_m2, 0u, m_mos, 1u);
            ed_shader_graph_add_link(g, fbm, 0u, m_mos, 2u);
            ed_shader_graph_add_link(g, m_rck, 0u, m_alb, 0u);
            ed_shader_graph_add_link(g, m_mos, 0u, m_alb, 1u);
            ed_shader_graph_add_link(g, msk, 0u, m_alb, 2u);
            ed_shader_graph_add_link(g, m_alb, 0u, out, 0u);
            ed_shader_graph_add_link(g, msk, 0u, m_rgh, 2u);
            ed_shader_graph_add_link(g, m_rgh, 0u, out, 2u);
            ed_shader_graph_add_link(g, fbm, 0u, ao_r, 0u);
            ed_shader_graph_add_link(g, ao_r, 0u, out, 5u);
            break;
        }
        case ED_SG_PRESET_COUNT:
            break;
    }

    g->needs_fit = true;
    (void)ed_shader_graph_compile_msl(g, false);
    ed_shader_graph_refresh_swatch(g, g->time_s);
}

void ed_shader_graph_init(EdShaderGraph *g) {
    if (!g) return;
    memset(g, 0, sizeof(*g));
    g->canvas.zoom     = (EdVec2){ 0.85f, 0.85f };
    g->animate_preview = true;
    g->image_slot      = ED_SG_DEFAULT_IMAGE_SLOT;
    g->selected_id     = ED_SG_ID_NONE;
    g->hovered_node_id = ED_SG_ID_NONE;
    g->hovered_link_id = ED_SG_ID_NONE;
    g->drag_node_id    = ED_SG_ID_NONE;
    g->wire_node_id    = ED_SG_ID_NONE;
    g->edit_node_id    = ED_SG_ID_NONE;
    sg_copy(g->graph_path, sizeof(g->graph_path), ED_SG_DEFAULT_GRAPH_PATH);
    sg_copy(g->metal_path, sizeof(g->metal_path), ED_SG_DEFAULT_METAL_PATH);
    ed_shader_graph_load_preset(g, ED_SG_PRESET_MOLTEN_OBSIDIAN);
}

void ed_shader_graph_fit_all(EdShaderGraph *g, EdRect vp, float pad_pt) {
    if (!g || g->node_count == 0u || vp.w < 16.0f || vp.h < 16.0f) return;
    float x0 = 1e9f, y0 = 1e9f, x1 = -1e9f, y1 = -1e9f;
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        EdVec2 sz = sg_node_size(g->nodes[i].type);
        x0 = sg_minf(x0, g->nodes[i].pos.x);
        y0 = sg_minf(y0, g->nodes[i].pos.y);
        x1 = sg_maxf(x1, g->nodes[i].pos.x + sz.x);
        y1 = sg_maxf(y1, g->nodes[i].pos.y + sz.y);
    }
    float bw = sg_maxf(x1 - x0, 100.0f);
    float bh = sg_maxf(y1 - y0, 80.0f);
    float aw = sg_maxf(vp.w - pad_pt * 2.0f, 32.0f);
    float ah = sg_maxf(vp.h - pad_pt * 2.0f, 32.0f);
    float z  = sg_clampf(sg_minf(aw / bw, ah / bh), ED_SG_ZOOM_MIN, 1.15f);
    g->canvas.zoom = (EdVec2){ z, z };
    float cx = 0.5f * (x0 + x1);
    float cy = 0.5f * (y0 + y1);
    g->canvas.pan = (EdVec2){ cx - (vp.w * 0.5f) / z, cy - (vp.h * 0.5f) / z };
    g->needs_fit = false;
}

/* -------------------------------------------------------------------------- */
/* 11. Optional Metal 64x64 Swatch Texture                                    */
/* -------------------------------------------------------------------------- */

bool ed_shader_graph_init_gpu(EdShaderGraph *g, id<MTLDevice> dev, uint32_t image_slot) {
    if (!g || !dev) return false;
    ed_shader_graph_shutdown_gpu(g);
    uint32_t slot = (image_slot < ED_UI_MAX_IMAGE_SLOTS) ? image_slot : ED_SG_DEFAULT_IMAGE_SLOT;
    MTLTextureDescriptor *td =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                           width:ED_SG_SWATCH_DIM
                                                          height:ED_SG_SWATCH_DIM
                                                       mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    if (!tex) return false;
    tex.label = @"bow.ed_shader_graph.swatch64";
    EdSgGpuHolder *h = [[EdSgGpuHolder alloc] init];
    h.tex = tex;
    g->gpu_opaque = (__bridge_retained void *)h;
    g->image_slot = slot;
    ed_shader_graph_upload_swatch(g);
    return true;
}

void ed_shader_graph_shutdown_gpu(EdShaderGraph *g) {
    if (!g) return;
    if (g->gpu_opaque) {
        if (g->image_slot < ED_UI_MAX_IMAGE_SLOTS) ed_ui_set_image_slot(g->image_slot, nil);
        EdSgGpuHolder *h = (__bridge_transfer EdSgGpuHolder *)g->gpu_opaque;
        h.tex = nil;
        g->gpu_opaque = NULL;
    }
}

void ed_shader_graph_upload_swatch(EdShaderGraph *g) {
    if (!g || !g->gpu_opaque) return;
    EdSgGpuHolder *h = (__bridge EdSgGpuHolder *)g->gpu_opaque;
    if (!h.tex) return;
    MTLRegion reg = MTLRegionMake2D(0, 0, ED_SG_SWATCH_DIM, ED_SG_SWATCH_DIM);
    [h.tex replaceRegion:reg
             mipmapLevel:0
               withBytes:g->swatch_rgba8
             bytesPerRow:ED_SG_SWATCH_DIM * 4u];
    if (g->image_slot < ED_UI_MAX_IMAGE_SLOTS) {
        ed_ui_set_image_slot(g->image_slot, h.tex);
    }
}

/* -------------------------------------------------------------------------- */
/* 12. Interactive ed_ui Canvas, Wires, Inline Controls & Popups              */
/* -------------------------------------------------------------------------- */

static inline EdVec2 sg_to_pt(const EdCanvas *c, EdVec2 d) {
    return (EdVec2){ c->rect.x + (d.x - c->pan.x) * c->zoom.x,
                     c->rect.y + (d.y - c->pan.y) * c->zoom.y };
}

static inline EdVec2 sg_from_pt(const EdCanvas *c, EdVec2 p) {
    float z = (c->zoom.x > 1e-4f) ? c->zoom.x : 1.0f;
    return (EdVec2){ c->pan.x + (p.x - c->rect.x) / z,
                     c->pan.y + (p.y - c->rect.y) / z };
}

static inline void sg_wire_ctrl(EdVec2 p0, EdVec2 p3, EdVec2 *c1, EdVec2 *c2) {
    float dx = fabsf(p3.x - p0.x);
    float span = sg_clampf(dx * 0.5f, 42.0f, 180.0f);
    *c1 = (EdVec2){ p0.x + span, p0.y };
    *c2 = (EdVec2){ p3.x - span, p3.y };
}

static float sg_dist_to_cubic_pt(EdVec2 p0, EdVec2 p1, EdVec2 p2, EdVec2 p3, EdVec2 m) {
    float best2 = 1e12f;
    EdVec2 prev = p0;
    const int segs = 16;
    for (int i = 1; i <= segs; ++i) {
        float t = (float)i / (float)segs;
        float u = 1.0f - t;
        float b0 = u * u * u, b1 = 3.0f * u * u * t, b2 = 3.0f * u * t * t, b3 = t * t * t;
        EdVec2 cur = {
            b0 * p0.x + b1 * p1.x + b2 * p2.x + b3 * p3.x,
            b0 * p0.y + b1 * p1.y + b2 * p2.y + b3 * p3.y
        };
        float vx = cur.x - prev.x, vy = cur.y - prev.y;
        float wx = m.x - prev.x,   wy = m.y - prev.y;
        float l2 = vx * vx + vy * vy;
        float h  = (l2 > 1e-6f) ? sg_satf((wx * vx + wy * vy) / l2) : 0.0f;
        float dx = wx - vx * h, dy = wy - vy * h;
        float d2 = dx * dx + dy * dy;
        if (d2 < best2) best2 = d2;
        prev = cur;
    }
    return sqrtf(best2);
}

static EdRect sg_inline_ctrl_rect_pt(const EdCanvas *c, const EdSgNode *n, uint8_t pin) {
    const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
    const EdSgPinDesc *pd = &info->inputs[pin];
    EdVec2 ip = sg_to_pt(c, sg_in_pin_data(n, pin));
    float z = c->zoom.x;
    float nw = info->width * z;
    float rh = (SG_NODE_ROW_H - 4.0f) * z;
    if (pd->is_color) {
        float sw = 34.0f * z;
        return (EdRect){ ip.x + nw - sw - 8.0f * z, ip.y - rh * 0.5f, sw, rh };
    }
    float x0 = ip.x + 10.0f * z;
    float w  = nw - 18.0f * z;
    return (EdRect){ x0, ip.y - rh * 0.5f, sg_maxf(w, 12.0f), rh };
}

static void sg_draw_grid(const EdCanvas *c) {
    float z = c->zoom.x;
    float step = 32.0f;
    while (step * z < 16.0f) step *= 2.0f;
    float major = step * 4.0f;

    float x0 = floorf(c->pan.x / step) * step;
    float y0 = floorf(c->pan.y / step) * step;
    float x1 = c->pan.x + c->rect.w / z;
    float y1 = c->pan.y + c->rect.h / z;

    for (float x = x0; x <= x1; x += step) {
        float px = c->rect.x + (x - c->pan.x) * z;
        bool is_maj = fabsf(fmodf(x, major)) < 0.01f || fabsf(fmodf(x, major)) > major - 0.01f;
        ed_ui_draw_line((EdVec2){ px, c->rect.y }, (EdVec2){ px, c->rect.y + c->rect.h },
                        1.0f, is_maj ? SG_COL_GRID_MAJOR : SG_COL_GRID_MINOR, false);
    }
    for (float y = y0; y <= y1; y += step) {
        float py = c->rect.y + (y - c->pan.y) * z;
        bool is_maj = fabsf(fmodf(y, major)) < 0.01f || fabsf(fmodf(y, major)) > major - 0.01f;
        ed_ui_draw_line((EdVec2){ c->rect.x, py }, (EdVec2){ c->rect.x + c->rect.w, py },
                        1.0f, is_maj ? SG_COL_GRID_MAJOR : SG_COL_GRID_MINOR, false);
    }
}

static void sg_draw_swatch_card(EdShaderGraph *g, EdRect card) {
    ed_ui_draw_shadow(card, ED_UI_RAD_CARD, 8.0f, 0.0f, 3.0f, ED_COL_SHADOW);
    ed_ui_draw_rect(card, ED_UI_RAD_CARD, SG_COL_DRAWER_BG, ED_COL_BORDER, 1.0f);

    EdRect img = { card.x + 8.0f, card.y + 8.0f, 68.0f, 68.0f };
    if (g->gpu_opaque && g->image_slot < ED_UI_MAX_IMAGE_SLOTS) {
        ed_ui_draw_image(img, g->image_slot, 0.0f, 0.0f, 1.0f, 1.0f, 0xFFFFFFFFu);
    } else {
        /* Crisp 16x16 box-downsampled fallback (256 SDF rects) from the 64x64 swatch */
        const uint32_t gd = 16u;
        const uint32_t blk = ED_SG_SWATCH_DIM / gd;
        float cw = img.w / (float)gd;
        float ch = img.h / (float)gd;
        for (uint32_t gy = 0u; gy < gd; ++gy) {
            for (uint32_t gx = 0u; gx < gd; ++gx) {
                uint32_t sr = 0u, sg_c = 0u, sb = 0u;
                for (uint32_t by = 0u; by < blk; ++by) {
                    for (uint32_t bx = 0u; bx < blk; ++bx) {
                        uint32_t p = g->swatch_rgba8[(gy * blk + by) * ED_SG_SWATCH_DIM + (gx * blk + bx)];
                        sr   +=  p         & 0xFFu;
                        sg_c += (p >> 8u)  & 0xFFu;
                        sb   += (p >> 16u) & 0xFFu;
                    }
                }
                uint32_t argb = 0xFF000000u | ((sr >> 4u) << 16u) | ((sg_c >> 4u) << 8u) | (sb >> 4u);
                ed_ui_draw_rect((EdRect){ img.x + (float)gx * cw, img.y + (float)gy * ch,
                                          cw + 0.35f, ch + 0.35f }, 0.0f, argb, 0u, 0.0f);
            }
        }
    }
    ed_ui_draw_rect(img, 4.0f, 0u, ED_COL_BORDER, 1.0f);

    uint32_t dot = g->dirty ? ED_COL_WARN : (g->compile_ok ? ED_COL_OK : ED_COL_ERR);
    ed_ui_draw_circle((EdVec2){ card.x + 12.0f, card.y + card.h - 11.0f }, 3.2f, dot, 0u, 0.0f);
    ed_ui_label_at((EdRect){ card.x + 19.0f, card.y + card.h - 19.0f, 36.0f, 16.0f },
                   "64²", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
    if (ed_ui_button_at((EdRect){ card.x + card.w - 28.0f, card.y + card.h - 20.0f, 22.0f, 16.0f },
                        g->animate_preview ? "||" : ">", ED_BTN_GHOST)) {
        g->animate_preview = !g->animate_preview;
    }
}

static void sg_draw_msl_drawer(EdShaderGraph *g, EdRect r, const EdInput *in) {
    ed_ui_draw_rect(r, 0.0f, SG_COL_DRAWER_BG, ED_COL_BORDER, 1.0f);
    ed_ui_label_at((EdRect){ r.x + 8.0f, r.y + 4.0f, r.w - 16.0f, 18.0f },
                   "Generated MSL 3.2", ED_FONT_UI_SEMI, ED_COL_GOLD, -1);

    EdRect code_r = { r.x + 4.0f, r.y + 24.0f, r.w - 8.0f, sg_maxf(r.h - 52.0f, 20.0f) };
    if (in && ed_ui_rect_contains(code_r, in->mx, in->my) && fabsf(in->scroll_y) > 0.001f) {
        g->msl_scroll_y -= in->scroll_y * (in->precise_scroll ? 1.0f : 18.0f);
    }

    const float lh = 13.5f;
    uint32_t total_lines = 1u;
    for (uint32_t i = 0u; i < g->msl_len; ++i) {
        if (g->msl_buf[i] == '\n') total_lines++;
    }
    float max_scroll = sg_maxf((float)total_lines * lh - code_r.h + 12.0f, 0.0f);
    g->msl_scroll_y = sg_clampf(g->msl_scroll_y, 0.0f, max_scroll);

    ed_ui_push_clip(code_r);
    const char *p = g->msl_buf;
    const char *end = g->msl_buf + g->msl_len;
    float y = code_r.y - g->msl_scroll_y;
    char line[160];
    while (p < end) {
        const char *nl = memchr(p, '\n', (size_t)(end - p));
        size_t ll = nl ? (size_t)(nl - p) : (size_t)(end - p);
        if (y + lh >= code_r.y && y <= code_r.y + code_r.h) {
            size_t cp = ll < sizeof(line) - 1u ? ll : sizeof(line) - 1u;
            memcpy(line, p, cp);
            line[cp] = '\0';
            uint32_t col = (cp >= 2u && line[0] == '/' && line[1] == '/') ? ED_COL_TEXT_MUTED
                         : (cp >= 6u && strstr(line, "// [") != NULL)     ? ED_COL_GOLD
                         : ED_COL_TEXT_PRIMARY;
            ed_ui_label_at((EdRect){ code_r.x + 4.0f, y, code_r.w - 8.0f, lh },
                           line, ED_FONT_MONO, col, -1);
        }
        y += lh;
        if (!nl) break;
        p = nl + 1;
    }
    ed_ui_pop_clip();

    EdRect diag_r = { r.x + 6.0f, r.y + r.h - 24.0f, r.w - 12.0f, 20.0f };
    uint32_t dc = g->compile_ok ? ED_COL_OK : ED_COL_ERR;
    ed_ui_label_at(diag_r, g->diag_buf[0] ? g->diag_buf : "Ready", ED_FONT_UI_SM, dc, -1);
}

uint32_t ed_shader_graph_draw(EdShaderGraph *g,
                              EdRect rect,
                              EdMatOverride *live_override_or_null) {
    if (!g || rect.w < 120.0f || rect.h < 100.0f) return ED_SG_ACT_NONE;
    uint32_t act = ED_SG_ACT_NONE;
    const EdInput *in = ed_ui_get_input();
    float dt = sg_clampf(ed_ui_get_dt(), 0.0f, 0.1f);
    bool l_press = in && (in->pressed  & ED_MB_LEFT)   != 0u;
    bool l_down  = in && (in->buttons  & ED_MB_LEFT)   != 0u;
    bool l_rel   = in && (in->released & ED_MB_LEFT)   != 0u;
    bool r_press = in && (in->pressed  & ED_MB_RIGHT)  != 0u;
    bool m_press = in && (in->pressed  & ED_MB_MIDDLE) != 0u;
    bool m_down  = in && (in->buttons  & ED_MB_MIDDLE) != 0u;
    EdVec2 mp    = in ? (EdVec2){ in->mx, in->my } : (EdVec2){ -9999.0f, -9999.0f };

    if (in && (in->focus_lost || ed_ui_key_pressed(in, ED_KEY_ESC))) {
        g->drag_mode = ED_SG_DRAG_NONE;
        g->add_menu_open = false;
        g->preset_menu_open = false;
        g->color_pop_open = false;
    }

    /* Advance preview time & throttled 64x64 swatch refresh */
    bool time_driven = ed_shader_graph_uses_time(g);
    if (g->animate_preview) {
        g->time_s += dt;
        if (time_driven) {
            g->swatch_accum_s += dt;
            if (g->swatch_accum_s >= 0.05f) {
                g->swatch_accum_s = 0.0f;
                g->swatch_dirty = true;
            }
        }
    }

    /* Outer frame & layout rects */
    ed_ui_draw_rect(rect, ED_UI_RAD_CTRL, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);
    EdRect tb = { rect.x, rect.y, rect.w, SG_TOOLBAR_H };
    EdRect sb = { rect.x, rect.y + rect.h - SG_STATUS_H, rect.w, SG_STATUS_H };
    float drawer_w = (g->show_msl_drawer && rect.w >= 520.0f) ? sg_minf(300.0f, rect.w * 0.36f) : 0.0f;
    EdRect cv = { rect.x, rect.y + SG_TOOLBAR_H, rect.w - drawer_w,
                  sg_maxf(rect.h - SG_TOOLBAR_H - SG_STATUS_H, 40.0f) };
    EdRect dr = { cv.x + cv.w, cv.y, drawer_w, cv.h };

    g->canvas.rect = cv;
    if (g->canvas.zoom.x < ED_SG_ZOOM_MIN || g->canvas.zoom.x > ED_SG_ZOOM_MAX) {
        g->canvas.zoom = (EdVec2){ 0.85f, 0.85f };
    }
    if (g->needs_fit) ed_shader_graph_fit_all(g, cv, 12.0f);

    /* ---- Toolbar ---- */
    ed_ui_draw_rect(tb, 0.0f, ED_COL_RAISED, ED_COL_BORDER, 1.0f);
    float tx = tb.x + 6.0f;
    float ty = tb.y + 4.0f;
    float th = SG_TOOLBAR_H - 8.0f;
    const float gap = 4.0f;

    if (ed_ui_button_at((EdRect){ tx, ty, 58.0f, th }, "+ Add", ED_BTN_DEFAULT)) {
        g->add_menu_open = !g->add_menu_open;
        g->preset_menu_open = false;
        g->color_pop_open = false;
        g->add_menu_pt = (EdVec2){ tx, tb.y + tb.h + 2.0f };
        g->add_spawn_data = sg_from_pt(&g->canvas, (EdVec2){ cv.x + cv.w * 0.45f, cv.y + cv.h * 0.45f });
    }
    tx += 58.0f + gap;

    EdRect preset_btn = { tx, ty, 126.0f, th };
    char plbl[40];
    snprintf(plbl, sizeof(plbl), "%.18s ▾", g->name[0] ? g->name : "Preset");
    if (ed_ui_button_at(preset_btn, plbl, ED_BTN_DEFAULT)) {
        g->preset_menu_open = !g->preset_menu_open;
        g->add_menu_open = false;
        g->color_pop_open = false;
    }
    tx += 126.0f + gap;

    if (ed_ui_button_at((EdRect){ tx, ty, 34.0f, th }, "Fit", ED_BTN_GHOST)) {
        ed_shader_graph_fit_all(g, cv, 38.0f);
    }
    tx += 34.0f + gap;

    if (g->selected_id != ED_SG_ID_NONE && g->selected_id != g->output_node_id) {
        if (ed_ui_button_at((EdRect){ tx, ty, 36.0f, th }, "Del", ED_BTN_DANGER)) {
            if (ed_shader_graph_remove_node(g, g->selected_id)) act |= ED_SG_ACT_GRAPH_CHANGED;
        }
        tx += 36.0f + gap;
    }

    if (ed_ui_button_at((EdRect){ tx, ty, 122.0f, th }, "Compile → MSL", ED_BTN_PRIMARY)) {
        if (ed_shader_graph_compile_msl(g, g->check_with_xcrun)) {
            act |= ED_SG_ACT_COMPILED;
            ed_ui_toast(ED_TOAST_OK, "%s", g->diag_buf);
        } else {
            act |= ED_SG_ACT_COMPILE_FAILED;
            ed_ui_toast(ED_TOAST_ERR, "MSL compile failed");
            g->show_msl_drawer = true;
        }
    }
    tx += 122.0f + gap;

    if (tx + 72.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 70.0f, th },
                            g->check_with_xcrun ? "Chk:ON" : "Chk:OFF", ED_BTN_GHOST)) {
            g->check_with_xcrun = !g->check_with_xcrun;
        }
        tx += 70.0f + gap;
    }
    if (tx + 46.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 44.0f, th }, "Copy", ED_BTN_GHOST)) {
            if (ed_shader_graph_copy_msl(g)) {
                act |= ED_SG_ACT_COPIED_MSL;
                ed_ui_toast(ED_TOAST_OK, "Copied MSL 3.2 to clipboard");
            }
        }
        tx += 44.0f + gap;
    }
    if (tx + 56.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 54.0f, th }, ".metal", ED_BTN_GHOST)) {
            if (ed_shader_graph_save_metal(g, NULL)) {
                act |= ED_SG_ACT_SAVED_METAL;
                ed_ui_toast(ED_TOAST_OK, "Saved %s", g->metal_path);
            } else {
                ed_ui_toast(ED_TOAST_ERR, "Failed saving %s", g->metal_path);
            }
        }
        tx += 54.0f + gap;
    }
    if (tx + 46.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 44.0f, th }, "Save", ED_BTN_GHOST)) {
            if (ed_shader_graph_save_json(g, NULL)) {
                act |= ED_SG_ACT_SAVED_JSON;
                ed_ui_toast(ED_TOAST_OK, "Saved %s", g->graph_path);
            } else {
                ed_ui_toast(ED_TOAST_ERR, "Failed saving %s", g->graph_path);
            }
        }
        tx += 44.0f + gap;
    }
    if (tx + 46.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 44.0f, th }, "Load", ED_BTN_GHOST)) {
            if (ed_shader_graph_load_json(g, NULL)) {
                act |= ED_SG_ACT_LOADED_JSON | ED_SG_ACT_GRAPH_CHANGED;
                ed_ui_toast(ED_TOAST_OK, "Loaded %s", g->graph_path);
            } else {
                ed_ui_toast(ED_TOAST_WARN, "Could not load %s", g->graph_path);
            }
        }
        tx += 44.0f + gap;
    }
    if (tx + 46.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 44.0f, th }, "MSL",
                            g->show_msl_drawer ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g->show_msl_drawer = !g->show_msl_drawer;
        }
        tx += 44.0f + gap;
    }
    if (live_override_or_null && tx + 76.0f < tb.x + tb.w) {
        if (ed_ui_button_at((EdRect){ tx, ty, 74.0f, th },
                            g->drive_override ? "Live:ON" : "Live:OFF",
                            g->drive_override ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g->drive_override = !g->drive_override;
            if (g->drive_override) g->swatch_dirty = true;
        }
    }

    /* Popup rects (precomputed to block canvas hit-testing underneath) */
    EdRect add_pop = { sg_clampf(g->add_menu_pt.x, rect.x + 4.0f, sg_maxf(rect.x + 4.0f, rect.x + rect.w - 340.0f)),
                       sg_clampf(g->add_menu_pt.y, cv.y + 2.0f, sg_maxf(cv.y + 2.0f, cv.y + cv.h - 216.0f)),
                       332.0f, 210.0f };
    EdRect pre_pop = { preset_btn.x, tb.y + tb.h + 2.0f, 156.0f, 96.0f };
    EdRect col_pop = { sg_clampf(g->color_pop_pt.x, rect.x + 4.0f, sg_maxf(rect.x + 4.0f, rect.x + rect.w - 176.0f)),
                       sg_clampf(g->color_pop_pt.y, cv.y + 2.0f, sg_maxf(cv.y + 2.0f, cv.y + cv.h - 114.0f)),
                       168.0f, 108.0f };
    bool show_swatch = (cv.w >= 180.0f && cv.h >= 140.0f);
    EdRect sw_card = { cv.x + 10.0f, cv.y + cv.h - 108.0f, 84.0f, 98.0f };

    bool in_popup = (g->add_menu_open    && ed_ui_rect_contains(add_pop, mp.x, mp.y)) ||
                    (g->preset_menu_open && ed_ui_rect_contains(pre_pop, mp.x, mp.y)) ||
                    (g->color_pop_open   && ed_ui_rect_contains(col_pop, mp.x, mp.y));
    bool in_swatch = show_swatch && ed_ui_rect_contains(sw_card, mp.x, mp.y);
    bool cv_hov = ed_ui_rect_contains(cv, mp.x, mp.y) && !in_popup && !in_swatch;

    /* Resolve types for wire coloring & badges */
    SgPlan pl;
    sg_build_plan(g, &pl);

    /* ---- Keyboard shortcuts (F = fit, Del/Backspace = delete node) ---- */
    if (in && cv_hov && !ed_ui_is_text_active()) {
        if (ed_ui_key_pressed(in, ED_KEY_F)) {
            ed_shader_graph_fit_all(g, cv, 38.0f);
        }
        if ((ed_ui_key_pressed(in, ED_KEY_DELETE) || ed_ui_key_pressed(in, ED_KEY_BACKSPACE)) &&
            g->selected_id != ED_SG_ID_NONE && g->selected_id != g->output_node_id) {
            if (ed_shader_graph_remove_node(g, g->selected_id)) {
                act |= ED_SG_ACT_GRAPH_CHANGED;
                sg_build_plan(g, &pl);
            }
        }
    }

    /* ---- Zoom (cursor-centered scroll & trackpad pinch) ---- */
    if (in && cv_hov && g->drag_mode == ED_SG_DRAG_NONE) {
        float z_delta = 0.0f;
        if (fabsf(in->magnify) > 0.0005f) z_delta += in->magnify;
        if (fabsf(in->scroll_y) > 0.001f) {
            z_delta += in->scroll_y * (in->precise_scroll ? 0.0045f : 0.08f);
        }
        if (fabsf(z_delta) > 0.0001f) {
            EdVec2 before = sg_from_pt(&g->canvas, mp);
            float nz = sg_clampf(g->canvas.zoom.x * expf(z_delta), ED_SG_ZOOM_MIN, ED_SG_ZOOM_MAX);
            g->canvas.zoom = (EdVec2){ nz, nz };
            g->canvas.pan.x = before.x - (mp.x - cv.x) / nz;
            g->canvas.pan.y = before.y - (mp.y - cv.y) / nz;
        }
    }

    /* ---- Hit-testing (pins, inline controls, nodes, wires) ---- */
    int32_t hit_pin_node = -1;
    uint8_t hit_pin_idx  = 0u;
    bool    hit_pin_out  = false;
    int32_t hit_ctrl_node = -1;
    uint8_t hit_ctrl_pin  = 0u;
    int32_t hit_node_idx  = -1;
    uint32_t hit_link_id  = ED_SG_ID_NONE;
    float z = g->canvas.zoom.x;

    if (cv_hov) {
        /* Pins (top-most node first) */
        for (int32_t i = (int32_t)g->node_count - 1; i >= 0 && hit_pin_node < 0; --i) {
            const EdSgNode *n = &g->nodes[i];
            const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
            for (uint8_t p = 0u; p < info->out_count; ++p) {
                EdVec2 pp = sg_to_pt(&g->canvas, sg_out_pin_data(n, p));
                float dx = mp.x - pp.x, dy = mp.y - pp.y;
                if (dx * dx + dy * dy <= SG_PIN_HIT_PT * SG_PIN_HIT_PT) {
                    hit_pin_node = i; hit_pin_idx = p; hit_pin_out = true; break;
                }
            }
            if (hit_pin_node >= 0) break;
            for (uint8_t p = 0u; p < info->in_count; ++p) {
                EdVec2 pp = sg_to_pt(&g->canvas, sg_in_pin_data(n, p));
                float dx = mp.x - pp.x, dy = mp.y - pp.y;
                if (dx * dx + dy * dy <= SG_PIN_HIT_PT * SG_PIN_HIT_PT) {
                    hit_pin_node = i; hit_pin_idx = p; hit_pin_out = false; break;
                }
            }
        }

        /* Nodes & inline controls */
        for (int32_t i = (int32_t)g->node_count - 1; i >= 0; --i) {
            const EdSgNode *n = &g->nodes[i];
            EdVec2 sz = sg_node_size(n->type);
            EdVec2 tl = sg_to_pt(&g->canvas, n->pos);
            EdRect nr = { tl.x, tl.y, sz.x * z, sz.y * z };
            if (ed_ui_rect_contains(nr, mp.x, mp.y)) {
                hit_node_idx = i;
                if (hit_pin_node < 0 && z >= 0.52f) {
                    const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
                    for (uint8_t p = 0u; p < info->in_count; ++p) {
                        if (pl.src_node[i][p] >= 0) continue;
                        const EdSgPinDesc *pd = &info->inputs[p];
                        if (pd->uses_semantic) continue;
                        if (pd->type != ED_SG_TYPE_FLOAT && !pd->is_color) continue;
                        EdRect cr = sg_inline_ctrl_rect_pt(&g->canvas, n, p);
                        if (ed_ui_rect_contains(cr, mp.x, mp.y)) {
                            hit_ctrl_node = i; hit_ctrl_pin = p; break;
                        }
                    }
                }
                break;
            }
        }

        /* Wires (only when not hovering a pin or node) */
        if (hit_pin_node < 0 && hit_node_idx < 0) {
            float best_d = 7.0f;
            for (uint32_t i = 0u; i < g->link_count; ++i) {
                int32_t fi = sg_find_node_idx(g, g->links[i].from_node);
                int32_t ti = sg_find_node_idx(g, g->links[i].to_node);
                if (fi < 0 || ti < 0) continue;
                EdVec2 d0 = sg_out_pin_data(&g->nodes[fi], g->links[i].from_pin);
                EdVec2 d3 = sg_in_pin_data(&g->nodes[ti], g->links[i].to_pin);
                EdVec2 dc1, dc2;
                sg_wire_ctrl(d0, d3, &dc1, &dc2);
                float dist = sg_dist_to_cubic_pt(sg_to_pt(&g->canvas, d0),
                                                 sg_to_pt(&g->canvas, dc1),
                                                 sg_to_pt(&g->canvas, dc2),
                                                 sg_to_pt(&g->canvas, d3), mp);
                if (dist < best_d) { best_d = dist; hit_link_id = g->links[i].id; }
            }
        }
    }

    g->hovered_node_id = (hit_node_idx >= 0) ? g->nodes[hit_node_idx].id : ED_SG_ID_NONE;
    g->hovered_link_id = hit_link_id;

    /* ---- Active drag updates ---- */
    if (g->drag_mode == ED_SG_DRAG_PAN) {
        if (m_down || l_down) {
            g->canvas.pan.x = g->drag_origin.x - (mp.x - g->press_pt.x) / z;
            g->canvas.pan.y = g->drag_origin.y - (mp.y - g->press_pt.y) / z;
            ed_ui_set_cursor_hint(ED_CURSOR_HAND);
        } else {
            g->drag_mode = ED_SG_DRAG_NONE;
        }
    } else if (g->drag_mode == ED_SG_DRAG_NODE) {
        EdSgNode *dn = ed_shader_graph_find_node(g, g->drag_node_id);
        if (l_down && dn) {
            dn->pos.x = g->drag_origin.x + (mp.x - g->press_pt.x) / z;
            dn->pos.y = g->drag_origin.y + (mp.y - g->press_pt.y) / z;
        } else {
            g->drag_mode = ED_SG_DRAG_NONE;
        }
    } else if (g->drag_mode == ED_SG_DRAG_SLIDER) {
        EdSgNode *en = ed_shader_graph_find_node(g, g->edit_node_id);
        if (l_down && en) {
            const EdSgPinDesc *pd = &ed_shader_graph_node_info(en->type)->inputs[g->edit_pin];
            float span = sg_maxf(pd->max_val - pd->min_val, 0.01f);
            float fine = (in && (in->mods & ED_MOD_SHIFT)) ? 0.1f : 1.0f;
            float nv = sg_clampf(g->drag_start_val + (mp.x - g->press_pt.x) * (span / 120.0f) * fine,
                                 pd->min_val, pd->max_val);
            if (fabsf(nv - en->in_val[g->edit_pin][0]) > 1e-6f) {
                sg_set_in_f(g, en->id, g->edit_pin, nv);
                sg_mark_dirty(g);
                act |= ED_SG_ACT_GRAPH_CHANGED;
            }
            ed_ui_set_cursor_hint(ED_CURSOR_RESIZE_EW);
        } else {
            g->drag_mode = ED_SG_DRAG_NONE;
        }
    } else if (g->drag_mode == ED_SG_DRAG_WIRE) {
        if (l_rel || !l_down) {
            if (hit_pin_node >= 0 && hit_pin_out != g->wire_from_output) {
                uint32_t fn = g->wire_from_output ? g->wire_node_id : g->nodes[hit_pin_node].id;
                uint8_t  fp = g->wire_from_output ? g->wire_pin     : hit_pin_idx;
                uint32_t tn = g->wire_from_output ? g->nodes[hit_pin_node].id : g->wire_node_id;
                uint8_t  tp = g->wire_from_output ? hit_pin_idx     : g->wire_pin;
                if (ed_shader_graph_would_cycle(g, fn, tn)) {
                    ed_ui_toast(ED_TOAST_WARN, "Cycle rejected");
                } else if (ed_shader_graph_add_link(g, fn, fp, tn, tp) != ED_SG_ID_NONE) {
                    act |= ED_SG_ACT_GRAPH_CHANGED;
                    sg_build_plan(g, &pl);
                }
            }
            g->drag_mode = ED_SG_DRAG_NONE;
        }
    } else if (g->drag_mode == ED_SG_DRAG_COLOR) {
        EdSgNode *en = ed_shader_graph_find_node(g, g->edit_node_id);
        if (l_down && en && g->edit_channel < 3u) {
            float nv = sg_satf(g->drag_start_val + (mp.x - g->press_pt.x) / 120.0f);
            en->in_val[g->edit_pin][g->edit_channel] = nv;
            sg_mark_dirty(g);
            act |= ED_SG_ACT_GRAPH_CHANGED;
        } else {
            g->drag_mode = ED_SG_DRAG_NONE;
        }
    }

    /* ---- New pointer presses on canvas ---- */
    if (g->drag_mode == ED_SG_DRAG_NONE && cv_hov) {
        bool want_pan = m_press ||
                        (l_press && in && ((in->mods & ED_MOD_OPT) != 0u || (in->held_nav & ED_NAV_SPACE) != 0u));
        if (want_pan) {
            g->drag_mode   = ED_SG_DRAG_PAN;
            g->press_pt    = mp;
            g->drag_origin = g->canvas.pan;
            g->add_menu_open = g->preset_menu_open = g->color_pop_open = false;
        } else if (l_press) {
            g->add_menu_open = g->preset_menu_open = g->color_pop_open = false;
            if (hit_pin_node >= 0) {
                uint32_t nid = g->nodes[hit_pin_node].id;
                if (!hit_pin_out && pl.src_node[hit_pin_node][hit_pin_idx] >= 0) {
                    /* Detach existing input wire and re-drag from its upstream output */
                    int8_t sn = pl.src_node[hit_pin_node][hit_pin_idx];
                    uint8_t sp = pl.src_pin[hit_pin_node][hit_pin_idx];
                    g->wire_node_id = g->nodes[sn].id;
                    g->wire_pin = sp;
                    g->wire_from_output = true;
                    (void)ed_shader_graph_disconnect_input(g, nid, hit_pin_idx);
                    act |= ED_SG_ACT_GRAPH_CHANGED;
                    sg_build_plan(g, &pl);
                } else {
                    g->wire_node_id = nid;
                    g->wire_pin = hit_pin_idx;
                    g->wire_from_output = hit_pin_out;
                }
                g->drag_mode = ED_SG_DRAG_WIRE;
            } else if (hit_ctrl_node >= 0) {
                EdSgNode *cn = &g->nodes[hit_ctrl_node];
                const EdSgPinDesc *pd = &ed_shader_graph_node_info(cn->type)->inputs[hit_ctrl_pin];
                g->selected_id = cn->id;
                g->edit_node_id = cn->id;
                g->edit_pin = hit_ctrl_pin;
                if (pd->is_color) {
                    g->color_pop_open = true;
                    g->color_pop_pt = (EdVec2){ mp.x + 8.0f, mp.y + 8.0f };
                } else {
                    g->drag_mode = ED_SG_DRAG_SLIDER;
                    g->press_pt = mp;
                    g->drag_start_val = cn->in_val[hit_ctrl_pin][0];
                }
            } else if (hit_node_idx >= 0) {
                g->selected_id  = g->nodes[hit_node_idx].id;
                g->drag_node_id = g->selected_id;
                g->drag_mode    = ED_SG_DRAG_NODE;
                g->press_pt     = mp;
                g->drag_origin  = g->nodes[hit_node_idx].pos;
            } else if (hit_link_id != ED_SG_ID_NONE) {
                /* Click wire to disconnect */
                if (ed_shader_graph_remove_link(g, hit_link_id)) {
                    act |= ED_SG_ACT_GRAPH_CHANGED;
                    sg_build_plan(g, &pl);
                }
            } else {
                g->selected_id = ED_SG_ID_NONE;
            }
        } else if (r_press) {
            g->preset_menu_open = g->color_pop_open = false;
            if (hit_pin_node >= 0 && !hit_pin_out) {
                if (ed_shader_graph_disconnect_input(g, g->nodes[hit_pin_node].id, hit_pin_idx)) {
                    act |= ED_SG_ACT_GRAPH_CHANGED;
                    sg_build_plan(g, &pl);
                }
            } else if (hit_link_id != ED_SG_ID_NONE) {
                if (ed_shader_graph_remove_link(g, hit_link_id)) {
                    act |= ED_SG_ACT_GRAPH_CHANGED;
                    sg_build_plan(g, &pl);
                }
            } else {
                g->add_menu_open  = true;
                g->add_menu_pt    = mp;
                g->add_spawn_data = sg_from_pt(&g->canvas, mp);
            }
        }
    }

    /* ---- Render Canvas ---- */
    ed_ui_draw_rect(cv, 0.0f, SG_COL_CANVAS_BG, 0u, 0.0f);
    ed_ui_push_clip(cv);
    sg_draw_grid(&g->canvas);

    /* Wires (cubic-Bezier colored by resolved source type) */
    for (uint32_t i = 0u; i < g->link_count; ++i) {
        int32_t fi = sg_find_node_idx(g, g->links[i].from_node);
        int32_t ti = sg_find_node_idx(g, g->links[i].to_node);
        if (fi < 0 || ti < 0) continue;
        EdVec2 d0 = sg_out_pin_data(&g->nodes[fi], g->links[i].from_pin);
        EdVec2 d3 = sg_in_pin_data(&g->nodes[ti], g->links[i].to_pin);
        EdVec2 c1, c2;
        sg_wire_ctrl(d0, d3, &c1, &c2);
        bool hov = (g->links[i].id == g->hovered_link_id);
        EdSgType st = pl.out_type[fi][g->links[i].from_pin];
        uint32_t col = hov ? SG_COL_WIRE_HOV : ed_shader_graph_type_color(st);
        ed_ui_canvas_cubic(&g->canvas, d0, c1, c2, d3, hov ? 3.2f : 2.0f, col);
        if (hov) {
            EdVec2 mid = sg_to_pt(&g->canvas, (EdVec2){
                0.125f * (d0.x + 3.0f * c1.x + 3.0f * c2.x + d3.x),
                0.125f * (d0.y + 3.0f * c1.y + 3.0f * c2.y + d3.y)
            });
            ed_ui_draw_circle(mid, 6.0f, SG_COL_HDR_OUTPUT, SG_COL_WIRE_HOV, 1.0f);
            ed_ui_label_at((EdRect){ mid.x - 6.0f, mid.y - 6.0f, 12.0f, 12.0f },
                           "×", ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, 0);
        }
    }

    /* Live in-flight wire */
    if (g->drag_mode == ED_SG_DRAG_WIRE) {
        int32_t wi = sg_find_node_idx(g, g->wire_node_id);
        if (wi >= 0) {
            EdVec2 anchor = g->wire_from_output
                            ? sg_out_pin_data(&g->nodes[wi], g->wire_pin)
                            : sg_in_pin_data(&g->nodes[wi], g->wire_pin);
            EdVec2 cur = sg_from_pt(&g->canvas, mp);
            EdVec2 d0 = g->wire_from_output ? anchor : cur;
            EdVec2 d3 = g->wire_from_output ? cur    : anchor;
            EdVec2 c1, c2;
            sg_wire_ctrl(d0, d3, &c1, &c2);
            bool bad = false;
            if (hit_pin_node >= 0 && hit_pin_out != g->wire_from_output) {
                uint32_t fn = g->wire_from_output ? g->wire_node_id : g->nodes[hit_pin_node].id;
                uint32_t tn = g->wire_from_output ? g->nodes[hit_pin_node].id : g->wire_node_id;
                bad = ed_shader_graph_would_cycle(g, fn, tn);
            }
            EdSgType wt = g->wire_from_output
                          ? pl.out_type[wi][g->wire_pin]
                          : ed_shader_graph_node_info(g->nodes[wi].type)->inputs[g->wire_pin].type;
            ed_ui_canvas_cubic(&g->canvas, d0, c1, c2, d3, 2.4f,
                               bad ? SG_COL_WIRE_BAD : ed_shader_graph_type_color(wt));
        }
    }

    /* Nodes */
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        const EdSgNode *n = &g->nodes[i];
        const EdSgNodeInfo *info = ed_shader_graph_node_info(n->type);
        EdVec2 sz = sg_node_size(n->type);
        EdVec2 tl = sg_to_pt(&g->canvas, n->pos);
        EdRect nr = { tl.x, tl.y, sz.x * z, sz.y * z };
        if (nr.x + nr.w < cv.x - 16.0f || nr.x > cv.x + cv.w + 16.0f ||
            nr.y + nr.h < cv.y - 16.0f || nr.y > cv.y + cv.h + 16.0f) continue;

        bool sel = (n->id == g->selected_id);
        float rad = sg_clampf(ED_UI_RAD_CARD * z, 3.0f, 9.0f);
        ed_ui_draw_shadow(nr, rad, 7.0f, 0.0f, 3.0f, ED_COL_SHADOW);
        ed_ui_draw_rect(nr, rad, SG_COL_NODE_BG,
                        sel ? SG_COL_NODE_SEL : SG_COL_NODE_BORDER, sel ? 1.8f : 1.0f);
        float hdr_h = (z >= 0.45f) ? sg_minf(nr.h, sg_maxf(SG_NODE_HDR_H * z, 13.0f)) : (SG_NODE_HDR_H * z);
        EdRect hr = { nr.x, nr.y, nr.w, hdr_h };
        ed_ui_draw_rect(hr, rad, info->header_col, 0u, 0.0f);
        if (z >= 0.45f) {
            EdFontId tf = (z >= 0.78f) ? ED_FONT_UI_SEMI : ED_FONT_UI_SM;
            float pad_x = sg_maxf(4.0f, 6.0f * z);
            EdRect tr = { hr.x + pad_x, hr.y, hr.w - pad_x * 2.0f, hr.h };
            if (tr.w > 10.0f) {
                const char *tstr = info->title;
                char tbuf[48];
                if (ed_ui_measure_text(tstr, tf) > tr.w) {
                    size_t slen = strlen(tstr);
                    if (slen > sizeof(tbuf) - 4u) slen = sizeof(tbuf) - 4u;
                    tbuf[0] = '\0';
                    while (slen > 0u) {
                        while (slen > 0u && tstr[slen - 1u] == ' ') --slen;
                        if (slen == 0u) break;
                        memcpy(tbuf, tstr, slen);
                        memcpy(tbuf + slen, "\xE2\x80\xA6", 4u);
                        if (ed_ui_measure_text(tbuf, tf) <= tr.w) break;
                        --slen;
                    }
                    tstr = (slen > 0u) ? tbuf : "";
                }
                if (tstr[0]) {
                    ed_ui_label_at(tr, tstr, tf, ED_COL_TEXT_PRIMARY, -1);
                }
            }
        }

        float pr = sg_clampf(SG_PIN_RAD * z, 3.0f, 6.0f);

        /* Output pins */
        for (uint8_t p = 0u; p < info->out_count; ++p) {
            EdVec2 pp = sg_to_pt(&g->canvas, sg_out_pin_data(n, p));
            uint32_t pc = ed_shader_graph_type_color(pl.out_type[i][p]);
            bool ph = (hit_pin_node == (int32_t)i && hit_pin_out && hit_pin_idx == p);
            ed_ui_draw_circle(pp, ph ? pr + 1.8f : pr, pc, SG_COL_CANVAS_BG, 1.2f);
            if (z >= 0.72f) {
                ed_ui_label_at((EdRect){ nr.x + 8.0f * z, pp.y - 8.0f, nr.w - 18.0f * z, 16.0f },
                               info->outputs[p].name, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, 1);
            }
        }

        /* Input pins + inline constant sliders / color swatches */
        for (uint8_t p = 0u; p < info->in_count; ++p) {
            const EdSgPinDesc *pd = &info->inputs[p];
            EdVec2 pp = sg_to_pt(&g->canvas, sg_in_pin_data(n, p));
            bool linked = (pl.src_node[i][p] >= 0);
            EdSgType pt = linked ? pl.out_type[pl.src_node[i][p]][pl.src_pin[i][p]] : pd->type;
            uint32_t pc = ed_shader_graph_type_color(pt);
            bool ph = (hit_pin_node == (int32_t)i && !hit_pin_out && hit_pin_idx == p);
            ed_ui_draw_circle(pp, ph ? pr + 1.8f : pr, linked ? pc : SG_COL_NODE_BG, pc, 1.4f);

            if (z < 0.72f) continue;
            if (!linked && !pd->uses_semantic && pd->type == ED_SG_TYPE_FLOAT) {
                EdRect cr = sg_inline_ctrl_rect_pt(&g->canvas, n, p);
                bool ch = (hit_ctrl_node == (int32_t)i && hit_ctrl_pin == p) ||
                          (g->drag_mode == ED_SG_DRAG_SLIDER && g->edit_node_id == n->id && g->edit_pin == p);
                float frac = sg_satf((n->in_val[p][0] - pd->min_val) /
                                     sg_maxf(pd->max_val - pd->min_val, 1e-4f));
                ed_ui_draw_rect(cr, 3.0f, SG_COL_SLIDER_BG,
                                ch ? SG_COL_NODE_SEL : ED_COL_BORDER, 0.8f);
                if (frac > 0.005f) {
                    ed_ui_draw_rect((EdRect){ cr.x + 1.0f, cr.y + 1.0f,
                                              (cr.w - 2.0f) * frac, sg_maxf(cr.h - 2.0f, 1.0f) },
                                    2.0f, ch ? SG_COL_SLIDER_HOV : SG_COL_SLIDER_FILL, 0u, 0.0f);
                }
                ed_ui_label_at((EdRect){ cr.x + 4.0f, cr.y, cr.w * 0.58f, cr.h },
                               pd->name, ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
                char vbuf[16];
                snprintf(vbuf, sizeof(vbuf), "%.2f", (double)n->in_val[p][0]);
                ed_ui_label_at((EdRect){ cr.x + 4.0f, cr.y, cr.w - 8.0f, cr.h },
                               vbuf, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, 1);
            } else {
                ed_ui_label_at((EdRect){ nr.x + 10.0f * z, pp.y - 8.0f, nr.w - 18.0f * z, 16.0f },
                               pd->name, ED_FONT_UI_SM,
                               linked ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
                if (!linked && pd->is_color) {
                    EdRect cr = sg_inline_ctrl_rect_pt(&g->canvas, n, p);
                    uint32_t sc = sg_pack_argb_lin(n->in_val[p][0], n->in_val[p][1], n->in_val[p][2], 1.0f);
                    ed_ui_draw_rect(cr, 3.0f, sc, ED_COL_TEXT_SECONDARY, 1.0f);
                }
            }
        }
    }

    ed_ui_pop_clip();

    /* Refresh 64x64 preview swatch & optional live EdMatOverride */
    if (g->swatch_dirty) {
        ed_shader_graph_refresh_swatch(g, g->time_s);
        if (g->drive_override && live_override_or_null) {
            ed_shader_graph_to_mat_override(g, g->time_s, live_override_or_null);
            if (g->on_override) g->on_override(g->user, live_override_or_null);
            act |= ED_SG_ACT_OVERRIDE_UPDATED;
        }
    }

    if (show_swatch) sg_draw_swatch_card(g, sw_card);
    if (drawer_w > 0.0f) sg_draw_msl_drawer(g, dr, in);

    /* ---- Status Bar ---- */
    ed_ui_draw_rect(sb, 0.0f, ED_COL_RAISED, ED_COL_BORDER, 1.0f);
    char sbuf[160];
    snprintf(sbuf, sizeof(sbuf), "%u/%u nodes · %u/%u links · %d%% · %s",
             g->node_count, ED_SG_MAX_NODES, g->link_count, ED_SG_MAX_LINKS,
             (int)lroundf(g->canvas.zoom.x * 100.0f),
             g->dirty ? "Modified (click Compile → MSL)"
                      : (g->diag_buf[0] ? g->diag_buf : "Ready"));
    ed_ui_label_at((EdRect){ sb.x + 8.0f, sb.y, sb.w - 16.0f, sb.h },
                   sbuf, ED_FONT_UI_SM,
                   g->dirty ? ED_COL_WARN : (g->compile_ok ? ED_COL_TEXT_SECONDARY : ED_COL_ERR), -1);

    /* ---- Popups (drawn on ED_LAYER_POPUP) ---- */
    if (g->add_menu_open || g->preset_menu_open || g->color_pop_open) {
        EdUiLayer prev_layer = ed_ui_get_layer();
        ed_ui_set_layer(ED_LAYER_POPUP);

        if (g->add_menu_open) {
            ed_ui_draw_shadow(add_pop, ED_UI_RAD_CARD, 10.0f, 0.0f, 4.0f, ED_COL_SHADOW);
            ed_ui_draw_rect(add_pop, ED_UI_RAD_CARD, SG_COL_POPUP_BG, SG_COL_NODE_SEL, 1.0f);
            static const EdSgCategory kCats[3] = { ED_SG_CAT_INPUT, ED_SG_CAT_MATH, ED_SG_CAT_PROCEDURAL };
            float col_w = (add_pop.w - 16.0f) / 3.0f;
            for (int ci = 0; ci < 3; ++ci) {
                float cx = add_pop.x + 6.0f + (float)ci * (col_w + 2.0f);
                float cy = add_pop.y + 6.0f;
                ed_ui_label_at((EdRect){ cx + 2.0f, cy, col_w - 4.0f, 16.0f },
                               ed_shader_graph_category_name(kCats[ci]),
                               ED_FONT_UI_SEMI, ED_COL_GOLD, -1);
                cy += 19.0f;
                for (uint32_t nt = 0u; nt < ED_SG_NODE_COUNT; ++nt) {
                    const EdSgNodeInfo *info = &kSgNodeInfo[nt];
                    if (info->category != kCats[ci]) continue;
                    if (ed_ui_button_at((EdRect){ cx, cy, col_w - 2.0f, 18.0f },
                                        info->title, ED_BTN_GHOST)) {
                        uint32_t nid = ed_shader_graph_add_node(g, (EdSgNodeType)nt, g->add_spawn_data);
                        if (nid != ED_SG_ID_NONE) {
                            g->selected_id = nid;
                            act |= ED_SG_ACT_GRAPH_CHANGED;
                        } else {
                            ed_ui_toast(ED_TOAST_WARN, "Max %u nodes reached", ED_SG_MAX_NODES);
                        }
                        g->add_menu_open = false;
                    }
                    cy += 20.0f;
                }
            }
        }

        if (g->preset_menu_open) {
            ed_ui_draw_shadow(pre_pop, ED_UI_RAD_CARD, 10.0f, 0.0f, 4.0f, ED_COL_SHADOW);
            ed_ui_draw_rect(pre_pop, ED_UI_RAD_CARD, SG_COL_POPUP_BG, SG_COL_NODE_SEL, 1.0f);
            for (uint32_t pi = 0u; pi < ED_SG_PRESET_COUNT; ++pi) {
                EdRect br = { pre_pop.x + 6.0f, pre_pop.y + 6.0f + (float)pi * 22.0f,
                              pre_pop.w - 12.0f, 20.0f };
                if (ed_ui_button_at(br, ed_shader_graph_preset_name((EdSgPreset)pi),
                                    (g->active_preset == (int32_t)pi) ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
                    ed_shader_graph_load_preset(g, (EdSgPreset)pi);
                    g->preset_menu_open = false;
                    act |= ED_SG_ACT_PRESET_LOADED | ED_SG_ACT_GRAPH_CHANGED | ED_SG_ACT_COMPILED;
                }
            }
        }

        if (g->color_pop_open) {
            EdSgNode *en = ed_shader_graph_find_node(g, g->edit_node_id);
            if (!en) {
                g->color_pop_open = false;
            } else {
                ed_ui_draw_shadow(col_pop, ED_UI_RAD_CARD, 10.0f, 0.0f, 4.0f, ED_COL_SHADOW);
                ed_ui_draw_rect(col_pop, ED_UI_RAD_CARD, SG_COL_POPUP_BG, SG_COL_NODE_SEL, 1.0f);
                static const char *const kCh[3] = { "R", "G", "B" };
                static const uint32_t kChCol[3] = { 0xB8E05A47u, 0xB87EC07Bu, 0xB8C9A25Au };
                for (uint8_t c = 0u; c < 3u; ++c) {
                    EdRect sr = { col_pop.x + 8.0f, col_pop.y + 8.0f + (float)c * 22.0f,
                                  col_pop.w - 16.0f, 18.0f };
                    float v = sg_satf(en->in_val[g->edit_pin][c]);
                    ed_ui_draw_rect(sr, 3.0f, SG_COL_SLIDER_BG, ED_COL_BORDER, 1.0f);
                    ed_ui_draw_rect((EdRect){ sr.x + 1.0f, sr.y + 1.0f, (sr.w - 2.0f) * v, sr.h - 2.0f },
                                    2.0f, kChCol[c], 0u, 0.0f);
                    char cb[16];
                    snprintf(cb, sizeof(cb), "%s  %.2f", kCh[c], (double)v);
                    ed_ui_label_at((EdRect){ sr.x + 6.0f, sr.y, sr.w - 12.0f, sr.h },
                                   cb, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, -1);
                    if (l_press && ed_ui_rect_contains(sr, mp.x, mp.y)) {
                        g->drag_mode = ED_SG_DRAG_COLOR;
                        g->edit_channel = c;
                        g->press_pt = mp;
                        g->drag_start_val = v;
                    }
                }
                /* 6 warm SUNSTRING quick swatches (zero neon-blue) */
                static const float kQuick[6][4] = {
                    { 0.045f, 0.036f, 0.032f, 1.0f }, /* obsidian  */
                    { 0.88f,  0.11f,  0.02f,  1.0f }, /* crimson   */
                    { 1.00f,  0.56f,  0.08f,  1.0f }, /* amber     */
                    { 0.95f,  0.72f,  0.28f,  1.0f }, /* warm gold */
                    { 0.88f,  0.82f,  0.71f,  1.0f }, /* alabaster */
                    { 0.24f,  0.38f,  0.13f,  1.0f }  /* moss      */
                };
                float qw = (col_pop.w - 16.0f - 5.0f * 4.0f) / 6.0f;
                for (int qi = 0; qi < 6; ++qi) {
                    EdRect qr = { col_pop.x + 8.0f + (float)qi * (qw + 4.0f),
                                  col_pop.y + 78.0f, qw, 20.0f };
                    uint32_t qc = sg_pack_argb_lin(kQuick[qi][0], kQuick[qi][1], kQuick[qi][2], 1.0f);
                    ed_ui_draw_rect(qr, 3.0f, qc, ED_COL_BORDER, 1.0f);
                    if (l_press && ed_ui_rect_contains(qr, mp.x, mp.y)) {
                        sg_set_in_rgb(g, en->id, g->edit_pin, kQuick[qi][0], kQuick[qi][1], kQuick[qi][2]);
                        sg_mark_dirty(g);
                        act |= ED_SG_ACT_GRAPH_CHANGED;
                    }
                }
            }
        }

        ed_ui_set_layer(prev_layer);
    }

    return act;
}

uint32_t ed_shader_graph_draw_modal(EdShaderGraph *g,
                                    bool *open,
                                    EdMatOverride *live_override_or_null) {
    if (!g || !open || !*open) return ED_SG_ACT_NONE;
    EdVec2 sz = ed_ui_get_size_pt();
    float w = sg_clampf(sz.x * 0.84f, 560.0f, 1180.0f);
    float h = sg_clampf(sz.y * 0.80f, 380.0f, 760.0f);
    uint32_t act = ED_SG_ACT_NONE;
    if (ed_ui_modal_begin("ed_shader_graph_modal", "Shader Graph — MSL 3.2", w, h, open)) {
        EdRect avail = ed_ui_avail_rect();
        act = ed_shader_graph_draw(g, avail, live_override_or_null);
        ed_ui_modal_end();
    }
    return act;
}