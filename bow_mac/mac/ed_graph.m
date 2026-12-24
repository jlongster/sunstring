/*
 * bow Wave 9 — Interactive 2D Node-and-Bezier-Wire Graph Inspector (`ed_graph.m`)
 */

#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <string.h>

#include "ed_graph.h"

/* -------------------------------------------------------------------------- */
/* 1. Small Math & String Helpers                                             */
/* -------------------------------------------------------------------------- */

static inline float gr_clampf(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static void gr_copy(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static inline EdVec2 gr_cubic_eval(EdVec2 p0, EdVec2 p1, EdVec2 p2, EdVec2 p3, float t) {
    float u = 1.0f - t;
    float u2 = u * u, t2 = t * t;
    float b0 = u2 * u;
    float b1 = 3.0f * u2 * t;
    float b2 = 3.0f * u * t2;
    float b3 = t2 * t;
    return (EdVec2){
        b0 * p0.x + b1 * p1.x + b2 * p2.x + b3 * p3.x,
        b0 * p0.y + b1 * p1.y + b2 * p2.y + b3 * p3.y
    };
}

static inline EdVec2 gr_cubic_tangent(EdVec2 p0, EdVec2 p1, EdVec2 p2, EdVec2 p3, float t) {
    float u = 1.0f - t;
    float a = 3.0f * u * u;
    float b = 6.0f * u * t;
    float c = 3.0f * t * t;
    return (EdVec2){
        a * (p1.x - p0.x) + b * (p2.x - p1.x) + c * (p3.x - p2.x),
        a * (p1.y - p0.y) + b * (p2.y - p1.y) + c * (p3.y - p2.y)
    };
}

static int32_t gr_find_node_idx(const EdGraph *g, uint32_t id) {
    if (!g || id == ED_GRAPH_ID_NONE) return -1;
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        if (g->nodes[i].id == id) return (int32_t)i;
    }
    return -1;
}

static EdGraphNode gr_make_node(uint32_t id, float x, float y, float w, float h,
                                const char *title, const char *sub, uint32_t header_col) {
    EdGraphNode n;
    memset(&n, 0, sizeof(n));
    n.id         = id;
    n.pos        = (EdVec2){ x, y };
    n.size       = (EdVec2){ w, h };
    n.header_col = header_col;
    n.bar0       = -1.0f;
    n.bar1       = -1.0f;
    n.state      = ED_GNODE_NORMAL;
    n.draggable  = true;
    n.show_ports = true;
    gr_copy(n.title, sizeof(n.title), title);
    gr_copy(n.subtitle, sizeof(n.subtitle), sub);
    return n;
}

static void gr_push_edge(EdGraph *g, uint32_t from_id, uint32_t to_id,
                         EdGraphSide fs, EdGraphSide ts, float offset,
                         uint32_t col, float width, bool active, bool dashed,
                         uint8_t pulses, const char *label, bool show_label) {
    EdGraphEdge e;
    memset(&e, 0, sizeof(e));
    e.from_id      = from_id;
    e.to_id        = to_id;
    e.from_side    = fs;
    e.to_side      = ts;
    e.curve_offset = offset;
    e.color        = col;
    e.width_pt     = width;
    e.active       = active;
    e.dashed       = dashed;
    e.pulse_count  = pulses;
    e.pulse_speed  = active ? 0.85f : 0.45f;
    e.pulse_phase  = (float)((from_id * 37u + to_id * 17u) % 100u) * 0.01f;
    e.show_label   = show_label;
    gr_copy(e.label, sizeof(e.label), label);
    ed_graph_add_edge(g, &e);
}

/* -------------------------------------------------------------------------- */
/* 2. Core Reusable Graph API                                                 */
/* -------------------------------------------------------------------------- */

void ed_graph_init(EdGraph *g) {
    if (!g) return;
    memset(g, 0, sizeof(*g));
    g->canvas.zoom     = (EdVec2){ 1.0f, 1.0f };
    g->target_zoom     = 1.0f;
    g->needs_fit       = true;
    g->show_toolbar    = true;
    g->show_dot_grid   = true;
    g->allow_node_drag = true;
    g->drag_node_idx   = -1;
    g->selected_id     = ED_GRAPH_ID_NONE;
    g->hovered_id      = ED_GRAPH_ID_NONE;
    g->last_click_id   = ED_GRAPH_ID_NONE;
    g->last_click_time_s = -10.0f;
}

void ed_graph_clear(EdGraph *g) {
    if (!g) return;
    g->node_count    = 0u;
    g->edge_count    = 0u;
    g->group_count   = 0u;
    g->drag_node_idx = -1;
    g->hovered_id    = ED_GRAPH_ID_NONE;
}

int32_t ed_graph_add_node(EdGraph *g, const EdGraphNode *node) {
    if (!g || !node || g->node_count >= ED_GRAPH_MAX_NODES) return -1;
    int32_t idx = (int32_t)g->node_count;
    g->nodes[g->node_count++] = *node;
    return idx;
}

int32_t ed_graph_add_edge(EdGraph *g, const EdGraphEdge *edge) {
    if (!g || !edge || g->edge_count >= ED_GRAPH_MAX_EDGES) return -1;
    int32_t idx = (int32_t)g->edge_count;
    g->edges[g->edge_count++] = *edge;
    return idx;
}

int32_t ed_graph_add_group(EdGraph *g, EdRect rect, const char *label, uint32_t color) {
    if (!g || g->group_count >= ED_GRAPH_MAX_GROUPS) return -1;
    int32_t idx = (int32_t)g->group_count;
    EdGraphGroup *gr = &g->groups[g->group_count++];
    gr->rect = rect;
    gr->color = color;
    gr_copy(gr->label, sizeof(gr->label), label);
    return idx;
}

EdGraphNode *ed_graph_find_node(EdGraph *g, uint32_t id) {
    int32_t idx = gr_find_node_idx(g, id);
    return idx >= 0 ? &g->nodes[idx] : NULL;
}

EdVec2 ed_graph_to_pt(const EdGraph *g, EdVec2 data) {
    if (!g) return data;
    return (EdVec2){
        g->canvas.rect.x + (data.x - g->canvas.pan.x) * g->canvas.zoom.x,
        g->canvas.rect.y + (data.y - g->canvas.pan.y) * g->canvas.zoom.y
    };
}

EdVec2 ed_graph_from_pt(const EdGraph *g, EdVec2 pt) {
    if (!g) return pt;
    float zx = fabsf(g->canvas.zoom.x) > 1e-5f ? g->canvas.zoom.x : 1.0f;
    float zy = fabsf(g->canvas.zoom.y) > 1e-5f ? g->canvas.zoom.y : 1.0f;
    return (EdVec2){
        g->canvas.pan.x + (pt.x - g->canvas.rect.x) / zx,
        g->canvas.pan.y + (pt.y - g->canvas.rect.y) / zy
    };
}

void ed_graph_fit_all(EdGraph *g, EdRect vp, float pad_pt, bool smooth) {
    if (!g || vp.w < 20.0f || vp.h < 20.0f) return;
    if (g->node_count == 0u) {
        g->target_pan  = (EdVec2){ 0.0f, 0.0f };
        g->target_zoom = 1.0f;
        g->canvas.pan  = g->target_pan;
        g->canvas.zoom = (EdVec2){ 1.0f, 1.0f };
        g->needs_fit   = false;
        return;
    }

    float min_x =  1e9f, min_y =  1e9f;
    float max_x = -1e9f, max_y = -1e9f;
    for (uint32_t i = 0u; i < g->node_count; ++i) {
        const EdGraphNode *n = &g->nodes[i];
        if (n->pos.x < min_x) min_x = n->pos.x;
        if (n->pos.y < min_y) min_y = n->pos.y;
        if (n->pos.x + n->size.x > max_x) max_x = n->pos.x + n->size.x;
        if (n->pos.y + n->size.y > max_y) max_y = n->pos.y + n->size.y;
    }
    for (uint32_t i = 0u; i < g->group_count; ++i) {
        EdRect gr = g->groups[i].rect;
        if (gr.x < min_x) min_x = gr.x;
        if (gr.y < min_y) min_y = gr.y;
        if (gr.x + gr.w > max_x) max_x = gr.x + gr.w;
        if (gr.y + gr.h > max_y) max_y = gr.y + gr.h;
    }

    float bw = fmaxf(max_x - min_x, 40.0f);
    float bh = fmaxf(max_y - min_y, 40.0f);
    float top_reserve = g->show_toolbar ? 28.0f : 0.0f;
    float avail_w = fmaxf(vp.w - pad_pt * 2.0f, 40.0f);
    float avail_h = fmaxf(vp.h - pad_pt * 2.0f - top_reserve, 40.0f);

    float z = gr_clampf(fminf(avail_w / bw, avail_h / bh), ED_GRAPH_ZOOM_MIN, 1.15f);
    float cx = 0.5f * (min_x + max_x);
    float cy = 0.5f * (min_y + max_y);
    EdVec2 pan = {
        cx - (vp.w * 0.5f) / z,
        cy - ((vp.h + top_reserve) * 0.5f) / z
    };

    g->target_pan  = pan;
    g->target_zoom = z;
    g->needs_fit   = false;
    if (smooth) {
        g->animating_view = true;
    } else {
        g->canvas.pan     = pan;
        g->canvas.zoom    = (EdVec2){ z, z };
        g->animating_view = false;
    }
}

/* -------------------------------------------------------------------------- */
/* 3. Canvas Rendering (Dot-Grid, Bezier Wires, Pulses, Arrowheads, Nodes)    */
/* -------------------------------------------------------------------------- */

static void gr_draw_dot_grid(const EdGraph *g, EdRect r) {
    float z = g->canvas.zoom.x;
    float step = 24.0f;
    while (step * z < 16.0f) step *= 2.0f;
    while (step * z > 48.0f) step *= 0.5f;

    EdVec2 d0 = ed_graph_from_pt(g, (EdVec2){ r.x, r.y });
    EdVec2 d1 = ed_graph_from_pt(g, (EdVec2){ r.x + r.w, r.y + r.h });
    int64_t ix0 = (int64_t)floorf(d0.x / step);
    int64_t ix1 = (int64_t)ceilf(d1.x / step);
    int64_t iy0 = (int64_t)floorf(d0.y / step);
    int64_t iy1 = (int64_t)ceilf(d1.y / step);

    /* Keep dot primitive count modest so we stay far below ED_MAX_UI_PRIMS. */
    while ((ix1 - ix0 + 1) * (iy1 - iy0 + 1) > 1600) {
        step *= 2.0f;
        ix0 = (int64_t)floorf(d0.x / step);
        ix1 = (int64_t)ceilf(d1.x / step);
        iy0 = (int64_t)floorf(d0.y / step);
        iy1 = (int64_t)ceilf(d1.y / step);
    }

    for (int64_t iy = iy0; iy <= iy1; ++iy) {
        float py = r.y + ((float)iy * step - g->canvas.pan.y) * z;
        bool my = (iy % 4 == 0);
        for (int64_t ix = ix0; ix <= ix1; ++ix) {
            float px = r.x + ((float)ix * step - g->canvas.pan.x) * z;
            bool major = my && (ix % 4 == 0);
            float rad = major ? 1.35f : 0.85f;
            uint32_t col = major ? 0x28FFFFFFu : 0x12FFFFFFu;
            ed_ui_draw_circle((EdVec2){ px, py }, rad, col, 0u, 0.0f);
        }
    }
}

static void gr_pick_anchor(const EdGraphNode *n, EdGraphSide side, float shift,
                           EdVec2 *out_p, EdVec2 *out_dir) {
    float cx = n->pos.x + n->size.x * 0.5f;
    float cy = n->pos.y + n->size.y * 0.5f;
    float shx = gr_clampf(shift, -n->size.x * 0.30f, n->size.x * 0.30f);
    float shy = gr_clampf(shift, -n->size.y * 0.28f, n->size.y * 0.28f);
    switch (side) {
        case ED_GSIDE_LEFT:
            *out_p = (EdVec2){ n->pos.x, cy + shy };
            *out_dir = (EdVec2){ -1.0f, 0.0f };
            break;
        case ED_GSIDE_TOP:
            *out_p = (EdVec2){ cx + shx, n->pos.y };
            *out_dir = (EdVec2){ 0.0f, -1.0f };
            break;
        case ED_GSIDE_BOTTOM:
            *out_p = (EdVec2){ cx + shx, n->pos.y + n->size.y };
            *out_dir = (EdVec2){ 0.0f, 1.0f };
            break;
        case ED_GSIDE_RIGHT:
        default:
            *out_p = (EdVec2){ n->pos.x + n->size.x, cy + shy };
            *out_dir = (EdVec2){ 1.0f, 0.0f };
            break;
    }
}

static void gr_draw_edge(const EdGraph *g, const EdGraphEdge *e, bool focus_boost) {
    int32_t fi = gr_find_node_idx(g, e->from_id);
    int32_t ti = gr_find_node_idx(g, e->to_id);
    if (fi < 0 || ti < 0 || fi == ti) return;

    const EdGraphNode *a = &g->nodes[fi];
    const EdGraphNode *b = &g->nodes[ti];
    float acx = a->pos.x + a->size.x * 0.5f, acy = a->pos.y + a->size.y * 0.5f;
    float bcx = b->pos.x + b->size.x * 0.5f, bcy = b->pos.y + b->size.y * 0.5f;
    float dx = bcx - acx, dy = bcy - acy;

    EdGraphSide fs = e->from_side;
    EdGraphSide ts = e->to_side;
    if (fs == ED_GSIDE_AUTO || ts == ED_GSIDE_AUTO) {
        if (fabsf(dx) >= fabsf(dy) * 0.75f) {
            if (fs == ED_GSIDE_AUTO) fs = (dx >= 0.0f) ? ED_GSIDE_RIGHT : ED_GSIDE_LEFT;
            if (ts == ED_GSIDE_AUTO) ts = (dx >= 0.0f) ? ED_GSIDE_LEFT  : ED_GSIDE_RIGHT;
        } else {
            if (fs == ED_GSIDE_AUTO) fs = (dy >= 0.0f) ? ED_GSIDE_BOTTOM : ED_GSIDE_TOP;
            if (ts == ED_GSIDE_AUTO) ts = (dy >= 0.0f) ? ED_GSIDE_TOP    : ED_GSIDE_BOTTOM;
        }
    }

    EdVec2 p0, d0, p3, d3;
    float anchor_shift = e->curve_offset * 0.45f;
    gr_pick_anchor(a, fs, anchor_shift, &p0, &d0);
    gr_pick_anchor(b, ts, anchor_shift, &p3, &d3);

    float dist = hypotf(p3.x - p0.x, p3.y - p0.y);
    float handle = gr_clampf(dist * 0.42f, 28.0f, 150.0f);
    /* Perpendicular bump for curve_offset (cleanly separates bidirectional wires) */
    float inv_d = dist > 1e-3f ? (1.0f / dist) : 0.0f;
    float nx = -(p3.y - p0.y) * inv_d;
    float ny =  (p3.x - p0.x) * inv_d;
    /* Keep sign consistent for horizontal/vertical pairs when offset is specified */
    float bump = e->curve_offset;
    EdVec2 p1 = { p0.x + d0.x * handle + nx * bump * 0.5f, p0.y + d0.y * handle + ny * bump * 0.5f };
    EdVec2 p2 = { p3.x + d3.x * handle + nx * bump * 0.5f, p3.y + d3.y * handle + ny * bump * 0.5f };

    float z = g->canvas.zoom.x;
    uint32_t base_col = e->color != 0u ? e->color : 0x669AA1B0u;
    bool hot = e->active || focus_boost;
    float w_pt = (e->width_pt > 0.0f ? e->width_pt : 1.6f) * gr_clampf(z, 0.65f, 1.35f);
    if (e->active) w_pt *= 1.35f;
    else if (focus_boost) w_pt *= 1.15f;

    uint32_t col = base_col;
    if (focus_boost && !e->active) {
        col = ed_col_with_alpha(base_col, 0.85f);
    }

    /* Soft glow under active wires */
    if (e->active) {
        ed_ui_canvas_cubic(&g->canvas, p0, p1, p2, p3, w_pt + 4.0f,
                           ed_col_with_alpha(col, 0.20f));
    }

    if (e->dashed) {
        const int segs = 18;
        EdVec2 prev = ed_graph_to_pt(g, p0);
        for (int s = 1; s <= segs; ++s) {
            float t = (float)s / (float)segs;
            EdVec2 cur = ed_graph_to_pt(g, gr_cubic_eval(p0, p1, p2, p3, t));
            if ((s & 1) == 1) {
                ed_ui_draw_line(prev, cur, w_pt, col, false);
            }
            prev = cur;
        }
    } else {
        ed_ui_canvas_cubic(&g->canvas, p0, p1, p2, p3, w_pt, col);
    }

    /* Tangent-aligned arrowhead at target endpoint */
    EdVec2 tip = ed_graph_to_pt(g, p3);
    EdVec2 tan = gr_cubic_tangent(p0, p1, p2, p3, 0.98f);
    float tlen = hypotf(tan.x, tan.y);
    if (tlen > 1e-4f) {
        float tx = tan.x / tlen, ty = tan.y / tlen;
        float px = -ty, py = tx;
        float alen = gr_clampf((hot ? 8.5f : 6.5f) * gr_clampf(z, 0.7f, 1.25f), 4.5f, 10.5f);
        float awid = alen * 0.52f;
        EdVec2 left  = { tip.x - tx * alen + px * awid, tip.y - ty * alen + py * awid };
        EdVec2 right = { tip.x - tx * alen - px * awid, tip.y - ty * alen - py * awid };
        float aw = fmaxf(w_pt, 1.4f);
        ed_ui_draw_line(left, tip, aw, col, false);
        ed_ui_draw_line(right, tip, aw, col, false);
    }

    /* Animated signal pulses */
    uint8_t pulses = e->pulse_count;
    if (pulses > 3u) pulses = 3u;
    if (pulses > 0u) {
        float spd = e->pulse_speed > 0.0f ? e->pulse_speed : 0.75f;
        float pr = gr_clampf(3.2f * gr_clampf(z, 0.7f, 1.25f), 2.2f, 4.5f);
        for (uint8_t k = 0u; k < pulses; ++k) {
            float t = fmodf(g->time_s * spd + e->pulse_phase + (float)k / (float)pulses, 1.0f);
            if (t < 0.0f) t += 1.0f;
            float t_tail = t - 0.045f;
            if (t_tail >= 0.0f) {
                EdVec2 tp = ed_graph_to_pt(g, gr_cubic_eval(p0, p1, p2, p3, t_tail));
                ed_ui_draw_circle(tp, pr * 0.75f, ed_col_with_alpha(col, 0.45f), 0u, 0.0f);
            }
            EdVec2 sp = ed_graph_to_pt(g, gr_cubic_eval(p0, p1, p2, p3, t));
            ed_ui_draw_circle(sp, pr * 2.1f, ed_col_with_alpha(col, 0.28f), 0u, 0.0f);
            ed_ui_draw_circle(sp, pr, 0xFFF8FAFCu, col, 1.0f);
        }
    }

    /* Optional midpoint label pill */
    if (e->label[0] != '\0' && (hot || (e->show_label && z >= 0.50f)) && z >= 0.38f) {
        EdVec2 mid = ed_graph_to_pt(g, gr_cubic_eval(p0, p1, p2, p3, 0.5f));
        float tw = ed_ui_measure_text(e->label, ED_FONT_UI_SM);
        float pw = fmaxf(tw + 10.0f, 26.0f);
        float ph = 14.0f;
        EdRect pr = { mid.x - pw * 0.5f, mid.y - ph * 0.5f, pw, ph };
        ed_ui_draw_rect(pr, 7.0f, 0xE60D0F13u, ed_col_with_alpha(col, 0.70f), 0.75f);
        ed_ui_label_at(pr, e->label, ED_FONT_UI_SM, hot ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, 0);
    }
}

static void gr_draw_node(const EdGraph *g, const EdGraphNode *n, bool hovered, bool selected) {
    float z = g->canvas.zoom.x;
    EdVec2 tl = ed_graph_to_pt(g, n->pos);
    EdRect nr = { tl.x, tl.y, n->size.x * z, n->size.y * z };
    float rad = gr_clampf(ED_UI_RAD_CARD * z, 3.0f, 10.0f);

    uint32_t hcol = n->header_col != 0u ? n->header_col : ED_COL_ACCENT;
    uint32_t gcol = n->glow_col != 0u ? n->glow_col
                  : (n->state == ED_GNODE_COMPLETED ? ED_COL_OK
                  : (n->state == ED_GNODE_WARN ? ED_COL_WARN : hcol));

    /* Drop shadow + pulsing glow on active / completed nodes */
    ed_ui_draw_shadow(nr, rad, 8.0f * gr_clampf(z, 0.6f, 1.3f), 0.0f, 3.0f, 0x78000000u);

    if (n->state == ED_GNODE_ACTIVE) {
        float pulse = 0.5f + 0.5f * sinf(g->time_s * 3.8f);
        float pad1 = (4.0f + 2.5f * pulse) * gr_clampf(z, 0.6f, 1.2f);
        ed_ui_draw_shadow(nr, rad, (12.0f + 6.0f * pulse), 0.0f, 0.0f,
                          ed_col_with_alpha(gcol, 0.42f + 0.22f * pulse));
        ed_ui_draw_rect((EdRect){ nr.x - pad1, nr.y - pad1, nr.w + pad1 * 2.0f, nr.h + pad1 * 2.0f },
                        rad + pad1, ed_col_with_alpha(gcol, 0.08f + 0.06f * pulse),
                        ed_col_with_alpha(gcol, 0.35f + 0.25f * pulse), 1.0f);
    } else if (n->state == ED_GNODE_COMPLETED) {
        ed_ui_draw_shadow(nr, rad, 9.0f, 0.0f, 0.0f, ed_col_with_alpha(gcol, 0.28f));
    } else if (n->state == ED_GNODE_WARN) {
        ed_ui_draw_shadow(nr, rad, 10.0f, 0.0f, 0.0f, ed_col_with_alpha(gcol, 0.32f));
    }

    bool dim = (n->state == ED_GNODE_LOCKED || n->state == ED_GNODE_MUTED);
    uint32_t body_col = dim ? 0xEB12141Au : (hovered ? 0xFF1F232Du : ED_COL_SURFACE);
    uint32_t border_col = (n->state == ED_GNODE_ACTIVE) ? gcol
                        : (n->state == ED_GNODE_WARN ? gcol
                        : (n->state == ED_GNODE_COMPLETED ? ed_col_with_alpha(gcol, 0.75f)
                        : (selected ? ED_COL_ACCENT_HOVER
                        : (hovered ? 0x55FFFFFFu : ED_COL_BORDER))));
    float border_w = (n->state == ED_GNODE_ACTIVE) ? 2.0f : ((selected || hovered) ? 1.5f : 1.0f);

    ed_ui_draw_rect(nr, rad, body_col, border_col, border_w);

    /* Colored header band */
    float hdr_h = gr_clampf(22.0f * z, 11.0f, fminf(26.0f, nr.h * 0.48f));
    EdRect hr = { nr.x + 1.0f, nr.y + 1.0f, nr.w - 2.0f, hdr_h };
    float ha = dim ? 0.14f : (n->state == ED_GNODE_ACTIVE ? 0.38f : 0.24f);
    ed_ui_draw_rect(hr, fmaxf(rad - 1.0f, 1.0f), ed_col_with_alpha(hcol, ha), 0u, 0.0f);
    /* Crisp accent stripe along bottom of header */
    ed_ui_draw_line((EdVec2){ hr.x, hr.y + hr.h }, (EdVec2){ hr.x + hr.w, hr.y + hr.h },
                    1.0f, ed_col_with_alpha(hcol, dim ? 0.25f : 0.65f), false);

    /* Clip text & bars inside node */
    if (nr.w >= 28.0f && nr.h >= 16.0f) {
        ed_ui_push_clip((EdRect){ nr.x + 2.0f, nr.y + 1.0f, nr.w - 4.0f, nr.h - 2.0f });

        float pad = gr_clampf(7.0f * z, 4.0f, 9.0f);
        float badge_w = 0.0f;
        if (n->badge[0] != '\0' && z >= 0.48f && nr.w >= 86.0f) {
            badge_w = fminf(ed_ui_measure_text(n->badge, ED_FONT_UI_SM) + 8.0f, nr.w * 0.44f);
            EdRect br = { nr.x + nr.w - pad - badge_w, hr.y + (hr.h - 13.0f) * 0.5f, badge_w, 13.0f };
            if (br.h <= hr.h) {
                uint32_t bc = (n->state == ED_GNODE_ACTIVE || n->state == ED_GNODE_COMPLETED ||
                               n->state == ED_GNODE_WARN) ? gcol : (dim ? ED_COL_TEXT_MUTED : hcol);
                ed_ui_draw_rect(br, 6.0f, ed_col_with_alpha(bc, 0.22f),
                                ed_col_with_alpha(bc, 0.55f), 0.75f);
                ed_ui_label_at(br, n->badge, ED_FONT_UI_SM,
                               dim ? ED_COL_TEXT_MUTED : ED_COL_TEXT_PRIMARY, 0);
                badge_w += 4.0f;
            } else {
                badge_w = 0.0f;
            }
        }

        /* Status dot + title */
        float dot_r = gr_clampf(3.0f * z, 1.8f, 3.5f);
        ed_ui_draw_circle((EdVec2){ nr.x + pad + dot_r, hr.y + hr.h * 0.5f }, dot_r,
                          dim ? ED_COL_TEXT_DISABLED : gcol, 0u, 0.0f);
        float tx = nr.x + pad + dot_r * 2.0f + 4.0f;
        float tw = (nr.x + nr.w - pad - badge_w) - tx;
        if (tw > 12.0f) {
            EdFontId tf = (z >= 0.72f) ? ED_FONT_UI_SEMI : ED_FONT_UI_SM;
            if (tf == ED_FONT_UI_SEMI && ed_ui_measure_text(n->title, tf) > tw) {
                tf = ED_FONT_UI_SM;
            }
            ed_ui_label_at((EdRect){ tx, hr.y, tw, hr.h }, n->title, tf,
                           dim ? ED_COL_TEXT_MUTED : ED_COL_TEXT_PRIMARY, -1);
        }

        /* Body: subtitle, detail, and up to 2 progress bars */
        float by = hr.y + hr.h + gr_clampf(4.0f * z, 2.0f, 5.0f);
        float bw = nr.w - pad * 2.0f;
        float bot = nr.y + nr.h - 3.0f;

        if (n->subtitle[0] != '\0' && z >= 0.45f && by + 11.0f <= bot) {
            ed_ui_label_at((EdRect){ nr.x + pad, by, bw, 12.0f }, n->subtitle,
                           ED_FONT_UI_SM, dim ? ED_COL_TEXT_DISABLED : ED_COL_TEXT_SECONDARY, -1);
            by += 13.0f;
        }
        if (n->detail[0] != '\0' && z >= 0.55f && by + 11.0f <= bot) {
            ed_ui_label_at((EdRect){ nr.x + pad, by, bw, 12.0f }, n->detail,
                           ED_FONT_MONO, dim ? ED_COL_TEXT_DISABLED : ED_COL_TEXT_MUTED, -1);
            by += 13.0f;
        }

        /* Anchor bars near bottom of node */
        float bar_h = gr_clampf(5.0f * z, 3.0f, 6.0f);
        float bar_y = bot - bar_h - 1.0f;
        if (n->bar1 >= 0.0f && bar_y - bar_h - 2.0f >= hr.y + hr.h + 2.0f) {
            EdRect b1 = { nr.x + pad, bar_y, bw, bar_h };
            ed_ui_draw_rect(b1, 2.0f, ED_COL_INPUT_WELL, 0u, 0.0f);
            float fw = gr_clampf(n->bar1, 0.0f, 1.0f) * bw;
            if (fw >= 0.75f) {
                ed_ui_draw_rect((EdRect){ b1.x, b1.y, fw, b1.h }, 2.0f,
                                n->bar1_col != 0u ? n->bar1_col : ED_COL_GOLD, 0u, 0.0f);
            }
            bar_y -= bar_h + 2.5f;
        }
        if (n->bar0 >= 0.0f && bar_y >= hr.y + hr.h + 2.0f) {
            EdRect b0 = { nr.x + pad, bar_y, bw, bar_h };
            ed_ui_draw_rect(b0, 2.0f, ED_COL_INPUT_WELL, 0u, 0.0f);
            float fw = gr_clampf(n->bar0, 0.0f, 1.0f) * bw;
            if (fw >= 0.75f) {
                ed_ui_draw_rect((EdRect){ b0.x, b0.y, fw, b0.h }, 2.0f,
                                n->bar0_col != 0u ? n->bar0_col : hcol, 0u, 0.0f);
            }
        }

        ed_ui_pop_clip();
    }

    /* Subtle left/right port sockets */
    if (n->show_ports && z >= 0.42f) {
        float pr = gr_clampf(3.0f * z, 2.0f, 3.8f);
        float cy = nr.y + nr.h * 0.5f;
        uint32_t pc = dim ? ED_COL_TEXT_DISABLED : (n->state == ED_GNODE_ACTIVE ? gcol : hcol);
        ed_ui_draw_circle((EdVec2){ nr.x, cy }, pr, ED_COL_INPUT_WELL, pc, 1.25f);
        ed_ui_draw_circle((EdVec2){ nr.x + nr.w, cy }, pr, ED_COL_INPUT_WELL, pc, 1.25f);
    }
}

EdGraphEvent ed_graph_draw(EdGraph *g, const char *id, EdRect r) {
    EdGraphEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.clicked_id        = ED_GRAPH_ID_NONE;
    ev.double_clicked_id = ED_GRAPH_ID_NONE;
    ev.hovered_id        = ED_GRAPH_ID_NONE;
    ev.selected_id       = g ? g->selected_id : ED_GRAPH_ID_NONE;
    ev.dragged_id        = ED_GRAPH_ID_NONE;
    if (!g || r.w < 40.0f || r.h < 40.0f) return ev;

    float dt = gr_clampf(ed_ui_get_dt(), 0.0f, 0.1f);
    g->time_s += dt;
    g->canvas.rect = r;
    if (g->canvas.zoom.x < ED_GRAPH_ZOOM_MIN || !isfinite(g->canvas.zoom.x)) {
        g->canvas.zoom = (EdVec2){ 1.0f, 1.0f };
    }

    if (g->needs_fit && g->node_count > 0u) {
        ed_graph_fit_all(g, r, 12.0f, false);
        ev.fitted = true;
    }

    if (g->animating_view) {
        float k = 1.0f - expf(-14.0f * dt);
        g->canvas.pan.x += (g->target_pan.x - g->canvas.pan.x) * k;
        g->canvas.pan.y += (g->target_pan.y - g->canvas.pan.y) * k;
        float nz = g->canvas.zoom.x + (g->target_zoom - g->canvas.zoom.x) * k;
        g->canvas.zoom = (EdVec2){ nz, nz };
        if (fabsf(g->target_pan.x - g->canvas.pan.x) < 0.25f &&
            fabsf(g->target_pan.y - g->canvas.pan.y) < 0.25f &&
            fabsf(g->target_zoom - nz) < 0.002f) {
            g->canvas.pan  = g->target_pan;
            g->canvas.zoom = (EdVec2){ g->target_zoom, g->target_zoom };
            g->animating_view = false;
        }
    }

    const EdInput *in = ed_ui_get_input();
    ed_ui_push_id_str(id ? id : "ed_graph");

    /* Background */
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, 0xFF0C0E13u, ED_COL_BORDER, 1.0f);
    EdRect inner = { r.x + 1.0f, r.y + 1.0f, r.w - 2.0f, r.h - 2.0f };
    ed_ui_push_clip(inner);

    /* Reserve toolbar button hitboxes so clicks on Fit/Reset don't hit nodes beneath */
    EdRect fit_r   = { r.x + r.w - 110.0f, r.y + 6.0f, 52.0f, 19.0f };
    EdRect reset_r = { r.x + r.w - 54.0f,  r.y + 6.0f, 48.0f, 19.0f };
    bool over_tb = g->show_toolbar && in &&
                   (ed_ui_rect_contains(fit_r, in->mx, in->my) ||
                    ed_ui_rect_contains(reset_r, in->mx, in->my));

    bool hov_canvas = in && !ed_ui_is_point_in_popup(in->mx, in->my) &&
                      ed_ui_rect_contains(inner, in->mx, in->my) && !over_tb;
    g->canvas.hovered = hov_canvas;

    /* `F` fit-all shortcut */
    if (hov_canvas && !ed_ui_is_text_active() &&
        (in->mods & (ED_MOD_CMD | ED_MOD_CTRL | ED_MOD_OPT)) == 0u &&
        ed_ui_key_pressed(in, ED_KEY_F)) {
        ed_graph_fit_all(g, r, 24.0f, true);
        ev.fitted = true;
    }

    /* Hit-test nodes top-to-bottom (last drawn = topmost) */
    int32_t hit_idx = -1;
    if (hov_canvas) {
        float z = g->canvas.zoom.x;
        for (int32_t i = (int32_t)g->node_count - 1; i >= 0; --i) {
            const EdGraphNode *n = &g->nodes[i];
            EdVec2 tl = ed_graph_to_pt(g, n->pos);
            EdRect nr = { tl.x, tl.y, n->size.x * z, n->size.y * z };
            if (ed_ui_rect_contains(nr, in->mx, in->my)) {
                hit_idx = i;
                break;
            }
        }
    }
    g->hovered_id = hit_idx >= 0 ? g->nodes[hit_idx].id : ED_GRAPH_ID_NONE;
    ev.hovered_id = g->hovered_id;

    /* Focus loss cancels active drag/pan */
    if (!in || in->focus_lost) {
        g->panning = false;
        g->drag_node_idx = -1;
    } else {
        /* Pan: MMB or Opt/Alt + LMB */
        bool pan_press = ((in->pressed & ED_MB_MIDDLE) != 0u) ||
                         (((in->pressed & ED_MB_LEFT) != 0u) && ((in->mods & ED_MOD_OPT) != 0u));
        if (hov_canvas && pan_press && g->drag_node_idx < 0 && !ed_ui_is_any_active()) {
            g->panning = true;
            g->animating_view = false;
        }
        if (g->panning) {
            g->canvas.pan.x -= in->dx / g->canvas.zoom.x;
            g->canvas.pan.y -= in->dy / g->canvas.zoom.y;
            ed_ui_set_cursor_hint(ED_CURSOR_HAND);
            if ((in->buttons & (ED_MB_MIDDLE | ED_MB_LEFT)) == 0u) {
                g->panning = false;
            }
        }

        /* Scroll / pinch zoom centered on cursor */
        if (hov_canvas && !g->panning && g->drag_node_idx < 0 && !ed_ui_is_any_active()) {
            float zf = 1.0f;
            if (fabsf(in->magnify) > 1e-4f) {
                zf = expf(in->magnify);
            } else if (fabsf(in->scroll_y) > 1e-4f) {
                float s = in->precise_scroll ? 0.008f : 0.12f;
                zf = expf(in->scroll_y * s);
            }
            if (fabsf(zf - 1.0f) > 1e-4f) {
                EdVec2 mpt = { in->mx, in->my };
                EdVec2 before = ed_graph_from_pt(g, mpt);
                float nz = gr_clampf(g->canvas.zoom.x * zf, ED_GRAPH_ZOOM_MIN, ED_GRAPH_ZOOM_MAX);
                g->canvas.zoom = (EdVec2){ nz, nz };
                g->canvas.pan.x = before.x - (mpt.x - r.x) / nz;
                g->canvas.pan.y = before.y - (mpt.y - r.y) / nz;
                g->animating_view = false;
            }
        }

        /* Node press / drag / click / double-click */
        if (hov_canvas && !g->panning && !ed_ui_is_any_active() &&
            (in->pressed & ED_MB_LEFT) && !(in->mods & ED_MOD_OPT)) {
            if (hit_idx >= 0) {
                g->drag_node_idx    = hit_idx;
                g->drag_moved       = false;
                g->press_pt         = (EdVec2){ in->mx, in->my };
                g->drag_node_origin = g->nodes[hit_idx].pos;
                g->selected_id      = g->nodes[hit_idx].id;
            } else {
                g->selected_id = ED_GRAPH_ID_NONE;
            }
        }

        if (g->drag_node_idx >= 0 && g->drag_node_idx < (int32_t)g->node_count) {
            EdGraphNode *dn = &g->nodes[g->drag_node_idx];
            float mdx = in->mx - g->press_pt.x;
            float mdy = in->my - g->press_pt.y;
            if (!g->drag_moved && (mdx * mdx + mdy * mdy) >= 9.0f) {
                g->drag_moved = true;
            }
            if (g->drag_moved && g->allow_node_drag && dn->draggable) {
                dn->pos.x = g->drag_node_origin.x + mdx / g->canvas.zoom.x;
                dn->pos.y = g->drag_node_origin.y + mdy / g->canvas.zoom.y;
                ev.dragged_id = dn->id;
                ed_ui_set_cursor_hint(ED_CURSOR_HAND);
                if (g->on_node_moved) g->on_node_moved(g->user, dn->id, g->drag_node_idx);
            }
            if ((in->buttons & ED_MB_LEFT) == 0u || (in->released & ED_MB_LEFT) != 0u) {
                if (!g->drag_moved) {
                    uint32_t cid = dn->id;
                    int32_t  cidx = g->drag_node_idx;
                    bool is_dbl = (in->clicks >= 2u) ||
                                  (g->last_click_id == cid && (g->time_s - g->last_click_time_s) <= 0.35f);
                    ev.clicked_id = cid;
                    ev.has_click  = true;
                    if (g->on_click) g->on_click(g->user, cid, cidx);
                    if (is_dbl) {
                        ev.double_clicked_id = cid;
                        ev.has_double_click  = true;
                        if (g->on_double_click) g->on_double_click(g->user, cid, cidx);
                        g->last_click_id = ED_GRAPH_ID_NONE;
                    } else {
                        g->last_click_id = cid;
                        g->last_click_time_s = g->time_s;
                    }
                }
                g->drag_node_idx = -1;
                g->drag_moved = false;
            }
        } else {
            g->drag_node_idx = -1;
        }
    }
    ev.selected_id = g->selected_id;

    /* 1. Dot grid */
    if (g->show_dot_grid) {
        gr_draw_dot_grid(g, inner);
    }

    /* 2. Group / tier backdrops */
    float z = g->canvas.zoom.x;
    for (uint32_t i = 0u; i < g->group_count; ++i) {
        const EdGraphGroup *gr = &g->groups[i];
        EdVec2 tl = ed_graph_to_pt(g, (EdVec2){ gr->rect.x, gr->rect.y });
        EdRect sr = { tl.x, tl.y, gr->rect.w * z, gr->rect.h * z };
        uint32_t c = gr->color != 0u ? gr->color : ED_COL_TEXT_MUTED;
        ed_ui_draw_rect(sr, 8.0f * gr_clampf(z, 0.5f, 1.2f),
                        ed_col_with_alpha(c, 0.045f), ed_col_with_alpha(c, 0.16f), 1.0f);
        if (gr->label[0] != '\0' && z >= 0.35f && sr.w >= 40.0f) {
            ed_ui_label_at((EdRect){ sr.x + 8.0f, sr.y + 4.0f, sr.w - 16.0f, 13.0f },
                           gr->label, ED_FONT_UI_SM, ed_col_with_alpha(c, 0.72f), -1);
        }
    }

    /* 3. Wires (inactive first, then active/focused on top) */
    for (int pass = 0; pass < 2; ++pass) {
        for (uint32_t i = 0u; i < g->edge_count; ++i) {
            const EdGraphEdge *e = &g->edges[i];
            bool focus = (g->hovered_id != ED_GRAPH_ID_NONE &&
                          (e->from_id == g->hovered_id || e->to_id == g->hovered_id));
            bool hot = e->active || focus;
            if ((pass == 0 && !hot) || (pass == 1 && hot)) {
                gr_draw_edge(g, e, focus);
            }
        }
    }

    /* 4. Nodes (active/selected drawn last for clean glow layering) */
    for (int pass = 0; pass < 2; ++pass) {
        for (uint32_t i = 0u; i < g->node_count; ++i) {
            const EdGraphNode *n = &g->nodes[i];
            bool top = (n->state == ED_GNODE_ACTIVE || n->id == g->selected_id ||
                        (int32_t)i == g->drag_node_idx);
            if ((pass == 0 && !top) || (pass == 1 && top)) {
                gr_draw_node(g, n, n->id == g->hovered_id, n->id == g->selected_id);
            }
        }
    }

    /* 5. Floating HUD toolbar */
    if (g->show_toolbar && r.w >= 180.0f) {
        char zbuf[24];
        snprintf(zbuf, sizeof(zbuf), "%.0f%%", (double)(g->canvas.zoom.x * 100.0f));
        ed_ui_label_at((EdRect){ fit_r.x - 44.0f, fit_r.y, 40.0f, fit_r.h },
                       zbuf, ED_FONT_MONO, ED_COL_TEXT_MUTED, 1);
        if (ed_ui_button_at(fit_r, "Fit [F]", ED_BTN_GHOST)) {
            ed_graph_fit_all(g, r, 24.0f, true);
            ev.fitted = true;
        }
        if (ed_ui_button_at(reset_r, "Reset", ED_BTN_GHOST)) {
            ev.reset_requested = true;
        }
        if (r.w >= 420.0f) {
            ed_ui_label_at((EdRect){ r.x + 8.0f, r.y + r.h - 16.0f, 320.0f, 13.0f },
                           "MMB/Opt-drag: Pan  ·  Scroll: Zoom  ·  Drag node  ·  F: Fit",
                           ED_FONT_UI_SM, 0x805E6575u, -1);
        }
    }

    ed_ui_pop_clip();
    ed_ui_pop_id();
    return ev;
}

