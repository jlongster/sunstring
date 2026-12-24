/*
 * bow Wave 8 — Story & Audio Studio (`Cmd+6`, `ed_ws_story.m`)
 *
 * Implements the frozen `ed_ws_story_*` contract in `ed_core.h`:
 *   1. Act / Chapter (1..5) / 4-Shrine / 10-Relic / Lore tree with live
 *      `EdStoryHooks` sync and local fallback state.
 *   2. Live serif lore preview (`ED_FONT_SERIF`, word-wrapped inside an
 *      obsidian-gold card) + inline text editing (title, subtitle, body),
 *      `Preview HUD`, `Teleport`, and `Snap to Cam`.
 *   3. 1-click Cheat Bar: Jump to Ch. 1..5, Unbind Shrine 1..4, Unlock All 6
 *      Arrows, Spawn Dawn Army, Trigger Boss P1..P3, Trigger Victory / Defeat,
 *      God Mode, and Heal.
 *   4. Wave Director (editable 8-node pacing curve, live `HordeDirector`
 *      playhead, intensity override, live history) & 2-Faction Army Clash
 *      controls (Dawn Sentinels/Stags vs Rift Horde/Archons, 3D battle-line
 *      gizmo preview).
 *   5. 5-Bus Procedural Audio Mixer (`MASTER/SFX/MUSIC/AMB/REVERB` sliders,
 *      mute/solo, dB readout, live stereo L/R peak meters with peak-hold),
 *      `trailer_intensity` test slider + quick chips, and 24-pad SFX
 *      Soundboard (Bank A hero 24 + Bank B remaining 24 = all 48 cues).
 *   6. Cinematic Camera Sequencer panel (wired to `ed_camseq.m`, live
 *      `event_trigger` dispatch, 3D spline/frustum preview, and 1080p60
 *      MP4/WAV recording).
 *
 * Invariants:
 *   - Pure ObjC ARC + C23, zero warnings under `-Wall -Wextra -Werror`.
 *   - Wires `ed_wave_designer` (`Waves` bottom-dock tab) & `ed_audio_viz`.
 *   - Zero 3-lane vectors (all 3D vectors are `float[4]` or scalars).
 *   - Printable ASCII UI labels only (guarantees `missing_glyphs == 0`).
 */

#import <Foundation/Foundation.h>

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ed_core.h"
#include "ed_graph.h"
#include "ed_audio_viz.h"
#include "ed_lore_editor.h"
#include "ed_sfx_lab.h"
#include "ed_wave_designer.h"

/* Companion functions exported by `ed_camseq.m`. */
typedef void (*EdCamSeqEventFn)(void *user, const char *event_trigger,
                                uint32_t key_idx, float time_s);
extern void        ed_camseq_quat_from_yaw_pitch(float yaw_rad, float pitch_rad,
                                                 float roll_deg, float out_q[4]);
extern void        ed_camseq_set_key_event(uint32_t idx, const char *event_trigger);
extern const char *ed_camseq_get_key_event(uint32_t idx);
extern void        ed_camseq_set_event_callback(EdCamSeqEventFn fn, void *user);
extern void        ed_camseq_step(EdCamSeq *seq, float dt, EdCam *cam);
extern void        ed_camseq_draw_3d_path(const EdCamSeq *seq);
extern void        ed_camseq_set_record_options(uint32_t codec, uint32_t backend,
                                                uint32_t bitrate_mbps, bool auto_mux_wav);
extern void        ed_camseq_set_default_paths(const char *seq_json_path,
                                               const char *mp4_out_path);
extern uint64_t    ed_camseq_record_frame_count(void);

/* Optional companion queries for host_mac.m audio/trailer/wave wire-up. */
float       ed_ws_story_get_trailer_intensity(void);
EdAudioViz *ed_ws_story_get_audio_viz(void);
void        ed_ws_story_open_waves(void);
void        ed_ws_story_open_sfx_lab(void);
void        ed_ws_story_open_lore_editor(void);
bool        ed_ws_story_wants_text(void);

/* -------------------------------------------------------------------------- */
/* Cheat IDs forwarded to `EdStoryHooks.trigger_cheat(user, id, val)`         */
/* -------------------------------------------------------------------------- */

enum : uint32_t {
    ED_CHEAT_UNLOCK_ALL_ARROWS  = 1u,  /* val = 0x3F (6 affinities) */
    ED_CHEAT_SPAWN_DAWN_ARMY    = 2u,  /* val = count */
    ED_CHEAT_SPAWN_RIFT_ARMY    = 3u,  /* val = count */
    ED_CHEAT_TRIGGER_ARMY_CLASH = 4u,  /* val = dawn_count */
    ED_CHEAT_CLEAR_ARMIES       = 5u,  /* val = 0 */
    ED_CHEAT_BOSS_PHASE         = 6u,  /* val = 1..3 (P1..P3), 0=idle */
    ED_CHEAT_TRIGGER_VICTORY    = 7u,  /* val = 1 */
    ED_CHEAT_TRIGGER_DEFEAT     = 8u,  /* val = 1 */
    ED_CHEAT_GOD_MODE           = 9u,  /* val = 0/1 */
    ED_CHEAT_HEAL_FULL          = 10u, /* val = 1 */
    ED_CHEAT_TRAILER_INTENSITY  = 11u, /* val = 0..1 */
    ED_CHEAT_JUMP_CHAPTER       = 12u, /* val = 1..5 */
    ED_CHEAT_UNBIND_SHRINE      = 13u, /* val = 0..3 */
    ED_CHEAT_SET_DAWN_RATIO     = 14u, /* val = 0..1 (Sentinel share) */
    ED_CHEAT_SET_CLASH_RADIUS   = 15u  /* val = meters */
};

/* -------------------------------------------------------------------------- */
/* Constants & Static Catalogs                                                */
/* -------------------------------------------------------------------------- */

#define ST_CHAPTER_COUNT   5u
#define ST_SHRINE_COUNT    4u
#define ST_RELIC_COUNT     10u
#define ST_LORE_COUNT      12u
#define ST_PACING_NODES    8u
#define ST_HIST_LEN        120u
#define ST_PATH_CAP        512u
#define ST_UID_LORE_BASE   0x00030000ULL

static const char *const kRightTabs[3]  = { "All", "Lore/Army", "Audio" };
static const char *const kBottomTabs[7] = { "Split", "Director", "CamSeq", "Quest Graph", "Waves", "SFX Lab", "Lore" };
static const char *const kBottomTabsCompact[7] = { "Split", "Director", "CamSeq", "Quests", "Waves", "SFX Lab", "Lore" };

static const char *const kBusNames[ED_MAX_AUDIO_BUSES] = {
    "MASTER", "SFX", "MUSIC", "AMB", "REVERB"
};
static const char *const kBusShort[ED_MAX_AUDIO_BUSES] = {
    "MST", "SFX", "MUS", "AMB", "REV"
};
static const uint32_t kBusColors[ED_MAX_AUDIO_BUSES] = {
    ED_COL_GOLD, ED_COL_ACCENT, 0xFFA78BFAu, ED_COL_OK, 0xFF22D3EEu
};

static const char *const kDirPhases[5] = {
    "CALM", "BUILD", "PEAK", "ECLIPSE", "DAWN"
};

typedef struct StChapterDef {
    uint32_t    act;      /* 1..3 */
    uint32_t    chapter;  /* 1..5 */
    const char *label;
    uint32_t    lore_idx;
    float       pos[4];
} StChapterDef;

static const StChapterDef kChapters[ST_CHAPTER_COUNT] = {
    { 1u, 1u, "Ch.1 Awakening",         0u, {   0.0f,  6.0f,  34.0f, 1.0f } },
    { 1u, 2u, "Ch.2 The Four Tethers",  1u, { -38.0f,  8.0f,  -8.0f, 1.0f } },
    { 2u, 3u, "Ch.3 Storm at the Arch", 2u, {   0.0f, 10.0f, -22.0f, 1.0f } },
    { 2u, 4u, "Ch.4 Blood Eclipse",     3u, {   0.0f, 14.0f, -32.0f, 1.0f } },
    { 3u, 5u, "Ch.5 Sunstring Dawn",    4u, {   0.0f, 18.0f, -16.0f, 1.0f } },
};

static const char *const kShrineNames[ST_SHRINE_COUNT] = {
    "S1 Sunward Mirror",
    "S2 Gale Chime",
    "S3 Storm Pylon",
    "S4 Rime Brazier"
};
static const float kShrineDefaultPos[ST_SHRINE_COUNT][4] = {
    { -56.0f,  9.5f, -14.0f, 1.0f },
    {  58.0f, 11.0f, -18.0f, 1.0f },
    { -44.0f, 15.0f, -76.0f, 1.0f },
    {  46.0f, 14.5f, -78.0f, 1.0f },
};

static const char *const kRelicNames[ST_RELIC_COUNT] = {
    "R01 First Bowstring",
    "R02 Vael's Signet",
    "R03 Orrery Astrolabe",
    "R04 Amber Tear",
    "R05 Dawn Crest",
    "R06 Ash-Wolf Fang",
    "R07 Wyvern Talon",
    "R08 Shattered Lens",
    "R09 Tether Nail",
    "R10 Sunlit Shard"
};

typedef struct StSfxPad {
    uint32_t    sfx_id; /* matches audio_abi.h SFX_* (0..47) without including it */
    const char *label;
    uint32_t    tint;
} StSfxPad;

/* Bank A: 24 hero pads (bow, 6 affinities, combos, feedback, creatures, finale) */
static const StSfxPad kSfxBankA[ED_MAX_SFX_PADS] = {
    {  1u, "Loose",   ED_COL_GOLD },
    {  2u, "Glint",   ED_COL_GOLD },
    {  5u, "Dash",    ED_COL_ACCENT },
    {  6u, "Blink",   ED_COL_ACCENT },
    { 10u, "Star",    0xFFF2F4F8u },
    { 11u, "Solar",   0xFFF97316u },
    { 12u, "Vortex",  0xFFA78BFAu },
    { 13u, "Gale",    ED_COL_OK },
    { 14u, "Storm",   0xFFFBBF24u },
    { 15u, "Rime",    0xFF22D3EEu },
    { 16u, "Nova",    0xFFF97316u },
    { 17u, "Colps",   0xFFA78BFAu },
    { 24u, "Kill",    ED_COL_OK },
    { 25u, "Crit",    ED_COL_GOLD },
    { 26u, "Shattr",  ED_COL_ERR },
    { 30u, "Wolf",    0xFF9AA1B0u },
    { 32u, "Wyvern",  0xFF9AA1B0u },
    { 34u, "Roar",    ED_COL_ERR },
    { 37u, "Horn",    ED_COL_GOLD },
    { 42u, "Purify",  ED_COL_OK },
    { 43u, "Relic",   ED_COL_GOLD },
    { 44u, "Orrery",  0xFFF97316u },
    { 45u, "Snap",    ED_COL_GOLD },
    { 47u, "Boss",    ED_COL_ERR },
};

/* Bank B: remaining 24 cues (foley, impacts, creatures, UI, world) */
static const StSfxPad kSfxBankB[ED_MAX_SFX_PADS] = {
    {  3u, "Cancel",  0xFF9AA1B0u },
    {  4u, "Swap",    0xFF9AA1B0u },
    {  7u, "JumpPd",  ED_COL_ACCENT },
    {  8u, "Mantle",  ED_COL_ACCENT },
    {  9u, "Step",    0xFF9AA1B0u },
    { 18u, "Combo",   ED_COL_GOLD },
    { 19u, "WShock",  0xFF22D3EEu },
    { 20u, "Wood",    0xFF9AA1B0u },
    { 21u, "Stone",   0xFF9AA1B0u },
    { 22u, "Dirt",    0xFF9AA1B0u },
    { 23u, "Water",   0xFF22D3EEu },
    { 27u, "Orb",     ED_COL_OK },
    { 28u, "PlrHit",  ED_COL_ERR },
    { 29u, "Immune",  0xFF9AA1B0u },
    { 31u, "Wendgo",  ED_COL_ERR },
    { 33u, "Beetle",  ED_COL_WARN },
    { 35u, "BStep",   0xFF9AA1B0u },
    { 36u, "Telegr",  ED_COL_WARN },
    { 38u, "Hover",   0xFF9AA1B0u },
    { 39u, "Click",   0xFF9AA1B0u },
    { 40u, "Lantrn",  ED_COL_GOLD },
    { 41u, "SNode",   ED_COL_OK },
    { 46u, "Wind",    ED_COL_OK },
    {  0u, "None",    ED_COL_TEXT_MUTED },
};

typedef struct StLoreEntry {
    char  title[64];
    char  subtitle[48];
    char  body[320];
    float pos[4];
} StLoreEntry;

/* -------------------------------------------------------------------------- */
/* Module State                                                               */
/* -------------------------------------------------------------------------- */

