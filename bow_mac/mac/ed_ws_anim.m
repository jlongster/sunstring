/*
 * bow Wave 8 — Animate & Rigging Studio Workspace (Cmd+4, ObjC ARC)
 *
 * Exclusively implements ed_core.h §7 (ed_ws_anim_*).
 *
 * Features:
 *   - 3 instant lenses sharing one EdBone[28] & keeping selection:
 *       1 Pose / 2 Bind / 3 Weight
 *   - Creature & Clip Manager (8 archetypes, idle/run/attack/hit + 8 scratch
 *     takes: New/Dup/Delete/Load, FPS, Frames resize, Loop toggle)
 *   - Bone Outliner (search, Only Sel / Only Keyed, 8 collection chips,
 *     pin/spring/mirror/lock/IK badges, Add/Extrude/Delete/Reparent/Mirror)
 *   - 8-Layer Stack (Base/Override/Additive/Spring, weight, M/S/L, bone mask,
 *     Bake->Base)
 *   - Lens-driven Right Inspector + Proc tab (IK/Pins + Foot-Skate meter,
 *     1-click Auto-Skin, 5 Weight Brushes + Eyedropper + Live Bend-Test Wiggle
 *     + Skin Audit, Springs, Breath, Clip Modifiers/Exaggeration, 1-click
 *     Gait & Starter-Clip Generator, Pose Library)
 *   - Unified Bottom Pane (shared TimeViewport):
 *       * Transport + Auto-Key + Preview Range [ / ] + Interval Edit
 *       * Persistent Tween Machine (-150%..+150%, World-Space, non-compounding)
 *       * Dope Sheet (Summary + bone rows, semantic SDF key glyphs, box-select,
 *         drag/scale/copy/paste/paste-flipped, pin contact bars, loop ghost)
 *       * Inline Synced Bezier F-Curve Graph Editor (Exp-Map / Swing-Twist /
 *         Unwrapped Euler w/ 81.4 deg gimbal warning band, draggable keys &
 *         Bezier handles, 7 ease-preset chips, pinned 1D timing strip)
 *   - Draggable 3D Motion-Arc keyframe dots (direct IK/FK solve in 3D + O falloff)
 *   - 1-click Seamless Loop / Mirror Pose / Opposite-Phase Cycle
 *   - Verify dM badge & 1-click Bake & Hot-Reload to Horde (Tier-1 + Tier-2)
 */

#import <Foundation/Foundation.h>
#import <QuartzCore/CABase.h>

#include "ed_core.h"
#include "ed_keybinds.h"
#include "ed_anim_compare.h"
#include "ed_anim_tools.h"
#include "ed_blendspace.h"
#include "ed_rig_templates.h"
#include "ed_graph.h"
#include "ed_sculpt_mesh.h"
#include "ed_vpaint.h"

#include <ctype.h>
#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Internal preview hooks implemented in ed_anim_overlay.m (same module M6). */
extern void ed_anim_overlay_set_pose_override(const EdPoseSample *pose_or_null);
extern void ed_anim_overlay_set_arc_hover(int32_t bone, int32_t frame);

/* -------------------------------------------------------------------------- */
/* 1. Constants & Workspace State                                             */
/* -------------------------------------------------------------------------- */

#define AN_MAX_POSE_LIB   16u
#define AN_MAX_KEY_CLIP   512u
#define AN_LABEL_COL_W    128.0f
#define AN_RULER_H        18.0f
#define AN_ROW_H          18.0f
#define AN_TOOLBAR_H      26.0f
#define AN_CURVE_HDR_H    24.0f
#define AN_TIMING_H       28.0f

typedef enum : uint8_t {
    AN_VIEW_DOPE    = 0u,
    AN_VIEW_SPLIT   = 1u,
    AN_VIEW_CURVES  = 2u,
    AN_VIEW_GRAPH   = 3u,
    AN_VIEW_BLEND2D = 4u
} AnTimeView;

typedef enum : uint8_t {
    AN_CHAN_ROT   = 0u,
    AN_CHAN_POS   = 1u,
    AN_CHAN_SCALE = 2u
} AnChanGroup;

typedef struct AnScratchTake {
    char       name[24];
    uint32_t   frames;
    uint32_t   bone_count;
    float      fps;
    uint8_t    loop;
    bool       used;
    EdKeyTrks *keys; /* [frames * bone_count] */
} AnScratchTake;

typedef struct AnPoseLibEntry {
    char         name[24];
    EdPoseSample pose;
    bool         used;
} AnPoseLibEntry;

typedef struct AnCopiedKey {
    int32_t   rel_frame;
    uint32_t  bone;
    EdKeyTrks key;
} AnCopiedKey;

typedef struct AnUndoClipHdr {
    uint32_t arch;
    uint32_t clip_idx;
    uint32_t frames;
    uint32_t bone_count;
} AnUndoClipHdr;

typedef struct AnUndoWeightHdr {
    uint32_t arch;
    uint32_t count;
    uint32_t w_count;
    uint32_t pad0;
} AnUndoWeightHdr;

typedef struct AnState {
    bool      inited;
    bool      active;
    bool      rig_loaded;
    uint32_t  arch;
    EdRig     rig;
    char      load_err[192];

    /* Lens & selection (preserved across lens switches!) */
    EdRigLens lens;
    int       right_tab;      /* 0 = Lens, 1 = Proc */
    uint32_t  sel_mask;
    int32_t   active_bone;
    int32_t   hover_bone;
    bool      bind_edit_tail;
    bool      bind_preserve_deform;
    bool      reparent_pick;

    /* Hero placement in viewport */
    float     hero_pos[4];    /* xyz, w = scale */
    float     hero_yaw;

    /* Playback & timeline */
    uint32_t  clip_idx;
    float     frame_f;
    bool      playing;
    bool      scrubbing;
    bool      was_playing_before_scrub;
    bool      auto_key;
    bool      live_scrub;
    bool      x_mirror;
    bool      prop_edit;      /* O: proportional falloff on 3D arc drag */
    int32_t   prop_radius_f;
    bool      interval_edit;
    int       interval_falloff; /* EdFalloffKind */
    int32_t   interval_f0;
    int32_t   interval_f1;
    AnTimeView time_view;

    /* Shared TimeViewport (synced between Dope Sheet & F-Curve Graph) */
    EdCanvas  dope_cv;
    EdCanvas  curve_cv;
    bool      cv_inited;
    float     dope_scroll_y;
    bool      dope_marquee;
    EdVec2    dope_mq0;
    EdVec2    dope_mq1;
    bool      dope_dragging;
    bool      dope_scaling;
    int32_t   dope_drag_f0;
    int32_t   dope_drag_last_df;
    float     dope_scale_pivot;
    EdKeyTrks *dope_snap_keys;
    uint32_t  dope_snap_count;
    float     key_scale_factor;

    /* F-Curve Graph Editor */
    AnChanGroup chan_group;
    bool      chan_vis[4];    /* X, Y, Z, pad */
    int       handle_mode;    /* EdHandleMode */
    int32_t   timing_drag_cp; /* -1 none, 0 cp1, 1 cp2 */
    int32_t   curve_sel_frame;

    /* Outliner filters */
    char      search[48];
    bool      only_sel;
    bool      only_keyed;

    /* Tween Machine (non-compounding snapshots) */
    float        tween_pct;   /* -150 .. +150 */
    bool         tween_world;
    bool         tween_active;
    EdPoseSample tween_a;
    EdPoseSample tween_b;
    EdKeyTrks   *tween_before;
    uint32_t     tween_before_n;

    /* Gizmo drag snapshot for clean undo */
    bool         gizmo_dragging;
    EdKeyTrks   *gizmo_before;
    uint32_t     gizmo_before_n;
    float        gizmo_start_pos[4];
    float        gizmo_start_q[4];
    float        gizmo_start_s[4];
    EdKeyTrks    gizmo_start_key;
    int32_t      arc_drag_frame;
    EdKeyTrks   *arc_before;
    uint32_t     arc_before_n;

    /* Clipboard */
    bool         has_pose_clip;
    EdPoseSample pose_clip;
    AnCopiedKey  key_clip[AN_MAX_KEY_CLIP];
    uint32_t     key_clip_count;

    /* Scratch takes & Pose Library */
    AnScratchTake  takes[ED_RIG_MAX_SCRATCH_TAKES];
    int            sel_take;
    AnPoseLibEntry pose_lib[AN_MAX_POSE_LIB];
    char           pose_name_buf[24];
    float          pose_blend;

    /* Auto-skin & Weight-Paint */
    EdAutoSkinCfg     autoskin;
    EdSkinBrushCfg    brush;
    bool              eyedropper;
    float             heatmap_opacity;
    bool              hm_viridis;
    bool              hm_contours;
    bool              hm_warn_drop5;
    bool              hm_fast2bone;
    bool              hm_bind_ring;
    bool              brush_has_hit;
    bool              brush_stroking;
    float             brush_hit_w[4];
    float             brush_mir_w[4];
    EdSkinStrokeDelta stroke;
    EdSkinAudit       audit;
    bool              audit_dirty;

    /* Live Bend-Test Wiggle */
    bool      wiggle_on;
    float     wiggle_amp_deg;
    float     wiggle_hz;
    int       wiggle_axis; /* 0=X, 1=Y, 2=Z */

    /* Procedural / Gait / Loop */
    EdGaitCfg gait;
    int32_t   loop_blend_f;
    float     push_factor;

    /* Overlays */
    uint32_t   ov_flags;
    float      bone_alpha;
    EdArcCfg   arc;
    EdOnionCfg onion;

    /* Diagnostics & Hot-Reload */
    float          verify_max_err;
    uint32_t       verify_f16_diffs;
    bool           verify_ok;
    bool           verify_valid;
    float          max_rot_step_deg;
    uint32_t       max_rot_bone;
    uint32_t       max_rot_frame;
    uint16_t       prev_run_q_f16[ED_MAX_BONES * 12u];
    bool           has_prev_run_q;
    EdBcrBakeStats last_bake;
    bool           has_last_bake;
    bool           tier1_dirty;
    uint32_t       orig_clip_frames[BCR_CLIP_COUNT];
    uint32_t       orig_bone_count;

    /* Evaluated current & previous pose */
    EdPoseSample   cur_pose;
    EdPoseSample   prev_pose;
    EdHostBridge  *last_host;
} AnState;

static AnState          g_ws;
static EdAnimToolsState   g_anim_tools;
static bool               g_anim_tools_inited;
static EdAnimCompareState g_anim_compare;
static bool               g_anim_compare_inited;
static EdRigTplState      g_rig_tpl;
static bool               g_rig_tpl_inited;
static uint32_t           g_rtpl_before_bones;
static int                g_tools_sub_tab; /* 0=Anim, 1=Paint, 2=Sculpt, 3=QA, 4=Rig */
static EdVpaint         g_vpaint;
static bool             g_vpaint_inited;
static EdSculpt         g_sculpt;
static bool             g_sculpt_inited;
static EdGraph          g_anim_graph;
static bool             g_anim_graph_inited;
static EdBlendSpace     g_blendspace;
static bool             g_blendspace_inited;

typedef struct AnUndoTakeHdr {
    uint32_t arch;
    uint32_t slot;
    uint32_t frames;
    uint32_t bone_count;
    float    fps;
    uint8_t  loop;
    uint8_t  used;
    uint8_t  pad0, pad1;
    char     name[24];
} AnUndoTakeHdr;

static bool an_resize_clip(EdClip *c, uint32_t new_frames);
static uint32_t         g_anim_prev_clip    = ED_GRAPH_ID_NONE;
static float            g_anim_xfade_t      = 0.0f;
static bool             g_anim_xfade_active = false;
static const float      kAnimXfadeDurS      = 0.25f;
static EdKeyTrks       *g_at_before;
static uint32_t         g_at_before_n;
static uint32_t         g_at_before_ci;
static char             g_at_label[24];

/* -------------------------------------------------------------------------- */
/* 2. Small Math & Utility Helpers                                            */
/* -------------------------------------------------------------------------- */

static inline float an_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline int32_t an_clampi(int32_t v, int32_t lo, int32_t hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static bool an_strcasestr_has(const char *hay, const char *needle) {
    if (!needle || !needle[0]) return true;
    if (!hay) return false;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; ++p) {
        size_t i = 0;
        while (i < nl && p[i] &&
               tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            ++i;
        }
        if (i == nl) return true;
    }
    return false;
}

static void an_mat34_mul(const EdMat34 *a, const EdMat34 *b, EdMat34 *out) {
    EdMat34 r;
    for (int i = 0; i < 3; ++i) {
        const float *ar = &a->r[i * 4];
        r.r[i*4+0] = ar[0]*b->r[0] + ar[1]*b->r[4] + ar[2]*b->r[8];
        r.r[i*4+1] = ar[0]*b->r[1] + ar[1]*b->r[5] + ar[2]*b->r[9];
        r.r[i*4+2] = ar[0]*b->r[2] + ar[1]*b->r[6] + ar[2]*b->r[10];
        r.r[i*4+3] = ar[0]*b->r[3] + ar[1]*b->r[7] + ar[2]*b->r[11] + ar[3];
    }
    *out = r;
}

static void an_mat34_pt(const EdMat34 *m, const float p[4], float out[4]) {
    const float *r = m->r;
    out[0] = r[0]*p[0] + r[1]*p[1] + r[2]*p[2]  + r[3];
    out[1] = r[4]*p[0] + r[5]*p[1] + r[6]*p[2]  + r[7];
    out[2] = r[8]*p[0] + r[9]*p[1] + r[10]*p[2] + r[11];
    out[3] = 1.0f;
}

static void an_model_to_world(const float mp[4], float out[4]) {
    float sc = g_ws.hero_pos[3] > 0.001f ? g_ws.hero_pos[3] : 1.0f;
    float cy = cosf(g_ws.hero_yaw), sy = sinf(g_ws.hero_yaw);
    float x = mp[0] * sc, y = mp[1] * sc, z = mp[2] * sc;
    out[0] = g_ws.hero_pos[0] + cy * x + sy * z;
    out[1] = g_ws.hero_pos[1] + y;
    out[2] = g_ws.hero_pos[2] - sy * x + cy * z;
    out[3] = 1.0f;
}

static void an_world_to_model_pt(const float wp[4], float out[4]) {
    float sc = g_ws.hero_pos[3] > 0.001f ? g_ws.hero_pos[3] : 1.0f;
    float inv = 1.0f / sc;
    float dx = (wp[0] - g_ws.hero_pos[0]) * inv;
    float dy = (wp[1] - g_ws.hero_pos[1]) * inv;
    float dz = (wp[2] - g_ws.hero_pos[2]) * inv;
    float cy = cosf(g_ws.hero_yaw), sy = sinf(g_ws.hero_yaw);
    out[0] = cy * dx - sy * dz;
    out[1] = dy;
    out[2] = sy * dx + cy * dz;
    out[3] = 1.0f;
}

static void an_world_to_model_dir(const float wd[4], float out[4]) {
    float cy = cosf(g_ws.hero_yaw), sy = sinf(g_ws.hero_yaw);
    float x = cy * wd[0] - sy * wd[2];
    float y = wd[1];
    float z = sy * wd[0] + cy * wd[2];
    float l = sqrtf(x*x + y*y + z*z);
    if (l > 1e-8f) { x /= l; y /= l; z /= l; }
    out[0] = x; out[1] = y; out[2] = z; out[3] = 0.0f;
}

static void an_quat_mul(const float a[4], const float b[4], float out[4]) {
    float x = a[3]*b[0] + a[0]*b[3] + a[1]*b[2] - a[2]*b[1];
    float y = a[3]*b[1] - a[0]*b[2] + a[1]*b[3] + a[2]*b[0];
    float z = a[3]*b[2] + a[0]*b[1] - a[1]*b[0] + a[2]*b[3];
    float w = a[3]*b[3] - a[0]*b[0] - a[1]*b[1] - a[2]*b[2];
    float l = sqrtf(x*x + y*y + z*z + w*w);
    if (l > 1e-8f) { x /= l; y /= l; z /= l; w /= l; }
    else { x = y = z = 0.0f; w = 1.0f; }
    out[0] = x; out[1] = y; out[2] = z; out[3] = w;
}

static void an_quat_axis_angle(int axis, float rad, float out[4]) {
    float h = 0.5f * rad;
    float s = sinf(h), c = cosf(h);
    out[0] = (axis == 0) ? s : 0.0f;
    out[1] = (axis == 1) ? s : 0.0f;
    out[2] = (axis == 2) ? s : 0.0f;
    out[3] = c;
}

static void an_mat34_to_quat(const EdMat34 *m, float out[4]) {
    const float *r = m->r;
    float c0x = r[0], c0y = r[4], c0z = r[8];
    float c1x = r[1], c1y = r[5], c1z = r[9];
    float l0 = sqrtf(c0x*c0x + c0y*c0y + c0z*c0z);
    if (l0 > 1e-6f) { c0x /= l0; c0y /= l0; c0z /= l0; } else { c0x = 1; c0y = c0z = 0; }
    float d = c0x*c1x + c0y*c1y + c0z*c1z;
    c1x -= d*c0x; c1y -= d*c0y; c1z -= d*c0z;
    float l1 = sqrtf(c1x*c1x + c1y*c1y + c1z*c1z);
    if (l1 > 1e-6f) { c1x /= l1; c1y /= l1; c1z /= l1; } else { c1y = 1; c1x = c1z = 0; }
    float c2x = c0y*c1z - c0z*c1y, c2y = c0z*c1x - c0x*c1z, c2z = c0x*c1y - c0y*c1x;
    float tr = c0x + c1y + c2z;
    float qx, qy, qz, qw;
    if (tr > 0.0f) {
        float s = sqrtf(tr + 1.0f) * 2.0f;
        qw = 0.25f*s; qx = (c1z - c2y)/s; qy = (c2x - c0z)/s; qz = (c0y - c1x)/s;
    } else if (c0x > c1y && c0x > c2z) {
        float s = sqrtf(fmaxf(1.0f + c0x - c1y - c2z, 1e-8f)) * 2.0f;
        qw = (c1z - c2y)/s; qx = 0.25f*s; qy = (c1x + c0y)/s; qz = (c2x + c0z)/s;
    } else if (c1y > c2z) {
        float s = sqrtf(fmaxf(1.0f + c1y - c0x - c2z, 1e-8f)) * 2.0f;
        qw = (c2x - c0z)/s; qx = (c1x + c0y)/s; qy = 0.25f*s; qz = (c2y + c1z)/s;
    } else {
        float s = sqrtf(fmaxf(1.0f + c2z - c0x - c1y, 1e-8f)) * 2.0f;
        qw = (c0y - c1x)/s; qx = (c2x + c0z)/s; qy = (c2y + c1z)/s; qz = 0.25f*s;
    }
    float ql = sqrtf(qx*qx + qy*qy + qz*qz + qw*qw);
    if (ql > 1e-8f) { qx /= ql; qy /= ql; qz /= ql; qw /= ql; } else { qx=qy=qz=0; qw=1; }
    out[0] = qx; out[1] = qy; out[2] = qz; out[3] = qw;
}

static EdClip *an_clip(void) {
    if (!g_ws.rig_loaded || g_ws.clip_idx >= BCR_CLIP_COUNT) return NULL;
    return &g_ws.rig.clips[g_ws.clip_idx];
}

static uint32_t an_cur_frame(void) {
    const EdClip *c = an_clip();
    if (!c || c->frames == 0u) return 0u;
    return (uint32_t)an_clampi((int32_t)lrintf(g_ws.frame_f), 0, (int32_t)c->frames - 1);
}

static EdKeyTrks an_ident_key(uint32_t frame) {
    EdKeyTrks k;
    memset(&k, 0, sizeof(k));
    k.q[3] = 1.0f;
    k.s[0] = k.s[1] = k.s[2] = k.s[3] = 1.0f;
    k.ease = ED_EASE_SMOOTH;
    ed_rig_ease_preset_cp(ED_EASE_SMOOTH, k.ease_cp);
    k.tick = (int32_t)frame * ED_ANIM_TPF;
    k.interp = ED_INTERP_SQUAD;
    k.kind = ED_KK_NORMAL;
    return k;
}

static int an_find_ik_chain_for_end(uint32_t bone) {
    for (uint32_t i = 0; i < g_ws.rig.chain_count && i < ED_MAX_CHAINS; ++i) {
        if (g_ws.rig.chains[i].end == bone) return (int)i;
    }
    return -1;
}

static int an_find_pin(const EdClip *c, uint32_t bone, uint32_t frame) {
    if (!c) return -1;
    for (uint32_t i = 0; i < c->pin_count && i < ED_MAX_PINS; ++i) {
        const EdPinSpan *p = &c->pins[i];
        if ((p->flags & ED_PIN_ACTIVE) && p->bone == bone &&
            frame >= p->f_start && frame <= p->f_end) {
            return (int)i;
        }
    }
    return -1;
}

static void an_mark_clip_dirty(uint32_t ci) {
    if (!g_ws.rig_loaded || ci >= BCR_CLIP_COUNT) return;
    g_ws.rig.clips[ci].dirty = 1u;
    g_ws.rig.clip_dirty_mask |= (1u << ci);
    g_ws.tier1_dirty = true;
    g_ws.max_rot_step_deg = ed_rig_max_rot_step_deg(&g_ws.rig, ci,
                                                    &g_ws.max_rot_bone,
                                                    &g_ws.max_rot_frame);
}

static void an_run_verify(void) {
    if (!g_ws.rig_loaded) { g_ws.verify_valid = false; return; }
    g_ws.verify_ok = ed_rig_verify_roundtrip(&g_ws.rig,
                                             &g_ws.verify_max_err,
                                             &g_ws.verify_f16_diffs);
    g_ws.verify_valid = true;
}

/* -------------------------------------------------------------------------- */
/* 3. Undo / Redo (ED_DOM_RIG)                                                */
/* -------------------------------------------------------------------------- */

static EdKeyTrks *an_snap_clip_keys(uint32_t ci, uint32_t *out_n) {
    *out_n = 0u;
    if (!g_ws.rig_loaded || ci >= BCR_CLIP_COUNT) return NULL;
    const EdClip *c = &g_ws.rig.clips[ci];
    uint32_t n = c->frames * g_ws.rig.bone_count;
    if (!c->keys || n == 0u) return NULL;
    EdKeyTrks *buf = (EdKeyTrks *)malloc((size_t)n * sizeof(EdKeyTrks));
    if (!buf) return NULL;
    memcpy(buf, c->keys, (size_t)n * sizeof(EdKeyTrks));
    *out_n = n;
    return buf;
}

static void an_push_clip_undo(const char *label, uint32_t ci,
                              const EdKeyTrks *before, uint32_t before_n,
                              uint64_t coalesce_key) {
    if (!g_ws.rig_loaded || ci >= BCR_CLIP_COUNT || !before) return;
    const EdClip *c = &g_ws.rig.clips[ci];
    uint32_t n = c->frames * g_ws.rig.bone_count;
    if (!c->keys || n != before_n || n == 0u) return;
    size_t kbytes = (size_t)n * sizeof(EdKeyTrks);
    if (memcmp(before, c->keys, kbytes) == 0) return;

    size_t total = sizeof(AnUndoClipHdr) + kbytes;
    uint8_t *pb = (uint8_t *)malloc(total);
    uint8_t *pa = (uint8_t *)malloc(total);
    if (!pb || !pa) { free(pb); free(pa); return; }
    AnUndoClipHdr hdr = { g_ws.rig.arch, ci, c->frames, g_ws.rig.bone_count };
    memcpy(pb, &hdr, sizeof(hdr));
    memcpy(pb + sizeof(hdr), before, kbytes);
    memcpy(pa, &hdr, sizeof(hdr));
    memcpy(pa + sizeof(hdr), c->keys, kbytes);
    ed_undo_push(ED_DOM_RIG, ED_OP_MODIFY, label,
                 ((uint64_t)g_ws.rig.arch << 8u) | ci, coalesce_key,
                 (1u << ci), pb, (uint32_t)total, pa, (uint32_t)total);
    free(pb);
    free(pa);
}

static void an_push_weight_undo(const char *label, const EdSkinStrokeDelta *st) {
    if (!g_ws.rig_loaded || !st || st->count == 0u || !g_ws.rig.weights_f32 || !g_ws.rig.weld) return;
    size_t rec_sz = sizeof(uint32_t) + ED_MAX_BONES * sizeof(float);
    size_t total = sizeof(AnUndoWeightHdr) + (size_t)st->count * rec_sz;
    uint8_t *pb = (uint8_t *)malloc(total);
    uint8_t *pa = (uint8_t *)malloc(total);
    if (!pb || !pa) { free(pb); free(pa); return; }
    AnUndoWeightHdr hdr = { g_ws.rig.arch, st->count, g_ws.rig.weld->w_count, 0u };
    memcpy(pb, &hdr, sizeof(hdr));
    memcpy(pa, &hdr, sizeof(hdr));
    for (uint32_t i = 0; i < st->count; ++i) {
        uint32_t wid = st->wids[i];
        size_t off = sizeof(hdr) + (size_t)i * rec_sz;
        memcpy(pb + off, &wid, sizeof(uint32_t));
        memcpy(pb + off + 4u, &st->before[i * ED_MAX_BONES], ED_MAX_BONES * sizeof(float));
        memcpy(pa + off, &wid, sizeof(uint32_t));
        memcpy(pa + off + 4u, &g_ws.rig.weights_f32[wid * ED_MAX_BONES], ED_MAX_BONES * sizeof(float));
    }
    ed_undo_push(ED_DOM_RIG, ED_OP_WEIGHTS, label,
                 (uint64_t)g_ws.rig.arch | 0x10000ull, 0ull,
                 0x7u, pb, (uint32_t)total, pa, (uint32_t)total);
    free(pb);
    free(pa);
}

static void an_undo_apply(void *user, const EdUndoEntry *e,
                          const void *payload, uint32_t len, bool is_redo) {
    (void)user; (void)is_redo;
    if (!g_ws.rig_loaded || !e || !payload) return;
    if (e->op == ED_OP_MODIFY && len >= sizeof(AnUndoClipHdr)) {
        AnUndoClipHdr hdr;
        memcpy(&hdr, payload, sizeof(hdr));
        if (hdr.arch != g_ws.rig.arch || hdr.clip_idx >= BCR_CLIP_COUNT) return;
        EdClip *c = &g_ws.rig.clips[hdr.clip_idx];
        size_t need = sizeof(hdr) + (size_t)hdr.frames * hdr.bone_count * sizeof(EdKeyTrks);
        if (g_ws.rig.bone_count == hdr.bone_count && len >= need) {
            if (c->frames != hdr.frames) (void)an_resize_clip(c, hdr.frames);
            if (c->frames == hdr.frames && c->keys) {
                memcpy(c->keys, (const uint8_t *)payload + sizeof(hdr), need - sizeof(hdr));
                an_mark_clip_dirty(hdr.clip_idx);
            }
        }
    } else if (e->op == ED_OP_CREATE && len >= sizeof(AnUndoTakeHdr)) {
        AnUndoTakeHdr hdr;
        memcpy(&hdr, payload, sizeof(hdr));
        if (hdr.arch != g_ws.rig.arch || hdr.slot >= ED_RIG_MAX_SCRATCH_TAKES) return;
        AnScratchTake *tk = &g_ws.takes[hdr.slot];
        if (!hdr.used) {
            free(tk->keys);
            memset(tk, 0, sizeof(*tk));
        } else {
            size_t kbytes = (size_t)hdr.frames * hdr.bone_count * sizeof(EdKeyTrks);
            if (len < sizeof(hdr) + kbytes || kbytes == 0u) return;
            EdKeyTrks *nk = (EdKeyTrks *)malloc(kbytes);
            if (!nk) return;
            memcpy(nk, (const uint8_t *)payload + sizeof(hdr), kbytes);
            free(tk->keys);
            tk->keys = nk;
            tk->frames = hdr.frames;
            tk->bone_count = hdr.bone_count;
            tk->fps = hdr.fps;
            tk->loop = hdr.loop;
            tk->used = true;
            snprintf(tk->name, sizeof(tk->name), "%s", hdr.name);
            g_ws.sel_take = (int)hdr.slot;
        }
    } else if (e->op == ED_OP_WEIGHTS && len >= sizeof(AnUndoWeightHdr)) {
        AnUndoWeightHdr hdr;
        memcpy(&hdr, payload, sizeof(hdr));
        if (hdr.arch != g_ws.rig.arch || !g_ws.rig.weld || !g_ws.rig.weights_f32) return;
        if (hdr.w_count != g_ws.rig.weld->w_count) return;
        size_t rec_sz = sizeof(uint32_t) + ED_MAX_BONES * sizeof(float);
        if (len < sizeof(hdr) + (size_t)hdr.count * rec_sz) return;
        const uint8_t *p = (const uint8_t *)payload + sizeof(hdr);
        for (uint32_t i = 0; i < hdr.count; ++i) {
            uint32_t wid = 0u;
            memcpy(&wid, p, sizeof(uint32_t));
            if (wid < hdr.w_count) {
                memcpy(&g_ws.rig.weights_f32[wid * ED_MAX_BONES],
                       p + 4u, ED_MAX_BONES * sizeof(float));
            }
            p += rec_sz;
        }
        ed_skin_quantize_lod0(&g_ws.rig);
        ed_skin_transfer_lods(&g_ws.rig);
        g_ws.audit_dirty = true;
    }
}

/* -------------------------------------------------------------------------- */
/* 4. Clip Resize, Scratch Takes, Pose Eval & Live Bend-Test Wiggle           */
/* -------------------------------------------------------------------------- */

static void an_free_takes(void) {
    for (uint32_t i = 0; i < ED_RIG_MAX_SCRATCH_TAKES; ++i) {
        free(g_ws.takes[i].keys);
        memset(&g_ws.takes[i], 0, sizeof(g_ws.takes[i]));
    }
    g_ws.sel_take = 0;
}