/* -------------------------------------------------------------------------- */
/* 4. Built-In View A: Creature AI FSM (16 AI_STATE_* states)                 */
/* -------------------------------------------------------------------------- */

typedef struct GrAiMeta {
    uint32_t    id;
    const char *name;
    const char *sub;
    float       x, y;
    uint32_t    col;
} GrAiMeta;

static const GrAiMeta kAiMeta[ED_GRAPH_AI_COUNT] = {
    /* Tier 0: Spawn / Rest */
    { ED_GRAPH_AI_SPAWN_DROP,  "SPAWN_DROP",  "01 · Entry",       20.0f,  90.0f, 0xFF64748Bu },
    { ED_GRAPH_AI_IDLE,        "IDLE",        "00 · Rest/Scan",   20.0f, 200.0f, 0xFF64748Bu },
    /* Tier 1: Locomotion */
    { ED_GRAPH_AI_MARCH,       "MARCH",       "02 · Advance",    220.0f,  45.0f, 0xFF38BDF8u },
    { ED_GRAPH_AI_CHASE,       "CHASE",       "03 · Pursue",     220.0f, 150.0f, 0xFF38BDF8u },
    { ED_GRAPH_AI_ORBIT,       "ORBIT",       "04 · Strafe",     220.0f, 255.0f, 0xFF22D3EEu },
    /* Tier 2: Offense */
    { ED_GRAPH_AI_TELEGRAPH,   "TELEGRAPH",   "05 · Wind-up",    430.0f,  45.0f, 0xFFF0B24Cu },
    { ED_GRAPH_AI_ATTACK,      "ATTACK",      "06 · Strike",     430.0f, 140.0f, 0xFFFB923Cu },
    { ED_GRAPH_AI_LUNGE,       "LUNGE",       "07 · Gap-close",  430.0f, 235.0f, 0xFFF97316u },
    { ED_GRAPH_AI_RECOVER,     "RECOVER",     "08 · Cooldown",   430.0f, 330.0f, 0xFFEAB308u },
    /* Tier 3: Crowd Control / Interrupts */
    { ED_GRAPH_AI_STAGGER,     "STAGGER",     "09 · Hit-stun",   650.0f,  45.0f, 0xFFA78BFAu },
    { ED_GRAPH_AI_AIRBORNE,    "AIRBORNE",    "10 · Launched",   650.0f, 150.0f, 0xFFC084FCu },
    { ED_GRAPH_AI_VORTEX_PULL, "VORTEX_PULL", "11 · Pulled",     650.0f, 255.0f, 0xFF818CF8u },
    /* Tier 4: Special / Volatile */
    { ED_GRAPH_AI_FUSE,        "FUSE",        "12 · Swell/Blast",860.0f,  90.0f, 0xFFFB7185u },
    { ED_GRAPH_AI_CRASH,       "CRASH",       "13 · 5m Meteor",  860.0f, 205.0f, 0xFFF43F5Eu },
    /* Tier 5: Terminal */
    { ED_GRAPH_AI_DYING,       "DYING",       "14 · Dissolve",  1070.0f, 110.0f, 0xFFEF4444u },
    { ED_GRAPH_AI_DEAD,        "DEAD",        "15 · Recycled",  1070.0f, 225.0f, 0xFF475569u }
};