typedef struct StoryWsState {
    bool          inited;
    EdHostBridge *last_host;
    EdDocument   *last_doc;

    int           right_tab;   /* 0=All, 1=Lore/Army, 2=Audio */
    int           bottom_tab;  /* 0=Split, 1=Director, 2=CamSeq, 3=Quest Graph, 4=Waves, 5=SFX Lab, 6=Lore */
    uint32_t      sel_lore;
    int           sel_shrine;  /* -1 or 0..3 */

    /* Campaign state (mirrored from EdStoryHooks when attached) */
    uint32_t      act;
    uint32_t      chapter;     /* 1..5 */
    uint32_t      shrine_mask; /* bits 0..3 */
    uint32_t      relic_mask;  /* bits 0..9 */
    bool          god_mode;
    bool          arrows_unlocked;
    uint32_t      boss_phase;  /* 0=idle, 1..3=P1..P3 */
    StLoreEntry   lore[ST_LORE_COUNT];
    bool          lore_seeded;
    float         shrine_pos[ST_SHRINE_COUNT][4];

    /* Wave Director & 2-Faction Army Clash */
    uint32_t      dir_phase;
    float         dir_intensity;
    float         dir_time_s;
    uint32_t      dir_wave;
    float         pacing[ST_PACING_NODES];
    int           drag_pace_node;
    float         hist[ST_HIST_LEN];
    uint32_t      hist_head;
    float         hist_accum;

    int32_t       dawn_count;
    int32_t       rift_count;
    float         dawn_sentinel_ratio; /* 0=all Stags, 1=all Sentinels */
    float         clash_radius_m;
    float         clash_z_m;

    /* 5-Bus Audio Mixer & 24-Pad Soundboard */
    float         bus_gain[ED_MAX_AUDIO_BUSES];
    bool          bus_mute[ED_MAX_AUDIO_BUSES];
    int           bus_solo; /* -1 or 0..4 */
    float         peak_l[ED_MAX_AUDIO_BUSES];
    float         peak_r[ED_MAX_AUDIO_BUSES];
    float         hold_l[ED_MAX_AUDIO_BUSES];
    float         hold_r[ED_MAX_AUDIO_BUSES];
    float         trailer_intensity;
    int           sfx_bank; /* 0=A, 1=B */
    float         sfx_gain;
    float         sfx_pitch;
    float         pad_flash[ED_MAX_SFX_PADS];
    int           last_pad;

    /* CamSeq recorder quick controls */
    int           rec_codec;   /* 0=HEVC, 1=H.264 */
    int           rec_backend; /* 0=Auto, 1=AVF, 2=ffmpeg */
    int32_t       rec_mbps;
    bool          rec_mux_wav;
} StoryWsState;

static EdGraph        g_story_graph;
static bool           g_story_graph_inited;
static bool           g_story_victory;
static uint32_t       g_story_seals_broken;
static EdWaveDesigner g_wave_designer;
static bool           g_wave_designer_inited;
static EdAudioViz     g_audio_viz;
static bool           g_audio_viz_inited;
static EdSfxLab       g_sfx_lab;
static bool           g_sfx_lab_inited;
static uint32_t       g_sfx_viz_cursor;
static EdLoreEditor   g_lore_editor;
static bool           g_lore_editor_inited;

static StoryWsState g_st = {
    .right_tab           = 0,
    .bottom_tab          = 0,
    .sel_lore            = 0u,
    .sel_shrine          = 0,
    .act                 = 1u,
    .chapter             = 1u,
    .shrine_mask         = 0x01u,
    .relic_mask          = 0x005u,
    .dir_phase           = 1u,
    .dir_intensity       = 0.38f,
    .dir_time_s          = 42.0f,
    .dir_wave            = 2u,
    .pacing              = { 0.12f, 0.28f, 0.55f, 0.35f, 0.72f, 0.92f, 1.00f, 0.20f },
    .drag_pace_node      = -1,
    .dawn_count          = 160,
    .rift_count          = 400,
    .dawn_sentinel_ratio = 0.65f,
    .clash_radius_m      = 32.0f,
    .clash_z_m           = -18.0f,
    .bus_gain            = { 0.85f, 0.90f, 0.72f, 0.65f, 0.45f },
    .bus_solo            = -1,
    .peak_l              = { 0.52f, 0.34f, 0.46f, 0.28f, 0.22f },
    .peak_r              = { 0.49f, 0.31f, 0.48f, 0.30f, 0.24f },
    .hold_l              = { 0.68f, 0.55f, 0.58f, 0.36f, 0.30f },
    .hold_r              = { 0.64f, 0.50f, 0.60f, 0.38f, 0.31f },
    .trailer_intensity   = 0.40f,
    .sfx_bank            = 0,
    .sfx_gain            = 0.90f,
    .sfx_pitch           = 1.00f,
    .last_pad            = -1,
    .rec_codec           = 0,
    .rec_backend         = 0,
    .rec_mbps            = 24,
    .rec_mux_wav         = false,
};

/* -------------------------------------------------------------------------- */
/* Helpers & Defaults                                                         */
/* -------------------------------------------------------------------------- */

static inline float st_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static void st_seed_lore(void) {
    if (g_st.lore_seeded) return;
    static const struct { const char *t; const char *s; const char *b; } defs[ST_LORE_COUNT] = {
        { "I. The Unspent Sun", "Act I - Prologue Stele",
          "Before the rings fell silent, the Helion Orrery spun a single thread of gold across the valley. Draw the string once more, and wake what remembers dawn." },
        { "II. The Four Tethers", "Act I - Warden's Ledger",
          "Four shrines pin the obsidian arch to the living ridge: Mirror, Chime, Pylon, and Brazier. Unbind them all, or the eclipse will never yield." },
        { "III. Storm Over the Arch", "Act II - Gate Inscription",
          "When the wind turns sharp with ash, the Dawn Sentinels kneel beneath the stone. Sound the horn and let gold meet obsidian across the ford." },
        { "IV. Blood Eclipse", "Act II - Vael's Oath",
          "I was the first to bind the star, and I shall be the last to guard its wound. No pale light breaks this velvet dark save a true-loosed Sunstring." },
        { "V. Sunstring Dawn", "Act III - Final Canticle",
          "Loose the last arrow straight through the quiet heart of the Orrery. Every shadow kept in iron returns to morning grass." },
        { "Sunward Mirror", "Shrine I - West Ridge",
          "Angled to catch the first amber ray. Strike its four brass nodes before the echo fades to restore the Solar tether." },
        { "Gale Chime", "Shrine II - East Bluff",
          "Hung above the cedar ravine, its bronze bells ring only for arrows that outrun the valley gust." },
        { "Storm Pylon", "Shrine III - North Crag",
          "Crowned in blackened copper, it drinks the thunderhead and answers in blazing arcs of gold." },
        { "Rime Brazier", "Shrine IV - High Tarn",
          "Cold fire sleeps in its basin, waiting for a spark fierce enough to split the frost-locked seal." },
        { "Vael, First Warden", "Codex - Boss Chronicle",
          "Three seals orbit his helm like broken hours. Shatter each ring to lay bare the Heart of the Orrery." },
        { "The Dawn Host", "Codex - Allied Faction",
          "Sentinels raise gilded shields while Dawn Stags cleave the Rift line in silence, lit by every shrine you free." },
        { "First Bowstring", "Relic I - Found at the Knoll",
          "Spun from sunglass and mountain sinew. Even unstrung, it hums faintly in D when turned toward the Arch." },
    };
    for (uint32_t i = 0u; i < ST_LORE_COUNT; ++i) {
        snprintf(g_st.lore[i].title, sizeof(g_st.lore[i].title), "%s", defs[i].t);
        snprintf(g_st.lore[i].subtitle, sizeof(g_st.lore[i].subtitle), "%s", defs[i].s);
        snprintf(g_st.lore[i].body, sizeof(g_st.lore[i].body), "%s", defs[i].b);
        if (i < ST_CHAPTER_COUNT) {
            memcpy(g_st.lore[i].pos, kChapters[i].pos, sizeof(float) * 4u);
        } else if (i < ST_CHAPTER_COUNT + ST_SHRINE_COUNT) {
            memcpy(g_st.lore[i].pos, kShrineDefaultPos[i - ST_CHAPTER_COUNT], sizeof(float) * 4u);
        } else {
            g_st.lore[i].pos[0] = 0.0f; g_st.lore[i].pos[1] = 10.0f;
            g_st.lore[i].pos[2] = -28.0f; g_st.lore[i].pos[3] = 1.0f;
        }
    }
    memcpy(g_st.shrine_pos, kShrineDefaultPos, sizeof(g_st.shrine_pos));
    for (uint32_t i = 0u; i < ST_HIST_LEN; ++i) {
        float u = (float)i / (float)(ST_HIST_LEN - 1u);
        g_st.hist[i] = 0.18f + 0.24f * u + 0.06f * sinf(u * 14.0f);
    }
    g_st.lore_seeded = true;
}

static void st_seed_default_camseq(EdDocument *doc) {
    if (!doc || doc->camseq.key_count > 0u) return;
    ed_camseq_init(&doc->camseq);
    doc->camseq.duration_s = 16.0f;
    doc->camseq.fps = 60.0f;

    const struct { float t, x, y, z, yaw, pitch, fov; const char *ev; } ks[4] = {
        {  0.0f, -26.0f, 14.0f,  28.0f,  0.34f,  0.10f, 58.0f, "mood:0" },
        {  5.0f,  22.0f, 18.0f,   4.0f, -0.42f,  0.12f, 52.0f, "army_clash" },
        { 10.5f,   8.0f, 26.0f, -18.0f, -0.22f,  0.06f, 46.0f, "orrery_erupt" },
        { 16.0f,   0.0f, 32.0f,  12.0f,  0.00f, -0.05f, 64.0f, "mood:4" },
    };
    for (int i = 0; i < 4; ++i) {
        EdCamSeqKey k;
        memset(&k, 0, sizeof(k));
        k.time_s  = ks[i].t;
        k.fov_deg = ks[i].fov;
        k.ease    = ED_EASE_SMOOTH;
        k.pos[0]  = ks[i].x; k.pos[1] = ks[i].y; k.pos[2] = ks[i].z; k.pos[3] = 1.0f;
        ed_camseq_quat_from_yaw_pitch(ks[i].yaw, ks[i].pitch, 0.0f, k.rot_q);
        int idx = ed_camseq_add_key(&doc->camseq, &k);
        if (idx >= 0) ed_camseq_set_key_event((uint32_t)idx, ks[i].ev);
    }
}

static void st_make_asset_path(EdHostBridge *host, const char *rel, char *out, size_t cap) {
    if (host && host->assets_dir && host->assets_dir[0]) {
        snprintf(out, cap, "%s/%s", host->assets_dir, rel);
    } else if (host && host->root_dir && host->root_dir[0]) {
        snprintf(out, cap, "%s/assets/%s", host->root_dir, rel);
    } else {
        snprintf(out, cap, "assets/%s", rel);
    }
}

static bool st_ensure_dir_for(const char *path) {
    if (!path || !path[0]) return false;
    @autoreleasepool {
        NSString *ns = [NSString stringWithUTF8String:path];
        if (!ns) return false;
        NSString *dir = [ns stringByDeletingLastPathComponent];
        if (dir.length == 0) return true;
        return [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                         withIntermediateDirectories:YES
                                                          attributes:nil
                                                               error:nil];
    }
}

static void st_cheat(EdHostBridge *host, uint32_t id, float val) {
    if (host && host->story.trigger_cheat) {
        host->story.trigger_cheat(host->story.user, id, val);
    }
}

static void st_jump_chapter(EdHostBridge *host, uint32_t ch1_5) {
    if (ch1_5 < 1u || ch1_5 > ST_CHAPTER_COUNT) return;
    const StChapterDef *cd = &kChapters[ch1_5 - 1u];
    g_st.act      = cd->act;
    g_st.chapter  = cd->chapter;
    g_st.sel_lore = cd->lore_idx;
    if (host && host->story.set_act) {
        host->story.set_act(host->story.user, cd->act, cd->chapter);
    }
    st_cheat(host, ED_CHEAT_JUMP_CHAPTER, (float)ch1_5);
    ed_ui_toast(ED_TOAST_OK, "Jumped to %s", cd->label);
}

static void st_set_shrine(EdHostBridge *host, uint32_t idx, bool lit) {
    if (idx >= ST_SHRINE_COUNT) return;
    if (lit) g_st.shrine_mask |= (1u << idx);
    else     g_st.shrine_mask &= ~(1u << idx);
    if (host && host->story.set_shrine_lit) {
        host->story.set_shrine_lit(host->story.user, idx, lit);
    }
    if (lit) st_cheat(host, ED_CHEAT_UNBIND_SHRINE, (float)idx);
}

static void st_spawn_faction_fallback(EdHostBridge *host, bool dawn, int32_t count) {
    if (!host || !host->push_horde_delta || count <= 0) return;
    int32_t cap = count > 256 ? 256 : count;
    float z_base = g_st.clash_z_m + (dawn ? 14.0f : -14.0f);
    for (int32_t i = 0; i < cap; ++i) {
        float u = ((float)(i % 32) / 31.0f) * 2.0f - 1.0f;
        float row = (float)(i / 32);
        uint32_t arch = dawn
            ? (((float)(i % 100) * 0.01f < g_st.dawn_sentinel_ratio)
               ? ED_ARCH_DAWN_SENTINEL : ED_ARCH_DAWN_STAG)
            : ((i % 16 == 0) ? ED_ARCH_RIFT_ARCHON : ED_ARCH_ASH_WOLF);
        HordeDeltaCmd cmd;
        memset(&cmd, 0, sizeof(cmd));
        cmd.op  = DELTA_OP_SPAWN;
        cmd.arg = arch;
        cmd.px  = u * g_st.clash_radius_m;
        cmd.py  = 4.0f;
        cmd.pz  = z_base + (dawn ? row * 2.2f : -row * 2.2f);
        cmd.pw  = 1.0f;
        host->push_horde_delta(host->user, &cmd);
    }
}