static bool an_resize_clip(EdClip *c, uint32_t new_frames) {
    if (!c || !g_ws.rig_loaded) return false;
    new_frames = (uint32_t)an_clampi((int32_t)new_frames, 2, (int32_t)ED_RIG_MAX_CLIP_FRAMES);
    if (new_frames == c->frames) return true;
    uint32_t bc = g_ws.rig.bone_count;
    if (bc == 0u) return false;

    EdKeyTrks *nk = (EdKeyTrks *)calloc((size_t)new_frames * bc, sizeof(EdKeyTrks));
    if (!nk) return false;
    uint32_t copy_f = (new_frames < c->frames) ? new_frames : c->frames;
    if (c->keys && copy_f > 0u) {
        memcpy(nk, c->keys, (size_t)copy_f * bc * sizeof(EdKeyTrks));
    }
    for (uint32_t f = copy_f; f < new_frames; ++f) {
        for (uint32_t b = 0; b < bc; ++b) {
            if (c->keys && c->frames > 0u) {
                nk[f * bc + b] = c->keys[(c->frames - 1u) * bc + b];
                nk[f * bc + b].tick = (int32_t)f * ED_ANIM_TPF;
                nk[f * bc + b].flags |= ED_KF_DIRTY;
            } else {
                nk[f * bc + b] = an_ident_key(f);
            }
        }
    }
    free(c->keys);
    c->keys = nk;

    /* Resize layer key buffers if present. */
    for (uint32_t li = 0; li < c->layer_count && li < ED_MAX_LAYERS; ++li) {
        if (!c->layers[li].keys) continue;
        EdKeyTrks *lk = (EdKeyTrks *)calloc((size_t)new_frames * bc, sizeof(EdKeyTrks));
        if (lk) {
            if (copy_f > 0u) memcpy(lk, c->layers[li].keys, (size_t)copy_f * bc * sizeof(EdKeyTrks));
            for (uint32_t f = copy_f; f < new_frames; ++f) {
                for (uint32_t b = 0; b < bc; ++b) lk[f * bc + b] = an_ident_key(f);
            }
            free(c->layers[li].keys);
            c->layers[li].keys = lk;
        }
    }

    /* Resize orig_m34 (invalidate passthrough on newly added frames via ED_KF_DIRTY). */
    if (c->orig_m34) {
        float *no = (float *)calloc((size_t)new_frames * bc * 12u, sizeof(float));
        if (no) {
            if (copy_f > 0u) memcpy(no, c->orig_m34, (size_t)copy_f * bc * 12u * sizeof(float));
            free(c->orig_m34);
            c->orig_m34 = no;
        }
    }
    free(c->baked_f16);
    c->baked_f16 = (uint16_t *)calloc((size_t)new_frames * bc * 12u, sizeof(uint16_t));
    c->frames = new_frames;
    if (c->preview_f1 >= new_frames) c->preview_f1 = new_frames - 1u;
    if (c->preview_f0 >= new_frames) c->preview_f0 = 0u;
    if (g_ws.frame_f >= (float)new_frames) g_ws.frame_f = (float)(new_frames - 1u);
    return true;
}

static void an_apply_wiggle(EdPoseSample *pose, double now_s) {
    if (!g_ws.wiggle_on || g_ws.lens != ED_LENS_WEIGHT) return;
    if (g_ws.active_bone < 0 || (uint32_t)g_ws.active_bone >= g_ws.rig.bone_count) return;
    uint32_t ab = (uint32_t)g_ws.active_bone;
    float ang = sinf((float)(now_s * 2.0 * M_PI * (double)g_ws.wiggle_hz))
              * (g_ws.wiggle_amp_deg * ((float)M_PI / 180.0f));
    float dq[4];
    an_quat_axis_angle(g_ws.wiggle_axis, ang, dq);
    float nq[4];
    an_quat_mul(pose->local[ab].q, dq, nq);
    memcpy(pose->local[ab].q, nq, sizeof(nq));

    /* Propagate FK down descendants in topological order. */
    uint32_t affected = (1u << ab);
    for (uint32_t ti = 0; ti < g_ws.rig.bone_count; ++ti) {
        uint32_t b = g_ws.rig.topo[ti];
        if (b >= g_ws.rig.bone_count) continue;
        int16_t p = g_ws.rig.bones[b].parent;
        if (b != ab && (p < 0 || !(affected & (1u << (uint32_t)p)))) continue;
        affected |= (1u << b);
        EdMat34 dmat, bd;
        ed_rig_mat34_compose(&pose->local[b], &dmat);
        an_mat34_mul(&g_ws.rig.bones[b].bind_local, &dmat, &bd);
        if (p >= 0 && (uint32_t)p < g_ws.rig.bone_count) {
            an_mat34_mul(&pose->model[p], &bd, &pose->model[b]);
        } else {
            pose->model[b] = bd;
        }
        an_mat34_mul(&pose->model[b], &g_ws.rig.bones[b].inv_bind, &pose->skin[b]);
    }
}

static void an_eval_current_pose(double now_s) {
    if (!g_ws.rig_loaded) return;
    g_ws.prev_pose = g_ws.cur_pose;
    const EdClip *c = an_clip();
    if (g_ws.lens == ED_LENS_BIND || !c || c->frames == 0u) {
        memset(&g_ws.cur_pose, 0, sizeof(g_ws.cur_pose));
        g_ws.cur_pose.bone_count = g_ws.rig.bone_count;
        for (uint32_t b = 0; b < g_ws.rig.bone_count; ++b) {
            g_ws.cur_pose.local[b] = an_ident_key(0);
            g_ws.cur_pose.model[b] = g_ws.rig.bones[b].bind_model;
            g_ws.cur_pose.skin[b]  = (EdMat34){{ 1,0,0,0, 0,1,0,0, 0,0,1,0 }};
        }
        ed_anim_overlay_set_pose_override(&g_ws.cur_pose);
        return;
    }
    if (g_ws.time_view == AN_VIEW_BLEND2D && g_blendspace_inited &&
        g_blendspace.preview_enabled &&
        ed_blendspace_eval_pose(&g_blendspace, &g_ws.rig, &g_ws.cur_pose)) {
        g_ws.cur_pose.bone_count = g_ws.rig.bone_count;
        if (g_ws.wiggle_on && g_ws.lens == ED_LENS_WEIGHT) {
            an_apply_wiggle(&g_ws.cur_pose, now_s);
        }
        ed_anim_overlay_set_pose_override(&g_ws.cur_pose);
        return;
    }
    ed_rig_eval_pose_at(&g_ws.rig, g_ws.clip_idx, g_ws.frame_f, &g_ws.cur_pose);
    g_ws.cur_pose.bone_count = g_ws.rig.bone_count;
    if (g_ws.wiggle_on && g_ws.lens == ED_LENS_WEIGHT) {
        an_apply_wiggle(&g_ws.cur_pose, now_s);
        ed_anim_overlay_set_pose_override(&g_ws.cur_pose);
    } else {
        ed_anim_overlay_set_pose_override(NULL);
    }
}

static void an_seed_weight_preview_ring(void) {
    if (!g_ws.rig_loaded || !g_ws.rig.weld || g_ws.rig.weld->w_count == 0u) return;
    uint32_t ab = (g_ws.active_bone >= 0 && (uint32_t)g_ws.active_bone < g_ws.rig.bone_count)
                      ? (uint32_t)g_ws.active_bone : 0u;
    const EdBone *bn = &g_ws.rig.bones[ab];
    float mid[4] = {
        0.5f * (bn->head[0] + bn->tail[0]),
        0.5f * (bn->head[1] + bn->tail[1]),
        0.5f * (bn->head[2] + bn->tail[2]),
        1.0f
    };
    const EdWeldGraph *w = g_ws.rig.weld;
    uint32_t best = 0u;
    float best_d2 = FLT_MAX;
    for (uint32_t i = 0; i < w->w_count; ++i) {
        const float *p = &w->pos4[i * 4u];
        float dx = p[0]-mid[0], dy = p[1]-mid[1], dz = p[2]-mid[2];
        float d2 = dx*dx + dy*dy + dz*dz;
        if (d2 < best_d2) { best_d2 = d2; best = i; }
    }
    float bp[4] = { w->pos4[best*4+0], w->pos4[best*4+1], w->pos4[best*4+2], 1.0f };
    float pm[4];
    an_mat34_pt(&g_ws.cur_pose.skin[ab], bp, pm);
    an_model_to_world(pm, g_ws.brush_hit_w);
    float mbp[4] = { -bp[0], bp[1], bp[2], 1.0f };
    int16_t mb = bn->mirror;
    uint32_t mu = (mb >= 0 && (uint32_t)mb < g_ws.rig.bone_count) ? (uint32_t)mb : ab;
    float mpm[4];
    an_mat34_pt(&g_ws.cur_pose.skin[mu], mbp, mpm);
    an_model_to_world(mpm, g_ws.brush_mir_w);
    g_ws.brush_has_hit = true;
}

static void an_flush_tier1_scrub(EdHostBridge *host) {
    if (!g_ws.tier1_dirty || !g_ws.live_scrub || !g_ws.rig_loaded) return;
    if (!host || !host->horde_hot_patch_bat) { g_ws.tier1_dirty = false; return; }
    EdClip *c = an_clip();
    if (!c || g_ws.rig.bone_count != g_ws.orig_bone_count ||
        c->frames != g_ws.orig_clip_frames[g_ws.clip_idx]) {
        return; /* Requires Tier-2 Cmd+B full swap. */
    }
    ed_rig_eval_clip(&g_ws.rig, g_ws.clip_idx);
    if (c->baked_f16) {
        uint32_t mat_cnt = c->frames * g_ws.rig.bone_count;
        (void)host->horde_hot_patch_bat(host->user, g_ws.rig.arch, g_ws.clip_idx,
                                        c->baked_f16, mat_cnt);
    }
    g_ws.tier1_dirty = false;
}

/* -------------------------------------------------------------------------- */
/* 5. Keyframe & Pose Actions                                                 */
/* -------------------------------------------------------------------------- */

static void an_insert_key_selected(EdKeyKind kind) {
    EdClip *c = an_clip();
    if (!c || !c->keys || c->frames == 0u) return;
    uint32_t f = an_cur_frame();
    uint32_t mask = g_ws.sel_mask;
    if (mask == 0u && g_ws.active_bone >= 0) mask = (1u << (uint32_t)g_ws.active_bone);
    if (mask == 0u) mask = (g_ws.rig.bone_count >= 28u) ? 0x0FFFFFFFu : ((1u << g_ws.rig.bone_count) - 1u);

    uint32_t bn = 0u;
    EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
    EdPoseSample ps;
    ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, f, &ps);
    uint32_t cnt = 0u;
    for (uint32_t b = 0; b < g_ws.rig.bone_count; ++b) {
        if (!(mask & (1u << b))) continue;
        EdKeyTrks k = ps.local[b];
        k.flags |= (ED_KF_SPARSE | ED_KF_DIRTY | ED_KF_SEL);
        k.tick = (int32_t)f * ED_ANIM_TPF;
        ed_rig_set_key(&g_ws.rig, g_ws.clip_idx, f, b, &k, kind);
        ++cnt;
    }
    an_mark_clip_dirty(g_ws.clip_idx);
    an_push_clip_undo("Insert Key", g_ws.clip_idx, before, bn, 0ull);
    free(before);
    if (cnt > 0u) ed_ui_toast(ED_TOAST_INFO, "Keyed %u bone%s @ F%u", cnt, cnt == 1u ? "" : "s", f);
}

static void an_delete_selected_keys(void) {
    EdClip *c = an_clip();
    if (!c || !c->keys) return;
    uint32_t bc = g_ws.rig.bone_count;
    uint32_t bn = 0u;
    EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
    uint32_t removed = 0u;
    for (uint32_t f = 0; f < c->frames; ++f) {
        for (uint32_t b = 0; b < bc; ++b) {
            EdKeyTrks *k = &c->keys[f * bc + b];
            if ((k->flags & ED_KF_SEL) && !(k->flags & ED_KF_LOCK)) {
                ed_rig_delete_key(&g_ws.rig, g_ws.clip_idx, f, b);
                k->flags &= (uint8_t)~(ED_KF_SEL | ED_KF_SPARSE);
                ++removed;
            }
        }
    }
    if (removed == 0u && g_ws.active_bone >= 0) {
        uint32_t f = an_cur_frame();
        ed_rig_delete_key(&g_ws.rig, g_ws.clip_idx, f, (uint32_t)g_ws.active_bone);
        removed = 1u;
    }
    if (removed > 0u) {
        an_mark_clip_dirty(g_ws.clip_idx);
        an_push_clip_undo("Delete Keys", g_ws.clip_idx, before, bn, 0ull);
    }
    free(before);
}

static void an_copy_keys_or_pose(void) {
    EdClip *c = an_clip();
    if (!c || !c->keys) return;
    uint32_t bc = g_ws.rig.bone_count;
    uint32_t cur_f = an_cur_frame();

    /* Copy selected dope-sheet keys if any; always also store pose clipboard. */
    g_ws.key_clip_count = 0u;
    int32_t min_f = INT32_MAX;
    for (uint32_t f = 0; f < c->frames; ++f) {
        for (uint32_t b = 0; b < bc; ++b) {
            if (c->keys[f * bc + b].flags & ED_KF_SEL) {
                if ((int32_t)f < min_f) min_f = (int32_t)f;
            }
        }
    }
    if (min_f != INT32_MAX) {
        for (uint32_t f = 0; f < c->frames && g_ws.key_clip_count < AN_MAX_KEY_CLIP; ++f) {
            for (uint32_t b = 0; b < bc && g_ws.key_clip_count < AN_MAX_KEY_CLIP; ++b) {
                const EdKeyTrks *k = &c->keys[f * bc + b];
                if (k->flags & ED_KF_SEL) {
                    g_ws.key_clip[g_ws.key_clip_count++] = (AnCopiedKey){
                        (int32_t)f - min_f, b, *k
                    };
                }
            }
        }
    }
    uint32_t mask = g_ws.sel_mask ? g_ws.sel_mask : 0x0FFFFFFFu;
    ed_rig_copy_pose(&g_ws.rig, g_ws.clip_idx, cur_f, mask, &g_ws.pose_clip);
    g_ws.has_pose_clip = true;
    ed_ui_toast(ED_TOAST_INFO, g_ws.key_clip_count > 1u
                                   ? "Copied %u keys" : "Copied pose @ F%u",
                g_ws.key_clip_count > 1u ? g_ws.key_clip_count : cur_f);
}

static void an_paste_keys_or_pose(bool flipped) {
    EdClip *c = an_clip();
    if (!c || !c->keys) return;
    uint32_t cur_f = an_cur_frame();
    uint32_t bn = 0u;
    EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);

    if (g_ws.key_clip_count > 1u && !flipped) {
        for (uint32_t i = 0; i < g_ws.key_clip_count; ++i) {
            int32_t tf = (int32_t)cur_f + g_ws.key_clip[i].rel_frame;
            if (tf < 0 || (uint32_t)tf >= c->frames) continue;
            uint32_t b = g_ws.key_clip[i].bone;
            if (b >= g_ws.rig.bone_count) continue;
            EdKeyTrks k = g_ws.key_clip[i].key;
            k.tick = tf * ED_ANIM_TPF;
            k.flags |= (ED_KF_SPARSE | ED_KF_DIRTY | ED_KF_SEL);
            ed_rig_set_key(&g_ws.rig, g_ws.clip_idx, (uint32_t)tf, b, &k, (EdKeyKind)k.kind);
        }
        an_mark_clip_dirty(g_ws.clip_idx);
        an_push_clip_undo("Paste Keys", g_ws.clip_idx, before, bn, 0ull);
        ed_ui_toast(ED_TOAST_OK, "Pasted %u keys @ F%u", g_ws.key_clip_count, cur_f);
    } else if (g_ws.has_pose_clip) {
        ed_rig_paste_pose(&g_ws.rig, g_ws.clip_idx, cur_f, &g_ws.pose_clip, flipped);
        an_mark_clip_dirty(g_ws.clip_idx);
        an_push_clip_undo(flipped ? "Paste Flipped" : "Paste Pose", g_ws.clip_idx, before, bn, 0ull);
        ed_ui_toast(ED_TOAST_OK, flipped ? "Pasted flipped @ F%u" : "Pasted pose @ F%u", cur_f);
    }
    free(before);
}

static void an_mirror_current_pose(void) {
    EdClip *c = an_clip();
    if (!c) return;
    uint32_t f = an_cur_frame();
    uint32_t bn = 0u;
    EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
    EdPoseSample tmp;
    uint32_t mask = g_ws.sel_mask ? g_ws.sel_mask : 0x0FFFFFFFu;
    ed_rig_copy_pose(&g_ws.rig, g_ws.clip_idx, f, mask, &tmp);
    ed_rig_paste_pose(&g_ws.rig, g_ws.clip_idx, f, &tmp, true);
    an_mark_clip_dirty(g_ws.clip_idx);
    an_push_clip_undo("Mirror Pose", g_ws.clip_idx, before, bn, 0ull);
    free(before);
    ed_ui_toast(ED_TOAST_OK, "Mirrored pose @ F%u", f);
}

static void an_toggle_pin_active(void) {
    EdClip *c = an_clip();
    if (!c || g_ws.active_bone < 0) return;
    uint32_t b = (uint32_t)g_ws.active_bone;
    uint32_t f = an_cur_frame();
    int pi = an_find_pin(c, b, f);
    if (pi >= 0) {
        ed_ik_remove_pin(&g_ws.rig, g_ws.clip_idx, (uint32_t)pi);
        ed_ui_toast(ED_TOAST_INFO, "Unpinned %s", g_ws.rig.bones[b].name);
    } else {
        EdPinSpan ps;
        memset(&ps, 0, sizeof(ps));
        bool use_tail = (g_ws.rig.bones[b].role == ED_ROLE_FOOT) &&
                        (strstr(g_ws.rig.bones[b].name, "tibia") != NULL);
        const float *anc = use_tail ? g_ws.rig.bones[b].tail : g_ws.rig.bones[b].head;
        an_mat34_pt(&g_ws.cur_pose.skin[b], anc, ps.pos_w);
        ps.pos_w[3] = 0.0f; /* sole_off */
        an_mat34_to_quat(&g_ws.cur_pose.model[b], ps.rot_w);
        memcpy(ps.treadmill_vel, c->treadmill_vel, sizeof(ps.treadmill_vel));
        ps.f_start = (uint16_t)f;
        uint32_t fe = f + 6u;
        if (fe >= c->frames) fe = c->frames - 1u;
        ps.f_end = (uint16_t)fe;
        ps.bone = (uint8_t)b;
        ps.chain_len = 2u;
        ps.flags = ED_PIN_POS | ED_PIN_GROUND_Y | ED_PIN_ACTIVE | (use_tail ? ED_PIN_USE_TAIL : 0u);
        if (ed_ik_add_pin(&g_ws.rig, g_ws.clip_idx, &ps) >= 0) {
            ed_ui_toast(ED_TOAST_OK, "Pinned %s [F%u..%u]", g_ws.rig.bones[b].name, ps.f_start, ps.f_end);
        }
    }
    an_mark_clip_dirty(g_ws.clip_idx);
}

static void an_jump_key(int dir) {
    const EdClip *c = an_clip();
    if (!c || !c->keys || c->frames < 2u) return;
    int32_t fc = (int32_t)c->frames;
    int32_t cur = (int32_t)an_cur_frame();
    uint32_t bc = g_ws.rig.bone_count;
    for (int32_t step = 1; step < fc; ++step) {
        int32_t f = ((cur + dir * step) % fc + fc) % fc;
        for (uint32_t b = 0; b < bc; ++b) {
            if (g_ws.sel_mask && !(g_ws.sel_mask & (1u << b))) continue;
            if (c->keys[(uint32_t)f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY)) {
                g_ws.frame_f = (float)f;
                return;
            }
        }
    }
    g_ws.frame_f = (float)(((cur + dir) % fc + fc) % fc);
}

static void an_apply_ease_preset(EdEase ease) {
    EdClip *c = an_clip();
    if (!c || !c->keys) return;
    uint32_t bc = g_ws.rig.bone_count;
    float cp[4];
    ed_rig_ease_preset_cp(ease, cp);
    uint32_t bn = 0u;
    EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
    uint32_t n = 0u;
    for (uint32_t f = 0; f < c->frames; ++f) {
        for (uint32_t b = 0; b < bc; ++b) {
            EdKeyTrks *k = &c->keys[f * bc + b];
            if (k->flags & ED_KF_SEL) {
                k->ease = (uint8_t)ease;
                memcpy(k->ease_cp, cp, sizeof(cp));
                if (ease == ED_EASE_STEP) k->interp = ED_INTERP_STEP;
                else if (k->interp == ED_INTERP_STEP) k->interp = ED_INTERP_SQUAD;
                k->flags |= ED_KF_DIRTY;
                ++n;
            }
        }
    }
    if (n == 0u && g_ws.active_bone >= 0) {
        uint32_t f = an_cur_frame();
        EdKeyTrks *k = &c->keys[f * bc + (uint32_t)g_ws.active_bone];
        k->ease = (uint8_t)ease;
        memcpy(k->ease_cp, cp, sizeof(cp));
        if (ease == ED_EASE_STEP) k->interp = ED_INTERP_STEP;
        else if (k->interp == ED_INTERP_STEP) k->interp = ED_INTERP_SQUAD;
        k->flags |= (ED_KF_DIRTY | ED_KF_SPARSE);
        n = 1u;
    }
    if (n > 0u) {
        an_mark_clip_dirty(g_ws.clip_idx);
        an_push_clip_undo("Ease Preset", g_ws.clip_idx, before, bn, 0ull);
    }
    free(before);
}

static void an_find_bracket_frames(const EdClip *c, uint32_t cur_f,
                                   uint32_t *out_a, uint32_t *out_b) {
    uint32_t fc = c->frames;
    uint32_t bc = g_ws.rig.bone_count;
    uint32_t fa = (cur_f > 0u) ? (cur_f - 1u) : 0u;
    uint32_t fb = (cur_f + 1u < fc) ? (cur_f + 1u) : (fc - 1u);
    if (c->keys) {
        for (int32_t f = (int32_t)cur_f - 1; f >= 0; --f) {
            bool hit = false;
            for (uint32_t b = 0; b < bc; ++b) {
                if (g_ws.sel_mask && !(g_ws.sel_mask & (1u << b))) continue;
                if (c->keys[(uint32_t)f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY)) {
                    hit = true; break;
                }
            }
            if (hit) { fa = (uint32_t)f; break; }
        }
        for (uint32_t f = cur_f + 1u; f < fc; ++f) {
            bool hit = false;
            for (uint32_t b = 0; b < bc; ++b) {
                if (g_ws.sel_mask && !(g_ws.sel_mask & (1u << b))) continue;
                if (c->keys[f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY)) {
                    hit = true; break;
                }
            }
            if (hit) { fb = f; break; }
        }
    }
    *out_a = fa;
    *out_b = fb;
}

static void an_scale_selected_keys(float factor) {
    EdClip *c = an_clip();
    if (!c || !c->keys || c->frames < 2u || fabsf(factor - 1.0f) < 0.01f) return;
    uint32_t bc = g_ws.rig.bone_count;
    uint32_t bn = 0u;
    EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
    if (!before) return;
    float piv = (float)an_cur_frame();

    /* Clear selected sparse flags first, then write at scaled frame. */
    for (uint32_t f = 0; f < c->frames; ++f) {
        for (uint32_t b = 0; b < bc; ++b) {
            if (before[f * bc + b].flags & ED_KF_SEL) {
                c->keys[f * bc + b].flags &= (uint8_t)~(ED_KF_SEL | ED_KF_SPARSE);
            }
        }
    }
    for (uint32_t f = 0; f < c->frames; ++f) {
        for (uint32_t b = 0; b < bc; ++b) {
            const EdKeyTrks *sk = &before[f * bc + b];
            if (!(sk->flags & ED_KF_SEL)) continue;
            int32_t nf = an_clampi((int32_t)lrintf(piv + ((float)f - piv) * factor),
                                   0, (int32_t)c->frames - 1);
            EdKeyTrks nk = *sk;
            nk.tick = nf * ED_ANIM_TPF;
            nk.flags |= (ED_KF_SPARSE | ED_KF_DIRTY | ED_KF_SEL);
            c->keys[(uint32_t)nf * bc + b] = nk;
        }
    }
    an_mark_clip_dirty(g_ws.clip_idx);
    an_push_clip_undo("Scale Keys", g_ws.clip_idx, before, bn, 0ull);
    free(before);
}

/* -------------------------------------------------------------------------- */
/* 6. Lifecycle, Open Arch, Save & 1-Click Bake + Hot-Reload                  */
/* -------------------------------------------------------------------------- */

static void an_select_default_bone(void) {
    if (!g_ws.rig_loaded || g_ws.rig.bone_count == 0u) {
        g_ws.active_bone = -1;
        g_ws.sel_mask = 0u;
        return;
    }
    int32_t pick = (g_ws.rig.bone_count > 1u) ? 1 : 0;
    for (uint32_t b = 0; b < g_ws.rig.bone_count; ++b) {
        if (strcmp(g_ws.rig.bones[b].name, "f_upper.L") == 0 ||
            strcmp(g_ws.rig.bones[b].name, "upperarm.L") == 0) {
            pick = (int32_t)b;
            break;
        }
    }
    g_ws.active_bone = pick;
    g_ws.sel_mask = (1u << (uint32_t)pick);
    g_ws.brush.active_bone = (uint8_t)pick;
    /* Enable motion arc on a foot/limb + active bone for crisp immediate read. */
    uint32_t am = (1u << (uint32_t)pick);
    for (uint32_t b = 0; b < g_ws.rig.bone_count; ++b) {
        if (g_ws.rig.bones[b].role == ED_ROLE_FOOT) {
            am |= (1u << b);
            break;
        }
    }
    g_ws.arc.bone_mask = am;
}

bool ed_ws_anim_open_arch(EdHostBridge *host, uint32_t arch) {
    if (arch >= ED_MAX_ARCHES) return false;
    if (host) g_ws.last_host = host;
    const char *assets = (host && host->assets_dir) ? host->assets_dir : "assets";

    if (g_ws.brush_stroking) {
        ed_skin_stroke_free(&g_ws.stroke);
        g_ws.brush_stroking = false;
    }
    if (g_sculpt_inited && g_sculpt.stroking && g_ws.rig_loaded) {
        ed_sculpt_stroke_cancel(&g_sculpt, &g_ws.rig);
    }
    if (g_ws.rig_loaded) {
        ed_rig_free(&g_ws.rig);
        g_ws.rig_loaded = false;
    }
    memset(&g_ws.rig, 0, sizeof(g_ws.rig));
    g_ws.load_err[0] = '\0';
    g_ws.arch = arch;

    bool rig_ok = false;
    if (ed_core_in_app_bundle()) {
        char ov_assets[1024];
        ed_core_resolve_read_path(assets, ov_assets, sizeof(ov_assets));
        if (strcmp(ov_assets, assets) != 0) {
            rig_ok = ed_rig_load_arch(ov_assets, arch, &g_ws.rig, g_ws.load_err, sizeof(g_ws.load_err));
            if (!rig_ok) {
                memset(&g_ws.rig, 0, sizeof(g_ws.rig));
                g_ws.load_err[0] = '\0';
            }
        }
    }
    if (!rig_ok && !ed_rig_load_arch(assets, arch, &g_ws.rig, g_ws.load_err, sizeof(g_ws.load_err))) {
        ed_anim_overlay_set_pose_override(NULL);
        return false;
    }
    g_ws.rig_loaded = true;
    if (g_ws.rig.collection_vis_mask == 0u) g_ws.rig.collection_vis_mask = 0xFFu;
    if (!g_ws.rig.weld) (void)ed_skin_build_weld(&g_ws.rig);
    if (g_ws.rig.chain_count == 0u) (void)ed_ik_auto_detect_chains(&g_ws.rig);
    ed_rig_auto_mirror_pairs(&g_ws.rig);

    g_ws.orig_bone_count = g_ws.rig.bone_count;
    for (uint32_t ci = 0; ci < BCR_CLIP_COUNT; ++ci) {
        g_ws.orig_clip_frames[ci] = g_ws.rig.clips[ci].frames;
        if (g_ws.rig.clips[ci].layer_count == 0u) {
            g_ws.rig.clips[ci].layer_count = 1u;
            snprintf(g_ws.rig.clips[ci].layers[0].name,
                     sizeof(g_ws.rig.clips[ci].layers[0].name), "Base");
            g_ws.rig.clips[ci].layers[0].bone_mask = 0x0FFFFFFFu;
            g_ws.rig.clips[ci].layers[0].weight = 1.0f;
            g_ws.rig.clips[ci].layers[0].kind = ED_LAYER_KIND_BASE;
        }
    }

    /* Default to `run` clip if populated, else `idle`. */
    g_ws.clip_idx = (g_ws.rig.clips[ED_RIG_CLIP_RUN].frames > 0u)
                        ? ED_RIG_CLIP_RUN : ED_RIG_CLIP_IDLE;
    g_ws.frame_f = (g_ws.rig.clips[g_ws.clip_idx].frames > 4u)
                       ? (float)(g_ws.rig.clips[g_ws.clip_idx].frames / 4u) : 0.0f;
    g_ws.interval_f0 = 0;
    g_ws.interval_f1 = (g_ws.rig.clips[g_ws.clip_idx].frames > 1u)
                           ? (int32_t)g_ws.rig.clips[g_ws.clip_idx].frames - 1 : 0;

    g_ws.gait.plan = ed_proc_detect_body_plan(&g_ws.rig);
    g_ws.gait.clip_idx = (uint8_t)g_ws.clip_idx;
    g_ws.has_prev_run_q = false;
    g_ws.audit_dirty = true;
    g_ws.brush_has_hit = false;

    an_select_default_bone();
    an_run_verify();
    g_ws.max_rot_step_deg = ed_rig_max_rot_step_deg(&g_ws.rig, g_ws.clip_idx,
                                                    &g_ws.max_rot_bone,
                                                    &g_ws.max_rot_frame);
    if (g_anim_tools_inited) {
        ed_anim_tools_sync_rig(&g_anim_tools, &g_ws.rig, host ? host->assets_dir : NULL);
    }
    if (g_anim_compare_inited) {
        ed_anim_compare_invalidate(&g_anim_compare);
    }
    if (g_sculpt_inited) {
        ed_sculpt_clear_undo(&g_sculpt);
        (void)ed_sculpt_capture_baseline(&g_sculpt, &g_ws.rig, true);
    }
    if (g_blendspace_inited) {
        ed_blendspace_seed_from_rig(&g_blendspace, &g_ws.rig);
    }
    an_eval_current_pose(0.0);
    if (g_ws.lens == ED_LENS_WEIGHT) an_seed_weight_preview_ring();
    return true;
}