typedef struct GrEdgeSpec { uint32_t a, b; bool dashed; float off; const char *lbl; } GrEdgeSpec;

static const GrEdgeSpec kAiEdges[] = {
    { ED_GRAPH_AI_SPAWN_DROP,  ED_GRAPH_AI_IDLE,        false,   0.0f, NULL },
    { ED_GRAPH_AI_SPAWN_DROP,  ED_GRAPH_AI_MARCH,       false,   0.0f, NULL },
    { ED_GRAPH_AI_IDLE,        ED_GRAPH_AI_MARCH,       false,   0.0f, NULL },
    { ED_GRAPH_AI_IDLE,        ED_GRAPH_AI_CHASE,       false,   0.0f, "aggro" },
    { ED_GRAPH_AI_MARCH,       ED_GRAPH_AI_CHASE,       false,   0.0f, NULL },
    { ED_GRAPH_AI_CHASE,       ED_GRAPH_AI_ORBIT,       false, -14.0f, NULL },
    { ED_GRAPH_AI_ORBIT,       ED_GRAPH_AI_CHASE,       false,  14.0f, NULL },
    { ED_GRAPH_AI_CHASE,       ED_GRAPH_AI_TELEGRAPH,   false,   0.0f, "range" },
    { ED_GRAPH_AI_ORBIT,       ED_GRAPH_AI_TELEGRAPH,   false,   0.0f, NULL },
    { ED_GRAPH_AI_CHASE,       ED_GRAPH_AI_LUNGE,       false,   0.0f, NULL },
    { ED_GRAPH_AI_TELEGRAPH,   ED_GRAPH_AI_ATTACK,      false,   0.0f, NULL },
    { ED_GRAPH_AI_TELEGRAPH,   ED_GRAPH_AI_LUNGE,       false,  18.0f, NULL },
    { ED_GRAPH_AI_ATTACK,      ED_GRAPH_AI_RECOVER,     false, -14.0f, NULL },
    { ED_GRAPH_AI_LUNGE,       ED_GRAPH_AI_RECOVER,     false,   0.0f, NULL },
    { ED_GRAPH_AI_RECOVER,     ED_GRAPH_AI_CHASE,       false,  26.0f, NULL },
    { ED_GRAPH_AI_RECOVER,     ED_GRAPH_AI_ORBIT,       false,   0.0f, NULL },
    { ED_GRAPH_AI_ATTACK,      ED_GRAPH_AI_STAGGER,     true,    0.0f, "hit" },
    { ED_GRAPH_AI_TELEGRAPH,   ED_GRAPH_AI_STAGGER,     true,    0.0f, "break" },
    { ED_GRAPH_AI_STAGGER,     ED_GRAPH_AI_AIRBORNE,    false,   0.0f, NULL },
    { ED_GRAPH_AI_STAGGER,     ED_GRAPH_AI_RECOVER,     false,   0.0f, NULL },
    { ED_GRAPH_AI_AIRBORNE,    ED_GRAPH_AI_STAGGER,     false,  18.0f, "land" },
    { ED_GRAPH_AI_VORTEX_PULL, ED_GRAPH_AI_AIRBORNE,    false,   0.0f, NULL },
    { ED_GRAPH_AI_VORTEX_PULL, ED_GRAPH_AI_STAGGER,     true,   18.0f, NULL },
    { ED_GRAPH_AI_CHASE,       ED_GRAPH_AI_VORTEX_PULL, true,   20.0f, NULL },
    { ED_GRAPH_AI_STAGGER,     ED_GRAPH_AI_FUSE,        false,   0.0f, "volatile" },
    { ED_GRAPH_AI_AIRBORNE,    ED_GRAPH_AI_CRASH,       false,   0.0f, "dive" },
    { ED_GRAPH_AI_FUSE,        ED_GRAPH_AI_DYING,       false,   0.0f, "blast" },
    { ED_GRAPH_AI_CRASH,       ED_GRAPH_AI_DYING,       false,   0.0f, "impact" },
    { ED_GRAPH_AI_STAGGER,     ED_GRAPH_AI_DYING,       true,  -20.0f, "HP=0" },
    { ED_GRAPH_AI_DYING,       ED_GRAPH_AI_DEAD,        false,   0.0f, NULL }
};