static void st_spawn_dawn(EdHostBridge *host) {
    if (host && host->story.trigger_cheat) {
        st_cheat(host, ED_CHEAT_SET_DAWN_RATIO, g_st.dawn_sentinel_ratio);
        st_cheat(host, ED_CHEAT_SET_CLASH_RADIUS, g_st.clash_radius_m);
        st_cheat(host, ED_CHEAT_SPAWN_DAWN_ARMY, (float)g_st.dawn_count);
    } else {
        st_spawn_faction_fallback(host, true, g_st.dawn_count);
    }
    if (host && host->audio.play_sfx) {
        host->audio.play_sfx(host->audio.user, 37u /* SFX_DAWN_HORN */, 0.9f, 1.0f);
    }
    ed_ui_toast(ED_TOAST_OK, "Spawned Dawn Army (%d)", g_st.dawn_count);
}

static void st_spawn_rift(EdHostBridge *host) {
    if (host && host->story.trigger_cheat) {
        st_cheat(host, ED_CHEAT_SET_CLASH_RADIUS, g_st.clash_radius_m);
        st_cheat(host, ED_CHEAT_SPAWN_RIFT_ARMY, (float)g_st.rift_count);
    } else {
        st_spawn_faction_fallback(host, false, g_st.rift_count);
    }
    ed_ui_toast(ED_TOAST_INFO, "Spawned Rift Army (%d)", g_st.rift_count);
}

static void st_trigger_clash(EdHostBridge *host) {
    if (host && host->story.trigger_cheat) {
        st_cheat(host, ED_CHEAT_SET_DAWN_RATIO, g_st.dawn_sentinel_ratio);
        st_cheat(host, ED_CHEAT_SET_CLASH_RADIUS, g_st.clash_radius_m);
        st_cheat(host, ED_CHEAT_SPAWN_RIFT_ARMY, (float)g_st.rift_count);
        st_cheat(host, ED_CHEAT_TRIGGER_ARMY_CLASH, (float)g_st.dawn_count);
    } else {
        st_spawn_faction_fallback(host, true, g_st.dawn_count);
        st_spawn_faction_fallback(host, false, g_st.rift_count);
    }
    if (host && host->audio.play_sfx) {
        host->audio.play_sfx(host->audio.user, 37u, 1.0f, 1.0f);
    }
    ed_ui_toast(ED_TOAST_OK, "2-Faction Clash: %d Dawn vs %d Rift",
                g_st.dawn_count, g_st.rift_count);
}

static void st_on_wave_spawn(const EdWavePreset *preset, uint32_t preset_idx, void *userdata) {
    (void)preset_idx;
    (void)userdata;
    if (!preset) return;
    EdHostBridge *host = g_st.last_host;
    EdDocument   *doc  = g_st.last_doc;

    g_st.rift_count     = (int32_t)preset->rift_count;
    g_st.dawn_count     = (int32_t)preset->dawn_count;
    g_st.clash_radius_m = preset->radius;
    g_st.clash_z_m      = preset->center_z;

    float sent_pct = preset->arch_pct[HORDE_ARCH_DAWN_SENTINEL];
    float stag_pct = preset->arch_pct[HORDE_ARCH_DAWN_STAG];
    float dawn_sum = sent_pct + stag_pct;
    if (dawn_sum > 1e-4f) {
        g_st.dawn_sentinel_ratio = st_clampf(sent_pct / dawn_sum, 0.0f, 1.0f);
    }

    if (doc && preset->mood < doc->mood_count) {
        doc->active_mood = preset->mood;
        if (host && host->apply_mood) {
            host->apply_mood(host->user, &doc->moods[preset->mood]);
        }
    }

    if (host && host->story.trigger_cheat) {
        st_cheat(host, ED_CHEAT_SET_DAWN_RATIO, g_st.dawn_sentinel_ratio);
        st_cheat(host, ED_CHEAT_SET_CLASH_RADIUS, preset->radius);
        if (preset->rift_count > 0u && preset->dawn_count > 0u) {
            st_cheat(host, ED_CHEAT_SPAWN_RIFT_ARMY, (float)preset->rift_count);
            st_cheat(host, ED_CHEAT_TRIGGER_ARMY_CLASH, (float)preset->dawn_count);
        } else if (preset->rift_count > 0u) {
            st_cheat(host, ED_CHEAT_SPAWN_RIFT_ARMY, (float)preset->rift_count);
        } else if (preset->dawn_count > 0u) {
            st_cheat(host, ED_CHEAT_SPAWN_DAWN_ARMY, (float)preset->dawn_count);
        }
    } else if (host && host->push_horde_delta) {
        uint32_t counts[HORDE_ARCH_COUNT];
        ed_wave_preset_compute_counts(preset, counts);
        uint32_t rift_tot = preset->rift_count > 256u ? 256u : preset->rift_count;
        uint32_t dawn_tot = preset->dawn_count > 256u ? 256u : preset->dawn_count;
        uint32_t ri = 0u, di = 0u;
        for (uint32_t a = 0u; a < HORDE_ARCH_COUNT; ++a) {
            bool is_ally = (a == HORDE_ARCH_DAWN_SENTINEL || a == HORDE_ARCH_DAWN_STAG);
            uint32_t f_src = is_ally ? preset->dawn_count : preset->rift_count;
            uint32_t f_cap = is_ally ? dawn_tot : rift_tot;
            if (f_src == 0u || f_cap == 0u || counts[a] == 0u) continue;
            uint32_t n = (uint32_t)(((uint64_t)counts[a] * (uint64_t)f_cap + f_src - 1u) / f_src);
            for (uint32_t k = 0u; k < n; ++k) {
                uint32_t idx = is_ally ? di : ri;
                if (idx >= f_cap) break;
                float wx = preset->center_x, wz = preset->center_z;
                ed_wave_sample_formation(preset, idx, f_cap, is_ally, a, &wx, &wz);
                HordeDeltaCmd cmd;
                memset(&cmd, 0, sizeof(cmd));
                cmd.op  = DELTA_OP_SPAWN;
                cmd.arg = a;
                cmd.px  = wx;
                cmd.py  = 4.0f;
                cmd.pz  = wz;
                cmd.pw  = 1.0f;
                host->push_horde_delta(host->user, &cmd);
                if (is_ally) ++di; else ++ri;
            }
        }
    }

    if (host && host->audio.play_sfx && preset->dawn_count > 0u) {
        host->audio.play_sfx(host->audio.user, 37u /* SFX_DAWN_HORN */, 0.95f, 1.0f);
    }
}

extern void ed_sfx_lab_set_volume(float vol);

static void st_ensure_wave_designer(EdHostBridge *host) {
    if (g_wave_designer_inited) return;
    char raw_wp[ST_PATH_CAP], read_wp[1024], write_wp[1024];
    st_make_asset_path(host, "levels/waves.json", raw_wp, sizeof(raw_wp));
    ed_core_resolve_read_path(raw_wp, read_wp, sizeof(read_wp));
    ed_core_resolve_write_path(raw_wp, write_wp, sizeof(write_wp));
    ed_wave_designer_init(&g_wave_designer, read_wp);
    snprintf(g_wave_designer.file_path, sizeof(g_wave_designer.file_path), "%s", write_wp);
    ed_wave_designer_set_spawn_cb(&g_wave_designer, st_on_wave_spawn, NULL);
    g_wave_designer_inited = true;
}