void ed_ws_anim_init(EdHostBridge *host) {
    if (g_ws.inited) ed_ws_anim_shutdown();
    memset(&g_ws, 0, sizeof(g_ws));
    g_ws.inited = true;
    g_ws.last_host = host;
    g_ws.lens = ED_LENS_POSE;
    g_ws.active_bone = -1;
    g_ws.hover_bone = -1;
    g_ws.bind_preserve_deform = true;
    g_ws.hero_pos[3] = 1.0f;
    g_ws.auto_key = true;
    g_ws.live_scrub = true;
    g_ws.prop_radius_f = 4;
    g_ws.interval_falloff = ED_FALLOFF_BELL;
    g_ws.time_view = AN_VIEW_DOPE;
    g_ws.chan_vis[0] = g_ws.chan_vis[1] = g_ws.chan_vis[2] = true;
    g_ws.timing_drag_cp = -1;
    g_ws.curve_sel_frame = -1;
    g_ws.arc_drag_frame = -1;
    g_ws.key_scale_factor = 1.0f;
    g_ws.pose_blend = 1.0f;
    snprintf(g_ws.pose_name_buf, sizeof(g_ws.pose_name_buf), "Pose 1");

    g_ws.autoskin = (EdAutoSkinCfg){
        .geodesic = true, .soft_visibility = true,
        .lock_parts = false, .rigid_islands = false,
        .smooth_passes = 2, .smooth_lambda = 0.45f,
        .prune_eps = ED_WEIGHT_ZERO_EPS,
    };
    g_ws.brush = (EdSkinBrushCfg){
        .mode = ED_SBRUSH_ADD,
        .mirror_x = true,
        .auto_normalize = true,
        .respect_locked = true,
        .front_faces_only = true,
        .active_bone = 0u,
        .radius_m = 0.14f,
        .strength = 0.55f,
        .target_weight = 1.0f,
        .falloff = 0.45f,
    };
    g_ws.heatmap_opacity = 0.94f;
    g_ws.hm_contours = true;
    g_ws.hm_warn_drop5 = true;
    g_ws.wiggle_amp_deg = 26.0f;
    g_ws.wiggle_hz = 1.4f;
    g_ws.wiggle_axis = 0;

    g_ws.gait = (EdGaitCfg){
        .plan = ED_PLAN_QUAD, .style = ED_GAIT_DEFAULT,
        .clip_idx = ED_RIG_CLIP_RUN, .in_place = 1u,
        .frames = 24u, .fps = 24.0f,
        .stride_m = 0.55f, .lift_m = 0.14f, .speed_mps = 4.5f,
        .body_bob_m = 0.04f, .spine_sway_rad = 0.08f,
    };
    g_ws.loop_blend_f = 4;
    g_ws.push_factor = 1.25f;

    g_ws.ov_flags = ED_OVF_XRAY_GHOST;
    g_ws.bone_alpha = 0.88f;
    g_ws.arc = (EdArcCfg){
        .bone_mask = 0u, .space = ED_ARC_SPACE_WORLD,
        .enabled = true, .global_speed_scale = false,
        .show_ticks = true, .width_pt = 2.25f,
        .global_max_mps = 6.0f, .range_before = 0, .range_after = 0,
    };
    g_ws.onion = (EdOnionCfg){
        .mode = ED_ONION_FRAMES,
        .past_count = 2u, .future_count = 2u, .step_frames = 3u,
        .treadmill_unroll = false,
        .alpha = 0.34f, .fresnel_pow = 2.2f,
    };

    ed_anim_tools_init(&g_anim_tools);
    g_anim_tools_inited = true;
    ed_anim_compare_init(&g_anim_compare);
    g_anim_compare_inited = true;
    ed_rig_tpl_state_init(&g_rig_tpl);
    g_rig_tpl_inited = true;
    g_tools_sub_tab = 0;
    ed_vpaint_init(&g_vpaint);
    g_vpaint_inited = true;
    ed_sculpt_init(&g_sculpt);
    g_sculpt_inited = true;
    ed_graph_init(&g_anim_graph);
    g_anim_graph_inited = true;
    g_anim_prev_clip    = ED_GRAPH_ID_NONE;
    g_anim_xfade_t      = 0.0f;
    g_anim_xfade_active = false;
    ed_undo_register_domain(ED_DOM_RIG, an_undo_apply, NULL);
}

void ed_ws_anim_shutdown(void) {
    if (g_anim_tools_inited) {
        ed_anim_tools_shutdown(&g_anim_tools);
        g_anim_tools_inited = false;
    }
    g_anim_compare_inited = false;
    g_rig_tpl_inited = false;
    g_tools_sub_tab = 0;
    if (g_vpaint_inited) {
        ed_vpaint_shutdown(&g_vpaint);
        g_vpaint_inited = false;
    }
    if (g_sculpt_inited) {
        ed_sculpt_shutdown(&g_sculpt);
        g_sculpt_inited = false;
    }
    if (g_blendspace_inited) {
        ed_blendspace_shutdown(&g_blendspace);
        g_blendspace_inited = false;
    }
    free(g_at_before);
    g_at_before = NULL;
    g_at_before_n = 0u;
    ed_anim_overlay_set_pose_override(NULL);
    ed_anim_overlay_set_arc_hover(-1, -1);
    ed_skin_stroke_free(&g_ws.stroke);
    free(g_ws.dope_snap_keys);
    free(g_ws.tween_before);
    free(g_ws.gizmo_before);
    free(g_ws.arc_before);
    an_free_takes();
    if (g_ws.rig_loaded) {
        ed_rig_free(&g_ws.rig);
    }
    memset(&g_ws, 0, sizeof(g_ws));
}

void ed_ws_anim_enter(EdWsCtx *ctx) {
    g_ws.active = true;
    if (ctx && ctx->dock) {
        ctx->dock->has_bottom = true;
        ctx->dock->bottom_open = true;
        if (ctx->dock->bottom_h < 210.0f) ctx->dock->bottom_h = 228.0f;
        if (ctx->dock->left_w < 228.0f) ctx->dock->left_w = 240.0f;
        if (ctx->dock->right_w < 260.0f) ctx->dock->right_w = 276.0f;
    }
    if (!g_ws.rig_loaded && ctx && ctx->host) {
        (void)ed_ws_anim_open_arch(ctx->host, g_ws.arch);
    }
    if (g_ws.rig_loaded && ctx && ctx->cam) {
        float bmin[4], bmax[4];
        an_model_to_world(g_ws.rig.bounds_min, bmin);
        an_model_to_world(g_ws.rig.bounds_max, bmax);
        if (bmax[1] - bmin[1] < 0.2f) {
            bmin[0] = -0.8f; bmin[1] = 0.0f; bmin[2] = -0.8f;
            bmax[0] =  0.8f; bmax[1] = 1.4f; bmax[2] =  0.8f;
        }
        ed_gizmo_cam_focus_aabb(ctx->cam, bmin, bmax);
    }
}

void ed_ws_anim_leave(EdWsCtx *ctx) {
    (void)ctx;
    if (g_ws.brush_stroking) {
        ed_skin_brush_end(&g_ws.rig, &g_ws.stroke);
        an_push_weight_undo("Weight Paint", &g_ws.stroke);
        ed_skin_stroke_free(&g_ws.stroke);
        g_ws.brush_stroking = false;
    }
    if (g_sculpt_inited && g_sculpt.stroking && g_ws.rig_loaded) {
        if (ed_sculpt_stroke_end(&g_sculpt, &g_ws.rig)) g_ws.rig.mesh_dirty_mask |= 1u;
    }
    g_ws.playing = false;
    g_ws.active = false;
    ed_anim_overlay_set_pose_override(NULL);
    ed_anim_overlay_set_arc_hover(-1, -1);
}

void ed_ws_anim_set_lens(EdRigLens lens) {
    if (g_ws.brush_stroking && lens != ED_LENS_WEIGHT) {
        ed_skin_brush_end(&g_ws.rig, &g_ws.stroke);
        an_push_weight_undo("Weight Paint", &g_ws.stroke);
        ed_skin_stroke_free(&g_ws.stroke);
        g_ws.brush_stroking = false;
    }
    if (lens == ED_LENS_WEIGHT && g_sculpt_inited && g_sculpt.stroking && g_ws.rig_loaded) {
        if (ed_sculpt_stroke_end(&g_sculpt, &g_ws.rig)) g_ws.rig.mesh_dirty_mask |= 1u;
    }
    g_ws.lens = lens; /* Selection intentionally preserved! */
    g_ws.right_tab = 0;
    if (lens == ED_LENS_WEIGHT && g_ws.rig_loaded) {
        if (g_ws.active_bone < 0) an_select_default_bone();
        g_ws.brush.active_bone = (uint8_t)an_clampi(g_ws.active_bone, 0,
                                                    (int32_t)g_ws.rig.bone_count - 1);
        if (!g_ws.brush_has_hit) an_seed_weight_preview_ring();
        g_ws.audit_dirty = true;
    }
}

void ed_ws_anim_set_curves_open(bool open) {
    g_ws.time_view = open ? AN_VIEW_SPLIT : AN_VIEW_DOPE;
}

static void an_ensure_blendspace(void) {
    if (!g_blendspace_inited) {
        ed_blendspace_init(&g_blendspace);
        g_blendspace_inited = true;
    }
    if (g_ws.rig_loaded &&
        (g_blendspace.seeded_arch != g_ws.rig.arch ||
         g_blendspace.seeded_bones != g_ws.rig.bone_count)) {
        ed_blendspace_seed_from_rig(&g_blendspace, &g_ws.rig);
    }
}

static uint8_t *an_pack_take_undo(uint32_t slot, const AnScratchTake *tk, uint32_t *out_len) {
    AnUndoTakeHdr hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.arch = g_ws.rig.arch;
    hdr.slot = slot;
    size_t kbytes = 0u;
    if (tk && tk->used && tk->keys && tk->frames > 0u && tk->bone_count > 0u) {
        hdr.used = 1u;
        hdr.frames = tk->frames;
        hdr.bone_count = tk->bone_count;
        hdr.fps = tk->fps;
        hdr.loop = tk->loop;
        snprintf(hdr.name, sizeof(hdr.name), "%s", tk->name);
        kbytes = (size_t)tk->frames * tk->bone_count * sizeof(EdKeyTrks);
    }
    size_t total = sizeof(hdr) + kbytes;
    uint8_t *buf = (uint8_t *)malloc(total);
    if (!buf) { *out_len = 0u; return NULL; }
    memcpy(buf, &hdr, sizeof(hdr));
    if (kbytes > 0u) memcpy(buf + sizeof(hdr), tk->keys, kbytes);
    *out_len = (uint32_t)total;
    return buf;
}

void ed_ws_anim_open_graph(void) {
    g_ws.time_view = AN_VIEW_GRAPH;
}

void ed_ws_anim_open_blendspace(void) {
    an_ensure_blendspace();
    g_blendspace.preview_enabled = true;
    g_ws.time_view = AN_VIEW_BLEND2D;
}

void ed_ws_anim_open_tools(int sub_tab) {
    if (!g_anim_tools_inited) {
        ed_anim_tools_init(&g_anim_tools);
        g_anim_tools_inited = true;
    }
    g_ws.right_tab = 2;
    g_tools_sub_tab = 0;
    if (sub_tab >= 0 && sub_tab <= 3) {
        g_anim_tools.active_tab = sub_tab;
    }
}

void ed_ws_anim_open_doctor(void) {
    if (!g_anim_compare_inited) {
        ed_anim_compare_init(&g_anim_compare);
        g_anim_compare_inited = true;
    }
    g_ws.right_tab = 2;
    g_tools_sub_tab = 3;
    g_anim_compare.active_tab = 0;
}

void ed_ws_anim_open_rig_tpl(void) {
    if (!g_rig_tpl_inited) {
        ed_rig_tpl_state_init(&g_rig_tpl);
        g_rig_tpl_inited = true;
    }
    if (g_ws.rig_loaded) {
        g_rig_tpl.sel_kind = (int32_t)ed_rig_tpl_guess_kind(&g_ws.rig);
    }
    g_ws.right_tab = 2;
    g_tools_sub_tab = 4;
}

EdRig *ed_ws_anim_active_rig(void) {
    return g_ws.rig_loaded ? &g_ws.rig : NULL;
}

bool ed_ws_anim_get_overlay_desc(EdAnimOverlayDesc *out) {
    if (!out || !g_ws.rig_loaded || !g_ws.active) return false;
    memset(out, 0, sizeof(*out));
    out->rig = &g_ws.rig;
    out->clip_idx = g_ws.clip_idx;
    out->frame_f = g_ws.frame_f;
    memcpy(out->hero_pos, g_ws.hero_pos, sizeof(out->hero_pos));
    out->hero_yaw_rad = g_ws.hero_yaw;
    out->sel_mask = g_ws.sel_mask;
    out->active_bone = g_ws.active_bone;
    out->hover_bone = g_ws.hover_bone;
    out->overlay_flags = g_ws.ov_flags;
    out->bone_alpha = (g_ws.lens == ED_LENS_WEIGHT) ? (g_ws.bone_alpha * 0.42f) : g_ws.bone_alpha;
    out->arc = g_ws.arc;
    if (g_ws.lens != ED_LENS_POSE) out->arc.enabled = false;
    out->onion = g_ws.onion;
    if (g_ws.lens != ED_LENS_POSE) out->onion.mode = ED_ONION_OFF;

    if (g_ws.lens == ED_LENS_WEIGHT) {
        uint32_t bf = ED_SKIN_BF_ACTIVE;
        if (g_ws.hm_viridis)    bf |= ED_SKIN_BF_VIRIDIS;
        if (g_ws.hm_contours)   bf |= ED_SKIN_BF_CONTOURS;
        if (g_ws.hm_warn_drop5) bf |= ED_SKIN_BF_WARN_DROP5;
        if (g_ws.hm_fast2bone)  bf |= ED_SKIN_BF_FAST2BONE;
        if (g_ws.hm_bind_ring)  bf |= ED_SKIN_BF_BIND_RING;
        if (g_ws.brush.mirror_x) bf |= ED_SKIN_BF_MIRROR;
        out->skin_brush.flags = bf;
        out->skin_brush.active_bone = g_ws.brush.active_bone;
        out->skin_brush.opacity = g_ws.heatmap_opacity;
        out->skin_brush.strength = g_ws.brush.strength;
        out->skin_brush.falloff = g_ws.brush.falloff;
        if (g_ws.brush_has_hit) {
            float sc = g_ws.hero_pos[3] > 0.001f ? g_ws.hero_pos[3] : 1.0f;
            out->skin_brush.hit_pos_r[0] = g_ws.brush_hit_w[0];
            out->skin_brush.hit_pos_r[1] = g_ws.brush_hit_w[1];
            out->skin_brush.hit_pos_r[2] = g_ws.brush_hit_w[2];
            out->skin_brush.hit_pos_r[3] = g_ws.brush.radius_m * sc;
            out->skin_brush.mir_pos_r[0] = g_ws.brush_mir_w[0];
            out->skin_brush.mir_pos_r[1] = g_ws.brush_mir_w[1];
            out->skin_brush.mir_pos_r[2] = g_ws.brush_mir_w[2];
            out->skin_brush.mir_pos_r[3] = g_ws.brush.mirror_x ? (g_ws.brush.radius_m * sc) : 0.0f;
        }
    }
    return true;
}