void ed_graph_sync_ai_fsm(EdGraph *g, const EdGraphAiState *st, bool reset_layout) {
    if (!g) return;
    if (!g->initialized_layout || reset_layout || g->node_count != ED_GRAPH_AI_COUNT) {
        ed_graph_clear(g);
        ed_graph_add_group(g, (EdRect){    4.0f, 12.0f, 178.0f, 396.0f }, "SPAWN / REST",   0xFF64748Bu);
        ed_graph_add_group(g, (EdRect){  204.0f, 12.0f, 178.0f, 396.0f }, "LOCOMOTION",     0xFF38BDF8u);
        ed_graph_add_group(g, (EdRect){  414.0f, 12.0f, 178.0f, 396.0f }, "OFFENSE",        0xFFF0B24Cu);
        ed_graph_add_group(g, (EdRect){  634.0f, 12.0f, 178.0f, 396.0f }, "CC / INTERRUPT", 0xFFA78BFAu);
        ed_graph_add_group(g, (EdRect){  844.0f, 12.0f, 178.0f, 396.0f }, "VOLATILE",       0xFFFB7185u);
        ed_graph_add_group(g, (EdRect){ 1054.0f, 12.0f, 178.0f, 396.0f }, "TERMINAL",       0xFFEF4444u);
        for (uint32_t i = 0u; i < ED_GRAPH_AI_COUNT; ++i) {
            const GrAiMeta *m = &kAiMeta[i];
            EdGraphNode n = gr_make_node(m->id, m->x, m->y, 146.0f, 62.0f, m->name, m->sub, m->col);
            ed_graph_add_node(g, &n);
        }
        g->initialized_layout = true;
        g->needs_fit = true;
    }

    uint32_t active = st ? st->active_state : ED_GRAPH_ID_NONE;
    uint32_t prev   = st ? st->prev_state   : ED_GRAPH_ID_NONE;

    for (uint32_t i = 0u; i < g->node_count; ++i) {
        EdGraphNode *n = &g->nodes[i];
        bool is_act  = (n->id == active);
        bool is_prev = (n->id == prev && prev != active);
        n->state = is_act ? ED_GNODE_ACTIVE : (is_prev ? ED_GNODE_WARN : ED_GNODE_NORMAL);
        n->glow_col = is_act ? ED_COL_GOLD : 0u;
        n->bar0 = -1.0f;
        n->detail[0] = '\0';

        if (is_act) {
            gr_copy(n->badge, sizeof(n->badge), "LIVE");
            if (st && st->state_dur_s > 0.001f) {
                n->bar0 = gr_clampf(st->state_timer_s / st->state_dur_s, 0.0f, 1.0f);
                n->bar0_col = ED_COL_GOLD;
                snprintf(n->detail, sizeof(n->detail), "%.2f / %.2fs",
                         (double)st->state_timer_s, (double)st->state_dur_s);
            } else if (st && st->state_timer_s > 0.0f) {
                snprintf(n->detail, sizeof(n->detail), "t=%.2fs", (double)st->state_timer_s);
            }
        } else if (st && n->id < ED_GRAPH_AI_COUNT && st->state_counts[n->id] > 0u) {
            snprintf(n->badge, sizeof(n->badge), "%u", st->state_counts[n->id]);
        } else {
            n->badge[0] = '\0';
        }
    }

    g->edge_count = 0u;
    size_t ec = sizeof(kAiEdges) / sizeof(kAiEdges[0]);
    for (size_t i = 0u; i < ec; ++i) {
        const GrEdgeSpec *s = &kAiEdges[i];
        bool taken = (prev == s->a && active == s->b && active != ED_GRAPH_ID_NONE);
        bool out_from_act = (active == s->a && active != ED_GRAPH_ID_NONE);
        uint32_t col = taken ? ED_COL_GOLD
                     : (out_from_act ? 0xCC5E9EFFu : (s->dashed ? 0x44A78BFAu : 0x4D9AA1B0u));
        uint8_t pulses = taken ? 2u : (out_from_act ? 1u : 0u);
        gr_push_edge(g, s->a, s->b, ED_GSIDE_AUTO, ED_GSIDE_AUTO, s->off,
                     col, taken ? 2.2f : 1.4f, taken || out_from_act, s->dashed,
                     pulses, s->lbl, false);
    }
}