static void st_ensure_audio_viz(EdHostBridge *host) {
    if (g_audio_viz_inited) return;
    ed_audio_viz_init(&g_audio_viz, 48000u);
    char ep[ST_PATH_CAP];
    ep[0] = '\0';
    @autoreleasepool {
        if ([[NSBundle mainBundle].bundlePath hasSuffix:@".app"]) {
            NSString *desk = [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop/preview_10s.wav"];
            if (desk.UTF8String) snprintf(ep, sizeof(ep), "%s", desk.UTF8String);
        }
    }
    if (!ep[0]) {
        if (host && host->build_dir && host->build_dir[0]) {
            snprintf(ep, sizeof(ep), "%s/preview_10s.wav", host->build_dir);
        } else {
            snprintf(ep, sizeof(ep), "build/preview_10s.wav");
        }
    }
    ed_audio_viz_set_export_path(&g_audio_viz, ep);
    g_audio_viz_inited = true;
}

EdAudioViz *ed_ws_story_get_audio_viz(void) {
    st_ensure_audio_viz(g_st.last_host);
    return &g_audio_viz;
}

static void st_on_sfx_viz_push(void *userdata, const float *interleaved_lr, uint32_t frames) {
    (void)userdata;
    if (!interleaved_lr || frames == 0u) return;
    EdAudioViz *viz = ed_ws_story_get_audio_viz();
    if (viz) ed_audio_viz_push_pcm(viz, interleaved_lr, frames);
    g_sfx_viz_cursor = frames;
}

static void st_ensure_sfx_lab(EdHostBridge *host) {
    if (g_sfx_lab_inited) return;
    st_ensure_audio_viz(host);
    if (ed_sfx_lab_init(&g_sfx_lab)) {
        ed_sfx_lab_set_viz_cb(&g_sfx_lab, st_on_sfx_viz_push, NULL);
        g_sfx_viz_cursor = 0u;
        g_sfx_lab_inited = true;
    }
}

static void st_on_lore_saved(const char *saved_path, void *userdata) {
    (void)userdata;
    EdCodex *codex = ed_core_codex();
    if (codex) {
        (void)ed_codex_load_lore(codex, saved_path);
    }
}

static void st_ensure_lore_editor(EdHostBridge *host) {
    if (g_lore_editor_inited) return;
    char lp[ST_PATH_CAP];
    st_make_asset_path(host, "levels/lore.json", lp, sizeof(lp));
    if (ed_lore_editor_init(&g_lore_editor, lp, true)) {
        ed_lore_editor_set_on_saved(&g_lore_editor, st_on_lore_saved, NULL);
        g_lore_editor_inited = true;
    }
}

static void st_play_pad(EdHostBridge *host, int pad_idx) {
    if (pad_idx < 0 || pad_idx >= (int)ED_MAX_SFX_PADS) return;
    const StSfxPad *bank = (g_st.sfx_bank == 0) ? kSfxBankA : kSfxBankB;
    const StSfxPad *p = &bank[pad_idx];
    g_st.pad_flash[pad_idx] = 1.0f;
    g_st.last_pad = pad_idx;
    if (host && host->audio.play_sfx && p->sfx_id != 0u) {
        host->audio.play_sfx(host->audio.user, p->sfx_id, g_st.sfx_gain, g_st.sfx_pitch);
    }
    /* Visual meter impulse when host meters aren't wired yet. */
    if (!host || !host->audio.get_bus_meters) {
        float imp = st_clampf(g_st.sfx_gain * 0.92f, 0.2f, 1.0f);
        g_st.peak_l[ED_BUS_SFX]    = fmaxf(g_st.peak_l[ED_BUS_SFX], imp);
        g_st.peak_r[ED_BUS_SFX]    = fmaxf(g_st.peak_r[ED_BUS_SFX], imp * 0.94f);
        g_st.peak_l[ED_BUS_MASTER] = fmaxf(g_st.peak_l[ED_BUS_MASTER], imp * g_st.bus_gain[0]);
        g_st.peak_r[ED_BUS_MASTER] = fmaxf(g_st.peak_r[ED_BUS_MASTER], imp * g_st.bus_gain[0] * 0.95f);
        g_st.peak_l[ED_BUS_REVERB] = fmaxf(g_st.peak_l[ED_BUS_REVERB], imp * 0.55f);
        g_st.peak_r[ED_BUS_REVERB] = fmaxf(g_st.peak_r[ED_BUS_REVERB], imp * 0.58f);
    }
}

/* Live CamSeq keyframe `event_trigger` dispatcher. */
static void st_on_camseq_event(void *user, const char *ev, uint32_t key_idx, float t_s) {
    (void)user; (void)key_idx; (void)t_s;
    if (!ev || !ev[0]) return;
    EdHostBridge *h = g_st.last_host;
    EdDocument   *d = g_st.last_doc ? g_st.last_doc : ed_core_get_doc();

    if (strcmp(ev, "orrery_erupt") == 0) {
        if (h && h->set_orrery_preview) h->set_orrery_preview(h->user, 3u, 0.0f, true);
        if (h && h->spawn_vfx_hero) {
            const float op[4] = { VFX_ORRERY_CX, VFX_ORRERY_CY, VFX_ORRERY_CZ, 1.0f };
            const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
            h->spawn_vfx_hero(h->user, VFX_FX_ORRERY_CORE_ERUPT, op, up, 1.2f);
        }
    } else if (strcmp(ev, "spawn_dawn") == 0) {
        st_spawn_dawn(h);
    } else if (strcmp(ev, "spawn_rift") == 0) {
        st_spawn_rift(h);
    } else if (strcmp(ev, "army_clash") == 0) {
        st_trigger_clash(h);
    } else if (strcmp(ev, "boss_p1") == 0) {
        g_st.boss_phase = 1u; st_cheat(h, ED_CHEAT_BOSS_PHASE, 1.0f);
    } else if (strcmp(ev, "boss_p2") == 0) {
        g_st.boss_phase = 2u; st_cheat(h, ED_CHEAT_BOSS_PHASE, 2.0f);
    } else if (strcmp(ev, "boss_p3") == 0) {
        g_st.boss_phase = 3u; st_cheat(h, ED_CHEAT_BOSS_PHASE, 3.0f);
    } else if (strcmp(ev, "victory") == 0) {
        st_cheat(h, ED_CHEAT_TRIGGER_VICTORY, 1.0f);
    } else if (strcmp(ev, "defeat") == 0) {
        st_cheat(h, ED_CHEAT_TRIGGER_DEFEAT, 1.0f);
    } else if (strcmp(ev, "unlock_arrows") == 0) {
        g_st.arrows_unlocked = true; st_cheat(h, ED_CHEAT_UNLOCK_ALL_ARROWS, 63.0f);
    } else if (strncmp(ev, "ch:", 3) == 0) {
        st_jump_chapter(h, (uint32_t)atoi(ev + 3));
    } else if (strncmp(ev, "shrine:", 7) == 0) {
        st_set_shrine(h, (uint32_t)atoi(ev + 7), true);
    } else if (strncmp(ev, "mood:", 5) == 0 && d && d->mood_count > 0u) {
        uint32_t mi = (uint32_t)atoi(ev + 5);
        if (mi < d->mood_count) {
            d->active_mood = mi;
            if (h && h->apply_mood) h->apply_mood(h->user, &d->moods[mi]);
        }
    } else if (strncmp(ev, "sfx:", 4) == 0 && h && h->audio.play_sfx) {
        h->audio.play_sfx(h->audio.user, (uint32_t)atoi(ev + 4), 1.0f, 1.0f);
    } else if (strncmp(ev, "vfx:", 4) == 0 && h && h->spawn_vfx_hero) {
        const float op[4] = { 0.0f, 8.0f, g_st.clash_z_m, 1.0f };
        const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
        h->spawn_vfx_hero(h->user, (uint32_t)atoi(ev + 4), op, up, 1.0f);
    } else if (strncmp(ev, "intensity:", 10) == 0) {
        float v = st_clampf((float)atof(ev + 10), 0.0f, 1.0f);
        g_st.trailer_intensity = v;
        st_cheat(h, ED_CHEAT_TRAILER_INTENSITY, v);
        if (h && h->story.set_director_intensity) {
            h->story.set_director_intensity(h->story.user, v);
        }
    }
}

static void st_undo_apply(void *user, const EdUndoEntry *e,
                          const void *payload, uint32_t len, bool is_redo) {
    (void)user; (void)is_redo;
    if (!e || !payload) return;
    if ((e->target_uid & 0xFFFF0000ULL) == ST_UID_LORE_BASE && len == sizeof(StLoreEntry)) {
        uint32_t idx = (uint32_t)(e->target_uid & 0xFFFFu);
        if (idx < ST_LORE_COUNT) {
            memcpy(&g_st.lore[idx], payload, sizeof(StLoreEntry));
            g_st.sel_lore = idx;
        }
    }
}

static void st_cmd_cheat(void *user, uint32_t arg) {
    (void)user;
    EdHostBridge *h = g_st.last_host;
    if (arg >= 1u && arg <= 5u) st_jump_chapter(h, arg);
    else if (arg == 10u) { g_st.arrows_unlocked = true; st_cheat(h, ED_CHEAT_UNLOCK_ALL_ARROWS, 63.0f); }
    else if (arg == 11u) st_spawn_dawn(h);
    else if (arg == 12u) st_trigger_clash(h);
    else if (arg == 13u) st_cheat(h, ED_CHEAT_TRIGGER_VICTORY, 1.0f);
    else if (arg == 14u) st_cheat(h, ED_CHEAT_TRIGGER_DEFEAT, 1.0f);
}

float ed_ws_story_get_trailer_intensity(void) {
    return g_st.trailer_intensity;
}

/* -------------------------------------------------------------------------- */
/* Lifecycle & Persistence                                                    */
/* -------------------------------------------------------------------------- */

void ed_ws_story_init(EdHostBridge *host) {
    g_st.last_host = host;
    st_seed_lore();
    ed_undo_register_domain(ED_DOM_STORY, st_undo_apply, NULL);
    ed_camseq_set_event_callback(st_on_camseq_event, NULL);

    char sp[ST_PATH_CAP], mp[ST_PATH_CAP];
    st_make_asset_path(host, "story/trailer.camseq.json", sp, sizeof(sp));
    if (host && host->build_dir && host->build_dir[0]) {
        snprintf(mp, sizeof(mp), "%s/trailer_1080p60.mp4", host->build_dir);
    } else {
        snprintf(mp, sizeof(mp), "build/trailer_1080p60.mp4");
    }
    ed_camseq_set_default_paths(sp, mp);
    ed_graph_init(&g_story_graph);
    g_story_graph_inited = true;
    st_ensure_wave_designer(host);
    st_ensure_audio_viz(host);

    if (!g_st.inited) {
        EdCmdItem ci;
        memset(&ci, 0, sizeof(ci));
        ci.prefix = '#';
        ci.ws_mask = 0xFFu;
        snprintf(ci.category, sizeof(ci.category), "Story");
        for (uint32_t i = 0u; i < ST_CHAPTER_COUNT; ++i) {
            snprintf(ci.label, sizeof(ci.label), "Jump to %s", kChapters[i].label);
            ci.fn = st_cmd_cheat; ci.arg = i + 1u;
            ed_core_register_cmd(&ci);
        }
        const struct { const char *lbl; uint32_t arg; } acts[] = {
            { "Unlock All 6 Arrows", 10u },
            { "Spawn Dawn Army", 11u },
            { "Trigger 2-Faction Army Clash", 12u },
            { "Trigger Victory", 13u },
            { "Trigger Defeat", 14u },
        };
        for (size_t i = 0; i < sizeof(acts) / sizeof(acts[0]); ++i) {
            snprintf(ci.label, sizeof(ci.label), "%s", acts[i].lbl);
            ci.fn = st_cmd_cheat; ci.arg = acts[i].arg;
            ed_core_register_cmd(&ci);
        }
        g_st.inited = true;
    }
}

void ed_ws_story_shutdown(void) {
    if (ed_camseq_is_recording()) {
        ed_camseq_record_end();
    }
    if (g_lore_editor_inited) {
        ed_lore_editor_shutdown(&g_lore_editor);
        g_lore_editor_inited = false;
    }
    if (g_sfx_lab_inited) {
        ed_sfx_lab_shutdown(&g_sfx_lab);
        g_sfx_lab_inited = false;
        g_sfx_viz_cursor = 0u;
    }
    if (g_audio_viz_inited) {
        ed_audio_viz_shutdown(&g_audio_viz);
        g_audio_viz_inited = false;
    }
    ed_camseq_set_event_callback(NULL, NULL);
}

void ed_ws_story_enter(EdWsCtx *ctx) {
    if (!ctx) return;
    g_st.last_host = ctx->host;
    g_st.last_doc  = ctx->doc;
    st_seed_lore();
    st_seed_default_camseq(ctx->doc);
    ed_camseq_set_event_callback(st_on_camseq_event, NULL);
    if (ctx->dock) {
        ctx->dock->has_bottom  = true;
        ctx->dock->bottom_open = true;
        if (ctx->dock->bottom_h < ED_UI_BOTTOM_MIN_H) {
            ctx->dock->bottom_h = 192.0f;
        }
    }
}

void ed_ws_story_leave(EdWsCtx *ctx) {
    (void)ctx;
    g_st.drag_pace_node = -1;
    if (g_lore_editor_inited) {
        g_lore_editor.body_focused = false;
        g_lore_editor.body_dragging = false;
    }
}

bool ed_ws_story_save(EdHostBridge *host, const EdDocument *doc, bool full_fsync) {
    st_seed_lore();
    bool ok = false;
    @autoreleasepool {
        char path[ST_PATH_CAP];
        st_make_asset_path(host, "story/campaign.json", path, sizeof(path));
        if (!st_ensure_dir_for(path)) return false;

        NSMutableArray *loreArr = [NSMutableArray arrayWithCapacity:ST_LORE_COUNT];
        for (uint32_t i = 0u; i < ST_LORE_COUNT; ++i) {
            const StLoreEntry *le = &g_st.lore[i];
            [loreArr addObject:@{
                @"id":       @(i),
                @"title":    [NSString stringWithUTF8String:le->title] ?: @"",
                @"subtitle": [NSString stringWithUTF8String:le->subtitle] ?: @"",
                @"body":     [NSString stringWithUTF8String:le->body] ?: @"",
                @"pos":      @[ @(le->pos[0]), @(le->pos[1]), @(le->pos[2]) ]
            }];
        }
        NSMutableArray *paceArr = [NSMutableArray arrayWithCapacity:ST_PACING_NODES];
        for (uint32_t i = 0u; i < ST_PACING_NODES; ++i) {
            [paceArr addObject:@(st_clampf(g_st.pacing[i], 0.0f, 1.0f))];
        }
        NSMutableArray *busArr = [NSMutableArray arrayWithCapacity:ED_MAX_AUDIO_BUSES];
        for (uint32_t i = 0u; i < ED_MAX_AUDIO_BUSES; ++i) {
            [busArr addObject:@{
                @"name": [NSString stringWithUTF8String:kBusNames[i]],
                @"gain": @(st_clampf(g_st.bus_gain[i], 0.0f, 1.0f)),
                @"mute": @(g_st.bus_mute[i])
            }];
        }

        NSDictionary *root = @{
            @"schema":            @1,
            @"act":               @(g_st.act),
            @"chapter":           @(g_st.chapter),
            @"shrine_mask":       @(g_st.shrine_mask),
            @"relic_mask":        @(g_st.relic_mask),
            @"trailer_intensity": @(st_clampf(g_st.trailer_intensity, 0.0f, 1.0f)),
            @"army": @{
                @"dawn_count":     @(g_st.dawn_count),
                @"rift_count":     @(g_st.rift_count),
                @"sentinel_ratio": @(g_st.dawn_sentinel_ratio),
                @"clash_radius_m": @(g_st.clash_radius_m),
                @"clash_z_m":      @(g_st.clash_z_m)
            },
            @"pacing": paceArr,
            @"buses":  busArr,
            @"lore":   loreArr
        };
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:root options:opts error:nil];
        if (data) {
            char err[256] = {0};
            ok = ed_persist_write_atomic(path, data.bytes, data.length,
                                         full_fsync, NULL, err, sizeof(err));
        }

        if (doc && doc->camseq.key_count > 0u) {
            char cpath[ST_PATH_CAP];
            st_make_asset_path(host, "story/trailer.camseq.json", cpath, sizeof(cpath));
            (void)ed_camseq_save(cpath, &doc->camseq, full_fsync);
        }
    }
    if (ok) ed_undo_mark_saved(ED_DOM_STORY);
    return ok;
}