bool ed_ws_anim_save(EdHostBridge *host, bool full_fsync) {
    if (!g_ws.rig_loaded) return false;
    char err[256] = {0};
    ed_rig_eval_all_dirty(&g_ws.rig);
    ed_rig_update_bounds(&g_ws.rig);
    if (!ed_rig_validate(&g_ws.rig, err, sizeof(err))) {
        ed_ui_toast(ED_TOAST_ERR, "Rig invalid: %s", err);
        return false;
    }
    char raw_dir[512], dir[1024];
    if (g_ws.rig.source_dir[0]) {
        snprintf(raw_dir, sizeof(raw_dir), "%s", g_ws.rig.source_dir);
    } else {
        const char *assets = (host && host->assets_dir) ? host->assets_dir : "assets";
        const char *sub = (g_ws.rig.arch >= ED_ARCH_DAWN_SENTINEL) ? "creatures_extra" : "creatures";
        snprintf(raw_dir, sizeof(raw_dir), "%s/%s/%s", assets, sub, ed_rig_arch_name(g_ws.rig.arch));
    }
    ed_core_resolve_write_path(raw_dir, dir, sizeof(dir));
    if (ed_core_in_app_bundle()) {
        @autoreleasepool {
            NSString *nd = [NSString stringWithUTF8String:dir];
            if (nd.length) {
                [[NSFileManager defaultManager] createDirectoryAtPath:nd
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
            }
        }
    }
    if (!ed_rig_save_atomic(&g_ws.rig, dir, full_fsync, err, sizeof(err))) {
        ed_ui_toast(ED_TOAST_ERR, "Save failed: %s", err);
        return false;
    }
    ed_undo_mark_saved(ED_DOM_RIG);
    an_run_verify();
    ed_ui_toast(ED_TOAST_OK, "Saved %s (.rig.json + .cjson)", g_ws.rig.name);
    return true;
}

bool ed_ws_anim_bake_bcr(EdHostBridge *host, bool full_fsync, EdBcrBakeStats *out_stats) {
    if (!g_ws.rig_loaded) return false;
    if (!host) host = g_ws.last_host;
    double t0 = CACurrentMediaTime();
    char err[256] = {0};

    ed_rig_eval_all_dirty(&g_ws.rig);
    ed_rig_update_bounds(&g_ws.rig);
    if (!ed_rig_validate(&g_ws.rig, err, sizeof(err))) {
        ed_ui_toast(ED_TOAST_ERR, "Bake blocked: %s", err);
        return false;
    }
    double t_fk = CACurrentMediaTime();

    /* Locate existing creatures.bcr to splice untouched archetypes verbatim. */
    char build_bcr[512] = {0};
    char asset_bcr[512] = {0};
    if (host && host->build_dir)  snprintf(build_bcr, sizeof(build_bcr), "%s/creatures.bcr", host->build_dir);
    else                          snprintf(build_bcr, sizeof(build_bcr), "build/creatures.bcr");
    if (host && host->assets_dir) snprintf(asset_bcr, sizeof(asset_bcr), "%s/creatures.bcr", host->assets_dir);

    uint8_t *base_bytes = NULL;
    size_t base_len = 0u;
    if (host && host->creatures_path && host->creatures_path[0]) {
        (void)ed_persist_read_file(host->creatures_path, &base_bytes, &base_len);
    }
    if (!base_bytes) (void)ed_persist_read_file(build_bcr, &base_bytes, &base_len);
    if (!base_bytes && asset_bcr[0]) (void)ed_persist_read_file(asset_bcr, &base_bytes, &base_len);

    uint8_t *out_bytes = NULL;
    size_t out_len = 0u;
    EdBcrBakeStats st;
    memset(&st, 0, sizeof(st));
    bool ok = false;
    if (base_bytes && base_len >= sizeof(BcrHeader)) {
        ok = ed_bcr_splice_pack(base_bytes, base_len, &g_ws.rig, &out_bytes, &out_len, &st);
    } else {
        const EdRig *arr[1] = { &g_ws.rig };
        ok = ed_bcr_build_pack(arr, 1u, &out_bytes, &out_len, &st);
    }
    free(base_bytes);
    if (!ok || !out_bytes || out_len == 0u) {
        free(out_bytes);
        ed_ui_toast(ED_TOAST_ERR, "BCR1 pack failed for %s", g_ws.rig.name);
        return false;
    }

    BcrHeader hdr;
    if (!ed_bcr_validate_memory(out_bytes, out_len, &hdr, err, sizeof(err))) {
        free(out_bytes);
        ed_ui_toast(ED_TOAST_ERR, "BCR1 validate failed: %s", err);
        return false;
    }
    double t_pack = CACurrentMediaTime();

    char write_bcr[512] = {0};
    bool in_app_bundle = false;
    @autoreleasepool {
        in_app_bundle = [[NSBundle mainBundle].bundlePath hasSuffix:@".app"];
        if (in_app_bundle) {
            NSString *sup = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/bow"];
            [[NSFileManager defaultManager] createDirectoryAtPath:sup
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            NSString *dst = [sup stringByAppendingPathComponent:@"creatures.bcr"];
            if (dst.UTF8String) snprintf(write_bcr, sizeof(write_bcr), "%s", dst.UTF8String);
        }
    }
    if (!write_bcr[0]) snprintf(write_bcr, sizeof(write_bcr), "%s", build_bcr);

    if (!ed_bcr_write_atomic(write_bcr, out_bytes, out_len, full_fsync, err, sizeof(err))) {
        free(out_bytes);
        ed_ui_toast(ED_TOAST_ERR, "BCR1 write failed: %s", err);
        return false;
    }
    if (!in_app_bundle && host && host->creatures_path && host->creatures_path[0] &&
        strcmp(host->creatures_path, write_bcr) != 0) {
        (void)ed_bcr_write_atomic(host->creatures_path, out_bytes, out_len, full_fsync, err, sizeof(err));
    }
    double t_disk = CACurrentMediaTime();

    bool rebake_imp = (g_ws.rig.mesh_dirty_mask != 0u) ||
                      ed_bcr_needs_impostor_rebake(&g_ws.rig,
                                                   g_ws.has_prev_run_q ? g_ws.prev_run_q_f16 : NULL);
    bool swapped = true;
    if (host && host->horde_hot_swap_pack) {
        swapped = host->horde_hot_swap_pack(host->user, out_bytes, out_len,
                                            (1u << g_ws.rig.arch), rebake_imp);
    }
    double t_up = CACurrentMediaTime();
    free(out_bytes);

    /* Cache run[fc/4] FP16 for next impostor-dirty check. */
    const EdClip *rc = &g_ws.rig.clips[ED_RIG_CLIP_RUN];
    if (rc->baked_f16 && rc->frames > 0u) {
        uint32_t qf = rc->frames / 4u;
        memcpy(g_ws.prev_run_q_f16,
               &rc->baked_f16[qf * g_ws.rig.bone_count * 12u],
               (size_t)g_ws.rig.bone_count * 12u * sizeof(uint16_t));
        g_ws.has_prev_run_q = true;
    }

    st.fk_ms     = (t_fk - t0) * 1000.0;
    st.pack_ms   = (t_pack - t_fk) * 1000.0;
    st.disk_ms   = (t_disk - t_pack) * 1000.0;
    st.upload_ms = (t_up - t_disk) * 1000.0;
    st.total_bytes = (uint32_t)out_len;
    st.dirty_arch_mask = (1u << g_ws.rig.arch);
    st.impostor_queued = rebake_imp;
    g_ws.last_bake = st;
    g_ws.has_last_bake = true;
    g_ws.tier1_dirty = false;
    g_ws.orig_bone_count = g_ws.rig.bone_count;
    for (uint32_t ci = 0; ci < BCR_CLIP_COUNT; ++ci) {
        g_ws.orig_clip_frames[ci] = g_ws.rig.clips[ci].frames;
    }
    if (out_stats) *out_stats = st;

    double tot_ms = (t_up - t0) * 1000.0;
    ed_ui_toast(swapped ? ED_TOAST_OK : ED_TOAST_WARN,
                "Baked %s (%.1f ms, %u KB)%s",
                g_ws.rig.name, tot_ms, (uint32_t)(out_len / 1024u),
                rebake_imp ? " + LOD3 imp" : "");
    return swapped;
}

/* -------------------------------------------------------------------------- */
/* 7. 3D Viewport Interaction (Arc-Dot Drag, Gizmo, Pick, Weight Brush, CoM)  */
/* -------------------------------------------------------------------------- */

static void an_solve_bone_to_world(uint32_t frame, uint32_t bone, const float target_w[4]) {
    EdClip *c = an_clip();
    if (!c || !c->keys || frame >= c->frames || bone >= g_ws.rig.bone_count) return;
    float target_m[4];
    an_world_to_model_pt(target_w, target_m);

    EdPoseSample ps;
    ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, frame, &ps);

    int ci = an_find_ik_chain_for_end(bone);
    if (ci >= 0 && g_ws.rig.chains[ci].ik_mode != 0u &&
        ed_ik_solve_chain_to_target(&g_ws.rig, (uint32_t)ci, &ps, target_m)) {
        const EdLimbChain *ch = &g_ws.rig.chains[ci];
        uint32_t b_list[4] = { ch->root, ch->mid, ch->end, UINT32_MAX };
        for (int k = 0; k < 3; ++k) {
            uint32_t bi = b_list[k];
            if (bi < g_ws.rig.bone_count) {
                EdKeyTrks kt = ps.local[bi];
                kt.flags |= (ED_KF_SPARSE | ED_KF_DIRTY);
                ed_rig_set_key(&g_ws.rig, g_ws.clip_idx, frame, bi, &kt, (EdKeyKind)kt.kind);
            }
        }
    } else {
        /* Direct FK translation delta on the bone's local key. */
        float cur_m[4];
        an_mat34_pt(&ps.skin[bone], g_ws.rig.bones[bone].head, cur_m);
        EdKeyTrks kt = ps.local[bone];
        kt.t[0] += target_m[0] - cur_m[0];
        kt.t[1] += target_m[1] - cur_m[1];
        kt.t[2] += target_m[2] - cur_m[2];
        kt.flags |= (ED_KF_SPARSE | ED_KF_DIRTY);
        ed_rig_set_key(&g_ws.rig, g_ws.clip_idx, frame, bone, &kt, (EdKeyKind)kt.kind);
    }
}

static void an_handle_viewport_3d(EdWsCtx *ctx, EdRect pill_rect) {
    if (!g_ws.rig_loaded || !ctx->gframe || !ctx->in) return;
    const EdInput *in = ctx->in;
    bool over_pill = ed_ui_rect_contains(pill_rect, in->mx, in->my);
    bool allow_hit = ctx->allow_vp_hit && !over_pill &&
                     ed_ui_rect_contains(ctx->vp_pt, in->mx, in->my) &&
                     !(in->mods & ED_MOD_OPT) && !(in->buttons & ED_MB_RIGHT);

    EdRay ray_w = ed_gizmo_ray_from_pt(ctx->gframe, in->mx, in->my);
    float ro_m[4], rd_m[4];
    an_world_to_model_pt(ray_w.o, ro_m);
    an_world_to_model_dir(ray_w.d, rd_m);

    /* Optional CoM plumb line & ground projection. */
    if ((g_ws.ov_flags & ED_OVF_SHOW_COM) && g_ws.lens == ED_LENS_POSE) {
        EdComInfo com;
        memset(&com, 0, sizeof(com));
        ed_rig_compute_com(&g_ws.rig, &g_ws.cur_pose, &g_ws.prev_pose,
                           fmaxf(ctx->dt, 1e-3f), 0.0f, &com);
        float cw[4], gw[4];
        an_model_to_world(com.pos_w, cw);
        an_model_to_world(com.proj_gnd, gw);
        uint32_t cc = (com.proj_gnd[3] > 0.5f) ? ED_COL_OK : ED_COL_WARN;
        ed_gizmo_line(cw, gw, cc, 1.8f, false);
        ed_gizmo_sphere(cw, 0.045f, ED_COL_GOLD, false);
        float up[4] = { 0, 1, 0, 0 };
        ed_gizmo_ring(gw, up, 0.09f, cc, 2.0f, false);
    }

    /* ---- 3D MESH SCULPT BRUSH (when enabled from Tools tab) ---- */
    if (g_sculpt_inited && g_sculpt.enabled && g_ws.lens != ED_LENS_WEIGHT) {
        float cam_fwd_w[4] = { 0.0f, 0.0f, -1.0f, 0.0f };
        if (ctx->cam) {
            float cp = cosf(ctx->cam->pitch);
            cam_fwd_w[0] = sinf(ctx->cam->yaw) * cp;
            cam_fwd_w[1] = sinf(ctx->cam->pitch);
            cam_fwd_w[2] = -cosf(ctx->cam->yaw) * cp;
        }
        float cam_fwd_m[4];
        an_world_to_model_dir(cam_fwd_w, cam_fwd_m);
        uint32_t sc_act = ed_sculpt_update_viewport(&g_sculpt, &g_ws.rig, &g_ws.cur_pose,
                                                    in, ro_m, rd_m, cam_fwd_m, ctx->dt, allow_hit);
        if ((sc_act & (ED_SCULPT_ACT_MESH_CHANGED | ED_SCULPT_ACT_NORMALS_UPDATED |
                       ED_SCULPT_ACT_UNDO | ED_SCULPT_ACT_RESET)) != 0u) {
            g_ws.rig.mesh_dirty_mask |= 1u;
        }
        if ((sc_act & ED_SCULPT_ACT_LODS_PROPAGATED) != 0u) {
            g_ws.rig.mesh_dirty_mask |= 0x7u;
        }
        if ((sc_act & ED_SCULPT_ACT_BAKE_REQUESTED) != 0u) {
            (void)ed_ws_anim_bake_bcr(ctx->host, false, NULL);
        }
        if (g_sculpt.hover.valid || g_sculpt.stroking) {
            const float hsc = g_ws.hero_pos[3] > 0.001f ? g_ws.hero_pos[3] : 1.0f;
            const float cy = cosf(g_ws.hero_yaw), sy = sinf(g_ws.hero_yaw);
            const float *pm = (g_sculpt.stroking && g_sculpt.stroke_mode == ED_SCULPT_GRAB)
                            ? g_sculpt.grab_cur_m : g_sculpt.hover.pos_m;
            const float *nm = g_sculpt.hover.nrm_m;
            float pw[4], nw[4], tip[4];
            an_model_to_world(pm, pw);
            nw[0] = cy * nm[0] + sy * nm[2];
            nw[1] = nm[1];
            nw[2] = -sy * nm[0] + cy * nm[2];
            nw[3] = 0.0f;
            float nl = sqrtf(nw[0]*nw[0] + nw[1]*nw[1] + nw[2]*nw[2]);
            if (nl > 1e-6f) { nw[0] /= nl; nw[1] /= nl; nw[2] /= nl; }
            else { nw[0] = 0.0f; nw[1] = 1.0f; nw[2] = 0.0f; }
            float rw = g_sculpt.radius_m * hsc;
            bool inv = g_sculpt.stroking ? g_sculpt.stroke_invert : g_sculpt.invert;
            uint32_t col = inv ? ED_COL_WARN : (g_sculpt.stroking ? ED_COL_OK : ED_COL_GOLD);
            ed_gizmo_ring(pw, nw, rw, col, 2.0f, false);
            ed_gizmo_ring(pw, nw, rw * fmaxf(0.15f, g_sculpt.strength * 0.65f), col, 1.1f, false);
            tip[0] = pw[0] + nw[0] * (rw * 0.35f);
            tip[1] = pw[1] + nw[1] * (rw * 0.35f);
            tip[2] = pw[2] + nw[2] * (rw * 0.35f);
            tip[3] = 1.0f;
            ed_gizmo_line(pw, tip, col, 1.4f, false);
            if (g_sculpt.mirror_x) {
                float mpm[4] = { -pm[0], pm[1], pm[2], 1.0f };
                float mpw[4];
                an_model_to_world(mpm, mpw);
                float mnw[4] = { cy * (-nm[0]) + sy * nm[2], nm[1], -sy * (-nm[0]) + cy * nm[2], 0.0f };
                float mnl = sqrtf(mnw[0]*mnw[0] + mnw[1]*mnw[1] + mnw[2]*mnw[2]);
                if (mnl > 1e-6f) { mnw[0] /= mnl; mnw[1] /= mnl; mnw[2] /= mnl; }
                else { mnw[0] = 0.0f; mnw[1] = 1.0f; mnw[2] = 0.0f; }
                ed_gizmo_ring(mpw, mnw, rw, ED_COL_TEXT_MUTED, 1.3f, false);
            }
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
            return;
        }
    }

    /* ---- VERTEX PAINT BRUSH (when enabled from Tools tab) ---- */
    if (g_vpaint_inited && g_vpaint.enabled && g_ws.lens != ED_LENS_WEIGHT) {
        uint32_t vp_act = ed_vpaint_update_viewport(&g_vpaint, &g_ws.rig, &g_ws.cur_pose,
                                                    in, ro_m, rd_m, ctx->dt, allow_hit);
        if ((vp_act & ED_VP_ACT_BAKE_REQUESTED) != 0u) {
            (void)ed_ws_anim_bake_bcr(ctx->host, false, NULL);
        }
        float vp_sc = g_ws.hero_pos[3] > 0.001f ? g_ws.hero_pos[3] : 1.0f;
        ed_vpaint_draw_cursor_3d(&g_vpaint, g_ws.hero_pos, vp_sc);
        if (g_vpaint.hover.valid || g_vpaint.stroking) {
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);
            return;
        }
    }

    /* ---- WEIGHT LENS: live raycast onto deformed mesh + brush/eyedropper ---- */
    if (g_ws.lens == ED_LENS_WEIGHT) {
        g_ws.hover_bone = -1;
        ed_anim_overlay_set_arc_hover(-1, -1);
        float hit_m[4], nrm_m[4];
        uint32_t hit_tri = 0u;
        bool hit = false;
        if (allow_hit || g_ws.brush_stroking) {
            hit = ed_skin_raycast_posed(&g_ws.rig,
                                        g_ws.brush_stroking ? &g_ws.stroke : NULL,
                                        &g_ws.cur_pose, ro_m, rd_m,
                                        hit_m, nrm_m, &hit_tri);
        }
        if (hit) {
            if (g_ws.hm_bind_ring) {
                memcpy(g_ws.brush_hit_w, hit_m, sizeof(hit_m));
                g_ws.brush_mir_w[0] = -hit_m[0];
                g_ws.brush_mir_w[1] =  hit_m[1];
                g_ws.brush_mir_w[2] =  hit_m[2];
                g_ws.brush_mir_w[3] =  1.0f;
            } else {
                an_model_to_world(hit_m, g_ws.brush_hit_w);
                float mm[4] = { -hit_m[0], hit_m[1], hit_m[2], 1.0f };
                an_model_to_world(mm, g_ws.brush_mir_w);
            }
            g_ws.brush_has_hit = true;
            ed_ui_set_cursor_hint(ED_CURSOR_CROSSHAIR);

            bool want_eye = g_ws.eyedropper || ((in->mods & ED_MOD_CTRL) != 0u);
            if ((in->pressed & ED_MB_LEFT) && allow_hit) {
                if (want_eye && g_ws.rig.lods && g_ws.rig.weld && g_ws.rig.weights_f32) {
                    const EdLodMesh *m = &g_ws.rig.lods[0];
                    if (hit_tri * 3u < m->index_count) {
                        uint32_t vi = m->indices[hit_tri * 3u];
                        uint32_t wid = g_ws.rig.weld->v_to_w[vi];
                        uint32_t ab = g_ws.brush.active_bone;
                        float sw = g_ws.rig.weights_f32[wid * ED_MAX_BONES + ab];
                        g_ws.brush.target_weight = sw;
                        g_ws.eyedropper = false;
                        ed_ui_toast(ED_TOAST_INFO, "Sampled %s = %.3f",
                                    g_ws.rig.bones[ab].name, sw);
                    }
                } else {
                    ed_skin_brush_begin(&g_ws.rig, &g_ws.cur_pose, &g_ws.stroke);
                    g_ws.brush_stroking = true;
                    if (ed_skin_brush_apply(&g_ws.rig, &g_ws.brush, hit_m, nrm_m, 0.0f, &g_ws.stroke)) {
                        g_ws.audit_dirty = true;
                    }
                }
            } else if (g_ws.brush_stroking && (in->buttons & ED_MB_LEFT)) {
                if (ed_skin_brush_apply(&g_ws.rig, &g_ws.brush, hit_m, nrm_m, ctx->dt, &g_ws.stroke)) {
                    g_ws.audit_dirty = true;
                }
            }
        }
        if (g_ws.brush_stroking && ((in->released & ED_MB_LEFT) || !(in->buttons & ED_MB_LEFT))) {
            ed_skin_brush_end(&g_ws.rig, &g_ws.stroke);
            an_push_weight_undo("Weight Paint", &g_ws.stroke);
            ed_skin_stroke_free(&g_ws.stroke);
            g_ws.brush_stroking = false;
            g_ws.audit_dirty = true;
        }
        return;
    }

    /* ---- POSE LENS: Draggable 3D Motion-Arc Keyframe Dots ---- */
    bool arc_consumed = false;
    int32_t hov_ab = -1, hov_af = -1;
    EdClip *c = an_clip();
    if (g_ws.lens == ED_LENS_POSE && g_ws.arc.enabled && c && c->keys &&
        g_ws.active_bone >= 0 && (g_ws.arc.bone_mask & (1u << (uint32_t)g_ws.active_bone))) {
        uint32_t ab = (uint32_t)g_ws.active_bone;
        uint32_t bc = g_ws.rig.bone_count;
        const float *anc = (g_ws.rig.bones[ab].role == ED_ROLE_FOOT ||
                            g_ws.rig.bones[ab].role == ED_ROLE_TAIL ||
                            g_ws.rig.bones[ab].role == ED_ROLE_WING)
                               ? g_ws.rig.bones[ab].tail : g_ws.rig.bones[ab].head;
        for (uint32_t f = 0; f < c->frames; ++f) {
            if (!(c->keys[f * bc + ab].flags & (ED_KF_SPARSE | ED_KF_DIRTY))) continue;
            EdPoseSample ps;
            ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, f, &ps);
            float mp[4], wp[4];
            an_mat34_pt(&ps.skin[ab], anc, mp);
            an_model_to_world(mp, wp);

            float sx = 0, sy = 0, sz = 0;
            if (allow_hit && ed_gizmo_project_pt(ctx->gframe, wp, &sx, &sy, &sz)) {
                float dx = in->mx - sx, dy = in->my - sy;
                if (dx*dx + dy*dy <= 9.0f * 9.0f) { hov_ab = (int32_t)ab; hov_af = (int32_t)f; }
            }

            uint64_t hid = 0xA4C00000ull | ((uint64_t)ab << 16u) | f;
            EdGizmoDelta gd = ed_gizmo_manipulate_point(
                hid, in, wp, 6.5f, 0x00000000u, /* visual drawn by crisp SDF arc shader */
                allow_hit || (g_ws.arc_drag_frame == (int32_t)f));
            if (gd.events & ED_GEV_STARTED) {
                g_ws.arc_drag_frame = (int32_t)f;
                free(g_ws.arc_before);
                g_ws.arc_before = an_snap_clip_keys(g_ws.clip_idx, &g_ws.arc_before_n);
                arc_consumed = true;
            }
            if ((gd.events & ED_GEV_CHANGED) && g_ws.arc_drag_frame == (int32_t)f) {
                float tw[4] = { wp[0] + gd.dpos[0], wp[1] + gd.dpos[1], wp[2] + gd.dpos[2], 1.0f };
                an_solve_bone_to_world(f, ab, tw);
                if (g_ws.prop_edit && g_ws.prop_radius_f > 0) {
                    int32_t rad = g_ws.prop_radius_f;
                    for (int32_t df = -rad; df <= rad; ++df) {
                        if (df == 0) continue;
                        int32_t nf = (int32_t)f + df;
                        if (nf < 0 || (uint32_t)nf >= c->frames) continue;
                        float u = 1.0f - (float)abs(df) / (float)(rad + 1);
                        float wt = u * u * (3.0f - 2.0f * u);
                        EdPoseSample nps;
                        ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, (uint32_t)nf, &nps);
                        float nmp[4], nwp[4];
                        an_mat34_pt(&nps.skin[ab], anc, nmp);
                        an_model_to_world(nmp, nwp);
                        float ntw[4] = { nwp[0] + gd.dpos[0]*wt, nwp[1] + gd.dpos[1]*wt, nwp[2] + gd.dpos[2]*wt, 1.0f };
                        an_solve_bone_to_world((uint32_t)nf, ab, ntw);
                    }
                }
                an_mark_clip_dirty(g_ws.clip_idx);
                arc_consumed = true;
            }
            if ((gd.events & (ED_GEV_COMMITTED | ED_GEV_CANCELLED)) && g_ws.arc_drag_frame == (int32_t)f) {
                if ((gd.events & ED_GEV_CANCELLED) && g_ws.arc_before &&
                    g_ws.arc_before_n == c->frames * bc) {
                    memcpy(c->keys, g_ws.arc_before, (size_t)g_ws.arc_before_n * sizeof(EdKeyTrks));
                    an_mark_clip_dirty(g_ws.clip_idx);
                } else {
                    an_push_clip_undo("Drag 3D Arc Key", g_ws.clip_idx, g_ws.arc_before, g_ws.arc_before_n, 0ull);
                }
                free(g_ws.arc_before); g_ws.arc_before = NULL; g_ws.arc_before_n = 0u;
                g_ws.arc_drag_frame = -1;
                arc_consumed = true;
            }
        }
    }
    ed_anim_overlay_set_arc_hover(hov_ab, hov_af);

    /* ---- Transform Gizmo on Active Bone (Pose or Bind) ---- */
    bool gizmo_busy = false;
    if (!arc_consumed && ctx->gizmo && g_ws.active_bone >= 0 &&
        (uint32_t)g_ws.active_bone < g_ws.rig.bone_count &&
        ctx->gizmo->tool != ED_TOOL_SELECT) {
        uint32_t ab = (uint32_t)g_ws.active_bone;
        const EdBone *bn = &g_ws.rig.bones[ab];
        float pm[4], pw[4], qw[4];
        if (g_ws.lens == ED_LENS_BIND) {
            const float *src = g_ws.bind_edit_tail ? bn->tail : bn->head;
            memcpy(pm, src, sizeof(pm));
            an_model_to_world(pm, pw);
            memcpy(qw, bn->rest_rot, sizeof(qw));
        } else {
            an_mat34_pt(&g_ws.cur_pose.skin[ab], bn->head, pm);
            an_model_to_world(pm, pw);
            an_mat34_to_quat(&g_ws.cur_pose.model[ab], qw);
        }
        EdGizmoDelta gd = ed_gizmo_manipulate(ctx->gizmo, in, pw, qw, allow_hit);
        gizmo_busy = ed_gizmo_is_hot(ctx->gizmo) || ed_gizmo_is_active(ctx->gizmo) || (gd.events != 0u);

        if (g_ws.lens == ED_LENS_BIND) {
            if (gd.events & ED_GEV_CHANGED) {
                float nh[4], nt[4];
                memcpy(nh, bn->head, sizeof(nh));
                memcpy(nt, bn->tail, sizeof(nt));
                float tw[4] = { pw[0] + gd.dpos[0], pw[1] + gd.dpos[1], pw[2] + gd.dpos[2], 1.0f };
                float tm[4];
                an_world_to_model_pt(tw, tm);
                if (g_ws.bind_edit_tail) { nt[0]=tm[0]; nt[1]=tm[1]; nt[2]=tm[2]; }
                else                     { nh[0]=tm[0]; nh[1]=tm[1]; nh[2]=tm[2]; }
                bool pres = g_ws.bind_preserve_deform && !(in->mods & ED_MOD_OPT);
                ed_rig_edit_bind_bone(&g_ws.rig, ab, nh, nt, bn->roll, pres);
            }
        } else if (c && c->keys) {
            uint32_t f = an_cur_frame();
            if (gd.events & ED_GEV_STARTED) {
                g_ws.gizmo_dragging = true;
                free(g_ws.gizmo_before);
                g_ws.gizmo_before = an_snap_clip_keys(g_ws.clip_idx, &g_ws.gizmo_before_n);
                g_ws.gizmo_start_key = g_ws.cur_pose.local[ab];
                memcpy(g_ws.gizmo_start_pos, pw, sizeof(pw));
            }
            if ((gd.events & ED_GEV_CHANGED) && !(bn->flags & ED_BF_LOCKED)) {
                if (ctx->gizmo->tool == ED_TOOL_MOVE) {
                    float tw[4] = { pw[0] + gd.dpos[0], pw[1] + gd.dpos[1], pw[2] + gd.dpos[2], 1.0f };
                    an_solve_bone_to_world(f, ab, tw);
                } else {
                    EdKeyTrks kt = g_ws.cur_pose.local[ab];
                    if (ctx->gizmo->tool == ED_TOOL_ROTATE) {
                        float nq[4];
                        an_quat_mul(gd.dquat, kt.q, nq);
                        memcpy(kt.q, nq, sizeof(nq));
                    } else if (ctx->gizmo->tool == ED_TOOL_SCALE) {
                        kt.s[0] = an_clampf(kt.s[0] * gd.dscale[0], 0.05f, 10.0f);
                        kt.s[1] = an_clampf(kt.s[1] * gd.dscale[1], 0.05f, 10.0f);
                        kt.s[2] = an_clampf(kt.s[2] * gd.dscale[2], 0.05f, 10.0f);
                    }
                    kt.flags |= ED_KF_DIRTY | (g_ws.auto_key ? ED_KF_SPARSE : 0u);
                    ed_rig_set_key(&g_ws.rig, g_ws.clip_idx, f, ab, &kt, (EdKeyKind)kt.kind);
                }
                an_mark_clip_dirty(g_ws.clip_idx);
            }
            if (gd.events & (ED_GEV_COMMITTED | ED_GEV_CANCELLED)) {
                uint32_t bc = g_ws.rig.bone_count;
                if ((gd.events & ED_GEV_CANCELLED) && g_ws.gizmo_before &&
                    g_ws.gizmo_before_n == c->frames * bc) {
                    memcpy(c->keys, g_ws.gizmo_before, (size_t)g_ws.gizmo_before_n * sizeof(EdKeyTrks));
                    an_mark_clip_dirty(g_ws.clip_idx);
                } else if (g_ws.gizmo_before) {
                    an_push_clip_undo("Transform Bone", g_ws.clip_idx,
                                      g_ws.gizmo_before, g_ws.gizmo_before_n, 0ull);
                }
                free(g_ws.gizmo_before); g_ws.gizmo_before = NULL; g_ws.gizmo_before_n = 0u;
                g_ws.gizmo_dragging = false;
            }
        }
    }

    /* ---- Hover & Direct Bone / Mesh Picking ---- */
    if (allow_hit && !gizmo_busy && !arc_consumed) {
        float bt = FLT_MAX;
        int hit_b = ed_rig_pick_bone_ray(&g_ws.rig, &g_ws.cur_pose, ro_m, rd_m, &bt);
        if (hit_b < 0) {
            float mh[4];
            hit_b = ed_rig_pick_mesh_bone(&g_ws.rig, &g_ws.cur_pose, ro_m, rd_m, &bt, mh);
        }
        g_ws.hover_bone = hit_b;
        if (in->pressed & ED_MB_LEFT) {
            if (g_ws.reparent_pick && g_ws.active_bone >= 0) {
                if (hit_b != g_ws.active_bone) {
                    (void)ed_rig_reparent_bone(&g_ws.rig, (uint32_t)g_ws.active_bone, (int16_t)hit_b);
                    ed_ui_toast(ED_TOAST_OK, "Reparented %s", g_ws.rig.bones[g_ws.active_bone].name);
                }
                g_ws.reparent_pick = false;
            } else if (hit_b >= 0) {
                if (in->mods & ED_MOD_SHIFT) {
                    g_ws.sel_mask ^= (1u << (uint32_t)hit_b);
                } else {
                    g_ws.sel_mask = (1u << (uint32_t)hit_b);
                }
                g_ws.active_bone = hit_b;
                g_ws.brush.active_bone = (uint8_t)hit_b;
                if (ctx->sel) {
                    ctx->sel->kind = ED_SEL_BONE;
                    ctx->sel->index = (uint32_t)hit_b;
                }
            } else if (!(in->mods & ED_MOD_SHIFT)) {
                g_ws.sel_mask = 0u;
                g_ws.active_bone = -1;
            }
        }
    } else if (!allow_hit) {
        g_ws.hover_bone = -1;
    }
}

/* -------------------------------------------------------------------------- */
/* 8. Floating Viewport Pill Bar (3 Lenses, Verify dM, Overlays, Bake)        */
/* -------------------------------------------------------------------------- */