int32_t ed_graph_draw_ai_fsm(EdGraph *g, EdRect r, const EdGraphAiState *st) {
    if (!g) return -1;
    ed_graph_sync_ai_fsm(g, st, false);
    EdGraphEvent ev = ed_graph_draw(g, "ed_graph_ai", r);
    if (ev.reset_requested) {
        ed_graph_sync_ai_fsm(g, st, true);
        ed_graph_fit_all(g, r, 24.0f, true);
    }
    if (ev.has_click && ev.clicked_id < ED_GRAPH_AI_COUNT) {
        if (st && st->on_force_state) {
            st->on_force_state(st->user, ev.clicked_id);
        }
        return (int32_t)ev.clicked_id;
    }
    return -1;
}

/* -------------------------------------------------------------------------- */
/* 5. Built-In View B: Animation State/Blend Graph (4 Clips + 8-Layer Stack)  */
/* -------------------------------------------------------------------------- */

static const char *const kDefaultClipNames[ED_GRAPH_CLIP_COUNT] = {
    "Idle", "Run/Fly", "Attack", "Hit"
};
static const uint32_t kDefaultClipCols[ED_GRAPH_CLIP_COUNT] = {
    0xFF38BDF8u, 0xFF34D399u, 0xFFF0B24Cu, 0xFFFB7185u
};
static const char *const kDefaultLayerNames[ED_MAX_LAYERS] = {
    "L0 Base", "L1 Locomotion", "L2 Upper/Aim", "L3 Additive",
    "L4 Hit React", "L5 Look/IK", "L6 Secondary", "L7 Override"
};
static const char *const kBlendModeTags[3] = { "OVR", "ADD", "MSK" };