bool ed_ws_story_load(EdHostBridge *host, EdDocument *doc) {
    st_seed_lore();
    bool ok = false;
    @autoreleasepool {
        char path[ST_PATH_CAP];
        st_make_asset_path(host, "story/campaign.json", path, sizeof(path));
        uint8_t *bytes = NULL;
        size_t len = 0;
        NSData *data = nil;
        if (ed_persist_read_file(path, &bytes, &len) && bytes && len > 0) {
            data = [NSData dataWithBytes:bytes length:len];
            free(bytes);
        } else {
            if (bytes) free(bytes);
            NSString *ns = [NSString stringWithUTF8String:path];
            data = ns ? [NSData dataWithContentsOfFile:ns] : nil;
        }
        if (data) {
            id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([root isKindOfClass:[NSDictionary class]]) {
                NSDictionary *rd = (NSDictionary *)root;
                if ([rd[@"act"] isKindOfClass:[NSNumber class]])     g_st.act = [rd[@"act"] unsignedIntValue];
                if ([rd[@"chapter"] isKindOfClass:[NSNumber class]]) g_st.chapter = [rd[@"chapter"] unsignedIntValue];
                if (g_st.chapter < 1u || g_st.chapter > ST_CHAPTER_COUNT) g_st.chapter = 1u;
                if ([rd[@"shrine_mask"] isKindOfClass:[NSNumber class]]) g_st.shrine_mask = [rd[@"shrine_mask"] unsignedIntValue] & 0xFu;
                if ([rd[@"relic_mask"] isKindOfClass:[NSNumber class]])  g_st.relic_mask  = [rd[@"relic_mask"] unsignedIntValue] & 0x3FFu;
                if ([rd[@"trailer_intensity"] isKindOfClass:[NSNumber class]]) {
                    g_st.trailer_intensity = st_clampf([rd[@"trailer_intensity"] floatValue], 0.0f, 1.0f);
                }
                NSDictionary *ad = [rd[@"army"] isKindOfClass:[NSDictionary class]] ? rd[@"army"] : nil;
                if (ad) {
                    g_st.dawn_count = (int32_t)st_clampf([ad[@"dawn_count"] floatValue], 1.0f, 4000.0f);
                    g_st.rift_count = (int32_t)st_clampf([ad[@"rift_count"] floatValue], 1.0f, 8000.0f);
                    g_st.dawn_sentinel_ratio = st_clampf([ad[@"sentinel_ratio"] floatValue], 0.0f, 1.0f);
                    g_st.clash_radius_m = st_clampf([ad[@"clash_radius_m"] floatValue], 8.0f, 120.0f);
                    g_st.clash_z_m = st_clampf([ad[@"clash_z_m"] floatValue], -120.0f, 60.0f);
                }
                NSArray *pa = [rd[@"pacing"] isKindOfClass:[NSArray class]] ? rd[@"pacing"] : nil;
                for (uint32_t i = 0u; pa && i < pa.count && i < ST_PACING_NODES; ++i) {
                    g_st.pacing[i] = st_clampf([pa[i] floatValue], 0.0f, 1.0f);
                }
                NSArray *ba = [rd[@"buses"] isKindOfClass:[NSArray class]] ? rd[@"buses"] : nil;
                for (uint32_t i = 0u; ba && i < ba.count && i < ED_MAX_AUDIO_BUSES; ++i) {
                    if (![ba[i] isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *bd = ba[i];
                    g_st.bus_gain[i] = st_clampf([bd[@"gain"] floatValue], 0.0f, 1.0f);
                    g_st.bus_mute[i] = [bd[@"mute"] boolValue];
                    if (host && host->audio.set_bus_gain) host->audio.set_bus_gain(host->audio.user, (EdAudioBus)i, g_st.bus_gain[i]);
                    if (host && host->audio.set_bus_mute) host->audio.set_bus_mute(host->audio.user, (EdAudioBus)i, g_st.bus_mute[i]);
                }
                NSArray *la = [rd[@"lore"] isKindOfClass:[NSArray class]] ? rd[@"lore"] : nil;
                for (id item in la) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *ld = item;
                    uint32_t idv = [ld[@"id"] unsignedIntValue];
                    if (idv >= ST_LORE_COUNT) continue;
                    if ([ld[@"title"] isKindOfClass:[NSString class]])
                        snprintf(g_st.lore[idv].title, sizeof(g_st.lore[idv].title), "%s", [ld[@"title"] UTF8String]);
                    if ([ld[@"subtitle"] isKindOfClass:[NSString class]])
                        snprintf(g_st.lore[idv].subtitle, sizeof(g_st.lore[idv].subtitle), "%s", [ld[@"subtitle"] UTF8String]);
                    if ([ld[@"body"] isKindOfClass:[NSString class]])
                        snprintf(g_st.lore[idv].body, sizeof(g_st.lore[idv].body), "%s", [ld[@"body"] UTF8String]);
                }
                ok = true;
            }
        }
        if (doc) {
            char cpath[ST_PATH_CAP];
            st_make_asset_path(host, "story/trailer.camseq.json", cpath, sizeof(cpath));
            if (ed_camseq_load(cpath, &doc->camseq)) ok = true;
        }
    }
    return ok;
}

/* -------------------------------------------------------------------------- */
/* Left Dock: Act/Chapter/4-Shrine/10-Relic/Lore Tree + 1-Click Cheat Bar     */
/* -------------------------------------------------------------------------- */

static void st_draw_left_dock(EdWsCtx *ctx) {
    if (ctx->left_pt.w <= ED_UI_RAIL_W + 4.0f || ctx->left_pt.h < 60.0f) return;
    EdHostBridge *host = ctx->host;

    if (!ed_ui_panel_begin("Campaign & Cheats", ctx->left_pt, true)) return;

    /* 1-Click Cheat Bar (always immediately accessible) */
    if (ed_ui_section("1-Click Cheats", true)) {
        ed_ui_label("Jump Chapter", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_row_begin(5, NULL);
        for (uint32_t c = 1u; c <= 5u; ++c) {
            char lbl[8];
            snprintf(lbl, sizeof(lbl), "C%u", c);
            if (ed_ui_chip(lbl, g_st.chapter == c)) st_jump_chapter(host, c);
        }
        ed_ui_row_end();

        ed_ui_label("Unbind Shrine", ED_FONT_UI_SM, ED_COL_TEXT_MUTED);
        ed_ui_row_begin(4, NULL);
        for (uint32_t s = 0u; s < ST_SHRINE_COUNT; ++s) {
            char lbl[8];
            snprintf(lbl, sizeof(lbl), "S%u", s + 1u);
            bool lit = (g_st.shrine_mask & (1u << s)) != 0u;
            if (ed_ui_chip(lbl, lit)) {
                st_set_shrine(host, s, !lit);
                ed_ui_toast(ED_TOAST_INFO, "Shrine %u %s", s + 1u, !lit ? "Unbound" : "Sealed");
            }
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("All 6 Arrows", g_st.arrows_unlocked ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
            g_st.arrows_unlocked = true;
            st_cheat(host, ED_CHEAT_UNLOCK_ALL_ARROWS, 63.0f);
            ed_ui_toast(ED_TOAST_OK, "Unlocked all 6 arrow affinities");
        }
        if (ed_ui_button("Dawn Army", ED_BTN_PRIMARY)) {
            st_spawn_dawn(host);
        }
        ed_ui_row_end();

        ed_ui_row_begin(3, NULL);
        for (uint32_t bp = 1u; bp <= 3u; ++bp) {
            char lbl[12];
            snprintf(lbl, sizeof(lbl), "Boss P%u", bp);
            if (ed_ui_chip(lbl, g_st.boss_phase == bp)) {
                g_st.boss_phase = bp;
                st_cheat(host, ED_CHEAT_BOSS_PHASE, (float)bp);
                ed_ui_toast(ED_TOAST_WARN, "Triggered Boss Phase %u", bp);
            }
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        if (ed_ui_button("Victory", ED_BTN_DEFAULT)) {
            st_cheat(host, ED_CHEAT_TRIGGER_VICTORY, 1.0f);
            ed_ui_toast(ED_TOAST_OK, "Triggered Victory");
        }
        if (ed_ui_button("Defeat", ED_BTN_DANGER)) {
            st_cheat(host, ED_CHEAT_TRIGGER_DEFEAT, 1.0f);
            ed_ui_toast(ED_TOAST_ERR, "Triggered Defeat");
        }
        ed_ui_row_end();

        ed_ui_row_begin(2, NULL);
        if (ed_ui_checkbox("God Mode", &g_st.god_mode)) {
            st_cheat(host, ED_CHEAT_GOD_MODE, g_st.god_mode ? 1.0f : 0.0f);
        }
        if (ed_ui_button("Heal", ED_BTN_GHOST)) {
            st_cheat(host, ED_CHEAT_HEAL_FULL, 1.0f);
        }
        ed_ui_row_end();
    }

    /* Act / Chapter Tree */
    if (ed_ui_section("Acts & Chapters", true)) {
        for (uint32_t act = 1u; act <= 3u; ++act) {
            char albl[16];
            snprintf(albl, sizeof(albl), "Act %u", act);
            bool asel = false;
            if (ed_ui_tree_node(0x100ULL + act, 0, albl, NULL, false, &asel)) {
                for (uint32_t i = 0u; i < ST_CHAPTER_COUNT; ++i) {
                    if (kChapters[i].act != act) continue;
                    bool csel = (g_st.sel_lore == kChapters[i].lore_idx);
                    const char *badge = (g_st.chapter == kChapters[i].chapter) ? "NOW" : NULL;
                    ed_ui_tree_node(0x200ULL + i, 1, kChapters[i].label, badge, true, &csel);
                    if (csel) g_st.sel_lore = kChapters[i].lore_idx;
                }
            }
        }
    }

    /* 4 Shrines */
    uint32_t lit_cnt = 0u;
    for (uint32_t s = 0u; s < ST_SHRINE_COUNT; ++s) {
        if (g_st.shrine_mask & (1u << s)) lit_cnt++;
    }
    char sh_hdr[32];
    snprintf(sh_hdr, sizeof(sh_hdr), "Shrines (%u/4)", lit_cnt);
    if (ed_ui_section(sh_hdr, true)) {
        for (uint32_t s = 0u; s < ST_SHRINE_COUNT; ++s) {
            bool lit = (g_st.shrine_mask & (1u << s)) != 0u;
            ed_ui_push_id_u64(0x300ULL + s);
            if (ed_ui_checkbox(kShrineNames[s], &lit)) {
                st_set_shrine(host, s, lit);
                g_st.sel_shrine = (int)s;
                g_st.sel_lore = ST_CHAPTER_COUNT + s;
            }
            ed_ui_pop_id();
        }
    }

    /* 10 Relics */
    uint32_t rel_cnt = 0u;
    for (uint32_t r = 0u; r < ST_RELIC_COUNT; ++r) {
        if (g_st.relic_mask & (1u << r)) rel_cnt++;
    }
    char rl_hdr[32];
    snprintf(rl_hdr, sizeof(rl_hdr), "Relics (%u/10)", rel_cnt);
    if (ed_ui_section(rl_hdr, true)) {
        for (uint32_t r = 0u; r < ST_RELIC_COUNT; ++r) {
            bool found = (g_st.relic_mask & (1u << r)) != 0u;
            ed_ui_push_id_u64(0x400ULL + r);
            if (ed_ui_checkbox(kRelicNames[r], &found)) {
                if (found) g_st.relic_mask |= (1u << r);
                else       g_st.relic_mask &= ~(1u << r);
                if (host && host->story.set_relic_found) {
                    host->story.set_relic_found(host->story.user, r, found);
                }
            }
            ed_ui_pop_id();
        }
    }

    /* Lore Codex Entries */
    if (ed_ui_section("Lore Codex (12)", false)) {
        for (uint32_t i = 0u; i < ST_LORE_COUNT; ++i) {
            bool sel = (g_st.sel_lore == i);
            ed_ui_tree_node(0x500ULL + i, 0, g_st.lore[i].title, NULL, true, &sel);
            if (sel) g_st.sel_lore = i;
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Reusable Widgets: Serif Lore Card, 5-Bus Mixer, 24-Pad SFX, Army Clash     */
/* -------------------------------------------------------------------------- */

static void st_draw_serif_lore_card(const StLoreEntry *le, float card_h) {
    EdRect r = ed_ui_next_rect(card_h);
    if (r.w < 60.0f || r.h < 40.0f) return;
    ed_ui_push_clip(r);
    ed_ui_draw_rect(r, ED_UI_RAD_CARD, 0xFF121015u,
                    ed_col_with_alpha(ED_COL_GOLD, 0.45f), 1.0f);

    const float pad = 8.0f;
    float y = r.y + 6.0f;
    float tw = r.w - pad * 2.0f;

    ed_ui_label_at((EdRect){ r.x + pad, y, tw, 19.0f },
                   le->title, ED_FONT_SERIF, ED_COL_GOLD, -1);
    y += 19.0f;
    ed_ui_label_at((EdRect){ r.x + pad, y, tw, 13.0f },
                   le->subtitle, ED_FONT_UI_SM, ED_COL_TEXT_MUTED, -1);
    y += 15.0f;

    /* Word-wrap body text using ED_FONT_SERIF metrics */
    const float lh = 17.5f;
    const char *p = le->body;
    char line[160];
    while (*p && y + lh <= r.y + r.h - 4.0f) {
        while (*p == ' ') ++p;
        if (!*p) break;
        size_t len = 0u;
        size_t last_sp = 0u;
        while (p[len] && p[len] != '\n' && len + 1u < sizeof(line)) {
            line[len] = p[len];
            line[len + 1u] = '\0';
            if (p[len] == ' ') last_sp = len;
            float mw = ed_ui_measure_text(line, ED_FONT_SERIF);
            if (mw > tw && len > 4u) {
                if (last_sp > 0u) len = last_sp;
                break;
            }
            ++len;
        }
        if (len == 0u) break;
        line[len] = '\0';
        ed_ui_label_at((EdRect){ r.x + pad, y, tw, lh },
                       line, ED_FONT_SERIF, ED_COL_TEXT_PRIMARY, -1);
        y += lh;
        p += len;
        if (*p == '\n') ++p;
    }
    ed_ui_pop_clip();
}

static void st_draw_meter_bar(EdRect r, float peak, float hold, bool muted) {
    if (r.w < 8.0f || r.h < 2.0f) return;
    ed_ui_draw_rect(r, 1.5f, ED_COL_INPUT_WELL, 0u, 0.0f);
    float p = muted ? 0.0f : st_clampf(peak, 0.0f, 1.0f);
    if (p > 0.005f) {
        float g_end = fminf(p, 0.70f);
        if (g_end > 0.0f) {
            ed_ui_draw_rect((EdRect){ r.x, r.y, r.w * g_end, r.h }, 1.0f, ED_COL_OK, 0u, 0.0f);
        }
        if (p > 0.70f) {
            float y_end = fminf(p, 0.90f);
            ed_ui_draw_rect((EdRect){ r.x + r.w * 0.70f, r.y, r.w * (y_end - 0.70f), r.h },
                            0.0f, ED_COL_WARN, 0u, 0.0f);
        }
        if (p > 0.90f) {
            ed_ui_draw_rect((EdRect){ r.x + r.w * 0.90f, r.y, r.w * (p - 0.90f), r.h },
                            0.0f, ED_COL_ERR, 0u, 0.0f);
        }
    }
    float h = muted ? 0.0f : st_clampf(hold, 0.0f, 1.0f);
    if (h > 0.02f) {
        float hx = r.x + h * (r.w - 1.5f);
        ed_ui_draw_rect((EdRect){ hx, r.y, 1.5f, r.h }, 0.0f, ED_COL_TEXT_PRIMARY, 0u, 0.0f);
    }
}

static void st_draw_audio_mixer(EdHostBridge *host, bool compact) {
    uint32_t voices = (host && host->audio.active_voices)
                    ? host->audio.active_voices(host->audio.user) : 0u;
    if (!compact) {
        const float w2[2] = { 0.65f, 0.35f };
        ed_ui_row_begin(2, w2);
        ed_ui_label_fmt(ED_FONT_MONO, ED_COL_TEXT_SECONDARY, "Voices: %u / 64", voices);
        if (ed_ui_button("Stop All", ED_BTN_DANGER)) {
            if (host && host->audio.stop_all) host->audio.stop_all(host->audio.user);
        }
        ed_ui_row_end();
    }

    for (uint32_t b = 0u; b < ED_MAX_AUDIO_BUSES; ++b) {
        ed_ui_push_id_u64(0x700ULL + b);
        bool eff_mute = g_st.bus_mute[b] || (g_st.bus_solo >= 0 && g_st.bus_solo != (int)b && b != 0u);
        const float w3[4] = { 0.72f, 0.14f, 0.14f, 0.0f };
        ed_ui_row_begin(3, w3);
        float g = g_st.bus_gain[b];
        if (ed_ui_slider_f32(compact ? kBusShort[b] : kBusNames[b],
                             &g, 0.0f, 1.0f, "%.2f", 0.80f) & ED_EDIT_CHANGED) {
            g_st.bus_gain[b] = g;
            if (host && host->audio.set_bus_gain) {
                host->audio.set_bus_gain(host->audio.user, (EdAudioBus)b, g);
            }
        }
        if (ed_ui_chip("M", g_st.bus_mute[b])) {
            g_st.bus_mute[b] = !g_st.bus_mute[b];
            if (host && host->audio.set_bus_mute) {
                host->audio.set_bus_mute(host->audio.user, (EdAudioBus)b, g_st.bus_mute[b]);
            }
        }
        if (ed_ui_chip("S", g_st.bus_solo == (int)b)) {
            g_st.bus_solo = (g_st.bus_solo == (int)b) ? -1 : (int)b;
            if (host && host->audio.set_bus_mute) {
                for (uint32_t k = 1u; k < ED_MAX_AUDIO_BUSES; ++k) {
                    bool km = g_st.bus_mute[k] || (g_st.bus_solo >= 0 && g_st.bus_solo != (int)k);
                    host->audio.set_bus_mute(host->audio.user, (EdAudioBus)k, km);
                }
            }
        }
        ed_ui_row_end();

        /* Stereo L/R live peak meter strip */
        EdRect mr = ed_ui_next_rect(compact ? 6.0f : 9.0f);
        if (mr.w > 16.0f) {
            float hh = (mr.h - 1.0f) * 0.5f;
            ed_ui_draw_rect((EdRect){ mr.x, mr.y, 3.0f, mr.h }, 1.0f, kBusColors[b], 0u, 0.0f);
            st_draw_meter_bar((EdRect){ mr.x + 5.0f, mr.y, mr.w - 5.0f, hh },
                              g_st.peak_l[b], g_st.hold_l[b], eff_mute);
            st_draw_meter_bar((EdRect){ mr.x + 5.0f, mr.y + hh + 1.0f, mr.w - 5.0f, hh },
                              g_st.peak_r[b], g_st.hold_r[b], eff_mute);
        }
        ed_ui_pop_id();
    }

    /* trailer_intensity test slider */
    if (ed_ui_slider_f32("trailer_int", &g_st.trailer_intensity,
                         0.0f, 1.0f, "%.2f", 0.40f) & ED_EDIT_CHANGED) {
        st_cheat(host, ED_CHEAT_TRAILER_INTENSITY, g_st.trailer_intensity);
        if (host && host->story.set_director_intensity) {
            host->story.set_director_intensity(host->story.user, g_st.trailer_intensity);
        }
    }
    if (!compact) {
        ed_ui_row_begin(4, NULL);
        const struct { const char *l; float v; } tp[4] = {
            { "Calm", 0.0f }, { "Rise", 0.40f }, { "Clash", 0.75f }, { "Climax", 1.0f }
        };
        for (int i = 0; i < 4; ++i) {
            if (ed_ui_chip(tp[i].l, fabsf(g_st.trailer_intensity - tp[i].v) < 0.05f)) {
                g_st.trailer_intensity = tp[i].v;
                st_cheat(host, ED_CHEAT_TRAILER_INTENSITY, tp[i].v);
            }
        }
        ed_ui_row_end();
    }
}

static void st_draw_sfx_soundboard(EdHostBridge *host, bool compact) {
    if (!compact) {
        ed_ui_row_begin(2, NULL);
        if (ed_ui_chip("Bank A (Hero 24)", g_st.sfx_bank == 0)) g_st.sfx_bank = 0;
        if (ed_ui_chip("Bank B (More 24)", g_st.sfx_bank == 1)) g_st.sfx_bank = 1;
        ed_ui_row_end();
        ed_ui_row_begin(2, NULL);
        ed_ui_slider_f32("Gain",  &g_st.sfx_gain,  0.0f, 1.5f, "%.2f", 0.90f);
        ed_ui_slider_f32("Pitch", &g_st.sfx_pitch, 0.5f, 2.0f, "%.2f", 1.00f);
        ed_ui_row_end();
    }

    const StSfxPad *bank = (g_st.sfx_bank == 0) ? kSfxBankA : kSfxBankB;
    const int cols = 4;
    const int rows = 6; /* 4 x 6 = 24 pads */
    const float rh = compact ? 19.0f : 24.0f;
    const float gap = 3.0f;

    for (int r = 0; r < rows; ++r) {
        EdRect rr = ed_ui_next_rect(rh);
        if (rr.w < 40.0f) continue;
        float pw = floorf((rr.w - gap * (float)(cols - 1)) / (float)cols);
        for (int c = 0; c < cols; ++c) {
            int idx = r * cols + c;
            const StSfxPad *p = &bank[idx];
            EdRect pr = { rr.x + (float)c * (pw + gap), rr.y, pw, rh };
            bool hot = (g_st.pad_flash[idx] > 0.15f);
            ed_ui_push_id_u64(0x800ULL + (uint64_t)idx);
            if (ed_ui_button_at(pr, p->label, hot ? ED_BTN_PRIMARY : ED_BTN_DEFAULT)) {
                st_play_pad(host, idx);
            }
            /* Subtle category accent tick along top edge */
            ed_ui_draw_rect((EdRect){ pr.x + 2.0f, pr.y + 1.0f, pr.w - 4.0f, 2.0f },
                            1.0f, ed_col_with_alpha(p->tint, hot ? 1.0f : 0.65f), 0u, 0.0f);
            ed_ui_pop_id();
        }
    }
}

static void st_draw_army_clash(EdHostBridge *host) {
    ed_ui_slider_i32("Dawn Cnt", &g_st.dawn_count, 10, 2000, 160);
    ed_ui_slider_i32("Rift Cnt", &g_st.rift_count, 10, 5000, 400);
    ed_ui_slider_f32("Sent/Stag", &g_st.dawn_sentinel_ratio, 0.0f, 1.0f, "%.2f", 0.65f);
    ed_ui_slider_f32("Radius m",  &g_st.clash_radius_m, 10.0f, 80.0f, "%.0f", 32.0f);
    ed_ui_slider_f32("Front Z",   &g_st.clash_z_m, -80.0f, 25.0f, "%.0f", -18.0f);

    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("Spawn Dawn", ED_BTN_DEFAULT)) st_spawn_dawn(host);
    if (ed_ui_button("Spawn Rift", ED_BTN_DEFAULT)) st_spawn_rift(host);
    ed_ui_row_end();

    ed_ui_row_begin(2, NULL);
    if (ed_ui_button("CLASH!", ED_BTN_PRIMARY)) st_trigger_clash(host);
    if (ed_ui_button("Clear", ED_BTN_DANGER)) {
        st_cheat(host, ED_CHEAT_CLEAR_ARMIES, 0.0f);
        if (host && host->push_horde_delta && !host->story.trigger_cheat) {
            HordeDeltaCmd cmd;
            memset(&cmd, 0, sizeof(cmd));
            cmd.op = DELTA_OP_CLEAR_ALL;
            host->push_horde_delta(host->user, &cmd);
        }
        ed_ui_toast(ED_TOAST_INFO, "Cleared armies");
    }
    ed_ui_row_end();
}

/* -------------------------------------------------------------------------- */
/* Right Dock: All / Lore & Army / Audio                                      */
/* -------------------------------------------------------------------------- */

static void st_draw_right_dock(EdWsCtx *ctx) {
    if (ctx->right_pt.w <= ED_UI_RAIL_W + 4.0f || ctx->right_pt.h < 60.0f) return;
    EdHostBridge *host = ctx->host;
    StLoreEntry  *le   = &g_st.lore[g_st.sel_lore % ST_LORE_COUNT];

    if (!ed_ui_panel_begin("Story & Audio", ctx->right_pt, true)) return;
    g_st.right_tab = ed_ui_tabs("st_rtabs", kRightTabs, 3, g_st.right_tab);
    ed_ui_spacing(3.0f);

    if (g_st.right_tab == 0) {
        /* Compact overview: Serif Lore + 5-Bus Mixer + compact Audio Viz + 24-Pad SFX */
        st_draw_serif_lore_card(le, 134.0f);
        ed_ui_spacing(3.0f);
        if (ed_ui_section("5-Bus Audio Mixer", true)) {
            st_draw_audio_mixer(host, true);
            ed_ui_spacing(3.0f);
            st_ensure_audio_viz(host);
            EdRect vr = ed_ui_next_rect(128.0f);
            ed_audio_viz_draw(&g_audio_viz, NULL, vr);
        }
        if (ed_ui_section("SFX Soundboard (24)", true)) {
            st_draw_sfx_soundboard(host, true);
        }
        if (ed_ui_section("2-Faction Army Clash", false)) {
            st_draw_army_clash(host);
        }
    } else if (g_st.right_tab == 1) {
        st_draw_serif_lore_card(le, 152.0f);
        ed_ui_spacing(4.0f);
        if (ed_ui_section("Inline Lore Editor", true)) {
            StLoreEntry pre = *le;
            bool chg = false;
            chg |= ed_ui_input_text("lore_title", le->title, sizeof(le->title), "Title");
            chg |= ed_ui_input_text("lore_sub", le->subtitle, sizeof(le->subtitle), "Subtitle");
            chg |= ed_ui_input_text("lore_body", le->body, sizeof(le->body), "Lore text...");
            if (chg && memcmp(&pre, le, sizeof(StLoreEntry)) != 0) {
                ed_undo_push(ED_DOM_STORY, ED_OP_MODIFY, "Edit Lore",
                             ST_UID_LORE_BASE | g_st.sel_lore,
                             ST_UID_LORE_BASE | g_st.sel_lore,
                             ED_REBUILD_NONE, &pre, sizeof(pre), le, sizeof(*le));
            }
            ed_ui_row_begin(3, NULL);
            if (ed_ui_button("Preview", ED_BTN_PRIMARY)) {
                if (host && host->story.preview_lore) {
                    host->story.preview_lore(host->story.user, g_st.sel_lore);
                }
            }
            if (ed_ui_button("Teleport", ED_BTN_DEFAULT)) {
                if (host && host->story.teleport_player) {
                    host->story.teleport_player(host->story.user, le->pos, 0.0f);
                } else if (ctx->cam) {
                    ed_gizmo_cam_set_pose(ctx->cam, le->pos, 0.0f, -0.1f);
                }
            }
            if (ed_ui_button("SnapCam", ED_BTN_GHOST) && ctx->cam) {
                memcpy(le->pos, ctx->cam->pos, sizeof(float) * 4u);
                ed_ui_toast(ED_TOAST_OK, "Snapped lore pos to camera");
            }
            ed_ui_row_end();
        }
        if (ed_ui_section("Wave Director", true)) {
            uint32_t pi = g_st.dir_phase % 5u;
            ed_ui_label_fmt(ED_FONT_MONO, ED_COL_GOLD,
                            "Phase: %s  Wave: %u  t=%.1fs",
                            kDirPhases[pi], g_st.dir_wave, g_st.dir_time_s);
            if (ed_ui_slider_f32("Intensity", &g_st.dir_intensity,
                                 0.0f, 1.0f, "%.2f", 0.38f) & ED_EDIT_CHANGED) {
                if (host && host->story.set_director_intensity) {
                    host->story.set_director_intensity(host->story.user, g_st.dir_intensity);
                }
            }
        }
        if (ed_ui_section("2-Faction Army Clash", true)) {
            st_draw_army_clash(host);
        }
        if (ed_ui_section("Recorder (1080p60)", false)) {
            static const char *const codecs[2] = { "HEVC (hvc1)", "H.264 (avc1)" };
            static const char *const backs[3]  = { "Auto (AVF->ff)", "AVAssetWriter", "ffmpeg pipe" };
            bool rc = false;
            rc |= ed_ui_dropdown("Codec", &g_st.rec_codec, codecs, 2);
            rc |= ed_ui_dropdown("Backend", &g_st.rec_backend, backs, 3);
            rc |= (ed_ui_slider_i32("Mbps", &g_st.rec_mbps, 6, 80, 24) & ED_EDIT_CHANGED) != 0u;
            rc |= ed_ui_checkbox("Auto-mux 48k WAV", &g_st.rec_mux_wav);
            if (rc) {
                ed_camseq_set_record_options((uint32_t)g_st.rec_codec,
                                             (uint32_t)g_st.rec_backend,
                                             (uint32_t)g_st.rec_mbps,
                                             g_st.rec_mux_wav);
            }
        }
        if (ed_ui_button("Save campaign.json", ED_BTN_PRIMARY)) {
            if (ed_ws_story_save(host, ctx->doc, true)) {
                ed_ui_toast(ED_TOAST_OK, "Saved story/campaign.json");
            } else {
                ed_ui_toast(ED_TOAST_ERR, "Failed saving campaign.json");
            }
        }
    } else {
        if (ed_ui_section("5-Bus Procedural Mixer", true)) {
            st_draw_audio_mixer(host, false);
        }
        if (ed_ui_section("Scope / Spectrum / VU", true)) {
            st_ensure_audio_viz(host);
            EdRect vr = ed_ui_next_rect(224.0f);
            ed_audio_viz_draw(&g_audio_viz, NULL, vr);
        }
        if (ed_ui_section("24-Pad SFX Soundboard", true)) {
            st_draw_sfx_soundboard(host, false);
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Bottom Dock: Wave Director Pacing Curve & CamSeq Timeline                  */
/* -------------------------------------------------------------------------- */

static void st_draw_director_curve(EdWsCtx *ctx, EdRect r) {
    if (r.w < 100.0f || r.h < 56.0f) return;
    ed_ui_push_clip(r);
    ed_ui_draw_rect(r, ED_UI_RAD_CTRL, ED_COL_INPUT_WELL, ED_COL_BORDER, 1.0f);

    uint32_t pi = g_st.dir_phase % 5u;
    char hdr[80];
    snprintf(hdr, sizeof(hdr), "Wave Director  %s  W%u  I=%.2f",
             kDirPhases[pi], g_st.dir_wave, g_st.dir_intensity);
    ed_ui_label_at((EdRect){ r.x + 6.0f, r.y + 3.0f, r.w - 12.0f, 16.0f },
                   hdr, ED_FONT_UI_SM, ED_COL_GOLD, -1);

    EdRect plot = { r.x + 10.0f, r.y + 22.0f, r.w - 20.0f, r.h - 30.0f };
    if (plot.w > 24.0f && plot.h > 18.0f) {
        /* Grid + chapter dividers */
        for (int g = 1; g < 4; ++g) {
            float gy = plot.y + plot.h * ((float)g * 0.25f);
            ed_ui_draw_line((EdVec2){ plot.x, gy }, (EdVec2){ plot.x + plot.w, gy },
                            1.0f, ed_col_with_alpha(ED_COL_BORDER, 0.08f), false);
        }
        for (int c = 1; c < 5; ++c) {
            float cx = plot.x + plot.w * ((float)c / 5.0f);
            ed_ui_draw_line((EdVec2){ cx, plot.y }, (EdVec2){ cx, plot.y + plot.h },
                            1.0f, ed_col_with_alpha(ED_COL_BORDER, 0.12f), true);
        }

        /* Live intensity history trace */
        EdVec2 hp = { 0.0f, 0.0f };
        for (uint32_t i = 0u; i < ST_HIST_LEN; ++i) {
            uint32_t ri = (g_st.hist_head + i) % ST_HIST_LEN;
            float u = (float)i / (float)(ST_HIST_LEN - 1u);
            EdVec2 pt = {
                plot.x + u * plot.w,
                plot.y + plot.h * (1.0f - st_clampf(g_st.hist[ri], 0.0f, 1.0f))
            };
            if (i > 0u) {
                ed_ui_draw_line(hp, pt, 1.25f, ed_col_with_alpha(ED_COL_ACCENT, 0.40f), false);
            }
            hp = pt;
        }

        /* Editable 8-node pacing curve */
        EdVec2 nodes[ST_PACING_NODES];
        for (uint32_t i = 0u; i < ST_PACING_NODES; ++i) {
            float u = (float)i / (float)(ST_PACING_NODES - 1u);
            nodes[i] = (EdVec2){
                plot.x + u * plot.w,
                plot.y + plot.h * (1.0f - st_clampf(g_st.pacing[i], 0.0f, 1.0f))
            };
        }

        const EdInput *in = ctx->in;
        if (in) {
            if ((in->pressed & ED_MB_LEFT) && ed_ui_rect_contains(r, in->mx, in->my) &&
                !ed_ui_is_point_in_popup(in->mx, in->my)) {
                for (uint32_t i = 0u; i < ST_PACING_NODES; ++i) {
                    if (fabsf(in->mx - nodes[i].x) <= 8.0f && fabsf(in->my - nodes[i].y) <= 8.0f) {
                        g_st.drag_pace_node = (int)i;
                        break;
                    }
                }
            }
            if ((in->buttons & ED_MB_LEFT) && g_st.drag_pace_node >= 0) {
                float nv = st_clampf(1.0f - (in->my - plot.y) / plot.h, 0.0f, 1.0f);
                g_st.pacing[g_st.drag_pace_node] = nv;
            }
            if ((in->released & ED_MB_LEFT) || !(in->buttons & ED_MB_LEFT)) {
                g_st.drag_pace_node = -1;
            }
        }

        for (uint32_t i = 0u; i + 1u < ST_PACING_NODES; ++i) {
            ed_ui_draw_line(nodes[i], nodes[i + 1u], 2.0f, ED_COL_GOLD, false);
        }
        for (uint32_t i = 0u; i < ST_PACING_NODES; ++i) {
            bool act = (g_st.drag_pace_node == (int)i);
            ed_ui_draw_diamond(nodes[i], act ? 5.5f : 4.2f,
                               act ? ED_COL_ACCENT : ED_COL_GOLD, ED_COL_TEXT_PRIMARY, 1.0f);
        }

        /* Live HordeDirector playhead (mapped across 300 s campaign arc) */
        float ph_u = fmodf(fmaxf(g_st.dir_time_s, 0.0f) / 300.0f, 1.0f);
        float phx = plot.x + ph_u * plot.w;
        float phy = plot.y + plot.h * (1.0f - st_clampf(g_st.dir_intensity, 0.0f, 1.0f));
        ed_ui_draw_line((EdVec2){ phx, plot.y }, (EdVec2){ phx, plot.y + plot.h },
                        1.5f, ED_COL_OK, false);
        ed_ui_draw_circle((EdVec2){ phx, phy }, 4.0f, ED_COL_OK, ED_COL_TEXT_PRIMARY, 1.0f);
    }

    ed_ui_pop_clip();
}

static bool g_story_graph_refit = false;
void ed_ws_story_open_graph(void) {
    g_st.bottom_tab = 3;
    g_story_graph_refit = true;
}

void ed_ws_story_open_waves(void) {
    g_st.bottom_tab = 4;
}

void ed_ws_story_open_sfx_lab(void) {
    g_st.bottom_tab = 5;
}

void ed_ws_story_open_lore_editor(void) {
    g_st.bottom_tab = 6;
}

bool ed_ws_story_wants_text(void) {
    return g_st.bottom_tab == 6 && g_lore_editor_inited &&
           ed_lore_editor_wants_text(&g_lore_editor);
}

static void st_draw_quest_graph(EdWsCtx *ctx, EdRect r) {
    if (!g_story_graph_inited) {
        ed_graph_init(&g_story_graph);
        g_story_graph_inited = true;
    }
    EdHostBridge *host = ctx->host;
    EdGraphStoryState sst;
    memset(&sst, 0, sizeof(sst));
    for (uint32_t i = 0u; i < ED_STORY_BEAT_COUNT; ++i) sst.beat_progress[i] = -1.0f;

    uint32_t sm = g_st.shrine_mask & 0xFu;
    uint32_t lit_n = 0u;
    uint32_t first_unlit = 0u;
    bool found_unlit = false;
    for (uint32_t i = 0u; i < ST_SHRINE_COUNT; ++i) {
        if (sm & (1u << i)) {
            sst.completed_mask |= (1u << (ED_STORY_SHRINE_HEARTH + i));
            lit_n++;
        } else if (!found_unlit) {
            first_unlit = i;
            found_unlit = true;
        }
    }
    bool all_shrines = (lit_n == ST_SHRINE_COUNT);
    if (g_st.chapter >= 2u || sm != 0u || g_st.boss_phase > 0u || g_story_victory) {
        sst.completed_mask |= (1u << ED_STORY_PROLOGUE);
    }
    if (g_st.chapter >= 4u || g_st.boss_phase >= 1u || g_story_victory) {
        sst.completed_mask |= (1u << ED_STORY_FOURTH_RING);
    }
    if (g_st.boss_phase >= 2u || g_story_victory) {
        sst.completed_mask |= (1u << ED_STORY_VAEL_P1);
    }
    if (g_st.boss_phase >= 3u || g_story_victory) {
        sst.completed_mask |= (1u << ED_STORY_THREE_SEALS_P2);
    }
    if (g_story_victory) {
        sst.completed_mask |= (1u << ED_STORY_HEART_P3) | (1u << ED_STORY_RADIANT_DAWN);
    }

    if (g_story_victory) {
        sst.active_beat = ED_STORY_RADIANT_DAWN;
    } else if (g_st.boss_phase >= 3u) {
        sst.active_beat = ED_STORY_HEART_P3;
    } else if (g_st.boss_phase == 2u) {
        sst.active_beat = ED_STORY_THREE_SEALS_P2;
    } else if (g_st.boss_phase == 1u) {
        sst.active_beat = ED_STORY_VAEL_P1;
    } else if (all_shrines || g_st.chapter >= 3u) {
        sst.active_beat = ED_STORY_FOURTH_RING;
    } else if (g_st.chapter >= 2u || sm != 0u) {
        sst.active_beat = ED_STORY_SHRINE_HEARTH + first_unlit;
    } else {
        sst.active_beat = ED_STORY_PROLOGUE;
    }

    sst.seals_broken = (g_st.boss_phase >= 3u || g_story_victory) ? 3u : g_story_seals_broken;
    if (lit_n > 0u && !all_shrines) {
        sst.beat_progress[ED_STORY_FOURTH_RING] = (float)lit_n / (float)ST_SHRINE_COUNT;
    }
    if (g_st.boss_phase == 2u) {
        sst.beat_progress[ED_STORY_THREE_SEALS_P2] = (float)sst.seals_broken / 3.0f;
    }

    static float s_last_gr_h = 0.0f;
    if (g_story_graph_refit || fabsf(r.h - s_last_gr_h) > 8.0f) {
        g_story_graph.needs_fit = true;
        g_story_graph_refit = false;
        s_last_gr_h = r.h;
    }
    int32_t jumped = ed_graph_draw_story(&g_story_graph, r, &sst);
    if (jumped < 0 || jumped >= (int32_t)ED_STORY_BEAT_COUNT) return;

    switch ((EdStoryBeatId)jumped) {
        case ED_STORY_PROLOGUE:
            g_story_victory = false;
            g_st.boss_phase = 0u;
            g_story_seals_broken = 0u;
            st_cheat(host, ED_CHEAT_BOSS_PHASE, 0.0f);
            st_jump_chapter(host, 1u);
            break;
        case ED_STORY_SHRINE_HEARTH:
        case ED_STORY_SHRINE_RIDGE:
        case ED_STORY_SHRINE_TARN:
        case ED_STORY_SHRINE_SPIRE: {
            uint32_t si = (uint32_t)jumped - (uint32_t)ED_STORY_SHRINE_HEARTH;
            bool lit = (g_st.shrine_mask & (1u << si)) == 0u;
            st_set_shrine(host, si, lit);
            g_st.sel_shrine = (int)si;
            ed_ui_toast(ED_TOAST_OK, "%s %s", kShrineNames[si], lit ? "purified" : "reset");
            break;
        }
        case ED_STORY_FOURTH_RING:
            g_story_victory = false;
            g_st.boss_phase = 0u;
            st_cheat(host, ED_CHEAT_BOSS_PHASE, 0.0f);
            st_jump_chapter(host, 3u);
            break;
        case ED_STORY_VAEL_P1:
            g_story_victory = false;
            g_st.boss_phase = 1u;
            g_story_seals_broken = 0u;
            st_jump_chapter(host, 4u);
            st_cheat(host, ED_CHEAT_BOSS_PHASE, 1.0f);
            break;
        case ED_STORY_THREE_SEALS_P2:
            g_story_victory = false;
            g_st.boss_phase = 2u;
            st_jump_chapter(host, 4u);
            st_cheat(host, ED_CHEAT_BOSS_PHASE, 2.0f);
            break;
        case ED_STORY_HEART_P3:
            g_story_victory = false;
            g_st.boss_phase = 3u;
            g_story_seals_broken = 3u;
            st_jump_chapter(host, 5u);
            st_cheat(host, ED_CHEAT_BOSS_PHASE, 3.0f);
            break;
        case ED_STORY_RADIANT_DAWN:
            g_story_victory = true;
            g_st.boss_phase = 3u;
            g_story_seals_broken = 3u;
            st_jump_chapter(host, 5u);
            st_cheat(host, ED_CHEAT_TRIGGER_VICTORY, 1.0f);
            break;
        case ED_STORY_BEAT_COUNT:
            break;
    }
}

static void st_draw_bottom_dock(EdWsCtx *ctx) {
    if (ctx->bottom_pt.w < 200.0f || ctx->bottom_pt.h < 60.0f) return;
    if (!ed_ui_panel_begin("Director & Camera Sequencer", ctx->bottom_pt, false)) return;

    const char *const *btabs = (ctx->bottom_pt.w >= 620.0f) ? kBottomTabs : kBottomTabsCompact;
    int prev_tab = g_st.bottom_tab;
    g_st.bottom_tab = ed_ui_tabs("st_btabs", btabs, 7, g_st.bottom_tab);
    if (prev_tab == 6 && g_st.bottom_tab != 6 && g_lore_editor_inited) {
        g_lore_editor.body_focused = false;
        g_lore_editor.body_dragging = false;
    }
    ed_ui_spacing(3.0f);
    EdRect body = ed_ui_avail_rect();
    if (body.w > 100.0f && body.h > 48.0f) {
        if (g_st.bottom_tab == 0 && body.w >= 620.0f) {
            const float gap = 8.0f;
            float lw = floorf(body.w * 0.40f);
            EdRect lr = { body.x, body.y, lw, body.h };
            EdRect rr = { body.x + lw + gap, body.y, body.w - lw - gap, body.h };
            st_draw_director_curve(ctx, lr);
            ed_camseq_draw_timeline(&ctx->doc->camseq, rr, ctx->cam);
        } else if (g_st.bottom_tab == 1 || (g_st.bottom_tab == 0 && body.w < 620.0f)) {
            st_draw_director_curve(ctx, body);
        } else if (g_st.bottom_tab == 3) {
            st_draw_quest_graph(ctx, body);
        } else if (g_st.bottom_tab == 4) {
            st_ensure_wave_designer(ctx->host);
            if (body.w >= 760.0f) {
                const float gap = 8.0f;
                float lw = floorf(body.w * 0.56f);
                EdRect lr = { body.x, body.y, lw, body.h };
                EdRect rr = { body.x + lw + gap, body.y, body.w - lw - gap, body.h };
                (void)ed_wave_designer_draw(&g_wave_designer, lr);
                bool pv_chg = false;
                ed_ui_push_id_str("st_wave_pv");
                ed_wave_designer_draw_preview(&g_wave_designer, rr, &pv_chg);
                ed_ui_pop_id();
                if (pv_chg) g_wave_designer.dirty = true;
            } else {
                (void)ed_wave_designer_draw(&g_wave_designer, body);
            }
        } else if (g_st.bottom_tab == 5) {
            st_ensure_sfx_lab(ctx->host);
            if (g_sfx_lab_inited) {
                const EdSettingsState *sst = ed_core_settings();
                if (sst) {
                    float vol = sst->cur.audio_muted
                        ? 0.0f
                        : (sst->cur.audio_master * sst->cur.audio_sfx);
                    ed_sfx_lab_set_volume(vol);
                }
                if (ed_ui_panel_begin("##st_sfx_lab", body, true)) {
                    (void)ed_sfx_lab_draw_contents(&g_sfx_lab);
                    ed_ui_panel_end();
                }
            }
        } else if (g_st.bottom_tab == 6) {
            st_ensure_lore_editor(ctx->host);
            if (g_lore_editor_inited) {
                (void)ed_lore_editor_draw(&g_lore_editor, body);
            }
        } else {
            ed_camseq_draw_timeline(&ctx->doc->camseq, body, ctx->cam);
        }
    }

    ed_ui_panel_end();
}

/* -------------------------------------------------------------------------- */
/* Main Per-Frame Draw & Key Handler                                          */
/* -------------------------------------------------------------------------- */

void ed_ws_story_draw(EdWsCtx *ctx) {
    if (!ctx || !ctx->doc) return;
    if (g_st.bottom_tab == 6 && ctx->dock && ctx->dock->bottom_h < 390.0f) {
        ctx->dock->bottom_h = 390.0f;
    } else if ((g_st.bottom_tab == 3 || g_st.bottom_tab == 4 || g_st.bottom_tab == 5) &&
               ctx->dock && ctx->dock->bottom_h < 380.0f) {
        ctx->dock->bottom_h = 380.0f;
        if (g_st.bottom_tab == 3) g_story_graph_refit = true;
    }
    if (g_sfx_lab_inited && g_sfx_lab.playing && g_sfx_lab.pcm && g_sfx_lab.pcm_frames > 0u) {
        uint32_t cur_f = (uint32_t)(fmaxf(0.0f, g_sfx_lab.playhead_s) * (float)ED_SFX_SAMPLE_RATE);
        if (cur_f > g_sfx_lab.pcm_frames) cur_f = g_sfx_lab.pcm_frames;
        if (cur_f > g_sfx_viz_cursor) {
            uint32_t n = cur_f - g_sfx_viz_cursor;
            if (n > 4096u) { g_sfx_viz_cursor = cur_f - 4096u; n = 4096u; }
            ed_audio_viz_push_pcm(ed_ws_story_get_audio_viz(),
                                  g_sfx_lab.pcm + (size_t)g_sfx_viz_cursor * 2u, n);
            g_sfx_viz_cursor = cur_f;
        }
    }
    EdHostBridge *host = ctx->host;
    g_st.last_host = host;
    g_st.last_doc  = ctx->doc;
    st_seed_lore();
    st_seed_default_camseq(ctx->doc);

    float dt = st_clampf(ctx->dt, 0.0f, 0.25f);

    /* Sync optional Story hooks */
    if (host) {
        if (host->story.get_act) {
            uint32_t ch = g_st.chapter, ac = 3u;
            g_st.act = host->story.get_act(host->story.user, &ch, &ac);
            if (ch >= 1u && ch <= ST_CHAPTER_COUNT) g_st.chapter = ch;
        }
        if (host->story.get_shrine_mask) {
            g_st.shrine_mask = host->story.get_shrine_mask(host->story.user) & 0xFu;
        }
        if (host->story.get_relic_mask) {
            uint32_t tot = ST_RELIC_COUNT;
            g_st.relic_mask = host->story.get_relic_mask(host->story.user, &tot) & 0x3FFu;
        }
        if (host->story.get_director) {
            host->story.get_director(host->story.user, &g_st.dir_phase,
                                     &g_st.dir_intensity, &g_st.dir_time_s, &g_st.dir_wave);
        }
    }

    /* Sample director intensity history every 0.25 s */
    g_st.hist_accum += dt;
    if (g_st.hist_accum >= 0.25f) {
        g_st.hist_accum = 0.0f;
        g_st.hist[g_st.hist_head] = st_clampf(g_st.dir_intensity, 0.0f, 1.0f);
        g_st.hist_head = (g_st.hist_head + 1u) % ST_HIST_LEN;
    }

    /* Sync optional Audio hooks & decay peak meters */
    float decay = expf(-6.5f * dt);
    float hdecay = expf(-1.4f * dt);
    for (uint32_t b = 0u; b < ED_MAX_AUDIO_BUSES; ++b) {
        if (host && host->audio.get_bus_gain) {
            g_st.bus_gain[b] = st_clampf(host->audio.get_bus_gain(host->audio.user, (EdAudioBus)b), 0.0f, 1.0f);
        }
        if (host && host->audio.get_bus_mute) {
            g_st.bus_mute[b] = host->audio.get_bus_mute(host->audio.user, (EdAudioBus)b);
        }
        if (host && host->audio.get_bus_meters) {
            float pl = 0.0f, pr = 0.0f;
            host->audio.get_bus_meters(host->audio.user, (EdAudioBus)b, &pl, &pr);
            g_st.peak_l[b] = fmaxf(g_st.peak_l[b] * decay, st_clampf(pl, 0.0f, 1.0f));
            g_st.peak_r[b] = fmaxf(g_st.peak_r[b] * decay, st_clampf(pr, 0.0f, 1.0f));
        } else {
            /* Gentle floor idle decay so meters stay responsive without host audio */
            float floor_v = (b == ED_BUS_MASTER) ? 0.22f * g_st.bus_gain[0]
                          : (b == ED_BUS_AMB)    ? 0.16f * g_st.bus_gain[b]
                          : (b == ED_BUS_MUSIC)  ? (0.14f + 0.30f * g_st.trailer_intensity) * g_st.bus_gain[b]
                          : 0.0f;
            g_st.peak_l[b] = fmaxf(g_st.peak_l[b] * decay, floor_v);
            g_st.peak_r[b] = fmaxf(g_st.peak_r[b] * decay, floor_v * 0.96f);
        }
        g_st.hold_l[b] = fmaxf(g_st.hold_l[b] * hdecay, g_st.peak_l[b]);
        g_st.hold_r[b] = fmaxf(g_st.hold_r[b] * hdecay, g_st.peak_r[b]);
    }
    for (uint32_t i = 0u; i < ED_MAX_SFX_PADS; ++i) {
        if (g_st.pad_flash[i] > 0.0f) {
            g_st.pad_flash[i] = fmaxf(0.0f, g_st.pad_flash[i] - dt * 3.8f);
        }
    }

    /* Forward live 5-bus telemetry to ed_audio_viz */
    if (g_audio_viz_inited) {
        BowAudioMeters bm;
        memset(&bm, 0, sizeof(bm));
        for (uint32_t b = 0u; b < ED_MAX_AUDIO_BUSES && b < BOW_MIX_COUNT; ++b) {
            bm.peak_l[b] = g_st.peak_l[b];
            bm.peak_r[b] = g_st.peak_r[b];
        }
        bm.rms_master = 0.5f * (g_st.peak_l[ED_BUS_MASTER] + g_st.peak_r[ED_BUS_MASTER]) * 0.707f;
        bm.intensity  = g_st.trailer_intensity;
        if (host && host->audio.active_voices) {
            bm.active_voices = host->audio.active_voices(host->audio.user);
        }
        ed_audio_viz_set_meters(&g_audio_viz, &bm);
    }

    /* Step CamSeq playback (fires event_trigger callbacks & drives camera) */
    ed_camseq_step(&ctx->doc->camseq, dt, ctx->cam);

    if (ctx->game_view) {
        if (g_lore_editor_inited) {
            g_lore_editor.body_focused = false;
            g_lore_editor.body_dragging = false;
        }
        return;
    }

    /* 3D CamSeq spline & shrine/army battle-line gizmos */
    ed_camseq_draw_3d_path(&ctx->doc->camseq);
    const float up[4] = { 0.0f, 1.0f, 0.0f, 0.0f };
    for (uint32_t s = 0u; s < ST_SHRINE_COUNT; ++s) {
        bool lit = (g_st.shrine_mask & (1u << s)) != 0u;
        ed_gizmo_ring(g_st.shrine_pos[s], up, 4.5f,
                      lit ? ED_COL_GOLD : ED_COL_TEXT_MUTED, 1.5f, true);
    }
    if (g_st.right_tab == 1) {
        float da[4] = { -g_st.clash_radius_m, 4.0f, g_st.clash_z_m + 14.0f, 1.0f };
        float db[4] = {  g_st.clash_radius_m, 4.0f, g_st.clash_z_m + 14.0f, 1.0f };
        float ra[4] = { -g_st.clash_radius_m, 4.0f, g_st.clash_z_m - 14.0f, 1.0f };
        float rb[4] = {  g_st.clash_radius_m, 4.0f, g_st.clash_z_m - 14.0f, 1.0f };
        ed_gizmo_line(da, db, ED_COL_GOLD, 2.5f, true);
        ed_gizmo_line(ra, rb, ED_COL_ERR,  2.5f, true);
    }
    if (g_st.bottom_tab == 4 && g_wave_designer_inited) {
        const EdWavePreset *wp = ed_wave_designer_current(&g_wave_designer);
        if (wp) {
            const float wc[4] = { wp->center_x, 4.0f, wp->center_z, 1.0f };
            ed_gizmo_ring(wc, up, wp->radius, ED_COL_ACCENT, 1.75f, true);
        }
    }

    st_draw_left_dock(ctx);
    st_draw_right_dock(ctx);
    st_draw_bottom_dock(ctx);
}

bool ed_ws_story_handle_key(EdWsCtx *ctx, uint16_t key, uint32_t mods) {
    if (!ctx || !ctx->allow_kbd || !ctx->doc || ed_ws_story_wants_text()) return false;
    if (key == ED_KEY_SPACE && mods == ED_MOD_NONE) {
        ctx->doc->camseq.playing = !ctx->doc->camseq.playing;
        return true;
    }
    if (key == ED_KEY_K && mods == ED_MOD_NONE && ctx->cam) {
        EdCamSeqKey k;
        memset(&k, 0, sizeof(k));
        k.time_s  = ctx->doc->camseq.playhead_s;
        k.fov_deg = ctx->cam->fov_deg;
        k.ease    = ED_EASE_SMOOTH;
        memcpy(k.pos, ctx->cam->pos, sizeof(float) * 4u);
        k.pos[3] = 1.0f;
        ed_camseq_quat_from_yaw_pitch(ctx->cam->yaw, ctx->cam->pitch, 0.0f, k.rot_q);
        int idx = ed_camseq_add_key(&ctx->doc->camseq, &k);
        if (idx >= 0) ed_ui_toast(ED_TOAST_OK, "CamSeq key #%d @ %.2fs", idx, k.time_s);
        return true;
    }
    if (key == ED_KEY_S && mods == ED_MOD_CMD) {
        if (ed_ws_story_save(ctx->host, ctx->doc, true)) {
            ed_ui_toast(ED_TOAST_OK, "Saved campaign & camseq");
        }
        return true;
    }
    return false;
}