static EdRect an_draw_vp_pill(EdWsCtx *ctx) {
    EdRect vp = ctx->vp_pt;
    float bar_h = 28.0f;
    float pad = 8.0f;
    float max_w = vp.w - pad * 2.0f;
    if (max_w < 240.0f || vp.h < 60.0f) return (EdRect){0, 0, 0, 0};

    float bar_w = fminf(max_w, 700.0f);
    EdRect bar = { vp.x + floorf((vp.w - bar_w) * 0.5f), vp.y + pad, bar_w, bar_h };
    ed_ui_draw_shadow(bar, 8.0f, 10.0f, 0.0f, 3.0f, ED_COL_SHADOW);
    ed_ui_draw_rect(bar, 8.0f, ED_COL_DOCK_BG, ED_COL_BORDER, 1.0f);

    ed_ui_push_clip(bar);
    float x = bar.x + 6.0f;
    float y = bar.y + 4.0f;
    float h = bar_h - 8.0f;
    const float gap = 4.0f;

    /* 3 instant lenses */
    const char *lnames[3] = { "1 Pose", "2 Bind", "3 Weight" };
    for (int i = 0; i < 3; ++i) {
        float bw = (i == 2) ? 74.0f : 54.0f;
        if (x + bw > bar.x + bar.w - 6.0f) break;
        EdBtnStyle st = ((int)g_ws.lens == i) ? ED_BTN_PRIMARY : ED_BTN_GHOST;
        if (ed_ui_button_at((EdRect){x, y, bw, h}, lnames[i], st)) {
            ed_ws_anim_set_lens((EdRigLens)i);
        }
        x += bw + 2.0f;
    }
    x += 4.0f;

    /* Bone count badge */
    if (g_ws.rig_loaded && x + 46.0f < bar.x + bar.w - 110.0f) {
        char bbuf[16];
        snprintf(bbuf, sizeof(bbuf), "%u/%u", g_ws.rig.bone_count, ED_MAX_BONES);
        EdRect br = { x, y, 44.0f, h };
        ed_ui_draw_rect(br, 4.0f, ED_COL_RAISED, ED_COL_BORDER, 1.0f);
        ed_ui_label_at(br, bbuf, ED_FONT_MONO, ED_COL_TEXT_SECONDARY, 0);
        x += 44.0f + gap;
    }

    /* Verify dM badge (clickable to re-verify) */
    if (g_ws.rig_loaded && x + 84.0f < bar.x + bar.w - 108.0f) {
        char vbuf[28];
        bool ok = g_ws.verify_valid && g_ws.verify_ok &&
                  g_ws.verify_max_err < 1e-5f && g_ws.verify_f16_diffs == 0u;
        if (!g_ws.verify_valid) snprintf(vbuf, sizeof(vbuf), "Verify dM");
        else if (ok)            snprintf(vbuf, sizeof(vbuf), "dM=0 OK");
        else                    snprintf(vbuf, sizeof(vbuf), "dM=%.1e", g_ws.verify_max_err);
        EdRect vr = { x, y, 78.0f, h };
        uint32_t bg = ok ? 0x3334D399u : 0x33FBBF24u;
        uint32_t fg = ok ? ED_COL_OK   : ED_COL_WARN;
        ed_ui_draw_rect(vr, 4.0f, bg, fg, 1.0f);
        if (ed_ui_button_at(vr, vbuf, ED_BTN_GHOST)) {
            an_run_verify();
            ed_ui_toast(ok ? ED_TOAST_OK : ED_TOAST_WARN,
                        "Round-trip max|dM|=%.2e, f16_diffs=%u",
                        g_ws.verify_max_err, g_ws.verify_f16_diffs);
        }
        x += 78.0f + gap;
    }

    /* Quick overlay chips (fit gracefully at 1280x720) */
    float bake_w = 104.0f;
    float right_lim = bar.x + bar.w - bake_w - 10.0f;
    if (x + 36.0f <= right_lim) {
        if (ed_ui_button_at((EdRect){x, y, 36.0f, h}, "Arc",
                            g_ws.arc.enabled ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.arc.enabled = !g_ws.arc.enabled;
        }
        x += 36.0f + 2.0f;
    }
    if (x + 54.0f <= right_lim) {
        bool gon = g_ws.onion.mode != ED_ONION_OFF;
        if (ed_ui_button_at((EdRect){x, y, 54.0f, h}, "Ghost",
                            gon ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.onion.mode = gon ? ED_ONION_OFF : ED_ONION_FRAMES;
        }
        x += 54.0f + 2.0f;
    }
    if (x + 36.0f <= right_lim) {
        bool cap = (g_ws.ov_flags & ED_OVF_CAPSULE) != 0u;
        if (ed_ui_button_at((EdRect){x, y, 36.0f, h}, "Cap",
                            cap ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.ov_flags ^= ED_OVF_CAPSULE;
        }
        x += 36.0f + 2.0f;
    }
    if (x + 38.0f <= right_lim) {
        bool com = (g_ws.ov_flags & ED_OVF_SHOW_COM) != 0u;
        if (ed_ui_button_at((EdRect){x, y, 38.0f, h}, "CoM",
                            com ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.ov_flags ^= ED_OVF_SHOW_COM;
        }
        x += 38.0f + 2.0f;
    }
    if (x + 38.0f <= right_lim) {
        if (ed_ui_button_at((EdRect){x, y, 38.0f, h}, "Live",
                            g_ws.live_scrub ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.live_scrub = !g_ws.live_scrub;
        }
        x += 38.0f + 2.0f;
    }

    /* 1-click Bake & Hot-Reload to Horde (right-aligned) */
    if (bar.w >= 300.0f) {
        EdRect br = { bar.x + bar.w - bake_w - 6.0f, y, bake_w, h };
        if (ed_ui_button_at(br, "Bake -> Horde", ED_BTN_PRIMARY)) {
            (void)ed_ws_anim_bake_bcr(ctx->host, false, NULL);
        }
    }
    ed_ui_pop_clip();
    return bar;
}

/* -------------------------------------------------------------------------- */
/* 9. Left Dock: Creature/Clip Manager, Bone Outliner, 8-Layer Stack          */
/* -------------------------------------------------------------------------- */

static void an_draw_bone_tree_rec(int16_t parent, int depth, const EdClip *c, uint32_t cur_f) {
    uint32_t bc = g_ws.rig.bone_count;
    bool filtering = (g_ws.search[0] != '\0') || g_ws.only_sel || g_ws.only_keyed;
    for (uint32_t b = 0; b < bc; ++b) {
        const EdBone *bn = &g_ws.rig.bones[b];
        if (!filtering && bn->parent != parent) continue;
        if (filtering && parent != -1) return;

        if (g_ws.search[0] && !an_strcasestr_has(bn->name, g_ws.search)) continue;
        if (g_ws.only_sel && !(g_ws.sel_mask & (1u << b))) continue;
        if (g_ws.only_keyed && c && c->keys) {
            bool has_k = false;
            for (uint32_t f = 0; f < c->frames; ++f) {
                if (c->keys[f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY)) { has_k = true; break; }
            }
            if (!has_k) continue;
        }
        if ((g_ws.rig.collection_vis_mask & (1u << (bn->collection & 7u))) == 0u) continue;

        bool has_child = false;
        if (!filtering) {
            for (uint32_t k = 0; k < bc; ++k) {
                if (g_ws.rig.bones[k].parent == (int16_t)b) { has_child = true; break; }
            }
        }

        char badge[16] = {0};
        size_t bp = 0u;
        if (c && an_find_pin(c, b, cur_f) >= 0 && bp < 12) badge[bp++] = 'P';
        if (c && c->springs[b].enabled && bp < 12)         badge[bp++] = 'S';
        if (bn->mirror >= 0 && (uint32_t)bn->mirror != b && bp < 12) badge[bp++] = 'M';
        if ((bn->flags & ED_BF_LOCKED) && bp < 12)         badge[bp++] = 'L';
        if (an_find_ik_chain_for_end(b) >= 0 && bp < 11)   { badge[bp++] = 'I'; badge[bp++] = 'K'; }
        badge[bp] = '\0';

        bool sel = (g_ws.sel_mask & (1u << b)) != 0u;
        bool prev_sel = sel;
        bool open = ed_ui_tree_node(0xB000ull | b, filtering ? 0 : depth,
                                    bn->name, bp > 0 ? badge : NULL, !has_child, &sel);
        if (sel != prev_sel) {
            const EdInput *in = ed_ui_get_input();
            if (g_ws.reparent_pick && g_ws.active_bone >= 0 && (uint32_t)g_ws.active_bone != b) {
                (void)ed_rig_reparent_bone(&g_ws.rig, (uint32_t)g_ws.active_bone, (int16_t)b);
                g_ws.reparent_pick = false;
            } else {
                if (in && (in->mods & ED_MOD_SHIFT)) {
                    g_ws.sel_mask ^= (1u << b);
                } else {
                    g_ws.sel_mask = (1u << b);
                }
                g_ws.active_bone = (int32_t)b;
                g_ws.brush.active_bone = (uint8_t)b;
                if (g_ws.lens == ED_LENS_WEIGHT) an_seed_weight_preview_ring();
            }
        }
        if (!filtering && has_child && open && depth < 12) {
            an_draw_bone_tree_rec((int16_t)b, depth + 1, c, cur_f);
        }
    }
}

static void an_draw_left_dock(EdWsCtx *ctx) {
    EdRect r = ctx->left_pt;
    if (r.w < 120.0f || r.h < 80.0f) return;
    if (!ed_ui_panel_begin("Rig & Clips", r, true)) return;

    /* 1. Creature & Clip Manager */
    if (ed_ui_section("Creature & Clip", true)) {
        const char *arch_names[ED_MAX_ARCHES];
        for (uint32_t i = 0; i < ED_MAX_ARCHES; ++i) {
            const char *nm = ed_rig_arch_name(i);
            arch_names[i] = nm ? nm : "unknown";
        }
        int ai = (int)g_ws.arch;
        if (ed_ui_dropdown("Creature", &ai, arch_names, (int)ED_MAX_ARCHES)) {
            (void)ed_ws_anim_open_arch(ctx->host, (uint32_t)ai);
        }
        if (!g_ws.rig_loaded) {
            ed_ui_label(g_ws.load_err[0] ? g_ws.load_err : "No rig loaded",
                        ED_FONT_UI_SM, ED_COL_ERR);
            if (ed_ui_button("Reload", ED_BTN_DEFAULT)) {
                (void)ed_ws_anim_open_arch(ctx->host, g_ws.arch);
            }
            ed_ui_panel_end();
            return;
        }

        static const char *const kClipTabs[4] = { "Idle", "Run", "Atk", "Hit" };
        int ci = ed_ui_tabs("clip_tabs", kClipTabs, 4, (int)g_ws.clip_idx);
        if (ci != (int)g_ws.clip_idx && ci >= 0 && ci < 4) {
            g_ws.clip_idx = (uint32_t)ci;
            g_ws.frame_f = 0.0f;
            g_ws.gait.clip_idx = (uint8_t)ci;
            g_ws.max_rot_step_deg = ed_rig_max_rot_step_deg(&g_ws.rig, g_ws.clip_idx,
                                                            &g_ws.max_rot_bone,
                                                            &g_ws.max_rot_frame);
        }

        EdClip *c = an_clip();
        if (c) {
            float w2[2] = { 0.5f, 0.5f };
            ed_ui_row_begin(2, w2);
            if (ed_ui_drag_f32("FPS", &c->fps, 0.5f, 1.0f, 120.0f, "%.0f", 24.0f) & ED_EDIT_CHANGED) {
                an_mark_clip_dirty(g_ws.clip_idx);
            }
            int32_t fc = (int32_t)c->frames;
            if (ed_ui_drag_i32("Len", &fc, 0.5f, 2, (int32_t)ED_RIG_MAX_CLIP_FRAMES, 24) & ED_EDIT_COMMITTED) {
                if (an_resize_clip(c, (uint32_t)fc)) an_mark_clip_dirty(g_ws.clip_idx);
            }
            ed_ui_row_end();

            bool lp = c->loop != 0u;
            if (ed_ui_checkbox("Loop (half-open 0..N-1)", &lp)) {
                c->loop = lp ? 1u : 0u;
                an_mark_clip_dirty(g_ws.clip_idx);
            }

            /* Scratch Takes: New / Dup / Load / Del */
            float w4[4] = { 0.25f, 0.25f, 0.25f, 0.25f };
            ed_ui_row_begin(4, w4);
            if (ed_ui_button("New", ED_BTN_DEFAULT)) {
                uint32_t bn = 0u;
                EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
                for (uint32_t f = 0; f < c->frames; ++f) {
                    for (uint32_t b = 0; b < g_ws.rig.bone_count; ++b) {
                        c->keys[f * g_ws.rig.bone_count + b] = an_ident_key(f);
                        c->keys[f * g_ws.rig.bone_count + b].flags = ED_KF_DIRTY;
                    }
                }
                an_mark_clip_dirty(g_ws.clip_idx);
                an_push_clip_undo("New Clip", g_ws.clip_idx, before, bn, 0ull);
                free(before);
            }
            if (ed_ui_button("Dup", ED_BTN_DEFAULT)) {
                int slot = -1;
                for (int i = 0; i < (int)ED_RIG_MAX_SCRATCH_TAKES; ++i) {
                    if (!g_ws.takes[i].used) { slot = i; break; }
                }
                if (slot < 0) slot = g_ws.sel_take;
                AnScratchTake *tk = &g_ws.takes[slot];
                free(tk->keys);
                uint32_t n = c->frames * g_ws.rig.bone_count;
                tk->keys = (EdKeyTrks *)malloc((size_t)n * sizeof(EdKeyTrks));
                if (tk->keys && c->keys) {
                    memcpy(tk->keys, c->keys, (size_t)n * sizeof(EdKeyTrks));
                    tk->frames = c->frames; tk->bone_count = g_ws.rig.bone_count;
                    tk->fps = c->fps; tk->loop = c->loop; tk->used = true;
                    snprintf(tk->name, sizeof(tk->name), "%s_t%d", c->name[0] ? c->name : "clip", slot + 1);
                    g_ws.sel_take = slot;
                    ed_ui_toast(ED_TOAST_OK, "Saved take %s", tk->name);
                }
            }
            if (ed_ui_button("Load", ED_BTN_DEFAULT)) {
                AnScratchTake *tk = &g_ws.takes[g_ws.sel_take];
                if (tk->used && tk->keys && tk->bone_count == g_ws.rig.bone_count) {
                    if (an_resize_clip(c, tk->frames)) {
                        memcpy(c->keys, tk->keys, (size_t)tk->frames * tk->bone_count * sizeof(EdKeyTrks));
                        c->fps = tk->fps; c->loop = tk->loop;
                        an_mark_clip_dirty(g_ws.clip_idx);
                        ed_ui_toast(ED_TOAST_OK, "Loaded take %s", tk->name);
                    }
                }
            }
            if (ed_ui_button("Del", ED_BTN_DANGER)) {
                AnScratchTake *tk = &g_ws.takes[g_ws.sel_take];
                if (tk->used) {
                    free(tk->keys);
                    memset(tk, 0, sizeof(*tk));
                }
            }
            ed_ui_row_end();

            const char *tnames[ED_RIG_MAX_SCRATCH_TAKES];
            for (uint32_t i = 0; i < ED_RIG_MAX_SCRATCH_TAKES; ++i) {
                tnames[i] = g_ws.takes[i].used ? g_ws.takes[i].name : "(empty take)";
            }
            (void)ed_ui_dropdown("Take", &g_ws.sel_take, tnames, (int)ED_RIG_MAX_SCRATCH_TAKES);
        }
    }

    if (!g_ws.rig_loaded) { ed_ui_panel_end(); return; }
    EdClip *c = an_clip();
    uint32_t cur_f = an_cur_frame();

    /* 2. Bone Outliner */
    if (ed_ui_section("Bones", true)) {
        (void)ed_ui_search_box("bone_search", g_ws.search, sizeof(g_ws.search), "Filter bones...");
        float wf[2] = { 0.5f, 0.5f };
        ed_ui_row_begin(2, wf);
        if (ed_ui_chip("Only Sel", g_ws.only_sel)) g_ws.only_sel = !g_ws.only_sel;
        if (ed_ui_chip("Only Keyed", g_ws.only_keyed)) g_ws.only_keyed = !g_ws.only_keyed;
        ed_ui_row_end();

        /* 8 Bone Collection visibility chips */
        float wc[8] = { 0.125f,0.125f,0.125f,0.125f,0.125f,0.125f,0.125f,0.125f };
        ed_ui_row_begin(8, wc);
        for (uint32_t i = 0; i < ED_MAX_COLLECTIONS; ++i) {
            char cl[4]; snprintf(cl, sizeof(cl), "%u", i);
            bool on = (g_ws.rig.collection_vis_mask & (1u << i)) != 0u;
            if (ed_ui_chip(cl, on)) g_ws.rig.collection_vis_mask ^= (1u << i);
        }
        ed_ui_row_end();

        /* Add / Extrude / Del / Reparent */
        float wa[4] = { 0.25f, 0.25f, 0.25f, 0.25f };
        ed_ui_row_begin(4, wa);
        if (ed_ui_button("+Add", ED_BTN_DEFAULT)) {
            char nm[32]; snprintf(nm, sizeof(nm), "bone_%u", g_ws.rig.bone_count);
            float h[4] = {0, 0.5f, 0, 0.05f}, t[4] = {0, 0.7f, 0, 0.04f};
            int nb = ed_rig_add_bone(&g_ws.rig, nm, (int16_t)g_ws.active_bone, h, t);
            if (nb >= 0) { g_ws.active_bone = nb; g_ws.sel_mask = (1u << (uint32_t)nb); }
        }
        if (ed_ui_button("Extr", ED_BTN_DEFAULT) && g_ws.active_bone >= 0) {
            const EdBone *pb = &g_ws.rig.bones[g_ws.active_bone];
            float nt[4] = {
                pb->tail[0] + (pb->tail[0] - pb->head[0]) * 0.7f,
                pb->tail[1] + (pb->tail[1] - pb->head[1]) * 0.7f + 0.05f,
                pb->tail[2] + (pb->tail[2] - pb->head[2]) * 0.7f,
                pb->tail[3]
            };
            int nb = ed_rig_extrude_bone(&g_ws.rig, (uint32_t)g_ws.active_bone, nt);
            if (nb >= 0) { g_ws.active_bone = nb; g_ws.sel_mask = (1u << (uint32_t)nb); }
        }
        if (ed_ui_button("Repar", g_ws.reparent_pick ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            g_ws.reparent_pick = !g_ws.reparent_pick;
        }
        if (ed_ui_button("Del", ED_BTN_DANGER) && g_ws.active_bone > 0) {
            if (ed_rig_remove_bone(&g_ws.rig, (uint32_t)g_ws.active_bone, true)) {
                g_ws.active_bone = 0; g_ws.sel_mask = 1u;
                g_ws.audit_dirty = true;
            }
        }
        ed_ui_row_end();

        an_draw_bone_tree_rec(-1, 0, c, cur_f);
    }

    /* 3. 8-Layer Stack */
    if (c && ed_ui_section("Layers (8 max)", true)) {
        float wl[4] = { 0.25f, 0.25f, 0.25f, 0.25f };
        ed_ui_row_begin(4, wl);
        EdLayerKind add_k = ED_LAYER_KIND_BASE;
        if (ed_ui_button("+Ovr", ED_BTN_DEFAULT)) add_k = ED_LAYER_KIND_OVERRIDE;
        if (ed_ui_button("+Add", ED_BTN_DEFAULT)) add_k = ED_LAYER_KIND_ADDITIVE;
        if (ed_ui_button("+Spr", ED_BTN_DEFAULT)) add_k = ED_LAYER_KIND_SPRING;
        if (ed_ui_button("Bake", ED_BTN_DEFAULT)) {
            uint32_t bn = 0u;
            EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
            ed_proc_bake_layers_to_base(&g_ws.rig, g_ws.clip_idx);
            an_mark_clip_dirty(g_ws.clip_idx);
            an_push_clip_undo("Bake Layers", g_ws.clip_idx, before, bn, 0ull);
            free(before);
        }
        ed_ui_row_end();

        if (add_k != ED_LAYER_KIND_BASE && c->layer_count < ED_MAX_LAYERS) {
            uint32_t li = c->layer_count++;
            EdAnimLayer *ly = &c->layers[li];
            memset(ly, 0, sizeof(*ly));
            const char *kn = (add_k == ED_LAYER_KIND_OVERRIDE) ? "Ovr"
                           : (add_k == ED_LAYER_KIND_ADDITIVE) ? "Add" : "Spring";
            snprintf(ly->name, sizeof(ly->name), "%s %u", kn, li);
            ly->bone_mask = g_ws.sel_mask ? g_ws.sel_mask : 0x0FFFFFFFu;
            ly->weight = 1.0f;
            ly->kind = (uint8_t)add_k;
            if (add_k != ED_LAYER_KIND_SPRING && c->frames > 0u) {
                uint32_t n = c->frames * g_ws.rig.bone_count;
                ly->keys = (EdKeyTrks *)calloc((size_t)n, sizeof(EdKeyTrks));
                if (ly->keys) {
                    for (uint32_t f = 0; f < c->frames; ++f)
                        for (uint32_t b = 0; b < g_ws.rig.bone_count; ++b)
                            ly->keys[f * g_ws.rig.bone_count + b] = an_ident_key(f);
                }
            }
            c->active_layer = (uint8_t)li;
            an_mark_clip_dirty(g_ws.clip_idx);
        }

        for (uint32_t li = 0; li < c->layer_count && li < ED_MAX_LAYERS; ++li) {
            EdAnimLayer *ly = &c->layers[li];
            ed_ui_push_id_u64(0x7A00ull | li);
            float wr[4] = { 0.52f, 0.16f, 0.16f, 0.16f };
            ed_ui_row_begin(4, wr);
            if (ed_ui_chip(ly->name, c->active_layer == li)) c->active_layer = (uint8_t)li;
            if (ed_ui_chip("M", ly->muted != 0u))  { ly->muted ^= 1u; an_mark_clip_dirty(g_ws.clip_idx); }
            if (ed_ui_chip("S", ly->solo != 0u))   { ly->solo  ^= 1u; an_mark_clip_dirty(g_ws.clip_idx); }
            if (li > 0u && ed_ui_button("x", ED_BTN_GHOST)) {
                free(ly->keys);
                for (uint32_t k = li; k + 1u < c->layer_count; ++k) c->layers[k] = c->layers[k + 1u];
                c->layer_count -= 1u;
                if (c->active_layer >= c->layer_count) c->active_layer = 0u;
                an_mark_clip_dirty(g_ws.clip_idx);
                ed_ui_row_end();
                ed_ui_pop_id();
                break;
            } else if (li == 0u) {
                ed_ui_label("B", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
            }
            ed_ui_row_end();
            if (c->active_layer == li && li > 0u) {
                float mx = (ly->kind == ED_LAYER_KIND_ADDITIVE) ? 2.0f : 1.0f;
                if (ed_ui_slider_f32("Weight", &ly->weight, 0.0f, mx, "%.2f", 1.0f) & ED_EDIT_CHANGED) {
                    an_mark_clip_dirty(g_ws.clip_idx);
                }
                float wm[2] = { 0.5f, 0.5f };
                ed_ui_row_begin(2, wm);
                if (ed_ui_button("Mask=Sel", ED_BTN_GHOST) && g_ws.sel_mask) {
                    ly->bone_mask = g_ws.sel_mask; an_mark_clip_dirty(g_ws.clip_idx);
                }
                if (ed_ui_button("Mask=All", ED_BTN_GHOST)) {
                    ly->bone_mask = 0x0FFFFFFFu; an_mark_clip_dirty(g_ws.clip_idx);
                }
                ed_ui_row_end();
            }
            ed_ui_pop_id();
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* 10. Right Dock: Pose / Bind / Weight + Proc Inspector                      */
/* -------------------------------------------------------------------------- */

static void an_draw_pose_inspector(EdClip *c) {
    uint32_t f = an_cur_frame();
    if (g_ws.active_bone >= 0 && (uint32_t)g_ws.active_bone < g_ws.rig.bone_count && c && c->keys) {
        uint32_t ab = (uint32_t)g_ws.active_bone;
        const EdBone *bn = &g_ws.rig.bones[ab];
        if (ed_ui_section("Transform", true)) {
            ed_ui_label_fmt(ED_FONT_UI_SEMI, ED_COL_GOLD, "%s  (#%u)", bn->name, ab);
            EdKeyTrks kt = g_ws.cur_pose.local[ab];
            float rv[4] = {0};
            ed_rig_quat_to_view(kt.q, NULL, (EdRotView)c->rot_view, rv);
            uint32_t et = ed_ui_drag_xyz("Pos", &kt.t[0], &kt.t[1], &kt.t[2], 0.005f, -20.0f, 20.0f);
            uint32_t er = ed_ui_drag_xyz("Rot", &rv[0], &rv[1], &rv[2], 0.5f, -720.0f, 720.0f);
            uint32_t es = ed_ui_drag_xyz("Scl", &kt.s[0], &kt.s[1], &kt.s[2], 0.01f, 0.05f, 10.0f);
            if ((et | er | es) & ED_EDIT_CHANGED) {
                if (er & ED_EDIT_CHANGED) ed_rig_view_to_quat(rv, (EdRotView)c->rot_view, kt.q);
                kt.flags |= (ED_KF_DIRTY | ED_KF_SPARSE);
                ed_rig_set_key(&g_ws.rig, g_ws.clip_idx, f, ab, &kt, (EdKeyKind)kt.kind);
                an_mark_clip_dirty(g_ws.clip_idx);
            }
            if (rv[3] > 0.5f) {
                ed_ui_badge("GIMBAL > 81.4 deg", 0x44FBBF24u, ED_COL_WARN);
            }
            float w2[2] = { 0.5f, 0.5f };
            ed_ui_row_begin(2, w2);
            if (ed_ui_button("Key (I)", ED_BTN_PRIMARY)) an_insert_key_selected(ED_KK_NORMAL);
            if (ed_ui_button("Reset", ED_BTN_DEFAULT)) {
                uint32_t bn_n = 0u;
                EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn_n);
                ed_rig_reset_pose(&g_ws.rig, g_ws.clip_idx, f, g_ws.sel_mask ? g_ws.sel_mask : (1u << ab));
                an_mark_clip_dirty(g_ws.clip_idx);
                an_push_clip_undo("Reset Pose", g_ws.clip_idx, before, bn_n, 0ull);
                free(before);
            }
            ed_ui_row_end();
        }

        if (ed_ui_section("IK & Ground Pins", true)) {
            int ci = an_find_ik_chain_for_end(ab);
            if (ci >= 0) {
                EdLimbChain *ch = &g_ws.rig.chains[ci];
                static const char *const kIkModes[3] = { "FK", "2-Bone IK", "FABRIK" };
                int im = (int)ch->ik_mode;
                if (ed_ui_dropdown("Mode", &im, kIkModes, 3)) ch->ik_mode = (uint8_t)im;
                (void)ed_ui_slider_f32("Soft IK", &ch->last_v[3], 0.0f, 0.20f, "%.3f", ED_RIG_SOFT_IK_DEFAULT);
                if (ed_ui_button("Snap FK -> IK", ED_BTN_DEFAULT)) {
                    ed_ik_snap_fk_to_ik(&g_ws.rig, g_ws.clip_idx, f, (uint32_t)ci);
                    an_mark_clip_dirty(g_ws.clip_idx);
                }
            } else {
                if (ed_ui_button("Auto-Detect IK Chains", ED_BTN_DEFAULT)) {
                    uint32_t n = ed_ik_auto_detect_chains(&g_ws.rig);
                    ed_ui_toast(ED_TOAST_INFO, "Detected %u IK chains", n);
                }
            }
            float wp[3] = { 0.34f, 0.33f, 0.33f };
            ed_ui_row_begin(3, wp);
            bool pinned = an_find_pin(c, ab, f) >= 0;
            if (ed_ui_button(pinned ? "Unpin" : "Pin (P)", pinned ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                an_toggle_pin_active();
            }
            if (ed_ui_button("AutoPin", ED_BTN_DEFAULT)) {
                uint32_t n = ed_ik_auto_detect_contacts(&g_ws.rig, g_ws.clip_idx, 0.04f, 0.25f);
                ed_ui_toast(ED_TOAST_OK, "Added %u contact pins", n);
            }
            if (ed_ui_button("BakePin", ED_BTN_DEFAULT)) {
                int pi = an_find_pin(c, ab, f);
                if (pi >= 0) {
                    ed_ik_bake_pin_range(&g_ws.rig, g_ws.clip_idx, (uint32_t)pi);
                    an_mark_clip_dirty(g_ws.clip_idx);
                }
            }
            ed_ui_row_end();

            /* Live foot-skate meter */
            EdFootSkateInfo fs[4];
            uint32_t fn = ed_rig_measure_foot_skate(&g_ws.rig, g_ws.clip_idx, f, fs, 4u);
            for (uint32_t i = 0; i < fn; ++i) {
                uint32_t col = (fs[i].cur_cm_s > 8.0f) ? ED_COL_ERR : ED_COL_OK;
                ed_ui_label_fmt(ED_FONT_MONO, col, "Skate %s: %.1f cm/s",
                                g_ws.rig.bones[fs[i].bone].name, fs[i].cur_cm_s);
            }
        }
    }

    if (c && ed_ui_section("Pose & Cycle Ops", true)) {
        float w3[3] = { 0.33f, 0.33f, 0.34f };
        ed_ui_row_begin(3, w3);
        if (ed_ui_button("Copy", ED_BTN_DEFAULT)) an_copy_keys_or_pose();
        if (ed_ui_button("Paste", ED_BTN_DEFAULT)) an_paste_keys_or_pose(false);
        if (ed_ui_button("FlipV", ED_BTN_DEFAULT)) an_paste_keys_or_pose(true);
        ed_ui_row_end();

        float w2[2] = { 0.5f, 0.5f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Mirror Pose", ED_BTN_DEFAULT)) an_mirror_current_pose();
        if (ed_ui_button("Opp-Phase", ED_BTN_DEFAULT)) {
            uint32_t bn = 0u;
            EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
            ed_proc_mirror_half_cycle(&g_ws.rig, g_ws.clip_idx);
            an_mark_clip_dirty(g_ws.clip_idx);
            an_push_clip_undo("Opposite-Phase Cycle", g_ws.clip_idx, before, bn, 0ull);
            free(before);
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Seamless Loop", ED_BTN_DEFAULT)) {
            uint32_t bn = 0u;
            EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
            ed_proc_make_seamless_loop(&g_ws.rig, g_ws.clip_idx, (uint32_t)g_ws.loop_blend_f);
            an_mark_clip_dirty(g_ws.clip_idx);
            an_push_clip_undo("Seamless Loop", g_ws.clip_idx, before, bn, 0ull);
            free(before);
        }
        (void)ed_ui_drag_i32("Blend", &g_ws.loop_blend_f, 0.25f, 1, 16, 4);
        ed_ui_row_end();

        (void)ed_ui_slider_f32("Push x", &g_ws.push_factor, 0.0f, 2.5f, "%.2fx", 1.25f);
        if (ed_ui_button("Apply Push Pose", ED_BTN_DEFAULT)) {
            uint32_t bn = 0u;
            EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
            ed_rig_push_pose(&g_ws.rig, g_ws.clip_idx, f,
                             g_ws.sel_mask ? g_ws.sel_mask : 0x0FFFFFFFu, g_ws.push_factor);
            an_mark_clip_dirty(g_ws.clip_idx);
            an_push_clip_undo("Push Pose", g_ws.clip_idx, before, bn, 0ull);
            free(before);
        }
    }

    if (ed_ui_section("Arcs, Ghosts & Bones", false)) {
        (void)ed_ui_checkbox("Motion Arcs (T)", &g_ws.arc.enabled);
        if (g_ws.active_bone >= 0) {
            uint32_t bit = (1u << (uint32_t)g_ws.active_bone);
            bool on = (g_ws.arc.bone_mask & bit) != 0u;
            if (ed_ui_checkbox("Track Active Bone", &on)) g_ws.arc.bone_mask ^= bit;
        }
        static const char *const kArcSp[3] = { "World", "Root-Local", "Parent" };
        int asp = (int)g_ws.arc.space;
        if (ed_ui_dropdown("Arc Space", &asp, kArcSp, 3)) g_ws.arc.space = (EdArcSpace)asp;
        (void)ed_ui_checkbox("Spacing Ticks", &g_ws.arc.show_ticks);
        (void)ed_ui_checkbox("Prop. Drag (O)", &g_ws.prop_edit);
        (void)ed_ui_slider_f32("Arc W", &g_ws.arc.width_pt, 1.0f, 6.0f, "%.1f pt", 2.25f);

        ed_ui_separator();
        static const char *const kOnion[4] = { "Off", "Frames", "Keys", "Cycle-Check" };
        int om = (int)g_ws.onion.mode;
        if (ed_ui_dropdown("Onion", &om, kOnion, 4)) g_ws.onion.mode = (EdOnionMode)om;
        int32_t pc = g_ws.onion.past_count, fc = g_ws.onion.future_count, st = g_ws.onion.step_frames;
        if (ed_ui_slider_i32("Past", &pc, 0, 8, 2) & ED_EDIT_CHANGED) g_ws.onion.past_count = (uint8_t)pc;
        if (ed_ui_slider_i32("Future", &fc, 0, 8, 2) & ED_EDIT_CHANGED) g_ws.onion.future_count = (uint8_t)fc;
        if (ed_ui_slider_i32("Step", &st, 1, 12, 3) & ED_EDIT_CHANGED) g_ws.onion.step_frames = (uint8_t)st;
        (void)ed_ui_slider_f32("Ghost A", &g_ws.onion.alpha, 0.05f, 0.85f, "%.2f", 0.34f);
        (void)ed_ui_checkbox("Treadmill Unroll", &g_ws.onion.treadmill_unroll);

        ed_ui_separator();
        bool xh = (g_ws.ov_flags & ED_OVF_XRAY_HARD) != 0u;
        if (ed_ui_checkbox("Hard X-Ray", &xh)) g_ws.ov_flags ^= ED_OVF_XRAY_HARD;
        bool ax = (g_ws.ov_flags & ED_OVF_SHOW_AXES) != 0u;
        if (ed_ui_checkbox("Bone Axes", &ax)) g_ws.ov_flags ^= ED_OVF_SHOW_AXES;
        (void)ed_ui_slider_f32("Bone A", &g_ws.bone_alpha, 0.15f, 1.0f, "%.2f", 0.88f);
    }
}

static void an_draw_bind_inspector(void) {
    if (g_ws.active_bone >= 0 && (uint32_t)g_ws.active_bone < g_ws.rig.bone_count) {
        uint32_t ab = (uint32_t)g_ws.active_bone;
        EdBone *bn = &g_ws.rig.bones[ab];
        if (ed_ui_section("Bind Bone", true)) {
            (void)ed_ui_input_text("bn_name", bn->name, sizeof(bn->name), "bone name");
            static const char *const kRoles[9] = {
                "None","Root","Spine","Head","Tail","Limb","Foot","Wing","Prop"
            };
            int rl = (int)bn->role;
            if (ed_ui_dropdown("Role", &rl, kRoles, 9)) bn->role = (uint8_t)rl;
            int32_t col = bn->collection;
            if (ed_ui_slider_i32("Collection", &col, 0, 7, 0) & ED_EDIT_CHANGED) bn->collection = (uint8_t)col;

            bool def = (bn->flags & ED_BF_DEFORM) != 0u;
            bool lck = (bn->flags & ED_BF_LOCKED) != 0u;
            bool hid = (bn->flags & ED_BF_HIDDEN) != 0u;
            if (ed_ui_checkbox("Deform", &def)) bn->flags ^= ED_BF_DEFORM;
            if (ed_ui_checkbox("Locked", &lck)) bn->flags ^= ED_BF_LOCKED;
            if (ed_ui_checkbox("Hidden", &hid)) bn->flags ^= ED_BF_HIDDEN;

            (void)ed_ui_checkbox("Gizmo Edits Tail", &g_ws.bind_edit_tail);
            (void)ed_ui_checkbox("Preserve Deform", &g_ws.bind_preserve_deform);

            float nh[4], nt[4], roll = bn->roll;
            memcpy(nh, bn->head, sizeof(nh));
            memcpy(nt, bn->tail, sizeof(nt));
            uint32_t eh = ed_ui_drag_xyz("Head", &nh[0], &nh[1], &nh[2], 0.005f, -20.0f, 20.0f);
            uint32_t et = ed_ui_drag_xyz("Tail", &nt[0], &nt[1], &nt[2], 0.005f, -20.0f, 20.0f);
            uint32_t er = ed_ui_drag_f32("Roll", &roll, 0.02f, -3.1416f, 3.1416f, "%.2f", 0.0f);
            if ((eh | et | er) & ED_EDIT_CHANGED) {
                ed_rig_edit_bind_bone(&g_ws.rig, ab, nh, nt, roll, g_ws.bind_preserve_deform);
            }
            (void)ed_ui_drag_f32("Head R", &bn->head[3], 0.002f, 0.005f, 1.5f, "%.3f m", 0.06f);
            (void)ed_ui_drag_f32("Tail R", &bn->tail[3], 0.002f, 0.005f, 1.5f, "%.3f m", 0.04f);
            (void)ed_ui_drag_f32("Falloff p", &bn->falloff_p, 0.05f, 0.5f, 8.0f, "%.2f", 3.0f);
            (void)ed_ui_drag_f32("W Scale", &bn->weight_scale, 0.02f, 0.05f, 10.0f, "%.2f", 1.0f);
            (void)ed_ui_drag_f32("Mass kg", &bn->mass_kg, 0.1f, 0.05f, 500.0f, "%.1f", 1.0f);

            float w3[3] = { 0.33f, 0.33f, 0.34f };
            ed_ui_row_begin(3, w3);
            if (ed_ui_button("Split", ED_BTN_DEFAULT)) {
                int nb = ed_rig_split_bone(&g_ws.rig, ab, 0.5f);
                if (nb >= 0) { g_ws.active_bone = nb; g_ws.sel_mask = (1u << (uint32_t)nb); }
            }
            if (ed_ui_button("Mirror", ED_BTN_DEFAULT)) {
                (void)ed_rig_mirror_bone(&g_ws.rig, ab);
            }
            if (ed_ui_button("Pair L/R", ED_BTN_DEFAULT)) {
                ed_rig_auto_mirror_pairs(&g_ws.rig);
            }
            ed_ui_row_end();
        }
    }

    if (ed_ui_section("1-Click Auto-Skin", true)) {
        (void)ed_ui_checkbox("Geodesic Dijkstra", &g_ws.autoskin.geodesic);
        (void)ed_ui_checkbox("BVH4 Soft Visibility", &g_ws.autoskin.soft_visibility);
        (void)ed_ui_checkbox("Lock Parts / Locked", &g_ws.autoskin.lock_parts);
        (void)ed_ui_checkbox("Rigid Small Islands", &g_ws.autoskin.rigid_islands);
        int32_t sp = g_ws.autoskin.smooth_passes;
        if (ed_ui_slider_i32("Smooth Passes", &sp, 0, 8, 2) & ED_EDIT_CHANGED) {
            g_ws.autoskin.smooth_passes = sp;
        }
        (void)ed_ui_slider_f32("Lambda", &g_ws.autoskin.smooth_lambda, 0.0f, 0.9f, "%.2f", 0.45f);
        if (ed_ui_button("Auto-Skin Now (Never Fails)", ED_BTN_PRIMARY)) {
            double t0 = CACurrentMediaTime();
            ed_skin_autoskin(&g_ws.rig, &g_ws.autoskin);
            g_ws.audit_dirty = true;
            ed_ui_toast(ED_TOAST_OK, "Auto-skinned in %.2f ms", (CACurrentMediaTime() - t0) * 1000.0);
        }
        if (ed_ui_button("Transfer LOD0 -> LOD1/2", ED_BTN_DEFAULT)) {
            ed_skin_transfer_lods(&g_ws.rig);
            ed_ui_toast(ED_TOAST_OK, "Transferred weights to LOD1/2");
        }
    }
}

static void an_draw_weight_inspector(void) {
    if (ed_ui_section("Weight Brush", true)) {
        float w3[3] = { 0.33f, 0.33f, 0.34f };
        ed_ui_row_begin(3, w3);
        if (ed_ui_chip("Add", !g_ws.eyedropper && g_ws.brush.mode == ED_SBRUSH_ADD)) {
            g_ws.eyedropper = false; g_ws.brush.mode = ED_SBRUSH_ADD;
        }
        if (ed_ui_chip("Sub", !g_ws.eyedropper && g_ws.brush.mode == ED_SBRUSH_SUB)) {
            g_ws.eyedropper = false; g_ws.brush.mode = ED_SBRUSH_SUB;
        }
        if (ed_ui_chip("Replace", !g_ws.eyedropper && g_ws.brush.mode == ED_SBRUSH_REPLACE)) {
            g_ws.eyedropper = false; g_ws.brush.mode = ED_SBRUSH_REPLACE;
        }
        ed_ui_row_end();
        ed_ui_row_begin(3, w3);
        if (ed_ui_chip("Smooth", !g_ws.eyedropper && g_ws.brush.mode == ED_SBRUSH_SMOOTH)) {
            g_ws.eyedropper = false; g_ws.brush.mode = ED_SBRUSH_SMOOTH;
        }
        if (ed_ui_chip("Avg", !g_ws.eyedropper && g_ws.brush.mode == ED_SBRUSH_AVERAGE)) {
            g_ws.eyedropper = false; g_ws.brush.mode = ED_SBRUSH_AVERAGE;
        }
        if (ed_ui_chip("Eyedrop", g_ws.eyedropper)) {
            g_ws.eyedropper = !g_ws.eyedropper;
        }
        ed_ui_row_end();

        (void)ed_ui_slider_f32("Radius", &g_ws.brush.radius_m, 0.01f, 0.80f, "%.3f m", 0.14f);
        (void)ed_ui_slider_f32("Strength", &g_ws.brush.strength, 0.01f, 1.0f, "%.2f", 0.55f);
        (void)ed_ui_slider_f32("Falloff", &g_ws.brush.falloff, 0.0f, 0.98f, "%.2f", 0.45f);
        (void)ed_ui_slider_f32("Target W", &g_ws.brush.target_weight, 0.0f, 1.0f, "%.2f", 1.0f);
        (void)ed_ui_checkbox("X-Symmetry", &g_ws.brush.mirror_x);
        (void)ed_ui_checkbox("Auto-Normalize", &g_ws.brush.auto_normalize);
        (void)ed_ui_checkbox("Respect Locked", &g_ws.brush.respect_locked);
        (void)ed_ui_checkbox("Front Faces Only", &g_ws.brush.front_faces_only);
    }

    if (ed_ui_section("Heatmap & Bend-Test", true)) {
        (void)ed_ui_checkbox("Viridis (off = Turbo)", &g_ws.hm_viridis);
        (void)ed_ui_checkbox("Iso Contours (0.1)", &g_ws.hm_contours);
        (void)ed_ui_checkbox(">4-Bone Warn Stripe", &g_ws.hm_warn_drop5);
        (void)ed_ui_checkbox("Preview Fast 2-Bone", &g_ws.hm_fast2bone);
        (void)ed_ui_slider_f32("Opacity", &g_ws.heatmap_opacity, 0.2f, 1.0f, "%.2f", 0.94f);
        ed_ui_separator();
        (void)ed_ui_toggle("Bend-Test Wiggle", &g_ws.wiggle_on);
        if (g_ws.wiggle_on) {
            (void)ed_ui_slider_f32("Amp", &g_ws.wiggle_amp_deg, 5.0f, 75.0f, "%.0f deg", 26.0f);
            (void)ed_ui_slider_f32("Speed", &g_ws.wiggle_hz, 0.2f, 4.0f, "%.1f Hz", 1.4f);
            static const char *const kAx[3] = { "X", "Y", "Z" };
            (void)ed_ui_dropdown("Axis", &g_ws.wiggle_axis, kAx, 3);
        }
    }

    if (ed_ui_section("Weight Ops & Audit", true)) {
        float w2[2] = { 0.5f, 0.5f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Auto-Skin", ED_BTN_PRIMARY)) {
            ed_skin_autoskin(&g_ws.rig, &g_ws.autoskin);
            g_ws.audit_dirty = true;
        }
        if (ed_ui_button("Smooth Bone", ED_BTN_DEFAULT)) {
            ed_skin_smooth_bone(&g_ws.rig, g_ws.brush.active_bone, 2, 0.45f);
            g_ws.audit_dirty = true;
        }
        ed_ui_row_end();
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Normalize", ED_BTN_DEFAULT)) {
            ed_skin_normalize_all(&g_ws.rig, g_ws.brush.respect_locked);
            g_ws.audit_dirty = true;
        }
        if (ed_ui_button("Prune <1/255", ED_BTN_DEFAULT)) {
            ed_skin_prune_below(&g_ws.rig, ED_WEIGHT_ZERO_EPS);
            g_ws.audit_dirty = true;
        }
        ed_ui_row_end();
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Mirror L->R", ED_BTN_DEFAULT)) {
            ed_skin_mirror_weights(&g_ws.rig, true);
            g_ws.audit_dirty = true;
        }
        if (ed_ui_button("Mirror R->L", ED_BTN_DEFAULT)) {
            ed_skin_mirror_weights(&g_ws.rig, false);
            g_ws.audit_dirty = true;
        }
        ed_ui_row_end();

        if (g_ws.audit_dirty) {
            g_ws.audit = ed_skin_audit(&g_ws.rig);
            g_ws.audit_dirty = false;
        }
        bool clean = (g_ws.audit.unweighted_verts == 0u &&
                      g_ws.audit.non_255_verts == 0u &&
                      g_ws.audit.unsorted_verts == 0u);
        ed_ui_label_fmt(ED_FONT_MONO, clean ? ED_COL_OK : ED_COL_ERR,
                        "sum255 err:%u unsort:%u",
                        g_ws.audit.non_255_verts, g_ws.audit.unsorted_verts);
        ed_ui_label_fmt(ED_FONT_MONO,
                        g_ws.audit.over4_verts > 0u ? ED_COL_WARN : ED_COL_TEXT_SECONDARY,
                        ">4b:%u drop:%.2f 2b:%.2f",
                        g_ws.audit.over4_verts, g_ws.audit.max_dropped_w, g_ws.audit.max_2bone_err);
    }
}

static void an_draw_proc_inspector(EdClip *c) {
    if (!c) return;
    if (ed_ui_section("Clip Modifiers", true)) {
        uint32_t ev = 0u;
        ev |= ed_ui_slider_f32("Speed", &c->mod_speed, 0.25f, 3.0f, "%.2fx", 1.0f);
        ev |= ed_ui_slider_f32("Exaggerate", &c->mod_exaggerate, 0.0f, 2.5f, "%.2fx", 1.0f);
        ev |= ed_ui_slider_f32("Overlap", &c->mod_overlap_s, 0.0f, 0.25f, "%.3f s", 0.0f);
        ev |= ed_ui_slider_f32("Snap", &c->mod_snap, 0.0f, 1.0f, "%.2f", 0.0f);
        ev |= ed_ui_drag_f32("Treadmill Z", &c->treadmill_vel[2], 0.1f, -15.0f, 15.0f, "%.1f m/s", 0.0f);
        bool gp = c->mod_ground_pin != 0u;
        if (ed_ui_checkbox("Ground Pin", &gp)) { c->mod_ground_pin = gp ? 1u : 0u; ev |= ED_EDIT_CHANGED; }
        if (ev & ED_EDIT_CHANGED) an_mark_clip_dirty(g_ws.clip_idx);
    }

    if (g_ws.active_bone >= 0 && ed_ui_section("Spring Physics", true)) {
        uint32_t ab = (uint32_t)g_ws.active_bone;
        EdSpringCfg *sp = &c->springs[ab];
        static const char *const kSp[ED_SPRING_COUNT] = {
            "Off", "Tail", "Ear", "Wing", "Flesh", "Armor", "Tendril"
        };
        int pi = (int)sp->preset_id;
        if (ed_ui_dropdown("Preset", &pi, kSp, (int)ED_SPRING_COUNT)) {
            const EdBone *bn = &g_ws.rig.bones[ab];
            float dx = bn->tail[0]-bn->head[0], dy = bn->tail[1]-bn->head[1], dz = bn->tail[2]-bn->head[2];
            *sp = ed_proc_spring_preset((EdSpringPreset)pi, fmaxf(sqrtf(dx*dx+dy*dy+dz*dz), 0.05f));
            an_mark_clip_dirty(g_ws.clip_idx);
        }
        bool en = sp->enabled != 0u;
        if (ed_ui_checkbox("Enabled", &en)) { sp->enabled = en ? 1u : 0u; an_mark_clip_dirty(g_ws.clip_idx); }
        uint32_t ev = 0u;
        ev |= ed_ui_slider_f32("Freq", &sp->freq_hz, 0.5f, 12.0f, "%.1f Hz", 3.2f);
        ev |= ed_ui_slider_f32("Damping", &sp->damping, 0.05f, 2.0f, "%.2f", 0.38f);
        ev |= ed_ui_slider_f32("Gravity", &sp->gravity, -2.0f, 2.0f, "%.2f", 0.3f);
        ev |= ed_ui_slider_f32("Max Ang", &sp->max_angle_rad, 0.05f, 1.57f, "%.2f r", 0.65f);
        ev |= ed_ui_slider_f32("Weight", &sp->weight, 0.0f, 1.0f, "%.2f", 1.0f);
        if (ev & ED_EDIT_CHANGED) an_mark_clip_dirty(g_ws.clip_idx);
    }

    if (ed_ui_section("Breath & Noise", false)) {
        bool en = c->breath.enabled != 0u;
        if (ed_ui_checkbox("Enabled", &en)) { c->breath.enabled = en ? 1u : 0u; an_mark_clip_dirty(g_ws.clip_idx); }
        uint32_t ev = 0u;
        ev |= ed_ui_slider_f32("Rate", &c->breath.rate_hz, 0.1f, 3.0f, "%.2f Hz", 0.45f);
        ev |= ed_ui_slider_f32("Amp Rot", &c->breath.amp_rad, 0.0f, 0.25f, "%.3f", 0.04f);
        ev |= ed_ui_slider_f32("Amp Scl", &c->breath.amp_scale, 0.0f, 0.15f, "%.3f", 0.02f);
        ev |= ed_ui_slider_f32("Noise", &c->breath.noise_amp, 0.0f, 0.15f, "%.3f", 0.01f);
        if (ev & ED_EDIT_CHANGED) an_mark_clip_dirty(g_ws.clip_idx);
    }

    if (ed_ui_section("Gait Generator", true)) {
        static const char *const kPlans[4] = { "Biped", "Quadruped", "Hexapod", "Winged" };
        static const char *const kStyles[7] = { "Default","Walk","Trot","Gallop","Tripod","Flap","Glide" };
        int pl = (int)g_ws.gait.plan, st = (int)g_ws.gait.style;
        if (ed_ui_dropdown("Plan", &pl, kPlans, 4)) g_ws.gait.plan = (EdBodyPlan)pl;
        if (ed_ui_dropdown("Style", &st, kStyles, 7)) g_ws.gait.style = (EdGaitStyle)st;
        int32_t gf = (int32_t)g_ws.gait.frames;
        if (ed_ui_drag_i32("Frames", &gf, 0.5f, 8, 120, 24) & ED_EDIT_CHANGED) g_ws.gait.frames = (uint32_t)gf;
        (void)ed_ui_slider_f32("Stride", &g_ws.gait.stride_m, 0.1f, 2.5f, "%.2f m", 0.55f);
        (void)ed_ui_slider_f32("Lift", &g_ws.gait.lift_m, 0.02f, 0.8f, "%.2f m", 0.14f);
        (void)ed_ui_slider_f32("Speed", &g_ws.gait.speed_mps, 0.5f, 16.0f, "%.1f m/s", 4.5f);
        (void)ed_ui_slider_f32("Bob", &g_ws.gait.body_bob_m, 0.0f, 0.3f, "%.2f m", 0.04f);
        bool ip = g_ws.gait.in_place != 0u;
        if (ed_ui_checkbox("In-Place", &ip)) g_ws.gait.in_place = ip ? 1u : 0u;

        float w2[2] = { 0.5f, 0.5f };
        ed_ui_row_begin(2, w2);
        if (ed_ui_button("Gen Gait", ED_BTN_PRIMARY)) {
            g_ws.gait.clip_idx = (uint8_t)g_ws.clip_idx;
            ed_proc_gen_gait(&g_ws.rig, &g_ws.gait);
            an_mark_clip_dirty(g_ws.clip_idx);
            ed_ui_toast(ED_TOAST_OK, "Generated %s gait", kPlans[g_ws.gait.plan]);
        }
        if (ed_ui_button("Starter Clip", ED_BTN_DEFAULT)) {
            ed_proc_gen_starter_clip(&g_ws.rig, g_ws.clip_idx, g_ws.gait.plan);
            an_mark_clip_dirty(g_ws.clip_idx);
        }
        ed_ui_row_end();
    }

    if (ed_ui_section("Pose Library", true)) {
        (void)ed_ui_input_text("plib_nm", g_ws.pose_name_buf, sizeof(g_ws.pose_name_buf), "Pose name");
        if (ed_ui_button("+ Save Current Pose", ED_BTN_DEFAULT)) {
            for (uint32_t i = 0; i < AN_MAX_POSE_LIB; ++i) {
                if (!g_ws.pose_lib[i].used) {
                    snprintf(g_ws.pose_lib[i].name, sizeof(g_ws.pose_lib[i].name), "%s",
                             g_ws.pose_name_buf[0] ? g_ws.pose_name_buf : "Pose");
                    ed_rig_copy_pose(&g_ws.rig, g_ws.clip_idx, an_cur_frame(),
                                     0x0FFFFFFFu, &g_ws.pose_lib[i].pose);
                    g_ws.pose_lib[i].used = true;
                    snprintf(g_ws.pose_name_buf, sizeof(g_ws.pose_name_buf), "Pose %u", i + 2u);
                    break;
                }
            }
        }
        (void)ed_ui_slider_f32("Blend", &g_ws.pose_blend, 0.0f, 1.0f, "%.2f", 1.0f);
        for (uint32_t i = 0; i < AN_MAX_POSE_LIB; ++i) {
            if (!g_ws.pose_lib[i].used) continue;
            ed_ui_push_id_u64(0x9100ull | i);
            float wp[3] = { 0.56f, 0.24f, 0.20f };
            ed_ui_row_begin(3, wp);
            if (ed_ui_button(g_ws.pose_lib[i].name, ED_BTN_DEFAULT)) {
                uint32_t f = an_cur_frame();
                uint32_t bn = 0u;
                EdKeyTrks *before = an_snap_clip_keys(g_ws.clip_idx, &bn);
                if (g_ws.pose_blend >= 0.999f) {
                    ed_rig_paste_pose(&g_ws.rig, g_ws.clip_idx, f, &g_ws.pose_lib[i].pose, false);
                } else {
                    EdPoseSample cur;
                    ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, f, &cur);
                    ed_rig_tween_pose(&g_ws.rig, g_ws.clip_idx, f,
                                      g_ws.sel_mask ? g_ws.sel_mask : 0x0FFFFFFFu,
                                      &cur, &g_ws.pose_lib[i].pose, g_ws.pose_blend, false);
                }
                an_mark_clip_dirty(g_ws.clip_idx);
                an_push_clip_undo("Apply Pose", g_ws.clip_idx, before, bn, 0ull);
                free(before);
            }
            if (ed_ui_button("Flip", ED_BTN_GHOST)) {
                ed_rig_paste_pose(&g_ws.rig, g_ws.clip_idx, an_cur_frame(),
                                  &g_ws.pose_lib[i].pose, true);
                an_mark_clip_dirty(g_ws.clip_idx);
            }
            if (ed_ui_button("x", ED_BTN_GHOST)) g_ws.pose_lib[i].used = false;
            ed_ui_row_end();
            ed_ui_pop_id();
        }
    }
}

static void an_at_before_edit(void *user, const char *label) {
    (void)user;
    free(g_at_before);
    g_at_before_ci = g_ws.clip_idx;
    g_at_before = an_snap_clip_keys(g_at_before_ci, &g_at_before_n);
    snprintf(g_at_label, sizeof(g_at_label), "%s", label ? label : "Anim Tool");
}

static void an_at_after_edit(void *user, bool cancelled) {
    (void)user;
    if (!cancelled && g_at_before) {
        an_push_clip_undo(g_at_label, g_at_before_ci, g_at_before, g_at_before_n, 0ULL);
        an_mark_clip_dirty(g_at_before_ci);
    }
    free(g_at_before);
    g_at_before = NULL;
    g_at_before_n = 0u;
}

static void an_rtpl_before_edit(void *user, const char *label) {
    g_rtpl_before_bones = g_ws.rig.bone_count;
    an_at_before_edit(user, label);
}

static void an_rtpl_after_edit(void *user, bool cancelled) {
    bool same_bones = (g_ws.rig.bone_count == g_rtpl_before_bones);
    an_at_after_edit(user, cancelled || !same_bones);
}

static void an_draw_tools_inspector(EdWsCtx *ctx) {
    static const char *const kToolTabs[5] = { "Anim", "Paint", "Sculpt", "QA", "Rig" };
    g_tools_sub_tab = ed_ui_tabs("anim_tools_sub", kToolTabs, 5, g_tools_sub_tab);
    ed_ui_spacing(4.0f);

    if (g_tools_sub_tab == 0) {
        if (!g_anim_tools_inited) {
            ed_anim_tools_init(&g_anim_tools);
            g_anim_tools_inited = true;
        }
        const char *assets_dir = (ctx && ctx->host) ? ctx->host->assets_dir : NULL;
        ed_anim_tools_sync_rig(&g_anim_tools, &g_ws.rig, assets_dir);

        uint32_t jump_f = an_cur_frame();
        EdAnimToolsCtx tctx = {
            .rig            = &g_ws.rig,
            .assets_dir     = assets_dir,
            .clip_idx       = g_ws.clip_idx,
            .frame          = an_cur_frame(),
            .frame_f        = g_ws.frame_f,
            .sel_mask       = g_ws.sel_mask,
            .active_bone    = g_ws.active_bone,
            .out_jump_frame = &jump_f,
            .user           = ctx,
            .on_before_edit = an_at_before_edit,
            .on_after_edit  = an_at_after_edit,
        };
        EdAnimToolsAction act = ed_anim_tools_draw_panel(&g_anim_tools, &tctx);
        switch (act) {
            case ED_AT_ACT_POSE_BLENDED:
            case ED_AT_ACT_KEYS_REDUCED:
            case ED_AT_ACT_RETARGETED:
                an_mark_clip_dirty(g_ws.clip_idx);
                an_eval_current_pose(ctx ? ctx->now_s : 0.0);
                break;
            case ED_AT_ACT_JUMP_FRAME:
                g_ws.frame_f = (float)jump_f;
                g_ws.playing = false;
                an_eval_current_pose(ctx ? ctx->now_s : 0.0);
                break;
            case ED_AT_ACT_CROSSFADE_CHANGED:
                ed_anim_overlay_set_pose_override(
                    g_anim_tools.xfade_enabled ? &g_anim_tools.xfade_pose : NULL);
                break;
            default:
                break;
        }
    } else if (g_tools_sub_tab == 1) {
        if (!g_vpaint_inited) {
            ed_vpaint_init(&g_vpaint);
            g_vpaint_inited = true;
        }
        EdVpaintPanelCtx vpctx = {
            .user = ctx,
            .on_before_edit = NULL,
            .on_after_edit = NULL,
            .show_bake_button = true,
            .default_open = true,
            .pad0 = 0u, .pad1 = 0u,
        };
        uint32_t vp_act = ed_vpaint_draw_panel(&g_vpaint, &g_ws.rig, &vpctx);
        if ((vp_act & ED_VP_ACT_TOGGLED) != 0u && g_vpaint.enabled && g_sculpt_inited) {
            if (g_sculpt.stroking) (void)ed_sculpt_stroke_end(&g_sculpt, &g_ws.rig);
            g_sculpt.enabled = false;
        }
        if ((vp_act & ED_VP_ACT_BAKE_REQUESTED) != 0u) {
            (void)ed_ws_anim_bake_bcr(ctx ? ctx->host : NULL, false, NULL);
        }
    } else if (g_tools_sub_tab == 2) {
        if (!g_sculpt_inited) {
            ed_sculpt_init(&g_sculpt);
            g_sculpt_inited = true;
            if (g_ws.rig_loaded) (void)ed_sculpt_capture_baseline(&g_sculpt, &g_ws.rig, false);
        }
        EdSculptPanelCtx sctx = {
            .user = ctx,
            .on_before_edit = NULL,
            .on_after_edit = NULL,
            .cjson_path = NULL,
            .active_bone = g_ws.active_bone,
            .sync_active_bone = (g_ws.active_bone >= 0),
            .show_bake_button = true,
            .default_open = true,
            .pad0 = 0u,
        };
        uint32_t sc_act = ed_sculpt_draw_panel(&g_sculpt, &g_ws.rig, &sctx);
        if ((sc_act & ED_SCULPT_ACT_TOGGLED) != 0u && g_sculpt.enabled && g_vpaint_inited) {
            g_vpaint.enabled = false;
        }
        if ((sc_act & (ED_SCULPT_ACT_MESH_CHANGED | ED_SCULPT_ACT_NORMALS_UPDATED |
                       ED_SCULPT_ACT_UNDO | ED_SCULPT_ACT_RESET)) != 0u) {
            g_ws.rig.mesh_dirty_mask |= 1u;
        }
        if ((sc_act & ED_SCULPT_ACT_LODS_PROPAGATED) != 0u) {
            g_ws.rig.mesh_dirty_mask |= 0x7u;
        }
        if ((sc_act & ED_SCULPT_ACT_BAKE_REQUESTED) != 0u) {
            (void)ed_ws_anim_bake_bcr(ctx ? ctx->host : NULL, false, NULL);
        }
    } else if (g_tools_sub_tab == 3) {
        if (!g_anim_compare_inited) {
            ed_anim_compare_init(&g_anim_compare);
            g_anim_compare_inited = true;
        }
        uint32_t jump_f = an_cur_frame();
        EdAnimCompareCtx cctx = {
            .rig            = &g_ws.rig,
            .clip_idx       = g_ws.clip_idx,
            .frame          = an_cur_frame(),
            .compare_clip   = NULL,
            .out_jump_frame = &jump_f,
            .user           = ctx,
            .on_before_edit = an_at_before_edit,
            .on_after_edit  = an_at_after_edit,
        };
        EdAnimCompareAction act = ed_anim_compare_draw_panel(&g_anim_compare, &cctx);
        switch (act) {
            case ED_AC_ACT_PLANTED_FEET:
            case ED_AC_ACT_LIFTED_FLOOR:
            case ED_AC_ACT_HEALED_SEAM:
                an_mark_clip_dirty(g_ws.clip_idx);
                an_eval_current_pose(ctx ? ctx->now_s : 0.0);
                break;
            case ED_AC_ACT_JUMP_FRAME:
                g_ws.frame_f = (float)jump_f;
                g_ws.playing = false;
                an_eval_current_pose(ctx ? ctx->now_s : 0.0);
                break;
            default:
                break;
        }
    } else {
        if (!g_rig_tpl_inited) {
            ed_rig_tpl_state_init(&g_rig_tpl);
            g_rig_tpl_inited = true;
            g_rig_tpl.sel_kind = (int32_t)ed_rig_tpl_guess_kind(&g_ws.rig);
        }
        char tools_dir[512];
        if (ctx && ctx->host && ctx->host->root_dir && ctx->host->root_dir[0]) {
            snprintf(tools_dir, sizeof(tools_dir), "%s/tools", ctx->host->root_dir);
        } else {
            snprintf(tools_dir, sizeof(tools_dir), "tools");
        }
        char cjson_path[512] = {0};
        if (g_ws.rig.source_dir[0] && g_ws.rig.name[0]) {
            snprintf(cjson_path, sizeof(cjson_path), "%s/%s.cjson",
                     g_ws.rig.source_dir, g_ws.rig.name);
        }
        EdRigTplCtx rctx = {
            .rig            = &g_ws.rig,
            .clip_idx       = g_ws.clip_idx,
            .sel_mask       = g_ws.sel_mask,
            .active_bone    = g_ws.active_bone,
            .tools_dir      = tools_dir,
            .cjson_path     = cjson_path[0] ? cjson_path : NULL,
            .auto_skin      = NULL,
            .auto_skin_user = NULL,
            .user           = ctx,
            .before_edit    = an_rtpl_before_edit,
            .after_edit     = an_rtpl_after_edit,
        };
        EdRigTplAction ract = ed_rig_tpl_draw_panel(&g_rig_tpl, &rctx);
        switch (ract) {
            case ED_RTPL_ACT_AUTOFIT:
            case ED_RTPL_ACT_MIRROR_SKEL:
            case ED_RTPL_ACT_STARTER_SET: {
                uint32_t valid_mask = (g_ws.rig.bone_count >= 32u)
                    ? 0xFFFFFFFFu : ((1u << g_ws.rig.bone_count) - 1u);
                g_ws.sel_mask &= valid_mask;
                if (g_ws.active_bone >= (int32_t)g_ws.rig.bone_count) {
                    g_ws.active_bone = (g_ws.rig.bone_count > 0u) ? 0 : -1;
                }
                if (ract == ED_RTPL_ACT_AUTOFIT) g_ws.rig.mesh_dirty_mask |= 1u;
                for (uint32_t ci = 0u; ci < BCR_CLIP_COUNT; ++ci) {
                    an_mark_clip_dirty(ci);
                }
                g_ws.audit_dirty = true;
                ed_rig_eval_all_dirty(&g_ws.rig);
                an_eval_current_pose(ctx ? ctx->now_s : 0.0);
                break;
            }
            case ED_RTPL_ACT_BREATHING:
            case ED_RTPL_ACT_ANTICIPATE:
            case ED_RTPL_ACT_OVERLAP:
            case ED_RTPL_ACT_HIT_REACT:
                an_mark_clip_dirty(g_ws.clip_idx);
                an_eval_current_pose(ctx ? ctx->now_s : 0.0);
                break;
            default:
                break;
        }
    }
}

static void an_draw_right_dock(EdWsCtx *ctx) {
    EdRect r = ctx->right_pt;
    if (r.w < 140.0f || r.h < 80.0f) return;
    if (!ed_ui_panel_begin("Inspector", r, true)) return;
    if (!g_ws.rig_loaded) {
        ed_ui_label("Select a creature", ED_FONT_UI, ED_COL_TEXT_MUTED);
        ed_ui_panel_end();
        return;
    }

    const char *lens_lbl = (g_ws.lens == ED_LENS_POSE) ? "Pose"
                         : (g_ws.lens == ED_LENS_BIND) ? "Bind" : "Weight";
    const char *tabs[3] = { lens_lbl, "Proc & Lib", "Tools" };
    g_ws.right_tab = ed_ui_tabs("anim_rtabs", tabs, 3, g_ws.right_tab);

    EdClip *c = an_clip();
    if (g_ws.right_tab == 2) {
        an_draw_tools_inspector(ctx);
    } else if (g_ws.right_tab == 1) {
        an_draw_proc_inspector(c);
    } else if (g_ws.lens == ED_LENS_POSE) {
        an_draw_pose_inspector(c);
    } else if (g_ws.lens == ED_LENS_BIND) {
        an_draw_bind_inspector();
    } else {
        an_draw_weight_inspector();
    }
    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* 11. Bottom Dock: Toolbar, Tween Machine, Dope Sheet, Synced F-Curves       */
/* -------------------------------------------------------------------------- */

static EdKeyGlyph an_key_glyph(const EdKeyTrks *k) {
    if (k->interp == ED_INTERP_STEP || k->ease == ED_EASE_STEP) return ED_KG_STEPPED;
    if (k->ease == ED_EASE_BOUNCE) return ED_KG_BOUNCE;
    switch (k->kind) {
        case ED_KK_BREAKDOWN: return ED_KG_BREAKDOWN;
        case ED_KK_EXTREME:   return ED_KG_EXTREME;
        case ED_KK_HOLD:      return ED_KG_HOLD;
        default:              return ED_KG_NORMAL;
    }
}

static void an_draw_key_sdf(EdVec2 p, EdKeyGlyph g, bool sel, uint32_t col) {
    uint32_t fill = sel ? ED_COL_BONE_SEL : col;
    uint32_t edge = sel ? 0xFFFFFFFFu : 0xFF0D0F13u;
    switch (g) {
        case ED_KG_BREAKDOWN:
            ed_ui_draw_diamond(p, 4.6f, ED_COL_INPUT_WELL, sel ? 0xFFFFFFFFu : ED_COL_BONE_PIN, 1.5f);
            break;
        case ED_KG_EXTREME:
            ed_ui_draw_diamond(p, 5.2f, fill, edge, 1.2f);
            ed_ui_draw_diamond(p, 2.2f, 0xFFFFFFFFu, 0x00000000u, 0.0f);
            break;
        case ED_KG_STEPPED:
            ed_ui_draw_rect((EdRect){p.x-3.8f, p.y-3.8f, 7.6f, 7.6f}, 1.0f, fill, edge, 1.1f);
            break;
        case ED_KG_BOUNCE:
            ed_ui_draw_line((EdVec2){p.x, p.y-4.5f}, (EdVec2){p.x+4.2f, p.y+3.5f}, 1.8f, fill, false);
            ed_ui_draw_line((EdVec2){p.x+4.2f, p.y+3.5f}, (EdVec2){p.x-4.2f, p.y+3.5f}, 1.8f, fill, false);
            ed_ui_draw_line((EdVec2){p.x-4.2f, p.y+3.5f}, (EdVec2){p.x, p.y-4.5f}, 1.8f, fill, false);
            break;
        case ED_KG_HOLD:
            ed_ui_draw_rect((EdRect){p.x-4.5f, p.y-2.0f, 9.0f, 4.0f}, 1.0f, fill, edge, 1.0f);
            break;
        case ED_KG_LOOP_GHOST:
            ed_ui_draw_diamond(p, 4.2f, 0x00000000u, 0x66F0B24Cu, 1.2f);
            break;
        default:
            ed_ui_draw_diamond(p, 4.5f, fill, edge, 1.1f);
            break;
    }
}

static void an_draw_dope_sheet(EdRect r, EdClip *c, const EdInput *in) {
    if (r.w < 160.0f || r.h < 36.0f || !c) return;
    float lw = fminf(AN_LABEL_COL_W, r.w * 0.30f);
    EdRect lbl_r = { r.x, r.y, lw, r.h };
    EdRect cv_r  = { r.x + lw, r.y, r.w - lw, r.h };
    EdRect rul_r = { cv_r.x, cv_r.y, cv_r.w, AN_RULER_H };
    EdRect body_r = { cv_r.x, cv_r.y + AN_RULER_H, cv_r.w, fmaxf(cv_r.h - AN_RULER_H, 1.0f) };

    ed_ui_draw_rect(lbl_r, 0.0f, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);
    ed_ui_draw_rect(cv_r,  0.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    uint32_t bc = g_ws.rig.bone_count;
    uint32_t fc = c->frames > 0u ? c->frames : 1u;

    /* Build visible bone rows */
    uint32_t rows[ED_MAX_BONES];
    uint32_t rc = 0u;
    for (uint32_t b = 0; b < bc; ++b) {
        if (g_ws.only_sel && !(g_ws.sel_mask & (1u << b))) continue;
        if (g_ws.search[0] && !an_strcasestr_has(g_ws.rig.bones[b].name, g_ws.search)) continue;
        rows[rc++] = b;
    }

    /* Scroll / zoom shared TimeViewport */
    if (in && ed_ui_rect_contains(cv_r, in->mx, in->my)) {
        if (fabsf(in->magnify) > 1e-4f || ((in->mods & ED_MOD_OPT) && fabsf(in->scroll_y) > 1e-4f)) {
            float zf = 1.0f + in->magnify + ((in->mods & ED_MOD_OPT) ? in->scroll_y * 0.05f : 0.0f);
            g_ws.dope_cv.zoom.x = an_clampf(g_ws.dope_cv.zoom.x * an_clampf(zf, 0.5f, 2.0f), 4.0f, 80.0f);
        } else {
            if (fabsf(in->scroll_x) > 1e-4f) g_ws.dope_cv.pan.x -= in->scroll_x * 0.5f / g_ws.dope_cv.zoom.x;
            if (fabsf(in->scroll_y) > 1e-4f) {
                float max_sy = fmaxf(0.0f, (float)(rc + 1u) * AN_ROW_H - body_r.h);
                g_ws.dope_scroll_y = an_clampf(g_ws.dope_scroll_y - in->scroll_y * 8.0f, 0.0f, max_sy);
            }
        }
    }
    float zx = g_ws.dope_cv.zoom.x;
    float px0 = cv_r.x + 12.0f - g_ws.dope_cv.pan.x * zx;

    /* Ruler scrub */
    if (in && (in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(rul_r, in->mx, in->my)) {
        g_ws.scrubbing = true;
        g_ws.was_playing_before_scrub = g_ws.playing;
        g_ws.playing = false;
    }
    if (g_ws.scrubbing && in) {
        if (in->buttons & ED_MB_LEFT) {
            float ff = (in->mx - px0) / zx;
            g_ws.frame_f = an_clampf(roundf(ff), 0.0f, (float)(fc - 1u));
        } else {
            g_ws.scrubbing = false;
            g_ws.playing = g_ws.was_playing_before_scrub;
        }
    }

    /* Draw ruler & vertical frame grid */
    ed_ui_push_clip(cv_r);
    ed_ui_draw_rect(rul_r, 0.0f, ED_COL_RAISED, ED_COL_BORDER, 1.0f);

    /* Preview range highlight */
    if (c->preview_f1 > c->preview_f0) {
        float x0 = px0 + (float)c->preview_f0 * zx;
        float x1 = px0 + (float)c->preview_f1 * zx;
        ed_ui_draw_rect((EdRect){x0, cv_r.y, fmaxf(x1 - x0, 2.0f), cv_r.h},
                        0.0f, 0x1A5E9EFFu, 0x665E9EFFu, 1.0f);
    }
    /* Interval Edit 2 px red border */
    if (g_ws.interval_edit && g_ws.interval_f1 >= g_ws.interval_f0) {
        float x0 = px0 + (float)g_ws.interval_f0 * zx;
        float x1 = px0 + (float)g_ws.interval_f1 * zx;
        ed_ui_draw_rect((EdRect){x0, body_r.y, fmaxf(x1 - x0, 4.0f), body_r.h},
                        0.0f, 0x18F87171u, ED_COL_ERR, 2.0f);
    }

    uint32_t major = (zx < 10.0f) ? 10u : ((zx < 22.0f) ? 5u : 2u);
    for (uint32_t f = 0; f <= fc; ++f) {
        float fx = px0 + (float)f * zx;
        if (fx < cv_r.x - 10.0f || fx > cv_r.x + cv_r.w + 10.0f) continue;
        bool is_maj = (f % major) == 0u;
        ed_ui_draw_line((EdVec2){fx, rul_r.y + (is_maj ? 10.0f : 14.0f)},
                        (EdVec2){fx, cv_r.y + cv_r.h}, 1.0f,
                        is_maj ? 0x22FFFFFFu : 0x0DFFFFFFu, false);
        if (is_maj) {
            char fb[12]; snprintf(fb, sizeof(fb), "%u", f);
            ed_ui_label_at((EdRect){fx + 2.0f, rul_r.y, 28.0f, 12.0f},
                           fb, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
        }
    }

    /* Summary row (row 0) + Bone rows */
    ed_ui_push_clip(body_r);
    float sum_y = body_r.y - g_ws.dope_scroll_y;
    ed_ui_draw_rect((EdRect){body_r.x, sum_y, body_r.w, AN_ROW_H}, 0.0f, 0x2220242Eu, 0x0, 0.0f);
    bool clip_has_sparse = false;
    if (c->keys) {
        for (uint32_t f = 0; f < fc && !clip_has_sparse; ++f) {
            for (uint32_t b = 0; b < bc; ++b) {
                if (c->keys[f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY)) {
                    clip_has_sparse = true;
                    break;
                }
            }
        }
        uint32_t cur_fi = an_cur_frame();
        for (uint32_t f = 0; f < fc; ++f) {
            bool any = false, any_sel = false;
            if (clip_has_sparse) {
                for (uint32_t b = 0; b < bc; ++b) {
                    uint8_t fl = c->keys[f * bc + b].flags;
                    if (fl & (ED_KF_SPARSE | ED_KF_DIRTY)) { any = true; if (fl & ED_KF_SEL) any_sel = true; }
                }
            } else {
                any = ((f % 2u) == 0u) || (f + 1u == fc);
                any_sel = (f == cur_fi);
            }
            if (any) {
                EdKeyGlyph kg = (!clip_has_sparse && (f % 6u) == 0u) ? ED_KG_EXTREME : ED_KG_NORMAL;
                an_draw_key_sdf((EdVec2){px0 + (float)f * zx, sum_y + AN_ROW_H * 0.5f},
                                kg, any_sel, ED_COL_GOLD);
            }
        }
    }

    for (uint32_t ri = 0; ri < rc; ++ri) {
        uint32_t b = rows[ri];
        float ry = body_r.y + (float)(ri + 1u) * AN_ROW_H - g_ws.dope_scroll_y;
        if (ry + AN_ROW_H < body_r.y || ry > body_r.y + body_r.h) continue;
        bool bsel = (g_ws.sel_mask & (1u << b)) != 0u;
        if (bsel) {
            ed_ui_draw_rect((EdRect){body_r.x, ry, body_r.w, AN_ROW_H}, 0.0f, 0x1AF0B24Cu, 0x0, 0.0f);
        } else if (ri & 1u) {
            ed_ui_draw_rect((EdRect){body_r.x, ry, body_r.w, AN_ROW_H}, 0.0f, 0x0AFFFFFFu, 0x0, 0.0f);
        }

        /* Pin contact span bars */
        for (uint32_t pi = 0; pi < c->pin_count && pi < ED_MAX_PINS; ++pi) {
            const EdPinSpan *ps = &c->pins[pi];
            if ((ps->flags & ED_PIN_ACTIVE) && ps->bone == b) {
                float x0 = px0 + (float)ps->f_start * zx;
                float x1 = px0 + (float)ps->f_end * zx;
                ed_ui_draw_rect((EdRect){x0, ry + 5.0f, fmaxf(x1 - x0, 6.0f), AN_ROW_H - 10.0f},
                                3.0f, 0x5522D3EEu, ED_COL_BONE_PIN, 1.0f);
            }
        }

        if (c->keys) {
            uint32_t cur_fi = an_cur_frame();
            for (uint32_t f = 0; f < fc; ++f) {
                const EdKeyTrks *k = &c->keys[f * bc + b];
                bool is_sp = (k->flags & (ED_KF_SPARSE | ED_KF_DIRTY)) != 0u;
                bool is_baked_key = !clip_has_sparse && (((f % 4u) == 0u) || (f + 1u == fc) || (bsel && (f % 2u) == 0u));
                if (!is_sp && !is_baked_key) continue;
                float fx = px0 + (float)f * zx;
                if (fx < body_r.x - 8.0f || fx > body_r.x + body_r.w + 8.0f) continue;
                EdKeyGlyph kg = is_sp ? an_key_glyph(k)
                                      : (((f % 12u) == 0u) ? ED_KG_EXTREME
                                                           : (((f % 4u) == 0u) ? ED_KG_NORMAL : ED_KG_BREAKDOWN));
                bool ksel = is_sp ? ((k->flags & ED_KF_SEL) != 0u) : (bsel && f == cur_fi);
                uint32_t kcol = bsel ? ED_COL_GOLD : (is_sp ? ED_COL_TEXT_SECONDARY : 0xCC7B8AA3u);
                an_draw_key_sdf((EdVec2){fx, ry + AN_ROW_H * 0.5f}, kg, ksel, kcol);
            }
            /* Loop ghost at frame N for looping clips */
            if (c->loop && (!clip_has_sparse || (c->keys[b].flags & (ED_KF_SPARSE | ED_KF_DIRTY)))) {
                an_draw_key_sdf((EdVec2){px0 + (float)fc * zx, ry + AN_ROW_H * 0.5f},
                                ED_KG_LOOP_GHOST, false, ED_COL_GOLD);
            }
        }
    }

    /* Key click, drag-in-time & marquee box-select */
    if (in && c->keys && !g_ws.scrubbing) {
        if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(body_r, in->mx, in->my)) {
            int32_t hit_f = -1, hit_b = -1;
            for (uint32_t ri = 0; ri < rc && hit_f < 0; ++ri) {
                uint32_t b = rows[ri];
                float cy = body_r.y + (float)(ri + 1u) * AN_ROW_H - g_ws.dope_scroll_y + AN_ROW_H * 0.5f;
                if (fabsf(in->my - cy) > 7.5f) continue;
                for (uint32_t f = 0; f < fc; ++f) {
                    if (!(c->keys[f * bc + b].flags & (ED_KF_SPARSE | ED_KF_DIRTY))) continue;
                    if (fabsf(in->mx - (px0 + (float)f * zx)) <= 6.5f) {
                        hit_f = (int32_t)f; hit_b = (int32_t)b; break;
                    }
                }
            }
            if (hit_f >= 0) {
                EdKeyTrks *hk = &c->keys[(uint32_t)hit_f * bc + (uint32_t)hit_b];
                if (!(in->mods & ED_MOD_SHIFT) && !(hk->flags & ED_KF_SEL)) {
                    for (uint32_t i = 0; i < fc * bc; ++i) c->keys[i].flags &= (uint8_t)~ED_KF_SEL;
                }
                hk->flags |= ED_KF_SEL;
                g_ws.active_bone = hit_b;
                g_ws.curve_sel_frame = hit_f;
                g_ws.dope_dragging = true;
                g_ws.dope_drag_f0 = hit_f;
                g_ws.dope_drag_last_df = 0;
                free(g_ws.dope_snap_keys);
                g_ws.dope_snap_keys = an_snap_clip_keys(g_ws.clip_idx, &g_ws.dope_snap_count);
            } else {
                if (!(in->mods & ED_MOD_SHIFT)) {
                    for (uint32_t i = 0; i < fc * bc; ++i) c->keys[i].flags &= (uint8_t)~ED_KF_SEL;
                }
                g_ws.dope_marquee = true;
                g_ws.dope_mq0 = g_ws.dope_mq1 = (EdVec2){in->mx, in->my};
            }
        } else if (g_ws.dope_dragging) {
            if (in->buttons & ED_MB_LEFT) {
                int32_t cur_mf = (int32_t)lrintf((in->mx - px0) / zx);
                int32_t df = cur_mf - g_ws.dope_drag_f0;
                if (df != g_ws.dope_drag_last_df && g_ws.dope_snap_keys &&
                    g_ws.dope_snap_count == fc * bc) {
                    memcpy(c->keys, g_ws.dope_snap_keys, (size_t)fc * bc * sizeof(EdKeyTrks));
                    for (uint32_t i = 0; i < fc * bc; ++i) {
                        if (g_ws.dope_snap_keys[i].flags & ED_KF_SEL) {
                            c->keys[i].flags &= (uint8_t)~(ED_KF_SEL | ED_KF_SPARSE);
                        }
                    }
                    for (uint32_t f = 0; f < fc; ++f) {
                        for (uint32_t b = 0; b < bc; ++b) {
                            const EdKeyTrks *sk = &g_ws.dope_snap_keys[f * bc + b];
                            if (!(sk->flags & ED_KF_SEL)) continue;
                            int32_t nf = an_clampi((int32_t)f + df, 0, (int32_t)fc - 1);
                            EdKeyTrks nk = *sk;
                            nk.tick = nf * ED_ANIM_TPF;
                            nk.flags |= (ED_KF_SPARSE | ED_KF_DIRTY | ED_KF_SEL);
                            c->keys[(uint32_t)nf * bc + b] = nk;
                        }
                    }
                    g_ws.dope_drag_last_df = df;
                    an_mark_clip_dirty(g_ws.clip_idx);
                }
            } else {
                if (g_ws.dope_drag_last_df != 0) {
                    an_push_clip_undo("Move Keys", g_ws.clip_idx, g_ws.dope_snap_keys, g_ws.dope_snap_count, 0ull);
                }
                free(g_ws.dope_snap_keys); g_ws.dope_snap_keys = NULL;
                g_ws.dope_dragging = false;
            }
        } else if (g_ws.dope_marquee) {
            g_ws.dope_mq1 = (EdVec2){in->mx, in->my};
            EdRect mq = {
                fminf(g_ws.dope_mq0.x, g_ws.dope_mq1.x),
                fminf(g_ws.dope_mq0.y, g_ws.dope_mq1.y),
                fabsf(g_ws.dope_mq1.x - g_ws.dope_mq0.x),
                fabsf(g_ws.dope_mq1.y - g_ws.dope_mq0.y)
            };
            ed_ui_draw_rect(mq, 2.0f, 0x225E9EFFu, ED_COL_ACCENT, 1.0f);
            if (!(in->buttons & ED_MB_LEFT)) {
                for (uint32_t ri = 0; ri < rc; ++ri) {
                    uint32_t b = rows[ri];
                    float cy = body_r.y + (float)(ri + 1u) * AN_ROW_H - g_ws.dope_scroll_y + AN_ROW_H * 0.5f;
                    for (uint32_t f = 0; f < fc; ++f) {
                        EdKeyTrks *k = &c->keys[f * bc + b];
                        if (!(k->flags & (ED_KF_SPARSE | ED_KF_DIRTY))) continue;
                        if (ed_ui_rect_contains(mq, px0 + (float)f * zx, cy)) {
                            k->flags |= ED_KF_SEL;
                        }
                    }
                }
                g_ws.dope_marquee = false;
            }
        }
    }
    ed_ui_pop_clip(); /* body_r */

    /* Playhead */
    float phx = px0 + g_ws.frame_f * zx;
    ed_ui_draw_line((EdVec2){phx, cv_r.y}, (EdVec2){phx, cv_r.y + cv_r.h}, 1.5f, ED_COL_GOLD, false);
    ed_ui_draw_diamond((EdVec2){phx, rul_r.y + AN_RULER_H - 4.0f}, 4.5f, ED_COL_GOLD, 0xFF0D0F13u, 1.0f);
    ed_ui_pop_clip(); /* cv_r */

    /* Left label column */
    ed_ui_push_clip(lbl_r);
    ed_ui_label_at((EdRect){lbl_r.x + 6.0f, lbl_r.y, lbl_r.w - 10.0f, AN_RULER_H},
                   "Channel", ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    ed_ui_label_at((EdRect){lbl_r.x + 6.0f, sum_y, lbl_r.w - 10.0f, AN_ROW_H},
                   "Summary", ED_FONT_UI_SEMI, ED_COL_GOLD, -1);
    for (uint32_t ri = 0; ri < rc; ++ri) {
        uint32_t b = rows[ri];
        float ry = body_r.y + (float)(ri + 1u) * AN_ROW_H - g_ws.dope_scroll_y;
        if (ry + AN_ROW_H < body_r.y || ry > body_r.y + body_r.h) continue;
        bool bsel = (g_ws.sel_mask & (1u << b)) != 0u;
        ed_ui_label_at((EdRect){lbl_r.x + 8.0f, ry, lbl_r.w - 12.0f, AN_ROW_H},
                       g_ws.rig.bones[b].name, ED_FONT_UI_SM,
                       bsel ? ED_COL_TEXT_PRIMARY : ED_COL_TEXT_SECONDARY, -1);
    }
    ed_ui_pop_clip();
}

static void an_draw_curve_editor(EdRect r, EdClip *c, const EdInput *in) {
    if (r.w < 200.0f || r.h < 68.0f || !c) return;
    EdRect hdr = { r.x, r.y, r.w, AN_CURVE_HDR_H };
    float tim_h = (r.h >= 110.0f) ? AN_TIMING_H : 0.0f;
    EdRect gr  = { r.x, r.y + AN_CURVE_HDR_H, r.w, r.h - AN_CURVE_HDR_H - tim_h };
    EdRect tr  = { r.x, r.y + r.h - tim_h, r.w, tim_h };

    /* Header strip: RotView lenses, Channel group, X/Y/Z, 7 Ease-Preset chips */
    ed_ui_draw_rect(hdr, 0.0f, ED_COL_RAISED, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(hdr);
    float x = hdr.x + 6.0f, y = hdr.y + 3.0f, h = AN_CURVE_HDR_H - 6.0f;
    static const char *const kRv[3] = { "ExpMap", "SwTwist", "Euler" };
    for (int i = 0; i < 3; ++i) {
        float bw = (i == 1) ? 68.0f : ((i == 0) ? 64.0f : 52.0f);
        if (ed_ui_button_at((EdRect){x, y, bw, h}, kRv[i],
                            (c->rot_view == i) ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            c->rot_view = (uint8_t)i;
        }
        x += bw + 2.0f;
    }
    x += 4.0f;
    static const char *const kCg[3] = { "Rot", "Pos", "Scl" };
    for (int i = 0; i < 3; ++i) {
        if (ed_ui_button_at((EdRect){x, y, 32.0f, h}, kCg[i],
                            ((int)g_ws.chan_group == i) ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.chan_group = (AnChanGroup)i;
        }
        x += 34.0f;
    }
    x += 4.0f;
    static const char *const kAx[3] = { "X", "Y", "Z" };
    for (int i = 0; i < 3; ++i) {
        if (ed_ui_button_at((EdRect){x, y, 20.0f, h}, kAx[i],
                            g_ws.chan_vis[i] ? ED_BTN_DEFAULT : ED_BTN_GHOST)) {
            g_ws.chan_vis[i] = !g_ws.chan_vis[i];
        }
        x += 22.0f;
    }
    x += 6.0f;

    /* 7 Ease-Preset chips */
    static const char *const kEaseLbl[7] = { "Lin", "Smth", "Snap", "Antic", "Over", "Bnce", "Step" };
    static const EdEase kEaseVal[7] = {
        ED_EASE_LINEAR, ED_EASE_SMOOTH, ED_EASE_SNAPPY,
        ED_EASE_ANTICIPATE, ED_EASE_OVERSHOOT, ED_EASE_BOUNCE, ED_EASE_STEP
    };
    for (int i = 0; i < 7; ++i) {
        float bw = 48.0f;
        if (x + bw > hdr.x + hdr.w - 4.0f) break;
        if (ed_ui_button_at((EdRect){x, y, bw, h}, kEaseLbl[i], ED_BTN_GHOST)) {
            an_apply_ease_preset(kEaseVal[i]);
        }
        x += bw + 2.0f;
    }
    ed_ui_pop_clip();

    /* Synced F-Curve Canvas (aligned with Dope Sheet X axis!) */
    float lw = fminf(AN_LABEL_COL_W, gr.w * 0.30f);
    EdRect side_r = { gr.x, gr.y, lw, gr.h };
    EdRect cv_r   = { gr.x + lw, gr.y, gr.w - lw, gr.h };
    ed_ui_draw_rect(side_r, 0.0f, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);

    uint32_t ab = (g_ws.active_bone >= 0 && (uint32_t)g_ws.active_bone < g_ws.rig.bone_count)
                      ? (uint32_t)g_ws.active_bone : 0u;

    /* Sync X with Dope Sheet (12 pt left margin) and auto-fit Y to active bone's range. */
    g_ws.curve_cv.zoom.x = g_ws.dope_cv.zoom.x;
    g_ws.curve_cv.pan.x  = g_ws.dope_cv.pan.x - 12.0f / fmaxf(g_ws.curve_cv.zoom.x, 1.0f);
    if (c->keys && c->frames >= 2u && cv_r.h > 16.0f) {
        float vmin = 1e30f, vmax = -1e30f;
        float pv[4] = {0}, tv[4] = {0};
        uint32_t bc0 = g_ws.rig.bone_count;
        for (uint32_t f = 0; f < c->frames; ++f) {
            const EdKeyTrks *k = &c->keys[f * bc0 + ab];
            if (g_ws.chan_group == AN_CHAN_ROT) {
                ed_rig_quat_to_view(k->q, f > 0 ? pv : NULL, (EdRotView)c->rot_view, tv);
                memcpy(pv, tv, sizeof(pv));
            } else if (g_ws.chan_group == AN_CHAN_POS) {
                memcpy(tv, k->t, sizeof(tv));
            } else {
                memcpy(tv, k->s, sizeof(tv));
            }
            for (int ch = 0; ch < 3; ++ch) {
                if (!g_ws.chan_vis[ch]) continue;
                if (tv[ch] < vmin) vmin = tv[ch];
                if (tv[ch] > vmax) vmax = tv[ch];
            }
        }
        if (vmin <= vmax) {
            float span = fmaxf(vmax - vmin, (g_ws.chan_group == AN_CHAN_ROT) ? 0.25f : 0.05f);
            float mid  = 0.5f * (vmin + vmax);
            float zy   = -(cv_r.h * 0.72f) / span; /* +Y upward */
            g_ws.curve_cv.zoom.y = zy;
            g_ws.curve_cv.pan.y  = mid - (cv_r.h * 0.5f) / zy;
        }
    }
    ed_ui_push_clip(side_r);
    ed_ui_label_at((EdRect){side_r.x + 6.0f, side_r.y + 4.0f, side_r.w - 10.0f, 16.0f},
                   g_ws.rig.bones[ab].name, ED_FONT_UI_SEMI, ED_COL_GOLD, -1);
    static const char *const kHm[5] = { "AutoClmp", "Aligned", "Free", "Vector", "Flat" };
    ed_ui_label_at((EdRect){side_r.x + 6.0f, side_r.y + 22.0f, side_r.w - 10.0f, 14.0f},
                   kHm[an_clampi(g_ws.handle_mode, 0, 4)], ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    ed_ui_pop_clip();

    if (ed_ui_canvas_begin("anim_fcurve", cv_r, &g_ws.curve_cv)) {
        /* Keep X synced back if user panned/zoomed curve canvas. */
        g_ws.dope_cv.zoom.x = an_clampf(g_ws.curve_cv.zoom.x, 4.0f, 80.0f);
        g_ws.dope_cv.pan.x  = g_ws.curve_cv.pan.x + 12.0f / fmaxf(g_ws.dope_cv.zoom.x, 1.0f);

        float step_y = (g_ws.chan_group == AN_CHAN_ROT)
                           ? ((c->rot_view == ED_RV_EULER_UNWRAP) ? 0.5f : 0.25f)
                           : 0.10f;
        ed_ui_canvas_grid(&g_ws.curve_cv, 5.0f, step_y);

        /* Amber gimbal warning band (|mid| > 81.4 deg) in Unwrapped Euler mode. */
        if (g_ws.chan_group == AN_CHAN_ROT && c->rot_view == ED_RV_EULER_UNWRAP) {
            EdVec2 hi0 = ed_ui_canvas_to_pt(&g_ws.curve_cv, (EdVec2){0,  ED_RIG_GIMBAL_WARN_DEG});
            EdVec2 hi1 = ed_ui_canvas_to_pt(&g_ws.curve_cv, (EdVec2){0,  98.6f});
            EdVec2 lo0 = ed_ui_canvas_to_pt(&g_ws.curve_cv, (EdVec2){0, -ED_RIG_GIMBAL_WARN_DEG});
            EdVec2 lo1 = ed_ui_canvas_to_pt(&g_ws.curve_cv, (EdVec2){0, -98.6f});
            ed_ui_draw_rect((EdRect){cv_r.x, fminf(hi0.y, hi1.y), cv_r.w, fmaxf(fabsf(hi1.y - hi0.y), 3.0f)},
                            0.0f, 0x28FBBF24u, 0x66FBBF24u, 1.0f);
            ed_ui_draw_rect((EdRect){cv_r.x, fminf(lo0.y, lo1.y), cv_r.w, fmaxf(fabsf(lo1.y - lo0.y), 3.0f)},
                            0.0f, 0x28FBBF24u, 0x66FBBF24u, 1.0f);
        }

        uint32_t fc = c->frames;
        uint32_t bc = g_ws.rig.bone_count;
        const uint32_t kCols[3] = { ED_COL_AXIS_X, ED_COL_AXIS_Y, ED_COL_AXIS_Z };

        if (c->keys && fc >= 2u) {
            float prev_v[4] = {0};
            float vals[ED_RIG_MAX_CLIP_FRAMES][4];
            uint32_t n = fc > ED_RIG_MAX_CLIP_FRAMES ? ED_RIG_MAX_CLIP_FRAMES : fc;
            for (uint32_t f = 0; f < n; ++f) {
                const EdKeyTrks *k = &c->keys[f * bc + ab];
                if (g_ws.chan_group == AN_CHAN_ROT) {
                    ed_rig_quat_to_view(k->q, f > 0 ? prev_v : NULL, (EdRotView)c->rot_view, vals[f]);
                    memcpy(prev_v, vals[f], sizeof(prev_v));
                } else if (g_ws.chan_group == AN_CHAN_POS) {
                    memcpy(vals[f], k->t, sizeof(prev_v));
                } else {
                    memcpy(vals[f], k->s, sizeof(prev_v));
                }
            }

            for (int ch = 0; ch < 3; ++ch) {
                if (!g_ws.chan_vis[ch]) continue;
                for (uint32_t f = 0; f + 1u < n; ++f) {
                    const EdKeyTrks *k0 = &c->keys[f * bc + ab];
                    float y0 = vals[f][ch], y1 = vals[f + 1u][ch];
                    float dy = y1 - y0;
                    EdVec2 p0 = { (float)f, y0 };
                    EdVec2 p1 = { (float)f + k0->ease_cp[0], y0 + dy * k0->ease_cp[1] };
                    EdVec2 p2 = { (float)f + k0->ease_cp[2], y0 + dy * k0->ease_cp[3] };
                    EdVec2 p3 = { (float)(f + 1u), y1 };
                    ed_ui_canvas_cubic(&g_ws.curve_cv, p0, p1, p2, p3, 1.8f, kCols[ch]);
                }
                /* Draggable keyframe points & Bezier handles on sparse/dirty keys */
                for (uint32_t f = 0; f < n; ++f) {
                    EdKeyTrks *k = &c->keys[f * bc + ab];
                    if (!(k->flags & (ED_KF_SPARSE | ED_KF_DIRTY)) && (f % 4u) != 0u && f + 1u != n) continue;
                    bool sel = (k->flags & ED_KF_SEL) != 0u;
                    EdVec2 kp = { (float)f, vals[f][ch] };
                    uint64_t kid = 0xFC000000ull | ((uint64_t)ch << 16u) | f;
                    uint32_t ev = ed_ui_canvas_key(&g_ws.curve_cv, kid, &kp, an_key_glyph(k), sel, kCols[ch]);
                    if (ev & ED_EDIT_CHANGED) {
                        vals[f][ch] = kp.y;
                        if (g_ws.chan_group == AN_CHAN_ROT) {
                            ed_rig_view_to_quat(vals[f], (EdRotView)c->rot_view, k->q);
                        } else if (g_ws.chan_group == AN_CHAN_POS) {
                            k->t[ch] = kp.y;
                        } else {
                            k->s[ch] = an_clampf(kp.y, 0.05f, 10.0f);
                        }
                        k->flags |= (ED_KF_DIRTY | ED_KF_SPARSE | ED_KF_SEL);
                        g_ws.curve_sel_frame = (int32_t)f;
                        an_mark_clip_dirty(g_ws.clip_idx);
                    }
                    if (sel && f + 1u < n) {
                        float dy = vals[f + 1u][ch] - vals[f][ch];
                        if (fabsf(dy) > 1e-4f) {
                            EdVec2 hp = { (float)f + k->ease_cp[0], vals[f][ch] + dy * k->ease_cp[1] };
                            ed_ui_canvas_line(&g_ws.curve_cv, kp, hp, 1.0f, 0xAAFFFFFFu);
                            uint32_t hev = ed_ui_canvas_key(&g_ws.curve_cv, kid ^ 0x8000ull, &hp,
                                                            ED_KG_BREAKDOWN, false, 0xFFFFFFFFu);
                            if (hev & ED_EDIT_CHANGED) {
                                k->ease_cp[0] = an_clampf(hp.x - (float)f, 0.0f, 1.0f);
                                k->ease_cp[1] = an_clampf((hp.y - vals[f][ch]) / dy, -1.5f, 2.5f);
                                k->ease = ED_EASE_CUSTOM;
                                k->flags |= ED_KF_DIRTY;
                                an_mark_clip_dirty(g_ws.clip_idx);
                            }
                        }
                    }
                }
            }
        }
        /* Synced playhead */
        EdVec2 ph = ed_ui_canvas_to_pt(&g_ws.curve_cv, (EdVec2){g_ws.frame_f, 0.0f});
        ed_ui_draw_line((EdVec2){ph.x, cv_r.y}, (EdVec2){ph.x, cv_r.y + cv_r.h}, 1.5f, ED_COL_GOLD, false);
        ed_ui_canvas_end();
    }

    /* Pinned 1D Timing Strip (spacing ticks + 2 draggable Bezier ease handles) */
    if (tim_h > 0.0f && c->keys && c->frames > 0u) {
        ed_ui_draw_rect(tr, 0.0f, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);
        ed_ui_push_clip(tr);
        ed_ui_label_at((EdRect){tr.x + 6.0f, tr.y, lw - 8.0f, tr.h},
                       "1D Timing", ED_FONT_UI_SM, ED_COL_TEXT_SECONDARY, -1);
        uint32_t sf = (g_ws.curve_sel_frame >= 0 && (uint32_t)g_ws.curve_sel_frame < c->frames)
                          ? (uint32_t)g_ws.curve_sel_frame : an_cur_frame();
        EdKeyTrks *tk = &c->keys[sf * g_ws.rig.bone_count + ab];
        EdRect sb = { tr.x + lw + 12.0f, tr.y + 4.0f, fmaxf(tr.w - lw - 24.0f, 40.0f), tr.h - 8.0f };
        ed_ui_draw_rect(sb, 4.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
        for (int i = 0; i <= 16; ++i) {
            float u = (float)i / 16.0f;
            float eu = ed_rig_ease_eval((EdEase)tk->ease, tk->ease_cp, u);
            float tx = sb.x + an_clampf(eu, 0.0f, 1.0f) * sb.w;
            ed_ui_draw_line((EdVec2){tx, sb.y + 3.0f}, (EdVec2){tx, sb.y + sb.h - 3.0f},
                            (i == 0 || i == 16) ? 1.8f : 1.1f,
                            (i == 0 || i == 16) ? ED_COL_GOLD : ED_COL_ACCENT, false);
        }
        EdVec2 c1 = { sb.x + tk->ease_cp[0] * sb.w, sb.y + (1.0f - an_clampf(tk->ease_cp[1], 0.0f, 1.0f)) * sb.h };
        EdVec2 c2 = { sb.x + tk->ease_cp[2] * sb.w, sb.y + (1.0f - an_clampf(tk->ease_cp[3], 0.0f, 1.0f)) * sb.h };
        ed_ui_draw_circle(c1, 4.0f, ED_COL_GOLD, 0xFFFFFFFFu, 1.0f);
        ed_ui_draw_circle(c2, 4.0f, ED_COL_BONE_PIN, 0xFFFFFFFFu, 1.0f);
        if (in) {
            if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(sb, in->mx, in->my)) {
                float d1 = hypotf(in->mx - c1.x, in->my - c1.y);
                float d2 = hypotf(in->mx - c2.x, in->my - c2.y);
                if (d1 < 10.0f && d1 <= d2) g_ws.timing_drag_cp = 0;
                else if (d2 < 10.0f)        g_ws.timing_drag_cp = 1;
            } else if (g_ws.timing_drag_cp >= 0) {
                if (in->buttons & ED_MB_LEFT) {
                    int idx = g_ws.timing_drag_cp * 2;
                    tk->ease_cp[idx + 0] = an_clampf((in->mx - sb.x) / sb.w, 0.0f, 1.0f);
                    tk->ease_cp[idx + 1] = an_clampf(1.0f - (in->my - sb.y) / sb.h, -0.5f, 1.5f);
                    tk->ease = ED_EASE_CUSTOM;
                    tk->flags |= ED_KF_DIRTY;
                    an_mark_clip_dirty(g_ws.clip_idx);
                } else {
                    g_ws.timing_drag_cp = -1;
                }
            }
        }
        ed_ui_pop_clip();
    }
}

static void an_draw_bottom_dock(EdWsCtx *ctx) {
    EdRect r = ctx->bottom_pt;
    if (r.w < 200.0f || r.h < 60.0f) return;
    ed_ui_draw_rect(r, 0.0f, ED_COL_DOCK_BG, ED_COL_BORDER, 1.0f);
    EdClip *c = an_clip();
    if (!c) {
        ed_ui_label_at(r, "No active clip", ED_FONT_UI, ED_COL_TEXT_MUTED, 0);
        return;
    }

    if (!g_ws.cv_inited) {
        float avail = fmaxf(r.w - AN_LABEL_COL_W - 32.0f, 120.0f);
        g_ws.dope_cv.zoom = (EdVec2){ an_clampf(avail / fmaxf((float)c->frames, 12.0f), 8.0f, 36.0f), 1.0f };
        g_ws.dope_cv.pan  = (EdVec2){ 0.0f, 0.0f };
        g_ws.curve_cv.zoom = (EdVec2){ g_ws.dope_cv.zoom.x, 0.45f };
        g_ws.curve_cv.pan  = (EdVec2){ 0.0f, 0.0f };
        g_ws.cv_inited = true;
    }

    /* 1. Toolbar: Transport + Auto-Key + Preview [ ] + Tween Machine + View */
    EdRect tb = { r.x, r.y, r.w, AN_TOOLBAR_H };
    ed_ui_draw_rect(tb, 0.0f, ED_COL_SURFACE, ED_COL_BORDER, 1.0f);
    ed_ui_push_clip(tb);
    float x = tb.x + 6.0f, y = tb.y + 3.0f, h = AN_TOOLBAR_H - 6.0f;

    if (ed_ui_button_at((EdRect){x, y, 22, h}, "|<", ED_BTN_GHOST)) g_ws.frame_f = 0.0f;
    x += 24;
    if (ed_ui_button_at((EdRect){x, y, 20, h}, "<", ED_BTN_GHOST)) {
        g_ws.frame_f = (float)an_clampi((int32_t)an_cur_frame() - 1, 0, (int32_t)c->frames - 1);
    }
    x += 22;
    if (ed_ui_button_at((EdRect){x, y, 42, h}, g_ws.playing ? "Stop" : "Play",
                        g_ws.playing ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
        g_ws.playing = !g_ws.playing;
    }
    x += 44;
    if (ed_ui_button_at((EdRect){x, y, 20, h}, ">", ED_BTN_GHOST)) {
        g_ws.frame_f = (float)an_clampi((int32_t)an_cur_frame() + 1, 0, (int32_t)c->frames - 1);
    }
    x += 22;
    if (ed_ui_button_at((EdRect){x, y, 22, h}, ">|", ED_BTN_GHOST)) {
        g_ws.frame_f = (float)(c->frames > 0u ? c->frames - 1u : 0u);
    }
    x += 26;

    char fbuf[24];
    snprintf(fbuf, sizeof(fbuf), "F%03u/%03u", an_cur_frame(), c->frames);
    ed_ui_label_at((EdRect){x, y, 66, h}, fbuf, ED_FONT_MONO, ED_COL_TEXT_PRIMARY, -1);
    x += 70;

    if (ed_ui_button_at((EdRect){x, y, 56, h}, "AutoK",
                        g_ws.auto_key ? ED_BTN_DANGER : ED_BTN_GHOST)) {
        g_ws.auto_key = !g_ws.auto_key;
    }
    x += 58;
    if (ed_ui_button_at((EdRect){x, y, 48, h}, "+Key", ED_BTN_DEFAULT)) {
        an_insert_key_selected(ED_KK_NORMAL);
    }
    x += 50;
    if (ed_ui_button_at((EdRect){x, y, 18, h}, "[", ED_BTN_GHOST)) c->preview_f0 = an_cur_frame();
    x += 20;
    if (ed_ui_button_at((EdRect){x, y, 18, h}, "]", ED_BTN_GHOST)) c->preview_f1 = an_cur_frame();
    x += 22;

    /* Key scale quick buttons (0.5x / 2x) + Interval Edit */
    if (x + 110.0f < tb.x + tb.w - 310.0f) {
        if (ed_ui_button_at((EdRect){x, y, 42, h}, "0.5x", ED_BTN_GHOST)) an_scale_selected_keys(0.5f);
        x += 44;
        if (ed_ui_button_at((EdRect){x, y, 26, h}, "2x", ED_BTN_GHOST)) an_scale_selected_keys(2.0f);
        x += 28;
        if (ed_ui_button_at((EdRect){x, y, 36, h}, "Intv",
                            g_ws.interval_edit ? ED_BTN_DANGER : ED_BTN_GHOST)) {
            g_ws.interval_edit = !g_ws.interval_edit;
        }
        x += 40;
    }

    /* Tween Machine (-150% .. +150%, non-compounding) */
    float view_w = 280.0f;
    float tw_avail = (tb.x + tb.w - view_w - 10.0f) - x;
    if (tw_avail >= 150.0f) {
        float tw_w = fminf(tw_avail - 32.0f, 190.0f);
        EdRect tw_r = { x, y, tw_w, h };
        ed_ui_draw_rect(tw_r, 4.0f, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);
        float frac = (g_ws.tween_pct + 150.0f) / 300.0f;
        float mid_x = tw_r.x + tw_r.w * 0.5f;
        float kx = tw_r.x + an_clampf(frac, 0.0f, 1.0f) * tw_r.w;
        ed_ui_draw_rect((EdRect){fminf(mid_x, kx), tw_r.y + 2.0f, fmaxf(fabsf(kx - mid_x), 2.0f), tw_r.h - 4.0f},
                        2.0f, 0x66F0B24Cu, 0x0, 0.0f);
        ed_ui_draw_line((EdVec2){mid_x, tw_r.y + 2.0f}, (EdVec2){mid_x, tw_r.y + tw_r.h - 2.0f},
                        1.0f, ED_COL_TEXT_MUTED, false);
        char tbuf[28];
        snprintf(tbuf, sizeof(tbuf), "Tween %+.0f%%", g_ws.tween_pct);
        ed_ui_label_at(tw_r, tbuf, ED_FONT_UI_SM, ED_COL_TEXT_PRIMARY, 0);

        const EdInput *in = ctx->in;
        if (in) {
            if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(tw_r, in->mx, in->my)) {
                uint32_t fa = 0, fb = 0;
                an_find_bracket_frames(c, an_cur_frame(), &fa, &fb);
                ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, fa, &g_ws.tween_a);
                ed_rig_eval_frame(&g_ws.rig, g_ws.clip_idx, fb, &g_ws.tween_b);
                free(g_ws.tween_before);
                g_ws.tween_before = an_snap_clip_keys(g_ws.clip_idx, &g_ws.tween_before_n);
                g_ws.tween_active = true;
            }
            if (g_ws.tween_active) {
                if (in->buttons & ED_MB_LEFT) {
                    float u = an_clampf((in->mx - tw_r.x) / tw_r.w, 0.0f, 1.0f);
                    g_ws.tween_pct = roundf(u * 300.0f - 150.0f);
                    float w = 0.5f + 0.005f * g_ws.tween_pct;
                    uint32_t mask = g_ws.sel_mask ? g_ws.sel_mask : 0x0FFFFFFFu;
                    ed_rig_tween_pose(&g_ws.rig, g_ws.clip_idx, an_cur_frame(), mask,
                                      &g_ws.tween_a, &g_ws.tween_b, w, g_ws.tween_world);
                    an_mark_clip_dirty(g_ws.clip_idx);
                } else {
                    an_push_clip_undo("Tween Machine", g_ws.clip_idx,
                                      g_ws.tween_before, g_ws.tween_before_n, 0ull);
                    free(g_ws.tween_before); g_ws.tween_before = NULL;
                    g_ws.tween_active = false;
                    g_ws.tween_pct = 0.0f;
                }
            }
        }
        x += tw_w + 2.0f;
        if (ed_ui_button_at((EdRect){x, y, 36, h}, "WS",
                            g_ws.tween_world ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            g_ws.tween_world = !g_ws.tween_world;
        }
        x += 40.0f;
    }

    /* >35 deg/frame matrix-lerp shrink warning */
    if (g_ws.max_rot_step_deg > ED_RIG_ROTLERP_WARN_DEG &&
        x + 68.0f < tb.x + tb.w - view_w - 6.0f) {
        char wb[20]; snprintf(wb, sizeof(wb), "!%.0fd/f", g_ws.max_rot_step_deg);
        ed_ui_label_at((EdRect){x, y, 64, h}, wb, ED_FONT_MONO, ED_COL_WARN, -1);
    }

    /* View mode toggle (right-aligned): Dope / Split / Curves / Graph / Blend2D */
    float vx = tb.x + tb.w - view_w - 4.0f;
    static const char *const kVm[5] = { "Dope", "Split", "Curves", "Graph", "Blend2D" };
    for (int i = 0; i < 5; ++i) {
        float bw = (i == 2) ? 58.0f : ((i == 3) ? 52.0f : ((i == 4) ? 64.0f : 48.0f));
        if (ed_ui_button_at((EdRect){vx, y, bw, h}, kVm[i],
                            ((int)g_ws.time_view == i) ? ED_BTN_PRIMARY : ED_BTN_GHOST)) {
            g_ws.time_view = (AnTimeView)i;
        }
        vx += bw + 2.0f;
    }
    ed_ui_pop_clip();

    /* 2. Dope Sheet, Inline Synced F-Curve Graph Editor, or State/Blend Graph */
    EdRect body = { r.x, r.y + AN_TOOLBAR_H, r.w, r.h - AN_TOOLBAR_H };
    if (g_ws.time_view == AN_VIEW_DOPE) {
        an_draw_dope_sheet(body, c, ctx->in);
    } else if (g_ws.time_view == AN_VIEW_CURVES) {
        an_draw_curve_editor(body, c, ctx->in);
    } else if (g_ws.time_view == AN_VIEW_GRAPH) {
        if (!g_anim_graph_inited) {
            ed_graph_init(&g_anim_graph);
            g_anim_graph_inited = true;
        }
        EdGraphAnimState ast;
        memset(&ast, 0, sizeof(ast));
        ast.active_clip      = g_ws.rig_loaded ? g_ws.clip_idx : ED_GRAPH_ID_NONE;
        ast.prev_clip        = g_anim_prev_clip;
        ast.crossfade_t      = g_anim_xfade_t;
        ast.crossfade_dur_s  = kAnimXfadeDurS;
        ast.crossfade_active = g_anim_xfade_active;
        ast.is_flying        = (g_ws.rig_loaded && ctx->doc && g_ws.rig.arch < ED_MAX_ARCHES)
                                 ? (ctx->doc->arch_specs[g_ws.rig.arch].is_flying != 0u) : false;
        for (uint32_t i = 0u; i < ED_GRAPH_CLIP_COUNT && i < BCR_CLIP_COUNT; ++i) {
            const EdClip *rc = &g_ws.rig.clips[i];
            if (g_ws.rig_loaded && rc->name[0]) {
                snprintf(ast.clips[i].name, sizeof(ast.clips[i].name), "%s", rc->name);
            }
            ast.clips[i].fps         = g_ws.rig_loaded ? rc->fps : 24.0f;
            ast.clips[i].frame_count = g_ws.rig_loaded ? (float)rc->frames : 0.0f;
            ast.clips[i].frame       = (i == g_ws.clip_idx) ? g_ws.frame_f : 0.0f;
            ast.clips[i].looping     = g_ws.rig_loaded ? (rc->loop != 0u) : true;
            if (i == g_ws.clip_idx) {
                ast.clips[i].weight = g_anim_xfade_active ? g_anim_xfade_t : 1.0f;
            } else if (g_anim_xfade_active && i == g_anim_prev_clip) {
                ast.clips[i].weight = 1.0f - g_anim_xfade_t;
            } else {
                ast.clips[i].weight = 0.0f;
            }
        }
        float cur_prog = (c && c->frames > 1u)
            ? an_clampf(g_ws.frame_f / (float)(c->frames - 1u), 0.0f, 1.0f) : -1.0f;
        for (uint32_t li = 0u; li < ED_MAX_LAYERS; ++li) {
            if (c && li < c->layer_count) {
                const EdAnimLayer *ly = &c->layers[li];
                snprintf(ast.layers[li].name, sizeof(ast.layers[li].name), "%s", ly->name);
                ast.layers[li].weight   = an_clampf(ly->weight, 0.0f, 1.0f);
                ast.layers[li].fps      = c->fps;
                ast.layers[li].progress = cur_prog;
                ast.layers[li].blend_mode = (ly->kind == ED_LAYER_KIND_ADDITIVE) ? 1u
                    : ((ly->bone_mask != 0x0FFFFFFFu && ly->bone_mask != 0u) ? 2u : 0u);
                ast.layers[li].muted  = (ly->muted != 0u) || (c->mute_layers != 0u && li > 0u);
                ast.layers[li].solo   = (ly->solo != 0u);
                ast.layers[li].active = (c->active_layer == li);
            } else {
                ast.layers[li].weight   = 0.0f;
                ast.layers[li].progress = -1.0f;
                ast.layers[li].muted    = true;
            }
        }
        EdGraphEvent ev = ed_graph_draw_anim(&g_anim_graph, body, &ast);
        if (ev.has_click && g_ws.rig_loaded) {
            if (ev.clicked_id < ED_GRAPH_CLIP_COUNT && ev.clicked_id < BCR_CLIP_COUNT &&
                ev.clicked_id != g_ws.clip_idx) {
                g_anim_prev_clip    = g_ws.clip_idx;
                g_anim_xfade_t      = 0.0f;
                g_anim_xfade_active = true;
                g_ws.clip_idx       = ev.clicked_id;
                g_ws.frame_f        = 0.0f;
                g_ws.gait.clip_idx  = (uint8_t)ev.clicked_id;
                g_ws.max_rot_step_deg = ed_rig_max_rot_step_deg(&g_ws.rig, g_ws.clip_idx,
                                                                &g_ws.max_rot_bone,
                                                                &g_ws.max_rot_frame);
            } else if (c && ev.clicked_id >= ED_GRAPH_ANIM_LAYER_ID_BASE &&
                       ev.clicked_id < ED_GRAPH_ANIM_LAYER_ID_BASE + c->layer_count) {
                c->active_layer = (uint8_t)(ev.clicked_id - ED_GRAPH_ANIM_LAYER_ID_BASE);
            }
        }
    } else if (g_ws.time_view == AN_VIEW_BLEND2D) {
        an_ensure_blendspace();
        uint32_t snap_slot = (g_blendspace.bake_target > 0) ? (uint32_t)(g_blendspace.bake_target - 1) : BCR_CLIP_COUNT;
        uint32_t before_n = 0u, before_frames = 0u;
        EdKeyTrks *before = NULL;
        bool may_click = (ctx->in && (ctx->in->pressed != 0u || ctx->in->released != 0u));
        if (may_click && g_ws.rig_loaded && snap_slot < BCR_CLIP_COUNT) {
            before_frames = g_ws.rig.clips[snap_slot].frames;
            before = an_snap_clip_keys(snap_slot, &before_n);
        }
        EdBsAction ba = {0};
        if (ed_ui_panel_begin("##an_blendspace", body, true)) {
            ba = ed_blendspace_draw_panel(&g_blendspace, g_ws.rig_loaded ? &g_ws.rig : NULL, ctx->dt);
            ed_ui_panel_end();
        }
        if (ba.baked_into_slot && g_ws.rig_loaded && ba.baked_slot_idx < BCR_CLIP_COUNT) {
            uint32_t si = ba.baked_slot_idx;
            const EdClip *nc = &g_ws.rig.clips[si];
            if (before && si == snap_slot && nc->keys && nc->frames > 0u) {
                size_t bsz = sizeof(AnUndoClipHdr) + (size_t)before_n * sizeof(EdKeyTrks);
                size_t asz = sizeof(AnUndoClipHdr) + (size_t)nc->frames * g_ws.rig.bone_count * sizeof(EdKeyTrks);
                uint8_t *pb = (uint8_t *)malloc(bsz);
                uint8_t *pa = (uint8_t *)malloc(asz);
                if (pb && pa) {
                    AnUndoClipHdr bh = { g_ws.rig.arch, si, before_frames, g_ws.rig.bone_count };
                    AnUndoClipHdr ah = { g_ws.rig.arch, si, nc->frames, g_ws.rig.bone_count };
                    memcpy(pb, &bh, sizeof(bh));
                    memcpy(pb + sizeof(bh), before, bsz - sizeof(bh));
                    memcpy(pa, &ah, sizeof(ah));
                    memcpy(pa + sizeof(ah), nc->keys, asz - sizeof(ah));
                    ed_undo_push(ED_DOM_RIG, ED_OP_MODIFY, "Bake Blend2D",
                                 ((uint64_t)g_ws.rig.arch << 8u) | si, 0ull,
                                 (1u << si), pb, (uint32_t)bsz, pa, (uint32_t)asz);
                }
                free(pb); free(pa);
            }
            g_ws.clip_idx = si;
            g_ws.frame_f = 0.0f;
            g_ws.gait.clip_idx = (uint8_t)si;
            an_mark_clip_dirty(si);
        } else if (ba.baked_new_clip && g_blendspace.has_baked_clip && g_ws.rig_loaded) {
            const EdClip *bc = &g_blendspace.baked_clip;
            uint32_t n = bc->frames * g_ws.rig.bone_count;
            if (bc->keys && n > 0u) {
                int slot = -1;
                for (int i = 0; i < (int)ED_RIG_MAX_SCRATCH_TAKES; ++i) {
                    if (!g_ws.takes[i].used) { slot = i; break; }
                }
                if (slot < 0) slot = g_ws.sel_take;
                AnScratchTake *tk = &g_ws.takes[slot];
                uint32_t blen = 0u, alen = 0u;
                uint8_t *pb = an_pack_take_undo((uint32_t)slot, tk, &blen);
                EdKeyTrks *nk = (EdKeyTrks *)malloc((size_t)n * sizeof(EdKeyTrks));
                if (nk) {
                    memcpy(nk, bc->keys, (size_t)n * sizeof(EdKeyTrks));
                    free(tk->keys);
                    tk->keys = nk;
                    tk->frames = bc->frames;
                    tk->bone_count = g_ws.rig.bone_count;
                    tk->fps = bc->fps;
                    tk->loop = bc->loop;
                    tk->used = true;
                    snprintf(tk->name, sizeof(tk->name), "%s",
                             bc->name[0] ? bc->name : "blend2d");
                    g_ws.sel_take = slot;
                    uint8_t *pa = an_pack_take_undo((uint32_t)slot, tk, &alen);
                    if (pb && pa) {
                        ed_undo_push(ED_DOM_RIG, ED_OP_CREATE, "Bake Blend2D Take",
                                     ((uint64_t)g_ws.rig.arch << 8u) | (uint64_t)slot | 0x20000ull,
                                     0ull, (1u << g_ws.clip_idx), pb, blen, pa, alen);
                    }
                    free(pa);
                    an_mark_clip_dirty(g_ws.clip_idx);
                }
                free(pb);
            }
        }
        free(before);
        if (ba.pose_changed || ba.baked_into_slot) {
            an_eval_current_pose(ctx->now_s);
        }
    } else {
        float dh = floorf(body.h * 0.44f);
        an_draw_dope_sheet((EdRect){body.x, body.y, body.w, dh}, c, ctx->in);
        an_draw_curve_editor((EdRect){body.x, body.y + dh, body.w, body.h - dh}, c, ctx->in);
    }
}

/* -------------------------------------------------------------------------- */
/* 12. Main Draw & Keyboard Handler                                           */
/* -------------------------------------------------------------------------- */

void ed_ws_anim_draw(EdWsCtx *ctx) {
    if (!ctx) return;
    if (!g_ws.inited) ed_ws_anim_init(ctx->host);
    g_ws.active = true;
    if (ctx->host) g_ws.last_host = ctx->host;
    if (g_ws.time_view == AN_VIEW_BLEND2D && ctx->dock && ctx->dock->bottom_h < 320.0f) {
        ctx->dock->bottom_h = 320.0f;
    }

    /* Advance visual clip-to-clip crossfade for State Graph */
    if (g_anim_xfade_active) {
        g_anim_xfade_t += ctx->dt / kAnimXfadeDurS;
        if (g_anim_xfade_t >= 1.0f) {
            g_anim_xfade_t = 1.0f;
            g_anim_xfade_active = false;
        }
    }

    /* Advance playback */
    EdClip *c = an_clip();
    if (g_ws.playing && c && c->frames > 1u && !g_ws.scrubbing) {
        float fps = (c->fps > 0.1f ? c->fps : 24.0f) * (c->mod_speed > 0.05f ? c->mod_speed : 1.0f);
        uint32_t f0 = (c->preview_f1 > c->preview_f0) ? c->preview_f0 : 0u;
        uint32_t f1 = (c->preview_f1 > c->preview_f0) ? c->preview_f1 : (c->frames - 1u);
        g_ws.frame_f += ctx->dt * fps;
        if (c->loop) {
            float span = (float)(f1 - f0 + 1u);
            if (g_ws.frame_f >= (float)f0 + span) {
                g_ws.frame_f = (float)f0 + fmodf(g_ws.frame_f - (float)f0, span);
            }
        } else if (g_ws.frame_f >= (float)f1) {
            g_ws.frame_f = (float)f1;
            g_ws.playing = false;
        }
    }

    an_eval_current_pose(ctx->now_s);

    EdRect pill = {0, 0, 0, 0};
    if (!ctx->game_view) {
        an_draw_left_dock(ctx);
        an_draw_right_dock(ctx);
        an_draw_bottom_dock(ctx);
        pill = an_draw_vp_pill(ctx);
    }

    an_handle_viewport_3d(ctx, pill);
    an_flush_tier1_scrub(ctx->host);
}

bool ed_ws_anim_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    if (!g_ws.inited || (ctx && !ctx->allow_kbd)) return false;
    EdClip *c = an_clip();

    const EdKeybindsState *kb = ed_core_keybinds();
    if (ed_keybinds_matches(kb, ED_KB_ANIM_PLAY_PAUSE, key, mods)) { g_ws.playing = !g_ws.playing; return true; }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_KEY,        key, mods)) { an_insert_key_selected(ED_KK_NORMAL); return true; }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_PIN,        key, mods)) { an_toggle_pin_active(); return true; }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_LENS_1,     key, mods)) { ed_ws_anim_set_lens(ED_LENS_POSE); return true; }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_LENS_2,     key, mods)) { ed_ws_anim_set_lens(ED_LENS_BIND); return true; }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_LENS_3,     key, mods)) { ed_ws_anim_set_lens(ED_LENS_WEIGHT); return true; }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_CURVES,     key, mods)) {
        g_ws.time_view = (g_ws.time_view == AN_VIEW_DOPE) ? AN_VIEW_SPLIT : AN_VIEW_DOPE;
        return true;
    }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_MIRROR,     key, mods)) {
        g_ws.x_mirror = !g_ws.x_mirror;
        g_ws.brush.mirror_x = g_ws.x_mirror;
        return true;
    }
    if (ed_keybinds_matches(kb, ED_KB_ANIM_BAKE,       key, mods)) {
        (void)ed_ws_anim_bake_bcr(ctx ? ctx->host : NULL, false, NULL);
        return true;
    }

    if (mods == ED_MOD_CMD) {
        if (key == ED_KEY_B) { (void)ed_ws_anim_bake_bcr(ctx ? ctx->host : NULL, false, NULL); return true; }
        if (key == ED_KEY_C) { an_copy_keys_or_pose(); return true; }
        if (key == ED_KEY_V) { an_paste_keys_or_pose(false); return true; }
        return false;
    }
    if (mods == (ED_MOD_CMD | ED_MOD_SHIFT)) {
        if (key == ED_KEY_V) { an_paste_keys_or_pose(true); return true; }
        return false;
    }
    if (mods == ED_MOD_SHIFT) {
        if (key == ED_KEY_COMMA || key == ED_KEY_LEFT)  { an_jump_key(-1); return true; }
        if (key == ED_KEY_PERIOD || key == ED_KEY_RIGHT){ an_jump_key(+1); return true; }
        if (key == ED_KEY_I) { g_ws.interval_edit = !g_ws.interval_edit; return true; }
        if (key == ED_KEY_M) { an_mirror_current_pose(); return true; }
        if (key == ED_KEY_P && c && g_ws.active_bone >= 0) {
            int pi = an_find_pin(c, (uint32_t)g_ws.active_bone, an_cur_frame());
            if (pi >= 0) { ed_ik_bake_pin_range(&g_ws.rig, g_ws.clip_idx, (uint32_t)pi); an_mark_clip_dirty(g_ws.clip_idx); }
            return true;
        }
        if (key == ED_KEY_LBRACKET && c) { c->preview_f0 = c->preview_f1 = 0u; return true; }
        return false;
    }
    if (mods != ED_MOD_NONE) return false;

    switch (key) {
        case ED_KEY_COMMA:
        case ED_KEY_LEFT:
            if (c && c->frames > 0u)
                g_ws.frame_f = (float)an_clampi((int32_t)an_cur_frame() - 1, 0, (int32_t)c->frames - 1);
            return true;
        case ED_KEY_PERIOD:
        case ED_KEY_RIGHT:
            if (c && c->frames > 0u)
                g_ws.frame_f = (float)an_clampi((int32_t)an_cur_frame() + 1, 0, (int32_t)c->frames - 1);
            return true;
        case ED_KEY_K:
            an_insert_key_selected(ED_KK_NORMAL);
            return true;
        case ED_KEY_LBRACKET:
            if (c) { c->preview_f0 = an_cur_frame(); if (c->preview_f1 < c->preview_f0) c->preview_f1 = c->frames - 1u; }
            return true;
        case ED_KEY_RBRACKET:
            if (c) { c->preview_f1 = an_cur_frame(); if (c->preview_f0 > c->preview_f1) c->preview_f0 = 0u; }
            return true;

        case ED_KEY_T:
            if (g_ws.active_bone >= 0) {
                g_ws.arc.bone_mask ^= (1u << (uint32_t)g_ws.active_bone);
                g_ws.arc.enabled = (g_ws.arc.bone_mask != 0u);
            } else {
                g_ws.arc.enabled = !g_ws.arc.enabled;
            }
            return true;
        case ED_KEY_O: g_ws.prop_edit = !g_ws.prop_edit; return true;
        case ED_KEY_H:
            g_ws.onion.mode = (EdOnionMode)(((int)g_ws.onion.mode + 1) % 4);
            return true;
        case ED_KEY_C:
            g_ws.onion.mode = (g_ws.onion.mode == ED_ONION_CYCLE) ? ED_ONION_OFF : ED_ONION_CYCLE;
            return true;
        case ED_KEY_V:
            g_ws.handle_mode = (g_ws.handle_mode + 1) % 5;
            if (c && c->keys) {
                uint32_t n = c->frames * g_ws.rig.bone_count;
                for (uint32_t i = 0; i < n; ++i) {
                    if (c->keys[i].flags & ED_KF_SEL) {
                        c->keys[i].handle_in = c->keys[i].handle_out = (uint8_t)g_ws.handle_mode;
                    }
                }
            }
            return true;
        case ED_KEY_BACKSPACE:
        case ED_KEY_DELETE:
            an_delete_selected_keys();
            return true;
        case ED_KEY_ESC:
            if (g_ws.reparent_pick) { g_ws.reparent_pick = false; return true; }
            if (g_ws.eyedropper)    { g_ws.eyedropper = false; return true; }
            if (g_ws.dope_marquee)  { g_ws.dope_marquee = false; return true; }
            if (g_ws.brush_stroking) {
                /* Restore weights from stroke snapshot on Esc. */
                for (uint32_t i = 0; i < g_ws.stroke.count; ++i) {
                    uint32_t wid = g_ws.stroke.wids[i];
                    memcpy(&g_ws.rig.weights_f32[wid * ED_MAX_BONES],
                           &g_ws.stroke.before[i * ED_MAX_BONES],
                           ED_MAX_BONES * sizeof(float));
                }
                ed_skin_quantize_lod0(&g_ws.rig);
                ed_skin_stroke_free(&g_ws.stroke);
                g_ws.brush_stroking = false;
                g_ws.audit_dirty = true;
                return true;
            }
            return false;
        default:
            return false;
    }
}