void ed_graph_sync_anim(EdGraph *g, const EdGraphAnimState *st, bool reset_layout) {
    if (!g) return;
    const uint32_t total_nodes = ED_GRAPH_CLIP_COUNT + ED_MAX_LAYERS + 1u;
    if (!g->initialized_layout || reset_layout || g->node_count != total_nodes) {
        ed_graph_clear(g);
        ed_graph_add_group(g, (EdRect){   4.0f,  10.0f, 836.0f, 175.0f }, "CLIP STATE MACHINE", 0xFF38BDF8u);
        ed_graph_add_group(g, (EdRect){   4.0f, 205.0f, 836.0f, 215.0f }, "8-LAYER BLEND STACK", 0xFFA78BFAu);

        /* 4-state horizontal chain: Idle <-> Run/Fly <-> Attack <-> Hit */
        for (uint32_t i = 0u; i < ED_GRAPH_CLIP_COUNT; ++i) {
            EdGraphNode n = gr_make_node(i, 24.0f + (float)i * 206.0f, 54.0f, 168.0f, 88.0f,
                                         kDefaultClipNames[i], "Clip", kDefaultClipCols[i]);
            ed_graph_add_node(g, &n);
        }
        /* 8-layer stack (2 rows x 4 cols, L0..L7) */
        for (uint32_t i = 0u; i < ED_MAX_LAYERS; ++i) {
            uint32_t col = i % 4u;
            uint32_t row = i / 4u;
            uint32_t lc = (i == 0u) ? 0xFF5E9EFFu : ((i == 3u || i == 4u) ? 0xFFA78BFAu : 0xFF22D3EEu);
            EdGraphNode n = gr_make_node(ED_GRAPH_ANIM_LAYER_ID_BASE + i,
                                         24.0f + (float)col * 206.0f, 242.0f + (float)row * 86.0f,
                                         168.0f, 68.0f, kDefaultLayerNames[i], "OVR", lc);
            ed_graph_add_node(g, &n);
        }
        /* Final Pose sink */
        EdGraphNode out = gr_make_node(ED_GRAPH_ANIM_OUTPUT_ID, 892.0f, 178.0f, 156.0f, 78.0f,
                                       "Final Pose", "28-Bone BAT", ED_COL_GOLD);
        ed_graph_add_node(g, &out);

        g->initialized_layout = true;
        g->needs_fit = true;
    }

    uint32_t act_clip  = st ? st->active_clip : ED_GRAPH_CLIP_IDLE;
    uint32_t prev_clip = st ? st->prev_clip   : ED_GRAPH_ID_NONE;
    bool xfade = st && st->crossfade_active && prev_clip < ED_GRAPH_CLIP_COUNT &&
                 act_clip < ED_GRAPH_CLIP_COUNT && prev_clip != act_clip;

    for (uint32_t i = 0u; i < ED_GRAPH_CLIP_COUNT; ++i) {
        EdGraphNode *n = ed_graph_find_node(g, i);
        if (!n) continue;
        const EdGraphAnimClip *c = st ? &st->clips[i] : NULL;
        if (c && c->name[0] != '\0') {
            gr_copy(n->title, sizeof(n->title), c->name);
        } else if (i == ED_GRAPH_CLIP_RUN_FLY && st && st->is_flying) {
            gr_copy(n->title, sizeof(n->title), "Fly");
        } else {
            gr_copy(n->title, sizeof(n->title), kDefaultClipNames[i]);
        }

        float w   = c ? gr_clampf(c->weight, 0.0f, 1.0f) : (i == act_clip ? 1.0f : 0.0f);
        float fps = c ? c->fps : 30.0f;
        float fr  = c ? c->frame : 0.0f;
        float fc  = (c && c->frame_count > 0.0f) ? c->frame_count : 1.0f;

        snprintf(n->badge, sizeof(n->badge), "w %.2f", (double)w);
        snprintf(n->subtitle, sizeof(n->subtitle), "%.0f FPS · %s",
                 (double)fps, (c && c->looping) ? "Loop" : "Once");
        snprintf(n->detail, sizeof(n->detail), "f %.1f / %.0f", (double)fr, (double)fc);
        n->bar0 = gr_clampf(fr / fc, 0.0f, 1.0f);
        n->bar0_col = kDefaultClipCols[i];
        n->bar1 = w;
        n->bar1_col = ED_COL_GOLD;

        if (i == act_clip) n->state = ED_GNODE_ACTIVE;
        else if (xfade && i == prev_clip) n->state = ED_GNODE_WARN;
        else if (w > 0.01f) n->state = ED_GNODE_NORMAL;
        else n->state = ED_GNODE_MUTED;
    }

    uint32_t active_layers = 0u;
    for (uint32_t i = 0u; i < ED_MAX_LAYERS; ++i) {
        EdGraphNode *n = ed_graph_find_node(g, ED_GRAPH_ANIM_LAYER_ID_BASE + i);
        if (!n) continue;
        const EdGraphAnimLayer *l = st ? &st->layers[i] : NULL;
        gr_copy(n->title, sizeof(n->title),
                (l && l->name[0] != '\0') ? l->name : kDefaultLayerNames[i]);
        float w = l ? gr_clampf(l->weight, 0.0f, 1.0f) : (i == 0u ? 1.0f : 0.0f);
        uint8_t bm = (l && l->blend_mode < 3u) ? l->blend_mode : 0u;
        bool muted = l && l->muted;
        bool solo  = l && l->solo;

        if (muted) gr_copy(n->badge, sizeof(n->badge), "MUTE");
        else if (solo) gr_copy(n->badge, sizeof(n->badge), "SOLO");
        else snprintf(n->badge, sizeof(n->badge), "%.0f%%", (double)(w * 100.0f));

        if (l && l->fps > 0.0f) {
            snprintf(n->subtitle, sizeof(n->subtitle), "%s · %.0f FPS", kBlendModeTags[bm], (double)l->fps);
        } else {
            snprintf(n->subtitle, sizeof(n->subtitle), "%s · w=%.2f", kBlendModeTags[bm], (double)w);
        }
        n->bar0 = muted ? 0.0f : w;
        n->bar0_col = solo ? ED_COL_GOLD : n->header_col;
        n->bar1 = (l && l->progress >= 0.0f) ? gr_clampf(l->progress, 0.0f, 1.0f) : -1.0f;
        n->bar1_col = ED_COL_TEXT_SECONDARY;

        if (muted || w <= 0.005f) n->state = ED_GNODE_MUTED;
        else if (l && l->active) { n->state = ED_GNODE_ACTIVE; active_layers++; }
        else { n->state = ED_GNODE_NORMAL; active_layers++; }
    }

    EdGraphNode *out = ed_graph_find_node(g, ED_GRAPH_ANIM_OUTPUT_ID);
    if (out) {
        out->state = ED_GNODE_COMPLETED;
        out->glow_col = ED_COL_GOLD;
        snprintf(out->badge, sizeof(out->badge), "%u/8 L", active_layers);
        if (xfade) {
            snprintf(out->detail, sizeof(out->detail), "XFADE %.0f%%", (double)(st->crossfade_t * 100.0f));
            out->bar0 = gr_clampf(st->crossfade_t, 0.0f, 1.0f);
            out->bar0_col = ED_COL_GOLD;
        } else {
            gr_copy(out->detail, sizeof(out->detail), "Skin -> GPU");
            out->bar0 = -1.0f;
        }
    }

    g->edge_count = 0u;
    /* Bidirectional Idle <-> Run/Fly <-> Attack <-> Hit */
    for (uint32_t i = 0u; i + 1u < ED_GRAPH_CLIP_COUNT; ++i) {
        uint32_t a = i, b = i + 1u;
        bool fwd_xf = xfade && prev_clip == a && act_clip == b;
        bool rev_xf = xfade && prev_clip == b && act_clip == a;
        char lbl_f[24] = "", lbl_r[24] = "";
        if (fwd_xf) snprintf(lbl_f, sizeof(lbl_f), "xf %.0f%%", (double)(st->crossfade_t * 100.0f));
        if (rev_xf) snprintf(lbl_r, sizeof(lbl_r), "xf %.0f%%", (double)(st->crossfade_t * 100.0f));
        gr_push_edge(g, a, b, ED_GSIDE_RIGHT, ED_GSIDE_LEFT, -16.0f,
                     fwd_xf ? ED_COL_GOLD : 0x779AA1B0u, fwd_xf ? 2.4f : 1.5f,
                     fwd_xf, false, fwd_xf ? 2u : 0u, lbl_f, fwd_xf);
        gr_push_edge(g, b, a, ED_GSIDE_LEFT, ED_GSIDE_RIGHT, 16.0f,
                     rev_xf ? ED_COL_GOLD : 0x559AA1B0u, rev_xf ? 2.4f : 1.3f,
                     rev_xf, false, rev_xf ? 2u : 0u, lbl_r, rev_xf);
    }
    /* Non-adjacent crossfade arc if currently transitioning (e.g. Idle -> Hit) */
    if (xfade && (act_clip > prev_clip + 1u || prev_clip > act_clip + 1u)) {
        char lbl[24];
        snprintf(lbl, sizeof(lbl), "xf %.0f%%", (double)(st->crossfade_t * 100.0f));
        gr_push_edge(g, prev_clip, act_clip, ED_GSIDE_TOP, ED_GSIDE_TOP, -32.0f,
                     ED_COL_GOLD, 2.4f, true, false, 2u, lbl, true);
    }
    /* Active clip -> L0 Base */
    if (act_clip < ED_GRAPH_CLIP_COUNT) {
        gr_push_edge(g, act_clip, ED_GRAPH_ANIM_LAYER_ID_BASE, ED_GSIDE_BOTTOM, ED_GSIDE_TOP,
                     0.0f, ED_COL_ACCENT, 1.9f, true, false, 1u, "base", false);
    }
    /* Chain L0 -> L1 -> ... -> L7 -> Final Pose */
    for (uint32_t i = 0u; i < ED_MAX_LAYERS; ++i) {
        const EdGraphAnimLayer *l = st ? &st->layers[i] : NULL;
        float w = (l && !l->muted) ? gr_clampf(l->weight, 0.0f, 1.0f) : (i == 0u ? 1.0f : 0.0f);
        uint32_t src = ED_GRAPH_ANIM_LAYER_ID_BASE + i;
        uint32_t dst = (i + 1u < ED_MAX_LAYERS) ? (ED_GRAPH_ANIM_LAYER_ID_BASE + i + 1u)
                                                : ED_GRAPH_ANIM_OUTPUT_ID;
        bool on = (w > 0.02f);
        gr_push_edge(g, src, dst, ED_GSIDE_AUTO, ED_GSIDE_AUTO, 0.0f,
                     on ? ed_col_with_alpha(0xFFA78BFAu, 0.40f + 0.55f * w) : 0x289AA1B0u,
                     1.1f + 1.2f * w, on && w > 0.5f, !on, on ? 1u : 0u, NULL, false);
    }
}

EdGraphEvent ed_graph_draw_anim(EdGraph *g, EdRect r, const EdGraphAnimState *st) {
    EdGraphEvent empty;
    memset(&empty, 0, sizeof(empty));
    empty.clicked_id = empty.double_clicked_id = empty.hovered_id =
        empty.selected_id = empty.dragged_id = ED_GRAPH_ID_NONE;
    if (!g) return empty;

    ed_graph_sync_anim(g, st, false);
    EdGraphEvent ev = ed_graph_draw(g, "ed_graph_anim", r);
    if (ev.reset_requested) {
        ed_graph_sync_anim(g, st, true);
        ed_graph_fit_all(g, r, 24.0f, true);
    }
    if (ev.has_click && st) {
        if (ev.clicked_id < ED_GRAPH_CLIP_COUNT && st->on_select_clip) {
            st->on_select_clip(st->user, ev.clicked_id);
        } else if (ev.clicked_id >= ED_GRAPH_ANIM_LAYER_ID_BASE &&
                   ev.clicked_id < ED_GRAPH_ANIM_LAYER_ID_BASE + ED_MAX_LAYERS &&
                   st->on_select_layer) {
            st->on_select_layer(st->user, ev.clicked_id - ED_GRAPH_ANIM_LAYER_ID_BASE);
        }
    }
    return ev;
}

/* -------------------------------------------------------------------------- */
/* 6. Built-In View C: SUNSTRING Story & Quest Graph                          */
/* -------------------------------------------------------------------------- */

typedef struct GrStoryMeta {
    EdStoryBeatId id;
    const char   *title;
    const char   *sub;
    float         x, y, w;
    uint32_t      col;
} GrStoryMeta;

static const GrStoryMeta kStoryMeta[ED_STORY_BEAT_COUNT] = {
    { ED_STORY_PROLOGUE,       "Prologue",       "The Unspent Sun",      20.0f, 148.0f, 178.0f, 0xFFF0B24Cu },
    { ED_STORY_SHRINE_HEARTH,  "Hearth",         "Cleat-Shrine I",      240.0f,  42.0f, 178.0f, 0xFFFB923Cu },
    { ED_STORY_SHRINE_RIDGE,   "Ridge",          "Cleat-Shrine II",     240.0f, 114.0f, 178.0f, 0xFF34D399u },
    { ED_STORY_SHRINE_TARN,    "Tarn",           "Cleat-Shrine III",    240.0f, 186.0f, 178.0f, 0xFF38BDF8u },
    { ED_STORY_SHRINE_SPIRE,   "Spire",          "Cleat-Shrine IV",     240.0f, 258.0f, 178.0f, 0xFFA78BFAu },
    { ED_STORY_FOURTH_RING,    "Fourth Ring",    "Orrery Unbound",      468.0f, 148.0f, 214.0f, 0xFFFBBF24u },
    { ED_STORY_VAEL_P1,        "Vael P1",        "First Warden · I",    714.0f, 148.0f, 178.0f, 0xFFFB7185u },
    { ED_STORY_THREE_SEALS_P2, "Three Seals P2", "Blood Eclipse · II",  924.0f, 148.0f, 224.0f, 0xFFF43F5Eu },
    { ED_STORY_HEART_P3,       "Heart P3",       "Unspent Core · III", 1180.0f, 148.0f, 182.0f, 0xFFEF4444u },
    { ED_STORY_RADIANT_DAWN,   "Radiant Dawn",   "Epilogue",           1398.0f, 148.0f, 216.0f, 0xFFFFD166u }
};

static const uint32_t kStoryEdges[][2] = {
    { ED_STORY_PROLOGUE,       ED_STORY_SHRINE_HEARTH },
    { ED_STORY_PROLOGUE,       ED_STORY_SHRINE_RIDGE },
    { ED_STORY_PROLOGUE,       ED_STORY_SHRINE_TARN },
    { ED_STORY_PROLOGUE,       ED_STORY_SHRINE_SPIRE },
    { ED_STORY_SHRINE_HEARTH,  ED_STORY_FOURTH_RING },
    { ED_STORY_SHRINE_RIDGE,   ED_STORY_FOURTH_RING },
    { ED_STORY_SHRINE_TARN,    ED_STORY_FOURTH_RING },
    { ED_STORY_SHRINE_SPIRE,   ED_STORY_FOURTH_RING },
    { ED_STORY_FOURTH_RING,    ED_STORY_VAEL_P1 },
    { ED_STORY_VAEL_P1,        ED_STORY_THREE_SEALS_P2 },
    { ED_STORY_THREE_SEALS_P2, ED_STORY_HEART_P3 },
    { ED_STORY_HEART_P3,       ED_STORY_RADIANT_DAWN }
};

void ed_graph_sync_story(EdGraph *g, const EdGraphStoryState *st, bool reset_layout) {
    if (!g) return;
    if (!g->initialized_layout || reset_layout || g->node_count != ED_STORY_BEAT_COUNT) {
        ed_graph_clear(g);
        ed_graph_add_group(g, (EdRect){ 222.0f, 10.0f, 214.0f, 326.0f }, "4 CLEAT-SHRINES", 0xFF38BDF8u);
        ed_graph_add_group(g, (EdRect){ 696.0f, 114.0f, 684.0f, 112.0f }, "VAEL ENCOUNTER",  0xFFFB7185u);
        for (uint32_t i = 0u; i < ED_STORY_BEAT_COUNT; ++i) {
            const GrStoryMeta *m = &kStoryMeta[i];
            EdGraphNode n = gr_make_node((uint32_t)m->id, m->x, m->y, m->w, 60.0f,
                                         m->title, m->sub, m->col);
            ed_graph_add_node(g, &n);
        }
        g->initialized_layout = true;
        g->needs_fit = true;
    }

    uint32_t act  = st ? st->active_beat : ED_STORY_PROLOGUE;
    uint32_t done = st ? st->completed_mask : 0u;
    uint32_t unl  = st ? st->unlocked_mask : 0u;

    const uint32_t shrines_mask = (1u << ED_STORY_SHRINE_HEARTH) |
                                  (1u << ED_STORY_SHRINE_RIDGE)  |
                                  (1u << ED_STORY_SHRINE_TARN)   |
                                  (1u << ED_STORY_SHRINE_SPIRE);
    uint32_t shrines_done = 0u;
    for (uint32_t b = ED_STORY_SHRINE_HEARTH; b <= ED_STORY_SHRINE_SPIRE; ++b) {
        if (done & (1u << b)) shrines_done++;
    }

    if (unl == 0u) {
        unl |= (1u << ED_STORY_PROLOGUE);
        if (done & (1u << ED_STORY_PROLOGUE)) unl |= shrines_mask;
        if ((done & shrines_mask) == shrines_mask) unl |= (1u << ED_STORY_FOURTH_RING);
        if (done & (1u << ED_STORY_FOURTH_RING))    unl |= (1u << ED_STORY_VAEL_P1);
        if (done & (1u << ED_STORY_VAEL_P1))        unl |= (1u << ED_STORY_THREE_SEALS_P2);
        if (done & (1u << ED_STORY_THREE_SEALS_P2)) unl |= (1u << ED_STORY_HEART_P3);
        if (done & (1u << ED_STORY_HEART_P3))       unl |= (1u << ED_STORY_RADIANT_DAWN);
        if (act < ED_STORY_BEAT_COUNT) unl |= (1u << act);
        unl |= done;
    }

    for (uint32_t i = 0u; i < ED_STORY_BEAT_COUNT; ++i) {
        EdGraphNode *n = ed_graph_find_node(g, i);
        if (!n) continue;
        bool is_act  = (i == act);
        bool is_done = (done & (1u << i)) != 0u;
        bool is_unl  = (unl  & (1u << i)) != 0u;

        if (is_act) {
            n->state = ED_GNODE_ACTIVE;
            n->glow_col = ED_COL_GOLD;
            gr_copy(n->badge, sizeof(n->badge), "ACTIVE");
        } else if (is_done) {
            n->state = ED_GNODE_COMPLETED;
            n->glow_col = ED_COL_OK;
            gr_copy(n->badge, sizeof(n->badge), "DONE");
        } else if (is_unl) {
            n->state = ED_GNODE_NORMAL;
            n->glow_col = 0u;
            gr_copy(n->badge, sizeof(n->badge), "OPEN");
        } else {
            n->state = ED_GNODE_LOCKED;
            n->glow_col = 0u;
            gr_copy(n->badge, sizeof(n->badge), "LOCKED");
        }

        n->detail[0] = '\0';
        if (i == ED_STORY_FOURTH_RING) {
            snprintf(n->detail, sizeof(n->detail), "Shrines %u / 4", shrines_done);
        } else if (i == ED_STORY_THREE_SEALS_P2 && st) {
            snprintf(n->detail, sizeof(n->detail), "Seals %u / 3", st->seals_broken > 3u ? 3u : st->seals_broken);
        }

        if (st && st->beat_progress[i] >= 0.0f) {
            n->bar0 = gr_clampf(st->beat_progress[i], 0.0f, 1.0f);
            n->bar0_col = is_done ? ED_COL_OK : (is_act ? ED_COL_GOLD : n->header_col);
        } else {
            n->bar0 = is_done ? 1.0f : -1.0f;
            n->bar0_col = ED_COL_OK;
        }
    }

    g->edge_count = 0u;
    size_t ec = sizeof(kStoryEdges) / sizeof(kStoryEdges[0]);
    for (size_t i = 0u; i < ec; ++i) {
        uint32_t a = kStoryEdges[i][0], b = kStoryEdges[i][1];
        bool a_done = (done & (1u << a)) != 0u;
        bool b_act  = (b == act);
        bool b_done = (done & (1u << b)) != 0u;
        bool b_unl  = (unl  & (1u << b)) != 0u;

        bool hot = (a_done && b_act) || (a == act && b_unl);
        uint32_t col = (a_done && b_act) ? ED_COL_GOLD
                     : ((a_done && b_done) ? 0xCC34D399u
                     : (a_done ? 0xAA5E9EFFu : 0x339AA1B0u));
        gr_push_edge(g, a, b, ED_GSIDE_RIGHT, ED_GSIDE_LEFT, 0.0f,
                     col, hot ? 2.2f : 1.5f, hot, !b_unl && !a_done,
                     hot ? 2u : ((a_done && b_done) ? 1u : 0u), NULL, false);
    }
}

int32_t ed_graph_draw_story(EdGraph *g, EdRect r, const EdGraphStoryState *st) {
    if (!g) return -1;
    ed_graph_sync_story(g, st, false);
    EdGraphEvent ev = ed_graph_draw(g, "ed_graph_story", r);
    if (ev.reset_requested) {
        ed_graph_sync_story(g, st, true);
        ed_graph_fit_all(g, r, 24.0f, true);
    }
    if (ev.has_click && ev.clicked_id < ED_STORY_BEAT_COUNT) {
        if (st && st->on_jump_beat) {
            st->on_jump_beat(st->user, (EdStoryBeatId)ev.clicked_id);
        }
        return (int32_t)ev.clicked_id;
    }
    return -1;
}

/* -------------------------------------------------------------------------- */
/* 7. Unified 3-Tab Graph Inspector                                           */
/* -------------------------------------------------------------------------- */

void ed_graph_inspector_init(EdGraphInspector *ins) {
    if (!ins) return;
    memset(ins, 0, sizeof(*ins));
    ins->active_view = ED_GVIEW_AI_FSM;
    ins->last_forced_ai_state = -1;
    ins->last_jumped_beat     = -1;
    ed_graph_init(&ins->ai_graph);
    ed_graph_init(&ins->anim_graph);
    ed_graph_init(&ins->story_graph);
}

void ed_graph_inspector_draw(EdGraphInspector *ins, EdRect r,
                             const EdGraphAiState *ai,
                             const EdGraphAnimState *anim,
                             const EdGraphStoryState *story) {
    if (!ins || r.w < 120.0f || r.h < 80.0f) return;

    ed_ui_push_id_str("ed_graph_inspector");
    ed_ui_draw_rect(r, ED_UI_RAD_CARD, ED_COL_DOCK_BG, ED_COL_BORDER, 1.0f);

    const float pad = 6.0f;
    const float tb_h = 20.0f;
    float cx = r.x + pad;
    float ty = r.y + pad;

    const char *const labels[ED_GVIEW_COUNT] = { "AI FSM (16)", "Anim Blend", "Story & Quest" };
    const float widths[ED_GVIEW_COUNT] = { 84.0f, 84.0f, 96.0f };
    for (int i = 0; i < (int)ED_GVIEW_COUNT; ++i) {
        bool act = ((int)ins->active_view == i);
        if (ed_ui_button_at((EdRect){ cx, ty, widths[i], tb_h }, labels[i],
                            act ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            ins->active_view = (EdGraphViewKind)i;
        }
        cx += widths[i] + 4.0f;
    }

    const char *hint = (ins->active_view == ED_GVIEW_AI_FSM) ? "Click any state to force-transition"
                     : (ins->active_view == ED_GVIEW_ANIM)   ? "Live clip weights, crossfade & 8-layer stack"
                     : "Click any beat to jump";
    if (r.x + r.w - cx > 140.0f) {
        ed_ui_label_at((EdRect){ cx + 6.0f, ty, (r.x + r.w - pad) - (cx + 6.0f), tb_h },
                       hint, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, 1);
    }

    EdRect canvas_r = { r.x + pad, ty + tb_h + 5.0f, r.w - pad * 2.0f, r.h - (tb_h + pad * 2.0f + 5.0f) };
    ins->last_forced_ai_state = -1;
    ins->last_jumped_beat     = -1;

    switch (ins->active_view) {
        case ED_GVIEW_AI_FSM:
            ins->last_forced_ai_state = ed_graph_draw_ai_fsm(&ins->ai_graph, canvas_r, ai);
            break;
        case ED_GVIEW_ANIM:
            (void)ed_graph_draw_anim(&ins->anim_graph, canvas_r, anim);
            break;
        case ED_GVIEW_STORY:
            ins->last_jumped_beat = ed_graph_draw_story(&ins->story_graph, canvas_r, story);
            break;
        default:
            break;
    }

    ed_ui_pop_id();
}
