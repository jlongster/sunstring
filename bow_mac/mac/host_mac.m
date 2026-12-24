#if !__has_feature(objc_arc)
#error "bow_mac/mac/host_mac.m requires ARC: compile with -fobjc-arc"
#endif
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "host_mac.h"
#include "platform_mesh.h"
#include "pbr_textures.h"
#include "world_meshes_v5.h"
#include "shader_pipeline.h"
#include "vfx_mac.h"
#include "horde_host.h"
#include "audio_mac.h"
#include "hud_atlas.h"
#include "game_data.h"
#include "prop_loader.h"
#include "creature_pack.h"
#include "ed_core.h"
#include "ed_atmos_studio.h"
#include "ed_mat_studio.h"
#include "ed_terrain.h"
#include "ed_replay.h"
#include "ed_audio_viz.h"
#include "ed_bow_tuner.h"
#include "ed_keybinds.h"
#include "ed_light_rig.h"

extern EdAudioViz *ed_ws_story_get_audio_viz(void);
extern EdBowTuner *ed_ws_lab_get_bow_tuner(void);
extern EdLightRig *ed_ws_world_get_light_rig(void);
extern bool ed_camseq_record_audio_f32(const float *interleaved_lr, uint32_t frames);

/* Lock-free SPSC ring (RT audio IO thread -> main thread) for CamSeq MP4 WAV audio. */
#define BOW_REC_PCM_CAP 16384u /* stereo frames (~341 ms @ 48 kHz), power of 2 */
static _Atomic bool     g_rec_pcm_active = false;
static _Atomic uint32_t g_rec_pcm_head   = 0u; /* consumer (main thread) */
static _Atomic uint32_t g_rec_pcm_tail   = 0u; /* producer (RT audio thread) */
static float            g_rec_pcm_buf[BOW_REC_PCM_CAP * 2u];

static void bow_audio_viz_pcm_tap(void *user, const float *interleaved_lr, uint32_t n_frames) {
    if (user) ed_audio_viz_push_pcm((EdAudioViz *)user, interleaved_lr, n_frames);
    if (interleaved_lr && n_frames > 0u &&
        atomic_load_explicit(&g_rec_pcm_active, memory_order_acquire)) {
        uint32_t tail = atomic_load_explicit(&g_rec_pcm_tail, memory_order_relaxed);
        uint32_t head = atomic_load_explicit(&g_rec_pcm_head, memory_order_acquire);
        uint32_t avail = BOW_REC_PCM_CAP - (tail - head);
        uint32_t n = n_frames < avail ? n_frames : avail;
        uint32_t mask = BOW_REC_PCM_CAP - 1u;
        for (uint32_t i = 0u; i < n; ++i) {
            uint32_t idx = ((tail + i) & mask) * 2u;
            g_rec_pcm_buf[idx + 0u] = interleaved_lr[i * 2u + 0u];
            g_rec_pcm_buf[idx + 1u] = interleaved_lr[i * 2u + 1u];
        }
        if (n > 0u) atomic_store_explicit(&g_rec_pcm_tail, tail + n, memory_order_release);
    }
}

static void bow_drain_rec_pcm(bool emit) {
    uint32_t head = atomic_load_explicit(&g_rec_pcm_head, memory_order_relaxed);
    uint32_t tail = atomic_load_explicit(&g_rec_pcm_tail, memory_order_acquire);
    if (head == tail) return;
    if (emit) {
        uint32_t mask = BOW_REC_PCM_CAP - 1u;
        while (head != tail) {
            uint32_t pos = head & mask;
            uint32_t rem = tail - head;
            uint32_t contig = BOW_REC_PCM_CAP - pos;
            uint32_t chunk = rem < contig ? rem : contig;
            (void)ed_camseq_record_audio_f32(&g_rec_pcm_buf[pos * 2u], chunk);
            head += chunk;
        }
    } else {
        head = tail;
    }
    atomic_store_explicit(&g_rec_pcm_head, head, memory_order_release);
}

#define BOW_PI 3.14159265358979323846f
#define BOW_TAU 6.28318530717958647692f
#define BOW_FRAME_STRIDE 768u
#define BOW_SHADOW_RES 2048u
#define BOW_POLLEN_COUNT 24000u
#define BOW_GRASS_TARGET 85000u
#define BOW_WILDFLOWER_TARGET 5000u
#define BOW_REED_TARGET 2800u
#define BOW_MAX_BURSTS 32u
#define BOW_BURST_PARTS 256u
#define BOW_ARROW_STRIDE (BOW_MAX_ARROWS * (uint32_t)sizeof(BowArrow))
#define BOW_BURST_STRIDE (BOW_MAX_BURSTS * 32u)
#define BOW_FLOW_BYTES (HORDE_FLOW_DIM * HORDE_FLOW_DIM * 2u)
#define BOW_CLUSTER_BYTES (VFX_CLUSTER_COUNT * 8u)
#define BOW_CAP_W 1920u
#define BOW_CAP_H 1080u
#define BOW_DBG_VIEW_COUNT 11u
#define BOW_DBG_CYCLE_COUNT 9u
#define BOW_FC_DEBUG_VIEW 10u
/* Exact normalized golden-hour sun direction from bow_core/src/world.blood. */
#define BOW_SUN_X 0.3596226f
#define BOW_SUN_Y 0.2497379f
#define BOW_SUN_Z (-0.8990565f)
#define BOW_POND_X (-11.0f)
#define BOW_POND_Z (-6.0f)

typedef struct { float px, py, pz, nx, ny, nz, path, pad; } TerrainVert;
typedef struct { float px, py, pz, nx, ny, nz, u, v; uint32_t mat; float sway; } MeshVert;
typedef struct { float x, y, z, yaw, height, width, lean, tint; } GrassInst;
typedef struct { float x, z, bed_y, pad; } WaterVert;
typedef struct { float inv_x, inv_y, weight; uint32_t is_first; } BloomParams;
typedef struct { float x, y, z, t0, nx, ny, nz; uint32_t kind_seed; } BowBurst;

/* Matches shaders/post_gtao_vol.metal PostAoVolUniforms (256 B, 16 B-aligned). */
typedef struct __attribute__((aligned(16))) PostAoVolUniforms {
    float    inv_view_proj[16];       /*   0.. 63 */
    float    light_view_proj[16];     /*  64..127 */
    float    cam_pos_time[4];         /* 128..143 */
    float    sun_dir_water_y[4];      /* 144..159 */
    float    sun_color_intensity[4];  /* 160..175 */
    float    proj_params[4];          /* 176..191 */
    float    gtao_params[4];          /* 192..207 */
    float    gtao_fade[4];            /* 208..223 */
    float    vol_params[4];           /* 224..239 */
    uint32_t frame_flags[4];          /* 240..255 */
} PostAoVolUniforms;

_Static_assert(sizeof(TerrainVert) == 32, "TerrainVert");
_Static_assert(sizeof(MeshVert) == 40, "MeshVert");
_Static_assert(sizeof(GrassInst) == 32, "GrassInst");
_Static_assert(sizeof(WaterVert) == 16, "WaterVert");
_Static_assert(sizeof(BloomParams) == 16, "BloomParams");
_Static_assert(sizeof(BowBurst) == 32, "BowBurst");
_Static_assert(sizeof(PostAoVolUniforms) == 256 && _Alignof(PostAoVolUniforms) == 16, "PostAoVolUniforms");
_Static_assert(sizeof(BowFrame) <= BOW_FRAME_STRIDE && (BOW_FRAME_STRIDE % 256u) == 0u, "BowFrame stride");

/* ---- Exact C23 mirrors of shaders/weather_beams.metal structs ---- */
#define BOW_ORB_STRIDE ((uint32_t)(BOW_MAX_ORBS * sizeof(BowOrb)))
#define BOW_WEATHER_MOTE_COUNT 16384u
#define BOW_ALLY_VOLLEY_COUNT 384u
#define BOW_RUIN_KIND_COUNT 24u
#define BOW_RUIN_MAX_INST 256u

static NSString *const kRuinFiles[BOW_RUIN_KIND_COUNT] = {
    @"assets/props_ruins/fourth_ring.pjson",
    @"assets/props_ruins/watcher_statue.pjson",
    @"assets/props_ruins/ruin_arch_broken.pjson",
    @"assets/props_ruins/ancient_brazier.pjson",
    @"assets/props_ruins/fallen_colossus_skull.pjson",
    @"assets/props_ruins/watcher_banner.pjson",
    @"assets/props_ruins/stone_lantern.pjson",
    @"assets/props_ruins/rift_obelisk.pjson",
    @"assets/props_ruins/golden_waygate.pjson",
    @"assets/props_ruins/watcher_cairn.pjson",
    @"assets/props_ruins/obsidian_spire_cluster.pjson",
    @"assets/props_ruins/ancient_sundial.pjson",
    @"assets/props_ruins/dawn_ballista.pjson",
    @"assets/props_ruins/fallen_orrery_gear.pjson",
    @"assets/props_ruins/watcher_bell_frame.pjson",
    @"assets/props_ruins/magma_fissure_vent.pjson",
    @"assets/props_ruins/titan_sun_arrow.pjson",
    @"assets/props_ruins/rift_ribcage_arch.pjson",
    @"assets/props_ruins/ruined_colonnade.pjson",
    @"assets/props_ruins/sun_altar_dais.pjson",
    @"assets/props_ruins/oathwood_bow_shrine.pjson",
    @"assets/props_ruins/dawn_war_tent.pjson",
    @"assets/props_ruins/ancient_bridge_pylon.pjson",
    @"assets/props_ruins/eclipse_monolith_gate.pjson",
};
#define BOW_MAX_SCRIPT_KEYS 256u

enum {
    WB_BEAM_FLAG_HIDE_RELICS   = 1u << 0,
    WB_BEAM_FLAG_HIDE_PILLARS  = 1u << 1,
    WB_BEAM_FLAG_ECLIPSE_LOCK  = 1u << 2,

    WB_WIND_FLAG_CONTINUOUS    = 1u << 0,

    WB_VOLLEY_FLAG_CENTER_OUT  = 1u << 0,
    WB_VOLLEY_FLAG_SINGLE_SHOT = 1u << 1,

    WB_PROP_KIND_SHRINE        = 0u,
    WB_PROP_KIND_MONOLITH      = 1u,
    WB_PROP_KIND_PYLON         = 2u,

    WB_PROP_FLAG_COLLECTED     = 1u << 0,
    WB_PROP_FLAG_ACTIVE        = 1u << 1,
    WB_PROP_FLAG_BROKEN        = 1u << 2,

    WB_SEAL_FLAG_FORCE_VISIBLE = 1u << 0,
    WB_SEAL_FLAG_DEAD          = 1u << 1,
};

enum {
    RUIN_FOURTH_RING            = 0u,
    RUIN_WATCHER_STATUE         = 1u,
    RUIN_ARCH_BROKEN            = 2u,
    RUIN_ANCIENT_BRAZIER        = 3u,
    RUIN_FALLEN_COLOSSUS_SKULL  = 4u,
    RUIN_WATCHER_BANNER         = 5u,
    RUIN_STONE_LANTERN          = 6u,
    RUIN_RIFT_OBELISK           = 7u,
    RUIN_GOLDEN_WAYGATE         = 8u,
    RUIN_WATCHER_CAIRN          = 9u,
    RUIN_OBSIDIAN_SPIRE_CLUSTER = 10u,
    RUIN_ANCIENT_SUNDIAL        = 11u,
    RUIN_DAWN_BALLISTA          = 12u,
    RUIN_FALLEN_ORRERY_GEAR     = 13u,
    RUIN_WATCHER_BELL_FRAME     = 14u,
    RUIN_MAGMA_FISSURE_VENT     = 15u,
    RUIN_TITAN_SUN_ARROW        = 16u,
    RUIN_RIFT_RIBCAGE_ARCH      = 17u,
    RUIN_RUINED_COLONNADE       = 18u,
    RUIN_SUN_ALTAR_DAIS         = 19u,
    RUIN_OATHWOOD_BOW_SHRINE    = 20u,
    RUIN_DAWN_WAR_TENT          = 21u,
    RUIN_ANCIENT_BRIDGE_PYLON   = 22u,
    RUIN_ECLIPSE_MONOLITH_GATE  = 23u,
};

typedef struct WbBeamParams {
    float    intensity, wind_flare, orrery_cy, eclipse_lock;
    uint32_t flare_shrine_idx, beam_segs, flags, pad0;
} WbBeamParams;

typedef struct WbWindGuideParams {
    float    origin_x, origin_y, origin_z, intensity;
    float    target_x, target_y, target_z, age;
    float    duration, speed;
    uint32_t ribbon_segs, flags_seed;
} WbWindGuideParams;

typedef struct WbVolleyParams {
    float    src_x, src_y, src_z, src_half_w;
    float    dst_x, dst_y, dst_z, dst_half_w;
    float    src_depth, dst_depth, apex_min, apex_max;
    float    salvo_period, flight_s, intensity, tail_len;
    uint32_t salvo_count, arrows_per_salvo, seed, flags;
} WbVolleyParams;

typedef struct WbHeroPropVert {
    float    px, py, pz, u;
    float    nx, ny, nz, v;
    float    ao;
    uint32_t color_rgba8;
    uint32_t meta;
    uint32_t pad0;
} WbHeroPropVert;

typedef struct WbHeroPropInst {
    float    px, py, pz, scale;
    float    yaw, purity, pulse, pivot_y;
    uint32_t kind, flags, seed, pad0;
} WbHeroPropInst;

typedef struct WbWeatherParams {
    float    intensity, mote_scale, box_scale;
    uint32_t flags;
} WbWeatherParams;

typedef struct WbSealNode {
    float    px, py, pz, radius;
    float    hp_frac, hit_flash, shroud;
    uint32_t flags;
} WbSealNode;

_Static_assert(sizeof(WbBeamParams)      == 32 && _Alignof(WbBeamParams)      == 4, "WbBeamParams");
_Static_assert(sizeof(WbWindGuideParams) == 48 && _Alignof(WbWindGuideParams) == 4, "WbWindGuideParams");
_Static_assert(sizeof(WbVolleyParams)    == 80 && _Alignof(WbVolleyParams)    == 4, "WbVolleyParams");
_Static_assert(sizeof(WbHeroPropVert)    == 48 && _Alignof(WbHeroPropVert)    == 4, "WbHeroPropVert");
_Static_assert(sizeof(WbHeroPropInst)    == 48 && _Alignof(WbHeroPropInst)    == 4, "WbHeroPropInst");
_Static_assert(sizeof(WbWeatherParams)   == 16 && _Alignof(WbWeatherParams)   == 4, "WbWeatherParams");
_Static_assert(sizeof(WbSealNode)        == 32 && _Alignof(WbSealNode)        == 4, "WbSealNode");
_Static_assert((BOW_ORB_STRIDE % 256u) == 0u, "BOW_ORB_STRIDE align");

typedef struct BowScriptKey {
    double   t;
    BOOL     has_cam, has_fov, has_mood, has_horde, has_allies, has_intensity;
    BOOL     has_hide_bow, has_hide_hud, cut, fired;
    float    cam[5]; /* x, y, z, yaw_deg, pitch_deg */
    float    fov_deg;
    int32_t  mood;
    uint32_t horde;
    uint32_t allies;
    float    intensity;
    BOOL     hide_bow;
    BOOL     hide_hud;
    char     action[32];
} BowScriptKey;

static inline float clampf_bow(float v, float lo, float hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

static inline float lerpf_bow(float a, float b, float t) {
    return a + (b - a) * t;
}

static void mat4_mul_col(const float a[16], const float b[16], float out[16]) {
    float r[16];
    for (int c = 0; c < 4; c++) {
        for (int row = 0; row < 4; row++) {
            r[c * 4 + row] =
                a[0 * 4 + row] * b[c * 4 + 0] +
                a[1 * 4 + row] * b[c * 4 + 1] +
                a[2 * 4 + row] * b[c * 4 + 2] +
                a[3 * 4 + row] * b[c * 4 + 3];
        }
    }
    memcpy(out, r, sizeof(r));
}

static BOOL mat4_inv_col(const float m[16], float out[16]) {
    double inv[16];
    inv[0]  =  m[5]*m[10]*m[15] - m[5]*m[11]*m[14] - m[9]*m[6]*m[15] + m[9]*m[7]*m[14] + m[13]*m[6]*m[11] - m[13]*m[7]*m[10];
    inv[4]  = -m[4]*m[10]*m[15] + m[4]*m[11]*m[14] + m[8]*m[6]*m[15] - m[8]*m[7]*m[14] - m[12]*m[6]*m[11] + m[12]*m[7]*m[10];
    inv[8]  =  m[4]*m[9]*m[15]  - m[4]*m[11]*m[13] - m[8]*m[5]*m[15] + m[8]*m[7]*m[13] + m[12]*m[5]*m[11] - m[12]*m[7]*m[9];
    inv[12] = -m[4]*m[9]*m[14]  + m[4]*m[10]*m[13] + m[8]*m[5]*m[14] - m[8]*m[6]*m[13] - m[12]*m[5]*m[10] + m[12]*m[6]*m[9];
    inv[1]  = -m[1]*m[10]*m[15] + m[1]*m[11]*m[14] + m[9]*m[2]*m[15] - m[9]*m[3]*m[14] - m[13]*m[2]*m[11] + m[13]*m[3]*m[10];
    inv[5]  =  m[0]*m[10]*m[15] - m[0]*m[11]*m[14] - m[8]*m[2]*m[15] + m[8]*m[3]*m[14] + m[12]*m[2]*m[11] - m[12]*m[3]*m[10];
    inv[9]  = -m[0]*m[9]*m[15]  + m[0]*m[11]*m[13] + m[8]*m[1]*m[15] - m[8]*m[3]*m[13] - m[12]*m[1]*m[11] + m[12]*m[3]*m[9];
    inv[13] =  m[0]*m[9]*m[14]  - m[0]*m[10]*m[13] - m[8]*m[1]*m[14] + m[8]*m[2]*m[13] + m[12]*m[1]*m[10] - m[12]*m[2]*m[9];
    inv[2]  =  m[1]*m[6]*m[15]  - m[1]*m[7]*m[14]  - m[5]*m[2]*m[15] + m[5]*m[3]*m[14] + m[13]*m[2]*m[7]  - m[13]*m[3]*m[6];
    inv[6]  = -m[0]*m[6]*m[15]  + m[0]*m[7]*m[14]  + m[4]*m[2]*m[15] - m[4]*m[3]*m[14] - m[12]*m[2]*m[7]  + m[12]*m[3]*m[6];
    inv[10] =  m[0]*m[5]*m[15]  - m[0]*m[7]*m[13]  - m[4]*m[1]*m[15] + m[4]*m[3]*m[13] + m[12]*m[1]*m[7]  - m[12]*m[3]*m[5];
    inv[14] = -m[0]*m[5]*m[14]  + m[0]*m[6]*m[13]  + m[4]*m[1]*m[14] - m[4]*m[2]*m[13] - m[12]*m[1]*m[6]  + m[12]*m[2]*m[5];
    inv[3]  = -m[1]*m[6]*m[11]  + m[1]*m[7]*m[10]  + m[5]*m[2]*m[11] - m[5]*m[3]*m[10] - m[9]*m[2]*m[7]   + m[9]*m[3]*m[6];
    inv[7]  =  m[0]*m[6]*m[11]  - m[0]*m[7]*m[10]  - m[4]*m[2]*m[11] + m[4]*m[3]*m[10] + m[8]*m[2]*m[7]   - m[8]*m[3]*m[6];
    inv[11] = -m[0]*m[5]*m[11]  + m[0]*m[7]*m[9]   + m[4]*m[1]*m[11] - m[4]*m[3]*m[9]  - m[8]*m[1]*m[7]   + m[8]*m[3]*m[5];
    inv[15] =  m[0]*m[5]*m[10]  - m[0]*m[6]*m[9]   - m[4]*m[1]*m[10] + m[4]*m[2]*m[9]  + m[8]*m[1]*m[6]   - m[8]*m[2]*m[5];
    double det = m[0]*inv[0] + m[1]*inv[4] + m[2]*inv[8] + m[3]*inv[12];
    if (fabs(det) < 1e-12) return NO;
    double invDet = 1.0 / det;
    for (int i = 0; i < 16; i++) out[i] = (float)(inv[i] * invDet);
    return YES;
}

static NSString *shell_quote_path(NSString *s) {
    NSString *esc = [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
    return [NSString stringWithFormat:@"'%@'", esc];
}

static NSString *find_asset_file(NSString *relPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *exeDir = [[[NSProcessInfo processInfo].arguments.firstObject stringByResolvingSymlinksInPath]
                        stringByDeletingLastPathComponent];
    NSMutableArray<NSString *> *cands = [NSMutableArray arrayWithCapacity:6];
    [cands addObject:relPath];
    [cands addObject:[@"bow" stringByAppendingPathComponent:relPath]];
    [cands addObject:[@".." stringByAppendingPathComponent:relPath]];
    if (exeDir.length > 0u) {
        [cands addObject:[exeDir stringByAppendingPathComponent:relPath]];
        [cands addObject:[[exeDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:relPath]];
    }
    NSString *bundleRes = [[NSBundle mainBundle] resourcePath];
    if (bundleRes.length > 0u) [cands addObject:[bundleRes stringByAppendingPathComponent:relPath]];
    for (NSString *c in cands) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    return nil;
}

static BOOL load_ruin_pjson(NSString *path, WbHeroPropVert **outV, uint32_t *outNV, uint32_t **outI, uint32_t *outNI) {
    if (!path) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length == 0u) return NO;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *root = (NSDictionary *)obj;
    NSArray *pos  = [root[@"positions"] isKindOfClass:[NSArray class]] ? root[@"positions"] : nil;
    NSArray *nrm  = [root[@"normals"]   isKindOfClass:[NSArray class]] ? root[@"normals"]   : nil;
    NSArray *uvs  = [root[@"uvs"]       isKindOfClass:[NSArray class]] ? root[@"uvs"]       : nil;
    NSArray *aos  = [root[@"ao"]        isKindOfClass:[NSArray class]] ? root[@"ao"]        : nil;
    NSArray *cols = [root[@"colors"]    isKindOfClass:[NSArray class]] ? root[@"colors"]    : nil;
    NSArray *meta = [root[@"meta"]      isKindOfClass:[NSArray class]] ? root[@"meta"]      : nil;
    NSArray *idxs = [root[@"indices"]   isKindOfClass:[NSArray class]] ? root[@"indices"]   : nil;
    if (!pos || !nrm || !idxs || pos.count == 0u || (pos.count % 3u) != 0u) return NO;
    NSUInteger nv = pos.count / 3u;
    if (nv > 262144u || nrm.count != nv * 3u) return NO;
    if (uvs && uvs.count != nv * 2u) return NO;
    if (aos && aos.count != nv) return NO;
    if (cols && cols.count != nv * 4u) return NO;
    if (meta && meta.count != nv * 4u) return NO;
    if (idxs.count == 0u || (idxs.count % 3u) != 0u || idxs.count > 1048576u) return NO;

    WbHeroPropVert *vb = malloc(sizeof(WbHeroPropVert) * nv);
    uint32_t *ib = malloc(sizeof(uint32_t) * idxs.count);
    if (!vb || !ib) { free(vb); free(ib); return NO; }
    for (NSUInteger i = 0u; i < nv; i++) {
        float px = [pos[i * 3u + 0u] floatValue];
        float py = [pos[i * 3u + 1u] floatValue];
        float pz = [pos[i * 3u + 2u] floatValue];
        float nx = [nrm[i * 3u + 0u] floatValue];
        float ny = [nrm[i * 3u + 1u] floatValue];
        float nz = [nrm[i * 3u + 2u] floatValue];
        float u  = uvs ? [uvs[i * 2u + 0u] floatValue] : (px * 0.5f);
        float v  = uvs ? [uvs[i * 2u + 1u] floatValue] : (py * 0.5f);
        float ao = aos ? clampf_bow([aos[i] floatValue], 0.05f, 1.0f) : 0.85f;
        if (!isfinite(px) || !isfinite(py) || !isfinite(pz) ||
            !isfinite(nx) || !isfinite(ny) || !isfinite(nz) ||
            !isfinite(u)  || !isfinite(v)  || !isfinite(ao)) {
            free(vb); free(ib); return NO;
        }
        uint8_t r = cols ? (uint8_t)clampf_bow([cols[i * 4u + 0u] floatValue], 0.0f, 255.0f) : 185u;
        uint8_t g = cols ? (uint8_t)clampf_bow([cols[i * 4u + 1u] floatValue], 0.0f, 255.0f) : 176u;
        uint8_t b = cols ? (uint8_t)clampf_bow([cols[i * 4u + 2u] floatValue], 0.0f, 255.0f) : 160u;
        uint8_t rough = cols ? (uint8_t)clampf_bow([cols[i * 4u + 3u] floatValue], 0.0f, 255.0f) : 200u;
        uint32_t mat_id = meta ? ([meta[i * 4u + 0u] unsignedIntValue] & 0xFFu) : 0u;
        uint32_t em_u8  = meta ? (uint32_t)clampf_bow([meta[i * 4u + 2u] floatValue], 0.0f, 255.0f) : 0u;
        /* Art-direction guard: strip any stray bright blue/cyan tint on non-glow ruin verts. */
        if (mat_id != 3u && b > 110u && (float)b > (float)r * 1.35f && (float)b > (float)g * 1.10f) {
            uint8_t avg = (uint8_t)(((uint32_t)r + (uint32_t)g + (uint32_t)b) / 3u);
            r = avg; g = (uint8_t)((uint32_t)avg * 92u / 100u); b = (uint8_t)((uint32_t)avg * 80u / 100u);
        }
        /* Keep part_id = 0 so static environmental ruins never bob/spin. */
        vb[i] = (WbHeroPropVert){
            .px = px, .py = py, .pz = pz, .u = u,
            .nx = nx, .ny = ny, .nz = nz, .v = v,
            .ao = ao,
            .color_rgba8 = (uint32_t)r | ((uint32_t)g << 8u) | ((uint32_t)b << 16u) | ((uint32_t)rough << 24u),
            .meta = mat_id | (em_u8 << 16u),
            .pad0 = 0u,
        };
    }
    for (NSUInteger i = 0u; i < idxs.count; i++) {
        NSInteger iv = [idxs[i] integerValue];
        if (iv < 0 || (NSUInteger)iv >= nv) { free(vb); free(ib); return NO; }
        ib[i] = (uint32_t)iv;
    }
    *outV = vb; *outNV = (uint32_t)nv;
    *outI = ib; *outNI = (uint32_t)idxs.count;
    return YES;
}

static int cmp_script_key(const void *a, const void *b) {
    const BowScriptKey *ka = (const BowScriptKey *)a;
    const BowScriptKey *kb = (const BowScriptKey *)b;
    return (ka->t > kb->t) - (ka->t < kb->t);
}

static void push_demo_sfx(BowAudioEvent *evts, uint32_t max_evts, uint32_t *n,
                          uint32_t cue, float gain, float pitch, float param,
                          uint32_t bus, uint32_t prio, uint32_t flags) {
    if (*n >= max_evts) return;
    evts[(*n)++] = (BowAudioEvent){
        .px = 0.0f, .py = 2.0f, .pz = -8.0f, .gain = gain,
        .pitch = pitch, .param = param,
        .cue_id = cue,
        .meta = bow_audio_pack_event_meta(bus, prio, flags | BOW_AE_FLAG_2D, cue),
    };
}

static void dump_wav_step_cb(uint32_t step_idx, double t,
                             BowAudioFrame *out_f, BowAudioEvent *out_e,
                             uint32_t max_e, uint32_t *out_n, void *ud) {
    (void)ud;
    memset(out_f, 0, sizeof(*out_f));
    *out_n = 0u;
    float prog = clampf_bow((float)(t / 20.0), 0.0f, 1.0f);
    uint32_t mood = BOW_MOOD_GOLDEN_HOUR;
    uint32_t boss = BOSS_PHASE_IDLE;
    uint32_t shrines = 0u;
    float intensity = 0.08f;
    uint32_t horde = 0u, allies = 0u;
    if (t < 4.0) {
        mood = BOW_MOOD_GOLDEN_HOUR; intensity = 0.08f + 0.14f * (float)(t / 4.0);
    } else if (t < 8.0) {
        mood = BOW_MOOD_AMBER_DUSK; intensity = 0.25f + 0.30f * (float)((t - 4.0) / 4.0);
        horde = 2500u; shrines = 1u;
    } else if (t < 12.0) {
        mood = BOW_MOOD_STORM_TWILIGHT; intensity = 0.58f + 0.24f * (float)((t - 8.0) / 4.0);
        horde = 12000u; allies = 3000u; shrines = 3u;
    } else if (t < 16.0) {
        mood = BOW_MOOD_BLOOD_ECLIPSE; intensity = 0.85f + 0.15f * (float)((t - 12.0) / 4.0);
        horde = 20000u; allies = 4000u; shrines = 4u; boss = BOSS_PHASE_P2_SEALS;
    } else {
        mood = BOW_MOOD_RADIANT_DAWN; intensity = clampf_bow(0.75f - 0.50f * (float)((t - 16.0) / 4.0), 0.15f, 0.75f);
        horde = 0u; allies = 4000u; shrines = 4u; boss = BOSS_PHASE_DAWN;
    }
    out_f->listener_y = 6.0f;
    out_f->listener_z = 24.0f;
    out_f->draw = (t >= 1.5 && t < 2.3) ? (float)((t - 1.5) / 0.8) : 0.0f;
    out_f->speed = (t >= 2.5 && t < 15.0) ? 5.5f : 1.0f;
    out_f->altitude = 2.0f;
    out_f->combat_intensity = intensity;
    out_f->mood_blend = prog;
    out_f->orrery_dist = 62.0f;
    out_f->wind_gust = 0.25f + 0.45f * sinf((float)t * 0.7f);
    out_f->trailer_intensity = intensity;
    out_f->horde_alive = horde;
    out_f->ally_alive = allies;
    out_f->state_bits = bow_audio_pack_state(mood, (t >= 12.0 && t < 16.0) ? 2u : 0u,
                                             shrines, 0u, ARROW_SOLAR, BOW_MODE_STORY, boss, 0u);

    if (step_idx == 30u)  push_demo_sfx(out_e, max_e, out_n, SFX_WIND_CALL, 0.8f, 1.0f, 0.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HIGH, 0u);
    if (step_idx == 132u) push_demo_sfx(out_e, max_e, out_n, SFX_PERFECT_GLINT, 0.9f, 1.0f, 0.0f, AUDIO_BUS_FEEDBACK, AUDIO_PRIO_HIGH, 0u);
    if (step_idx == 138u) push_demo_sfx(out_e, max_e, out_n, SFX_BOW_LOOSE, 0.95f, 1.0f, 1.0f, AUDIO_BUS_FOLEY, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 180u) push_demo_sfx(out_e, max_e, out_n, SFX_ARROW_SOLAR, 0.95f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 270u) push_demo_sfx(out_e, max_e, out_n, SFX_SHRINE_PURIFY, 0.95f, 1.0f, 0.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 360u) push_demo_sfx(out_e, max_e, out_n, SFX_ARROW_VORTEX, 0.9f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HIGH, 0u);
    if (step_idx == 420u) push_demo_sfx(out_e, max_e, out_n, SFX_HORDE_SHATTER, 0.85f, 1.0f, 24.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HIGH, 0u);
    if (step_idx == 490u) push_demo_sfx(out_e, max_e, out_n, SFX_DAWN_HORN, 1.0f, 1.0f, 0.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 560u) push_demo_sfx(out_e, max_e, out_n, SFX_ARROW_STORM, 0.95f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 640u) push_demo_sfx(out_e, max_e, out_n, SFX_BEHEMOTH_ROAR, 0.9f, 0.95f, 0.0f, AUDIO_BUS_CREATURES, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 720u) push_demo_sfx(out_e, max_e, out_n, SFX_BOSS_PHASE, 1.0f, 1.0f, 2.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, BOW_AE_FLAG_VACUUM_DIP);
    if (step_idx == 810u) push_demo_sfx(out_e, max_e, out_n, SFX_ORRERY_HIT, 1.0f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, BOW_AE_FLAG_VACUUM_DIP);
    if (step_idx == 900u) push_demo_sfx(out_e, max_e, out_n, SFX_SUPERNOVA, 1.0f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, 0u);
    if (step_idx == 960u) push_demo_sfx(out_e, max_e, out_n, SFX_SUNSTRING_SNAP, 1.0f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, BOW_AE_FLAG_VACUUM_DIP);
    if (step_idx == 1020u) push_demo_sfx(out_e, max_e, out_n, SFX_DAWN_HORN, 0.85f, 1.0f, 1.0f, AUDIO_BUS_SFX, AUDIO_PRIO_HERO, 0u);
}

static BOOL is_menu_mode(uint32_t mode) {
    return mode == BOW_MODE_TITLE || mode == BOW_MODE_PAUSED ||
           mode == BOW_MODE_VICTORY || mode == BOW_MODE_DEFEAT;
}

static int cmp_float(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

static void build_ground_light_vp(float sun_x, float sun_y, float sun_z,
                                  float focus_x, float focus_y, float focus_z,
                                  float half_ext, float out[16]) {
    float fx = -sun_x, fy = -sun_y, fz = -sun_z;
    float fl = sqrtf(fx * fx + fy * fy + fz * fz);
    if (fl > 1e-6f) { float inv = 1.0f / fl; fx *= inv; fy *= inv; fz *= inv; }
    else { fx = 0.0f; fy = -1.0f; fz = 0.0f; }

    /* s = normalize(cross(f, (0, 1, 0))) = normalize((-fz, 0, fx)) */
    float sx = -fz, sy = 0.0f, sz = fx;
    float sl = sqrtf(sx * sx + sz * sz);
    if (sl > 1e-6f) { float inv = 1.0f / sl; sx *= inv; sz *= inv; }
    else { sx = 1.0f; sy = 0.0f; sz = 0.0f; }

    /* u = cross(s, f) */
    float ux = sy * fz - sz * fy;
    float uy = sz * fx - sx * fz;
    float uz = sx * fy - sy * fx;

    /* Snap focus X/Y in light space to shadow texel grid to prevent shimmer. */
    float lx = sx * focus_x + sy * focus_y + sz * focus_z;
    float ly = ux * focus_x + uy * focus_y + uz * focus_z;
    float lz = -(fx * focus_x + fy * focus_y + fz * focus_z);
    float texel = (half_ext * 2.0f) / (float)BOW_SHADOW_RES;
    float slx = floorf(lx / texel + 0.5f) * texel;
    float sly = floorf(ly / texel + 0.5f) * texel;

    float wx = sx * slx + ux * sly - fx * lz;
    float wy = sy * slx + uy * sly - fy * lz;
    float wz = sz * slx + uz * sly - fz * lz;

    const float back = 180.0f, zn = 1.0f, zf = 360.0f;
    float ex = wx - fx * back, ey = wy - fy * back, ez = wz - fz * back;
    float tx = -(sx * ex + sy * ey + sz * ez);
    float ty = -(ux * ex + uy * ey + uz * ez);
    float tz =  (fx * ex + fy * ey + fz * ez);

    float ox = 1.0f / half_ext;
    float oy = 1.0f / half_ext;
    float oz = 1.0f / (zn - zf);
    float ow = zn * oz;

    out[0]  = sx * ox; out[1]  = ux * oy; out[2]  = -fx * oz; out[3]  = 0.0f;
    out[4]  = sy * ox; out[5]  = uy * oy; out[6]  = -fy * oz; out[7]  = 0.0f;
    out[8]  = sz * ox; out[9]  = uz * oy; out[10] = -fz * oz; out[11] = 0.0f;
    out[12] = tx * ox; out[13] = ty * oy; out[14] = tz * oz + ow; out[15] = 1.0f;
}

static float wrap_angle_rad(float a) {
    while (a > BOW_PI)  a -= BOW_TAU;
    while (a < -BOW_PI) a += BOW_TAU;
    return a;
}

/* Gribb-Hartmann inward-pointing normalized frustum planes for column-major
 * Metal clip matrices (x,y in [-w, w], z in [0, w]; inside <=> dot(n,p)+d >= 0). */
static void extract_frustum_planes(const float m[16], float out[24]) {
    const float r0[4] = { m[0], m[4], m[8],  m[12] };
    const float r1[4] = { m[1], m[5], m[9],  m[13] };
    const float r2[4] = { m[2], m[6], m[10], m[14] };
    const float r3[4] = { m[3], m[7], m[11], m[15] };
    float p[6][4] = {
        { r3[0] + r0[0], r3[1] + r0[1], r3[2] + r0[2], r3[3] + r0[3] }, /* left   */
        { r3[0] - r0[0], r3[1] - r0[1], r3[2] - r0[2], r3[3] - r0[3] }, /* right  */
        { r3[0] + r1[0], r3[1] + r1[1], r3[2] + r1[2], r3[3] + r1[3] }, /* bottom */
        { r3[0] - r1[0], r3[1] - r1[1], r3[2] - r1[2], r3[3] - r1[3] }, /* top    */
        { r2[0],         r2[1],         r2[2],         r2[3]         }, /* near   */
        { r3[0] - r2[0], r3[1] - r2[1], r3[2] - r2[2], r3[3] - r2[3] }, /* far    */
    };
    for (int i = 0; i < 6; i++) {
        float len = sqrtf(p[i][0] * p[i][0] + p[i][1] * p[i][1] + p[i][2] * p[i][2]);
        float inv = len > 1e-8f ? (1.0f / len) : 0.0f;
        out[i * 4 + 0] = p[i][0] * inv;
        out[i * 4 + 1] = p[i][1] * inv;
        out[i * 4 + 2] = p[i][2] * inv;
        out[i * 4 + 3] = p[i][3] * inv;
    }
}

static BOOL parse_horde_token(const char *s, size_t len, uint32_t *out) {
    while (len > 0 && (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r')) { s++; len--; }
    while (len > 0 && (s[len - 1] == ' ' || s[len - 1] == '\t' || s[len - 1] == '\n' || s[len - 1] == '\r')) len--;
    if (len == 0) return NO;
    uint64_t mult = 1u;
    if (s[len - 1] == 'k' || s[len - 1] == 'K') {
        if (len < 2) return NO;
        mult = 1000u;
        len--;
    }
    uint64_t acc = 0u;
    for (size_t i = 0; i < len; i++) {
        if (s[i] < '0' || s[i] > '9') return NO;
        acc = acc * 10u + (uint64_t)(s[i] - '0');
        if (acc > 0xFFFFFFFFu) return NO;
    }
    uint64_t tot = acc * mult;
    if (tot > 0xFFFFFFFFu) return NO;
    *out = (uint32_t)tot;
    return YES;
}

static const char *arrow_kind_label(uint32_t kind) {
    switch (kind) {
        case 0u: return "[1:Starlight]";
        case 1u: return "[2:Solar]";
        case 2u: return "[3:Vortex]";
        case 3u: return "[4:Gale]";
        case 4u: return "[5:Storm]";
        case 5u: return "[6:Rime]";
        default: return "[1:Starlight]";
    }
}

static const char *debug_view_label(uint32_t dv) {
    switch (dv) {
        case 0u:  return "Off";
        case 1u:  return "Albedo";
        case 2u:  return "Normal";
        case 3u:  return "Roughness";
        case 4u:  return "AO";
        case 5u:  return "Shadow";
        case 6u:  return "Lighting";
        case 7u:  return "LOD";
        case 8u:  return "Clusters";
        case 9u:  return "Metallic";
        case 10u: return "Height";
        default:  return "Off";
    }
}

static BOOL point_in_platform(float x, float z, const BowPlatform *plats, uint32_t count, float pad) {
    for (uint32_t pi = 0u; pi < count; pi++) {
        const BowPlatform *pl = &plats[pi];
        if (pl->kind == PLAT_TOWER || pl->kind == PLAT_STEP) {
            if (fabsf(x - pl->cx) <= pl->hx + pad && fabsf(z - pl->cz) <= pl->hz + pad) {
                return YES;
            }
        } else if (pl->kind == PLAT_JUMPPAD) {
            float pr = fmaxf(pl->hx, pl->hz) * 1.12f + fmaxf(pad - 0.15f, 0.15f);
            float dx = x - pl->cx, dz = z - pl->cz;
            if (dx * dx + dz * dz <= pr * pr) {
                return YES;
            }
        }
    }
    return NO;
}

static inline void draw_wv5_slice(id<MTLRenderCommandEncoder> enc,
                                  id<MTLBuffer> ib,
                                  WorldMeshSliceV5 sl,
                                  id<MTLBuffer> instBuf,
                                  uint32_t instCount) {
    if (sl.indexCount == 0u || instCount == 0u || !instBuf) return;
    [enc setVertexBuffer:instBuf offset:0 atIndex:2];
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                    indexCount:sl.indexCount
                     indexType:MTLIndexTypeUInt32
                   indexBuffer:ib
             indexBufferOffset:(NSUInteger)sl.indexOffset * sizeof(uint32_t)
                 instanceCount:instCount
                    baseVertex:(NSInteger)sl.baseVertex
                  baseInstance:0];
}

static uint32_t rng_u32(uint32_t *s) {
    *s = (*s) * 1664525u + 1013904223u;
    uint32_t x = *s;
    x = ((x >> 16u) ^ x) * 0x45d9f3bu;
    x = ((x >> 16u) ^ x) * 0x45d9f3bu;
    return (x >> 16u) ^ x;
}
static float rng_f32(uint32_t *s) {
    return (float)(rng_u32(s) & 0x00FFFFFFu) / 16777215.0f;
}

// ---- Tiny Procedural Mesh Builder (CCW front faces, RH +Y up) ----

typedef struct { float x, y, z; } V3;
static inline V3 v3(float x, float y, float z) { return (V3){x, y, z}; }
static inline V3 v3_add(V3 a, V3 b) { return v3(a.x + b.x, a.y + b.y, a.z + b.z); }
static inline V3 v3_sub(V3 a, V3 b) { return v3(a.x - b.x, a.y - b.y, a.z - b.z); }
static inline V3 v3_mul(V3 a, float s) { return v3(a.x * s, a.y * s, a.z * s); }
static inline float v3_dot(V3 a, V3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline V3 v3_cross(V3 a, V3 b) {
    return v3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}
static inline V3 v3_norm(V3 a) {
    float l = sqrtf(v3_dot(a, a));
    return l > 1e-6f ? v3_mul(a, 1.0f / l) : v3(0.0f, 1.0f, 0.0f);
}

typedef struct {
    MeshVert *v;
    uint32_t len, cap;
} MeshBuf;

static void mb_push(MeshBuf *m, V3 p, V3 n, float u, float v, uint32_t mat, float sway) {
    if (m->len == m->cap) {
        uint32_t nc = m->cap ? m->cap * 2u : 256u;
        MeshVert *nv = realloc(m->v, sizeof(MeshVert) * (size_t)nc);
        if (!nv) return;
        m->v = nv; m->cap = nc;
    }
    m->v[m->len++] = (MeshVert){ p.x, p.y, p.z, n.x, n.y, n.z, u, v, mat, sway };
}

static void mb_tri_flat(MeshBuf *m, V3 a, V3 b, V3 c, float ua, float va, float ub, float vb, float uc, float vc, uint32_t mat, float sa, float sb, float sc) {
    V3 n = v3_norm(v3_cross(v3_sub(b, a), v3_sub(c, a)));
    mb_push(m, a, n, ua, va, mat, sa);
    mb_push(m, b, n, ub, vb, mat, sb);
    mb_push(m, c, n, uc, vc, mat, sc);
}

static void mb_quad_flat(MeshBuf *m, V3 a, V3 b, V3 c, V3 d, uint32_t mat, float sway) {
    mb_tri_flat(m, a, b, c, 0, 0, 1, 0, 1, 1, mat, sway, sway, sway);
    mb_tri_flat(m, a, c, d, 0, 0, 1, 1, 0, 1, mat, sway, sway, sway);
}

static void mb_tube_seg(MeshBuf *m, V3 a, V3 b, float ra, float rb, int segs, uint32_t mat, float va, float vb) {
    V3 axis = v3_sub(b, a);
    V3 t = v3_norm(axis);
    V3 ref = fabsf(t.y) < 0.9f ? v3(0, 1, 0) : v3(1, 0, 0);
    V3 u = v3_norm(v3_cross(t, ref));
    V3 w = v3_cross(t, u);
    for (int i = 0; i < segs; i++) {
        float ang0 = BOW_TAU * (float)i / (float)segs;
        float ang1 = BOW_TAU * (float)(i + 1) / (float)segs;
        V3 d0 = v3_add(v3_mul(u, cosf(ang0)), v3_mul(w, sinf(ang0)));
        V3 d1 = v3_add(v3_mul(u, cosf(ang1)), v3_mul(w, sinf(ang1)));
        V3 p0 = v3_add(a, v3_mul(d0, ra));
        V3 p1 = v3_add(a, v3_mul(d1, ra));
        V3 q0 = v3_add(b, v3_mul(d0, rb));
        V3 q1 = v3_add(b, v3_mul(d1, rb));
        float u0 = (float)i / (float)segs, u1 = (float)(i + 1) / (float)segs;
        // cross(p1 - p0, q0 - p0) = cross(w, t) = +u (outward!)
        if (rb > 1e-4f) {
            mb_push(m, p0, d0, u0, va, mat, 0.0f); mb_push(m, p1, d1, u1, va, mat, 0.0f); mb_push(m, q1, d1, u1, vb, mat, 0.0f);
            mb_push(m, p0, d0, u0, va, mat, 0.0f); mb_push(m, q1, d1, u1, vb, mat, 0.0f); mb_push(m, q0, d0, u0, vb, mat, 0.0f);
        } else {
            V3 nt = v3_norm(v3_add(v3_add(d0, d1), v3_mul(t, 0.8f)));
            mb_push(m, p0, d0, u0, va, mat, 0.0f); mb_push(m, p1, d1, u1, va, mat, 0.0f); mb_push(m, b, nt, 0.5f, vb, mat, 0.0f);
        }
    }
}

static MeshBuf build_arrow_mesh(void) {
    MeshBuf m = {0};
    // World-space arrow (+Z = forward, ~0.865 m long; tip embeds 6.5 cm past contact point z=0).
    mb_tube_seg(&m, v3(0.0f, 0.0f, -0.80f), v3(0.0f, 0.0f, 0.0f), 0.0085f, 0.0080f, 7, 13u, 0.0f, 1.0f);
    mb_tube_seg(&m, v3(0.0f, 0.0f, 0.0f), v3(0.0f, 0.0f, 0.065f), 0.019f, 0.0f, 6, 15u, 0.0f, 1.0f);
    for (int k = 0; k < 3; k++) {
        float ang = (float)k * (BOW_TAU / 3.0f) + 0.35f;
        V3 dir = v3(cosf(ang), sinf(ang), 0.0f);
        V3 v0 = v3(0.0f, 0.0f, -0.785f);
        V3 v1 = v3(0.0f, 0.0f, -0.635f);
        V3 v2 = v3_add(v3(0.0f, 0.0f, -0.675f), v3_mul(dir, 0.030f));
        V3 v3p = v3_add(v3(0.0f, 0.0f, -0.770f), v3_mul(dir, 0.033f));
        mb_quad_flat(&m, v0, v1, v2, v3p, 14u, 0.0f);
    }
    return m;
}

static MeshBuf build_viewmodel_mesh(void) {
    MeshBuf m = {0};
    // 22-segment sleek wooden recurve bow in local space (grip at origin, limbs along Y, belly +Z).
    const int nseg = 22;
    const int ring = 10;
    V3 pts[23];
    float rx[23], rz[23];
    for (int i = 0; i <= nseg; i++) {
        float s = ((float)i / (float)nseg) * 2.0f - 1.0f; // -1..+1
        float as = fabsf(s);
        float y = s * 0.48f;
        // Classic recurve profile: riser slightly forward (-Z), limbs sweep back (+Z), tips flick forward.
        float z = -0.09f + 0.21f * as * as - 0.055f * powf(fmaxf(as - 0.68f, 0.0f) / 0.32f, 2.0f);
        pts[i] = v3(0.0f, y, z);
        float grip = as < 0.16f ? 1.0f : 0.0f;
        float tip_taper = (i == 0 || i == nseg) ? 0.35f : 1.0f;
        rx[i] = ((0.014f * (1.0f - 0.62f * as)) + grip * 0.004f) * tip_taper;
        rz[i] = ((0.011f * (1.0f - 0.58f * as)) + grip * 0.005f) * tip_taper;
    }
    for (int i = 0; i < nseg; i++) {
        V3 a = pts[i], b = pts[i + 1];
        V3 ta = v3_norm(v3_sub(pts[i < nseg ? i + 1 : i], pts[i > 0 ? i - 1 : i]));
        V3 tb = v3_norm(v3_sub(pts[i + 1 < nseg ? i + 2 : nseg], pts[i]));
        V3 ua = v3(1, 0, 0), wa = v3_norm(v3_cross(ua, ta));
        V3 ub = v3(1, 0, 0), wb = v3_norm(v3_cross(ub, tb));
        float smid = fabsf(((float)i + 0.5f) / (float)nseg * 2.0f - 1.0f);
        uint32_t mat = smid < 0.15f ? 11u : 10u;
        float va = (float)i / (float)nseg, vb = (float)(i + 1) / (float)nseg;
        for (int j = 0; j < ring; j++) {
            float a0 = BOW_TAU * (float)j / (float)ring;
            float a1 = BOW_TAU * (float)(j + 1) / (float)ring;
            float c0 = cosf(a0), s0 = sinf(a0), c1 = cosf(a1), s1 = sinf(a1);
            V3 p0 = v3_add(a, v3_add(v3_mul(ua, c0 * rx[i]), v3_mul(wa, s0 * rz[i])));
            V3 p1 = v3_add(a, v3_add(v3_mul(ua, c1 * rx[i]), v3_mul(wa, s1 * rz[i])));
            V3 q0 = v3_add(b, v3_add(v3_mul(ub, c0 * rx[i + 1]), v3_mul(wb, s0 * rz[i + 1])));
            V3 q1 = v3_add(b, v3_add(v3_mul(ub, c1 * rx[i + 1]), v3_mul(wb, s1 * rz[i + 1])));
            V3 na0 = v3_norm(v3_add(v3_mul(ua, c0), v3_mul(wa, s0)));
            V3 na1 = v3_norm(v3_add(v3_mul(ua, c1), v3_mul(wa, s1)));
            V3 nb0 = v3_norm(v3_add(v3_mul(ub, c0), v3_mul(wb, s0)));
            V3 nb1 = v3_norm(v3_add(v3_mul(ub, c1), v3_mul(wb, s1)));
            // Check outward winding: ua=(1,0,0), ta=(0,1,0) => wa=(0,0,1). (p0, q0, q1, p1) faces +X.
            mb_push(&m, p0, na0, (float)j / ring, va, mat, 0);
            mb_push(&m, q0, nb0, (float)j / ring, vb, mat, 0);
            mb_push(&m, q1, nb1, (float)(j + 1) / ring, vb, mat, 0);
            mb_push(&m, p0, na0, (float)j / ring, va, mat, 0);
            mb_push(&m, q1, nb1, (float)(j + 1) / ring, vb, mat, 0);
            mb_push(&m, p1, na1, (float)(j + 1) / ring, va, mat, 0);
        }
    }
    // Two-segment taut pale bowstring meeting at the exact nocking point (v.v = 0, 0.5, 1).
    V3 nock = v3(0.0f, 0.032f, pts[0].z);
    mb_tube_seg(&m, pts[0], nock, 0.0022f, 0.0022f, 6, 12u, 0.0f, 0.5f);
    mb_tube_seg(&m, nock, pts[nseg], 0.0022f, 0.0022f, 6, 12u, 0.5f, 1.0f);

    // Arrow in arrow-local space (nock at origin, shaft along -Z); viewmodel_vs anchors
    // the nock directly on the string midpoint and aims it cleanly across the riser rest.
    float z_tip = -0.56f;
    mb_tube_seg(&m, v3(0.0f, 0.0f, 0.0f), v3(0.0f, 0.0f, z_tip), 0.0044f, 0.0042f, 7, 13u, 0.0f, 1.0f);
    mb_tube_seg(&m, v3(0.0f, 0.0f, z_tip), v3(0.0f, 0.0f, z_tip - 0.058f), 0.010f, 0.0f, 6, 15u, 0.0f, 1.0f);
    for (int k = 0; k < 3; k++) {
        float ang = (float)k * (BOW_TAU / 3.0f) + 0.4f;
        V3 dir = v3(cosf(ang), sinf(ang), 0.0f);
        V3 v0 = v3(0.0f, 0.0f, -0.012f);
        V3 v1 = v3(0.0f, 0.0f, -0.112f);
        V3 v2 = v3_add(v3(0.0f, 0.0f, -0.088f), v3_mul(dir, 0.017f));
        V3 v3p = v3_add(v3(0.0f, 0.0f, -0.022f), v3_mul(dir, 0.019f));
        mb_quad_flat(&m, v0, v1, v2, v3p, 14u, 0.0f);
    }
    return m;
}

// ---- Input View (FPS mouse-lock + WASD/Arrows/Shift/Space/1-4/-/=/H/0/M/V/Scroll/Esc/Q/F/R) ----

static uint32_t ed_mods_from_ns(NSEventModifierFlags f) {
    uint32_t m = ED_MOD_NONE;
    if (f & NSEventModifierFlagShift)   m |= ED_MOD_SHIFT;
    if (f & NSEventModifierFlagControl) m |= ED_MOD_CTRL;
    if (f & NSEventModifierFlagOption)  m |= ED_MOD_OPT;
    if (f & NSEventModifierFlagCommand) m |= ED_MOD_CMD;
    return m;
}

static uint32_t ed_nav_bit_for_key(uint16_t kc) {
    switch (kc) {
        case ED_KEY_W:     return ED_NAV_W;
        case ED_KEY_A:     return ED_NAV_A;
        case ED_KEY_S:     return ED_NAV_S;
        case ED_KEY_D:     return ED_NAV_D;
        case ED_KEY_Q:     return ED_NAV_Q;
        case ED_KEY_E:     return ED_NAV_E;
        case ED_KEY_UP:    return ED_NAV_UP;
        case ED_KEY_DOWN:  return ED_NAV_DOWN;
        case ED_KEY_LEFT:  return ED_NAV_LEFT;
        case ED_KEY_RIGHT: return ED_NAV_RIGHT;
        case ED_KEY_SPACE: return ED_NAV_SPACE;
        default:           return 0u;
    }
}

static BOOL write_bgra_png(NSString *path, const uint8_t *bgra, uint32_t w, uint32_t h, size_t bpr) {
    if (!path.length || !bgra || w == 0u || h == 0u || bpr < (size_t)w * 4u) return NO;
    NSString *dir = [path stringByDeletingLastPathComponent];
    if (dir.length) {
        NSError *derr = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&derr]) {
            fprintf(stderr, "bow: failed creating directory %s: %s\n",
                    dir.UTF8String, derr.localizedDescription.UTF8String);
            return NO;
        }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!cs) return NO;
    CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, bgra, bpr * (size_t)h, NULL);
    if (!prov) { CGColorSpaceRelease(cs); return NO; }
    CGBitmapInfo bi = (CGBitmapInfo)kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst;
    CGImageRef img = CGImageCreate((size_t)w, (size_t)h, 8u, 32u, bpr, cs, bi, prov,
                                   NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(prov);
    CGColorSpaceRelease(cs);
    if (!img) return NO;
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1u, NULL);
    BOOL ok = NO;
    if (dst) {
        CGImageDestinationAddImage(dst, img, NULL);
        ok = CGImageDestinationFinalize(dst) ? YES : NO;
        CFRelease(dst);
    }
    CGImageRelease(img);
    return ok;
}

static void compute_bgra_luma_stats(const uint8_t *bgra, uint32_t w, uint32_t h, size_t bpr,
                                    float *outMean, float *outDarkLt10Pct) {
    double sum = 0.0;
    uint64_t dark = 0u;
    uint64_t total = (uint64_t)w * (uint64_t)h;
    for (uint32_t y = 0u; y < h; y++) {
        const uint8_t *row = bgra + (size_t)y * bpr;
        for (uint32_t x = 0u; x < w; x++) {
            double b = (double)row[x * 4u + 0u];
            double g = (double)row[x * 4u + 1u];
            double r = (double)row[x * 4u + 2u];
            double l = 0.2126 * r + 0.7152 * g + 0.0722 * b;
            sum += l;
            if (l < 10.0) dark++;
        }
    }
    if (outMean) *outMean = total > 0u ? (float)(sum / (double)total) : 0.0f;
    if (outDarkLt10Pct) *outDarkLt10Pct = total > 0u ? (float)(100.0 * (double)dark / (double)total) : 100.0f;
}

static void ed_default_studio_stage(const float vp[16], EdLabStageGpu *outStage, HordeLightEnv *outEnv) {
    memset(outStage, 0, sizeof(*outStage));
    memset(outEnv, 0, sizeof(*outEnv));
    if (vp) memcpy(outStage->view_proj, vp, sizeof(outStage->view_proj));
    outStage->disc_params[0] = ED_LAB_DISC_RADIUS_M;
    outStage->disc_params[1] = 1.0f;
    outStage->disc_params[2] = 5.0f;
    outStage->disc_params[3] = 0.14f;
    V3 sd = v3_norm(v3(0.45f, 0.68f, 0.58f));
    outStage->sun_dir_int[0] = sd.x;
    outStage->sun_dir_int[1] = sd.y;
    outStage->sun_dir_int[2] = sd.z;
    outStage->sun_dir_int[3] = 2.1f;
    outStage->light_preset = 1u; /* Neutral studio */
    outStage->flags = (1u << 1) | (1u << 3) | (1u << 4) | (1u << 5); /* grid | rings | shadow | ao */
    outEnv->sun_r = 2.0f; outEnv->sun_g = 1.92f; outEnv->sun_b = 1.78f;
    outEnv->sky_r = 0.42f; outEnv->sky_g = 0.46f; outEnv->sky_b = 0.54f; outEnv->amb_mul = 1.0f;
    outEnv->gnd_r = 0.18f; outEnv->gnd_g = 0.19f; outEnv->gnd_b = 0.22f; outEnv->fog_mul = 0.15f;
    outEnv->rim_r = 0.90f; outEnv->rim_g = 0.85f; outEnv->rim_b = 0.72f; outEnv->bg_luma = 0.14f;
}

@interface BowView : NSView {
    id<MTLDevice> _device;
    float _dx, _dy, _scrollDy;
    float _mouseX, _mouseY;
    uint32_t _held, _edges;
    int _navDelta, _navHoriz;
    uint32_t _menuQuickKey; /* 1 or 2 when pressed in menu mode */
    BOOL _cursorLocked, _menuMode, _ctrlDown, _cDown, _cycleDebugView;
    BOOL _mouseMoved, _mouseClicked, _navConfirm, _escPressed, _toggleMute, _windPulse;
    EdInput _edIn;
    BOOL _edActive, _edWantMouse, _edWantKbd, _edWantText;
    NSTrackingArea *_tracking;
}
- (instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device;
- (void)setCursorLocked:(BOOL)locked;
- (void)setMenuMode:(BOOL)menuMode;
- (void)setEditorCapture:(EdInputCapture)cap active:(BOOL)active;
- (void)consumeEdInput:(EdInput *)out;
- (void)markEdFocusLost;
- (void)cancelBowDraw;
- (void)fillInput:(BowInput *)in width:(uint32_t)w height:(uint32_t)h dt:(float)dt;
- (BOOL)consumeDebugViewCycle;
- (BOOL)consumeToggleMute;
- (BOOL)consumeWindPulse;
- (BOOL)consumeMenuMouseX:(float *)outX y:(float *)outY clicked:(BOOL *)outClicked;
- (void)consumeMenuNavDelta:(int *)outDelta horiz:(int *)outHoriz confirm:(BOOL *)outConfirm esc:(BOOL *)outEsc quickKey:(uint32_t *)outQuick;
@end

@implementation BowView
- (instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device {
    if ((self = [super initWithFrame:frame])) {
        _device = device;
        self.wantsLayer = YES;
        memset(&_edIn, 0, sizeof(_edIn));
    }
    return self;
}
- (CALayer *)makeBackingLayer {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = _device;
    l.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB;
    l.opaque = YES;
    l.framebufferOnly = YES;
    l.maximumDrawableCount = 3;
    l.displaySyncEnabled = YES;
    l.presentsWithTransaction = NO;
    l.allowsNextDrawableTimeout = YES;
    return l;
}
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isOpaque { return YES; }
- (void)cancelBowDraw {
    if (_held & BTN_DRAW) { _edges |= BTN_CANCEL; _held &= ~BTN_DRAW; }
}
- (void)setCursorLocked:(BOOL)locked {
    if (_cursorLocked == locked) return;
    _cursorLocked = locked;
    if (locked) {
        CGAssociateMouseAndMouseCursorPosition(false);
        [NSCursor hide];
        _dx = 0.0f; _dy = 0.0f;
    } else {
        [self cancelBowDraw];
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
    }
}
- (void)setEditorCapture:(EdInputCapture)cap active:(BOOL)active {
    _edActive = active;
    _edWantMouse = cap.want_mouse ? YES : NO;
    _edWantKbd = cap.want_kbd ? YES : NO;
    _edWantText = cap.want_text ? YES : NO;
    if (_edActive || _edWantMouse) {
        [self cancelBowDraw];
        _dx = 0.0f; _dy = 0.0f; _scrollDy = 0.0f;
    }
    if (_edActive || _edWantKbd || _edWantText) {
        _held &= BTN_DRAW;
        if (_edActive || _edWantMouse) _held = 0u;
        _ctrlDown = NO; _cDown = NO;
    }
}
- (void)consumeEdInput:(EdInput *)out {
    *out = _edIn;
    _edIn.dx = 0.0f;
    _edIn.dy = 0.0f;
    _edIn.scroll_x = 0.0f;
    _edIn.scroll_y = 0.0f;
    _edIn.magnify = 0.0f;
    _edIn.rotate = 0.0f;
    _edIn.pressed = 0u;
    _edIn.released = 0u;
    _edIn.key_count = 0u;
    _edIn.clicks = 0u;
    _edIn.precise_scroll = 0u;
    _edIn.focus_lost = 0u;
    _edIn.text_len = 0u;
    _edIn.text_utf8[0] = '\0';
}
- (void)markEdFocusLost {
    _edIn.focus_lost = 1u;
    _edIn.buttons = 0u;
    _edIn.held_nav = 0u;
}
- (void)recordEdMouse:(NSEvent *)e addDelta:(BOOL)addDelta {
    NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
    CGFloat h = self.bounds.size.height;
    _edIn.mx = (float)pt.x;
    _edIn.my = (float)(h - pt.y);
    if (addDelta) {
        _edIn.dx += (float)e.deltaX;
        _edIn.dy += (float)e.deltaY;
    }
    _edIn.mods = ed_mods_from_ns(e.modifierFlags);
}
- (void)recordEdKey:(NSEvent *)e down:(BOOL)down {
    uint16_t kc = (uint16_t)e.keyCode;
    uint32_t mods = ed_mods_from_ns(e.modifierFlags);
    _edIn.mods = mods;
    uint32_t nav = ed_nav_bit_for_key(kc);
    if (nav) {
        if (down) _edIn.held_nav |= nav;
        else      _edIn.held_nav &= ~nav;
    }
    if (!down) return;
    if (_edIn.key_count < 8u) {
        _edIn.key_down[_edIn.key_count++] = kc;
    }
    if ((mods & (ED_MOD_CMD | ED_MOD_CTRL)) == 0u) {
        NSString *chars = e.characters;
        NSUInteger n = chars.length;
        for (NSUInteger i = 0; i < n; i++) {
            unichar ch = [chars characterAtIndex:i];
            if (ch < 0x20u || ch == 0x7Fu || (ch >= 0xF700u && ch <= 0xF8FFu)) continue;
            NSRange r = [chars rangeOfComposedCharacterSequenceAtIndex:i];
            NSString *sub = [chars substringWithRange:r];
            const char *u8 = sub.UTF8String;
            if (u8) {
                size_t len = strlen(u8);
                if (len > 0u && (size_t)_edIn.text_len + len < sizeof(_edIn.text_utf8)) {
                    memcpy(_edIn.text_utf8 + _edIn.text_len, u8, len);
                    _edIn.text_len += (uint32_t)len;
                    _edIn.text_utf8[_edIn.text_len] = '\0';
                }
            }
            if (r.length > 1u) i += r.length - 1u;
        }
    }
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    NSTrackingAreaOptions o = NSTrackingMouseMoved | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    _tracking = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:o owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}
- (void)setMenuMode:(BOOL)menuMode {
    if (_menuMode == menuMode) return;
    _menuMode = menuMode;
    if (menuMode) {
        [self setCursorLocked:NO];
        _held = 0u; _ctrlDown = NO; _cDown = NO;
        _dx = 0.0f; _dy = 0.0f; _scrollDy = 0.0f;
    }
}
- (void)recordMenuCursor:(NSEvent *)e clicked:(BOOL)clicked {
    NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
    CGFloat scale = (self.window && self.window.backingScaleFactor > 0.0) ? self.window.backingScaleFactor : 1.0;
    CGFloat h = self.bounds.size.height;
    _mouseX = (float)(pt.x * scale);
    _mouseY = (float)((h - pt.y) * scale);
    _mouseMoved = YES;
    if (clicked) _mouseClicked = YES;
}
- (void)accumMouse:(NSEvent *)e {
    [self recordEdMouse:e addDelta:YES];
    if (_edActive || _edWantMouse) return;
    if (_menuMode || !_cursorLocked) {
        [self recordMenuCursor:e clicked:NO];
        return;
    }
    _dx += (float)e.deltaX;
    _dy += (float)e.deltaY;
}
- (void)mouseMoved:(NSEvent *)e { [self accumMouse:e]; }
- (void)mouseDragged:(NSEvent *)e { [self accumMouse:e]; }
- (void)rightMouseDragged:(NSEvent *)e { [self accumMouse:e]; }
- (void)otherMouseDragged:(NSEvent *)e { [self recordEdMouse:e addDelta:YES]; }
- (void)mouseDown:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.buttons |= ED_MB_LEFT;
    _edIn.pressed |= ED_MB_LEFT;
    if (e.clickCount > 0) _edIn.clicks = (uint8_t)MIN(e.clickCount, 3);
    if (_edActive || _edWantMouse) return;
    if (_menuMode) { [self recordMenuCursor:e clicked:YES]; return; }
    if (!_cursorLocked) { [self setCursorLocked:YES]; return; }
    _held |= BTN_DRAW;
}
- (void)mouseUp:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.buttons &= ~ED_MB_LEFT;
    _edIn.released |= ED_MB_LEFT;
    _held &= ~BTN_DRAW;
}
- (void)rightMouseDown:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.buttons |= ED_MB_RIGHT;
    _edIn.pressed |= ED_MB_RIGHT;
    if (_edActive || _edWantMouse) return;
    if (!_menuMode && _cursorLocked) _edges |= BTN_CANCEL;
}
- (void)rightMouseUp:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.buttons &= ~ED_MB_RIGHT;
    _edIn.released |= ED_MB_RIGHT;
}
- (void)otherMouseDown:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.buttons |= ED_MB_MIDDLE;
    _edIn.pressed |= ED_MB_MIDDLE;
}
- (void)otherMouseUp:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.buttons &= ~ED_MB_MIDDLE;
    _edIn.released |= ED_MB_MIDDLE;
}
- (void)scrollWheel:(NSEvent *)e {
    [self recordEdMouse:e addDelta:NO];
    _edIn.scroll_x += (float)e.scrollingDeltaX;
    _edIn.scroll_y += (float)e.scrollingDeltaY;
    if (e.hasPreciseScrollingDeltas) _edIn.precise_scroll = 1u;
    if (_edActive || _edWantMouse || _menuMode) return;
    float dy = (float)e.scrollingDeltaY;
    if (e.hasPreciseScrollingDeltas) dy *= 0.1f;
    _scrollDy += dy;
}
- (void)magnifyWithEvent:(NSEvent *)e {
    _edIn.magnify += (float)e.magnification;
    _edIn.mods = ed_mods_from_ns(e.modifierFlags);
}
- (void)rotateWithEvent:(NSEvent *)e {
    _edIn.rotate += (float)e.rotation;
    _edIn.mods = ed_mods_from_ns(e.modifierFlags);
}
- (void)syncFlyDown {
    if (_ctrlDown || _cDown) _held |= BTN_FLY_DOWN;
    else _held &= ~BTN_FLY_DOWN;
}
- (void)flagsChanged:(NSEvent *)e {
    _edIn.mods = ed_mods_from_ns(e.modifierFlags);
    if (_edActive || _edWantKbd || _edWantText || _menuMode) {
        _held &= ~BTN_SPRINT;
        _ctrlDown = NO;
        [self syncFlyDown];
        return;
    }
    if (e.modifierFlags & NSEventModifierFlagShift) _held |= BTN_SPRINT;
    else _held &= ~BTN_SPRINT;
    _ctrlDown = (e.modifierFlags & NSEventModifierFlagControl) != 0;
    [self syncFlyDown];
}
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    if (e.type == NSEventTypeKeyDown && (e.modifierFlags & NSEventModifierFlagCommand) != 0) {
        NSString *s = e.charactersIgnoringModifiers.lowercaseString;
        BOOL ctrl = (e.modifierFlags & NSEventModifierFlagControl) != 0;
        if ([s isEqualToString:@"q"] && !ctrl) { _edges |= BTN_QUIT; return YES; }
        /* Pass standard macOS app/window shortcuts through to NSMenu. */
        if ([s isEqualToString:@"h"] || [s isEqualToString:@"m"] || [s isEqualToString:@"w"] ||
            (ctrl && [s isEqualToString:@"f"])) {
            return NO;
        }
        [self recordEdKey:e down:YES];
        return YES;
    }
    return [super performKeyEquivalent:e];
}
static bool bow_kb_match_held(const EdKeybindsState *kb, EdKbAction act,
                              uint16_t kc, uint32_t mods, BOOL down) {
    if (ed_keybinds_matches(kb, act, kc, mods)) return true;
    /* Allow holding Shift (sprint) or Ctrl (fly-down) alongside unmodified movement/action keys. */
    uint32_t stripped = mods & ~(uint32_t)(ED_MOD_SHIFT | ED_MOD_CTRL);
    if (stripped != mods && ed_keybinds_matches(kb, act, kc, stripped)) return true;
    /* On keyUp, also match regardless of modifiers so releasing a modifier first cannot stick a bit. */
    if (!down) {
        EdKeyChord c = ed_keybinds_get(kb, act);
        if (ed_kb_is_bound(c) && c.key == kc) return true;
    }
    return false;
}
- (void)setKey:(NSEvent *)e down:(BOOL)down {
    [self recordEdKey:e down:down];
    unsigned short kc = e.keyCode;
    uint32_t mods = ed_mods_from_ns(e.modifierFlags);
    const EdKeybindsState *kb = ed_core_keybinds();
    NSString *s = e.charactersIgnoringModifiers.lowercaseString;
    if (down && (e.modifierFlags & NSEventModifierFlagCommand) != 0) {
        if ([s isEqualToString:@"q"]) _edges |= BTN_QUIT;
        return;
    }
    /* Editor toggle & developer console belong to ed_core (supports live rebinds; NULL uses defaults). */
    if (ed_keybinds_matches(kb, ED_KB_PLAY_TOGGLE_EDITOR, kc, mods) ||
        ed_keybinds_matches(kb, ED_KB_PLAY_TOGGLE_EDITOR_ALT, kc, mods) ||
        ed_keybinds_matches(kb, ED_KB_PLAY_CONSOLE, kc, mods)) {
        return;
    }
    if (_edActive || _edWantKbd || _edWantText || (kb && ed_keybinds_is_rebinding(kb))) {
        if (!down) {
            if (kc == 126 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_FWD, kc, mods, NO)) _held &= ~BTN_FWD;
            if (kc == 125 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_BACK, kc, mods, NO)) _held &= ~BTN_BACK;
            if (kc == 123 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_LEFT, kc, mods, NO)) _held &= ~BTN_LEFT;
            if (kc == 124 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_RIGHT, kc, mods, NO)) _held &= ~BTN_RIGHT;
            if (bow_kb_match_held(kb, ED_KB_PLAY_JUMP, kc, mods, NO)) _held &= ~BTN_JUMP;
            if (bow_kb_match_held(kb, ED_KB_PLAY_FOCUS_DRAW, kc, mods, NO)) _held &= ~BTN_DRAW;
            if ([s isEqualToString:@"e"]) _held &= ~BTN_FLY_UP;
            if ([s isEqualToString:@"c"]) { _cDown = NO; [self syncFlyDown]; }
        }
        return;
    }
    if (down && !e.isARepeat &&
        (kc == 53 || ed_keybinds_matches(kb, ED_KB_PLAY_PAUSE, kc, mods))) {
        _escPressed = YES;
        return;
    }
    if (_menuMode) {
        if (down && !e.isARepeat) {
            if ([s isEqualToString:@"f"]) { [self.window toggleFullScreen:nil]; return; }
            if ([s isEqualToString:@"n"]) { _toggleMute = YES; return; }
            if (kc == 126 || [s isEqualToString:@"w"] ||
                ed_keybinds_matches(kb, ED_KB_PLAY_MOVE_FWD, kc, mods)) _navDelta -= 1;
            else if (kc == 125 || [s isEqualToString:@"s"] ||
                     ed_keybinds_matches(kb, ED_KB_PLAY_MOVE_BACK, kc, mods)) _navDelta += 1;
            else if (kc == 123 || [s isEqualToString:@"a"] ||
                     ed_keybinds_matches(kb, ED_KB_PLAY_MOVE_LEFT, kc, mods)) _navHoriz -= 1;
            else if (kc == 124 || [s isEqualToString:@"d"] ||
                     ed_keybinds_matches(kb, ED_KB_PLAY_MOVE_RIGHT, kc, mods)) _navHoriz += 1;
            else if (kc == 36 || kc == 76 || kc == 49) _navConfirm = YES;
            else if ([s isEqualToString:@"1"]) _menuQuickKey = 1u;
            else if ([s isEqualToString:@"2"]) _menuQuickKey = 2u;
            else if ([s isEqualToString:@"p"]) _escPressed = YES;
            else if ([s isEqualToString:@"b"]) _cycleDebugView = YES;
        }
        return;
    }
    /* Tactical Map, Lore Codex & Photo Mode are dispatched by ed_core; don't shadow them. */
    if (down && (ed_keybinds_matches(kb, ED_KB_PLAY_TACTICAL_MAP, kc, mods) ||
                 ed_keybinds_matches(kb, ED_KB_PLAY_LORE_CODEX, kc, mods) ||
                 ed_keybinds_matches(kb, ED_KB_PLAY_PHOTO_MODE, kc, mods))) {
        return;
    }
    uint32_t bit = 0u;
    BOOL matched = NO;
    /* 1. Exact/live edge-triggered Play bindings first (so modified chords like Shift+X win). */
    if (down && !e.isARepeat) {
        uint32_t edgeMods = mods & ~(uint32_t)(ED_MOD_SHIFT | ED_MOD_CTRL);
        if (ed_keybinds_matches(kb, ED_KB_PLAY_DASH, kc, mods) ||
            (edgeMods != mods && ed_keybinds_matches(kb, ED_KB_PLAY_DASH, kc, edgeMods))) {
            _edges |= BTN_DASH; matched = YES;
        } else if (ed_keybinds_matches(kb, ED_KB_PLAY_ARROW_1, kc, mods)) { _edges |= BTN_ARROW1; matched = YES; }
        else if (ed_keybinds_matches(kb, ED_KB_PLAY_ARROW_2, kc, mods)) { _edges |= BTN_ARROW2; matched = YES; }
        else if (ed_keybinds_matches(kb, ED_KB_PLAY_ARROW_3, kc, mods)) { _edges |= BTN_ARROW3; matched = YES; }
        else if (ed_keybinds_matches(kb, ED_KB_PLAY_ARROW_4, kc, mods)) { _edges |= BTN_ARROW4; matched = YES; }
        else if (ed_keybinds_matches(kb, ED_KB_PLAY_ARROW_5, kc, mods)) { _edges |= BTN_ARROW5; matched = YES; }
        else if (ed_keybinds_matches(kb, ED_KB_PLAY_ARROW_6, kc, mods)) { _edges |= BTN_ARROW6; matched = YES; }
        else if (ed_keybinds_matches(kb, ED_KB_PLAY_GOD_MODE, kc, mods)) { _edges |= BTN_GOD_MODE; matched = YES; }
    }
    /* 2. Held Play bindings (WASD, Jump, Focus/Draw) + arrow-key aliases. */
    if (!matched) {
        if (kc == 126 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_FWD, kc, mods, down)) { bit |= BTN_FWD; matched = YES; }
        if (kc == 125 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_BACK, kc, mods, down)) { bit |= BTN_BACK; matched = YES; }
        if (kc == 123 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_LEFT, kc, mods, down)) { bit |= BTN_LEFT; matched = YES; }
        if (kc == 124 || bow_kb_match_held(kb, ED_KB_PLAY_MOVE_RIGHT, kc, mods, down)) { bit |= BTN_RIGHT; matched = YES; }
        if (bow_kb_match_held(kb, ED_KB_PLAY_JUMP, kc, mods, down)) { bit |= BTN_JUMP; matched = YES; }
        if (bow_kb_match_held(kb, ED_KB_PLAY_FOCUS_DRAW, kc, mods, down)) { bit |= BTN_DRAW; matched = YES; }
    }
    /* 3. Secondary / un-remapped utility keys (only when not claimed by a live Play binding). */
    if (!matched) {
        if ([s isEqualToString:@"e"]) bit = BTN_FLY_UP;
        else if ([s isEqualToString:@"c"]) { _cDown = down; [self syncFlyDown]; }
        else if (down && !e.isARepeat) {
            if ([s isEqualToString:@"f"]) { [self.window toggleFullScreen:nil]; return; }
            else if ([s isEqualToString:@"n"]) { _toggleMute = YES; return; }
            else if ([s isEqualToString:@"r"]) _edges |= BTN_RESET;
            else if ([s isEqualToString:@"x"]) _edges |= BTN_DASH;
            else if ([s isEqualToString:@"k"]) _edges |= BTN_ARMY_CLASH;
            else if ([s isEqualToString:@"z"]) { _edges |= BTN_WIND_GUIDE; _windPulse = YES; }
            else if ([s isEqualToString:@"p"]) _edges |= BTN_PAUSE;
            else if ([s isEqualToString:@"-"] || [s isEqualToString:@"_"]) _edges |= BTN_HORDE_DOWN;
            else if ([s isEqualToString:@"="] || [s isEqualToString:@"+"]) _edges |= BTN_HORDE_UP;
            else if ([s isEqualToString:@"h"]) _edges |= BTN_HORDE_CYCLE;
            else if ([s isEqualToString:@"0"]) _edges |= BTN_HORDE_CLEAR;
            else if ([s isEqualToString:@"m"]) {
                if ((e.modifierFlags & NSEventModifierFlagShift) != 0) _edges |= BTN_MAGNET;
            }
            else if ([s isEqualToString:@"v"]) _edges |= BTN_VFX_TOGGLE;
            else if ([s isEqualToString:@"b"]) _cycleDebugView = YES;
        }
    }
    if (bit) {
        if (down) _held |= bit;
        else _held &= ~bit;
    }
}
- (void)keyDown:(NSEvent *)e { [self setKey:e down:YES]; }
- (void)keyUp:(NSEvent *)e { [self setKey:e down:NO]; }
- (void)clearHeld {
    _held = 0u; _ctrlDown = NO; _cDown = NO; _dx = 0.0f; _dy = 0.0f; _scrollDy = 0.0f;
    [self markEdFocusLost];
}
- (BOOL)consumeDebugViewCycle { BOOL v = _cycleDebugView; _cycleDebugView = NO; return v; }
- (BOOL)consumeToggleMute { BOOL v = _toggleMute; _toggleMute = NO; return v; }
- (BOOL)consumeWindPulse { BOOL v = _windPulse; _windPulse = NO; return v; }
- (BOOL)consumeMenuMouseX:(float *)outX y:(float *)outY clicked:(BOOL *)outClicked {
    if (!_mouseMoved && !_mouseClicked) return NO;
    *outX = _mouseX; *outY = _mouseY; *outClicked = _mouseClicked;
    _mouseMoved = NO; _mouseClicked = NO;
    return YES;
}
- (void)consumeMenuNavDelta:(int *)outDelta horiz:(int *)outHoriz confirm:(BOOL *)outConfirm esc:(BOOL *)outEsc quickKey:(uint32_t *)outQuick {
    *outDelta = _navDelta; *outHoriz = _navHoriz; *outConfirm = _navConfirm; *outEsc = _escPressed; *outQuick = _menuQuickKey;
    _navDelta = 0; _navHoriz = 0; _navConfirm = NO; _escPressed = NO; _menuQuickKey = 0u;
}
- (void)fillInput:(BowInput *)in width:(uint32_t)w height:(uint32_t)h dt:(float)dt {
    in->dt_raw = dt;
    in->look_dx = _dx;
    in->look_dy = _dy;
    in->reserved0 = _scrollDy;
    in->buttons = _held | _edges;
    in->width = w;
    in->height = h;
    in->reserved1 = 0u;
    _dx = 0.0f; _dy = 0.0f; _scrollDy = 0.0f; _edges = 0u;
}
@end

// ---- Host Runner ----

@interface BowRunner : NSObject <NSWindowDelegate, NSApplicationDelegate> {
@public
    BowConfig _cfg;
    NSString *_shotPath, *_shaderHint, *_benchHordeCsv, *_creaturesPath, *_dumpPbrPath;
    NSString *_dumpWavPath, *_recordPath, *_scriptPath;
    NSString *_editorShotTarget, *_shotOutPath, *_replayPath, *_recordKeysPath, *_levelPath;
    NSString *_edRootDir;
    id<MTLDevice> _dev;
    id<MTLCommandQueue> _queue;
    id<MTLLibrary> _lib, _pbrLib, _vfxLib, _hordeLib, _gameLib, _editorLib;
    ShaderPipeline *_sp;
    uint32_t _debugView, _spReloadGen, _spReloadErrors;
    dispatch_semaphore_t _sem;
    id<MTLFence> _fHorde, _fPre, _fScene, _fAoVol, _fLod4, _fVfx;

    SpPsoHandle _hTerrShadow, _hPropShadow, _hFolShadow, _hPlatShadow, _hArrowShadow;
    SpPsoHandle _hPollen, _hTrail, _hBurst, _hBloomDown, _hBloomUp;
    SpPsoHandle _hHeroPropShadow, _hHeroProp, _hShrineBeam, _hWindGuide, _hAllyVolley, _hWeatherMote, _hOrb, _hSealNode;
    SpPsoHandle _hSky[BOW_DBG_VIEW_COUNT], _hTerrain[BOW_DBG_VIEW_COUNT];
    SpPsoHandle _hProp[BOW_DBG_VIEW_COUNT], _hFol[BOW_DBG_VIEW_COUNT], _hPlat[BOW_DBG_VIEW_COUNT];
    SpPsoHandle _hArrow[BOW_DBG_VIEW_COUNT], _hGrass[BOW_DBG_VIEW_COUNT], _hWater[BOW_DBG_VIEW_COUNT];
    SpPsoHandle _hVm[BOW_DBG_VIEW_COUNT], _hComp[BOW_DBG_VIEW_COUNT];
    SpPsoHandle _hGtaoMain, _hGtaoBlur, _hVolSun, _hVolBlur;

    id<MTLRenderPipelineState> _pTerrShadow, _pPropShadow, _pFolShadow, _pPlatShadow, _pArrowShadow;
    id<MTLRenderPipelineState> _pSky, _pTerrain, _pProp, _pFol, _pPlat, _pArrow, _pGrass, _pWater, _pPollen, _pTrail, _pBurst, _pVm;
    id<MTLRenderPipelineState> _pHeroPropShadow, _pHeroProp, _pShrineBeam, _pWindGuide, _pAllyVolley, _pWeatherMote, _pOrb, _pSealNode;
    id<MTLRenderPipelineState> _pBloomDown, _pBloomUp, _pComp;
    id<MTLComputePipelineState> _pGtaoMain, _pGtaoBlur, _pVolSun, _pVolBlur;
    id<MTLDepthStencilState> _dsWrite, _dsSky, _dsReadOnly, _dsNone;
    id<MTLSamplerState> _sampLinear, _sampShadow;

    id<MTLBuffer> _frameRing, _arrowRing, _burstRing, _orbRing;
    id<MTLBuffer> _dummyZeroBuf, _dummyClusterBuf;
    id<MTLTexture> _dummyAoTex, _dummyRippleTex, _dummyDistortTex, _dummyDepthTex, _dummyGtaoTex, _dummyVolTex;
    PbrTexBank _pbr;

    id<MTLBuffer> _arrowVB;
    uint32_t _arrowVertCount, _slotArrowCount[3];
    BowBurst _bursts[BOW_MAX_BURSTS];
    uint32_t _burstHead, _burstSeq;
    id<MTLBuffer> _terrVB, _terrIB;
    uint32_t _terrIdxCount;
    WorldMeshBankV5 _worldMesh;
    id<MTLBuffer> _propInst[PROP_KIND_COUNT];
    uint32_t _propInstCount[PROP_KIND_COUNT];
    id<MTLBuffer> _scatterInst[WV5_SCATTER_COUNT];
    uint32_t _scatterCount[WV5_SCATTER_COUNT];
    id<MTLBuffer> _edScatterPropBuf[PROP_KIND_COUNT];
    uint32_t _edScatterPropCount[PROP_KIND_COUNT];
    id<MTLBuffer> _edScatterWfBuf;
    uint32_t _edScatterWfCount;
    id<MTLBuffer> _edScatterLanternBuf;
    uint32_t _edScatterLanternCount;
    uint32_t _totalProps;
    BowPlatform _plats[BOW_MAX_PLATFORMS];
    uint32_t _platCount;
    PlatformMeshBank _platMesh;
    id<MTLBuffer> _grassBuf;
    uint32_t _grassCount;
    id<MTLBuffer> _waterVB, _waterIB;
    uint32_t _waterIdxCount;
    id<MTLBuffer> _vmVB;
    uint32_t _vmVertCount;

    id<MTLTexture> _shadowTex, _msaaColor, _msaaDepth, _hdrTex, _depthTex, _gtaoA, _gtaoB, _volA, _volB, _bloom[3], _offTex;
    uint32_t _drawW, _drawH, _renderW, _renderH, _frameIdx, _screenHz;

    uint64_t _world;
    VfxSystem *_vfx;
    HordeSystem *_horde;
    int8_t *_flowBuf;

    BowStats _lastStats;
    VfxStats _lastVfxStats;
    float _vfxBudgetQ, _hordeLodBias;
    _Atomic float _atomicGpuMs;
    _Atomic uint32_t _atomicGpuSeq;
    uint32_t _seenGpuSeq;

    BOOL _slotSubmitted[3];
    uint32_t _lastDoneSlot;
    BOOL _hasPrevCam, _forceVfxReset, _forceHordeClear;
    float _prevInvViewProj[16], _prevYaw, _prevPitch;

    VfxFrameGpu _slotVfxFrame[3];
    HordeFrameGpu _slotHordeFrame[3];
    BOOL _slotVfxOn[3], _slotHordeOn[3], _slotHordeRunSim[3], _slotGtaoOn[3], _slotVolOn[3];
    BowV3ShadeParams _slotShade[3];
    id<MTLTexture> _slotBloomTex[3], _slotDistortTex[3];

    /* v6 (SUNSTRING): hero props, ruins, HUD, lore/save, audio, story/mood, script */
    HeroPropBank _heroProps;
    id<MTLBuffer> _heroWbVB;
    id<MTLBuffer> _ruinVB, _ruinIB;
    WorldMeshSliceV5 _ruinSlice[BOW_RUIN_KIND_COUNT];
    WbHeroPropInst _ruinInst[BOW_RUIN_KIND_COUNT][BOW_RUIN_MAX_INST];
    uint32_t _ruinInstCount[BOW_RUIN_KIND_COUNT];
    id<MTLBuffer> _ruinInstBuf[BOW_RUIN_KIND_COUNT];

    BowHudRenderer _hud;
    BOOL _hudReady;
    BowLoreTable _lore;
    BowValleyData _valley;
    BowAudioHost *_audio;
    BOOL _muted, _hideHud, _hideBow, _clashActive, _recording, _pendingReset;
    float _trailerIntensityOverride;
    float _scriptFovDeg; /* <= 0 means use sim FOV */
    float _windPulseAge;
    uint32_t _windPulseSeed;
    double _titleOrbitT;
    uint32_t _curMode, _prevShrinesLitMask, _prevSavedMode, _activeMapIdx;

    BowHudState _slotHud[3];
    BowMood _slotMood[3];
    BowBossState _slotBoss[3];
    BowShrine _slotShrines[3][BOW_MAX_SHRINES];
    BowShrineNode _slotNodes[3][BOW_MAX_SHRINE_NODES];
    BowRelic _slotRelics[3][BOW_MAX_RELICS];
    BowPopup _slotPopups[3][BOW_MAX_POPUPS];
    uint32_t _slotShrineCount[3], _slotNodeCount[3], _slotRelicCount[3], _slotOrbCount[3], _slotPopupCount[3];
    BowAudioFrame _slotAudioFrame[3];
    BowAudioEvent _slotAudioEvts[3][BOW_MAX_AUDIO_EVENTS];
    uint32_t _slotAudioEvtCount[3];
    BowAudioEvent _pendingSfx[8];
    uint32_t _pendingSfxCount;
    float _slotDt[3];
    BOOL _slotHideHud[3], _slotHideBow[3];

    BowScriptKey _scriptKeys[BOW_MAX_SCRIPT_KEYS];
    uint32_t _scriptCount;
    BOOL _scriptActive;
    float _scriptDrawRemain;
    BOOL _scriptReleaseNext;

    /* v7 (3D Editor & Animation Studio) */
    SpPsoHandle _hLabSky, _hLabDisc, _hLabSkirt, _hLabLure;
    id<MTLRenderPipelineState> _pLabSky, _pLabDisc, _pLabSkirt, _pLabLure;
    id<MTLBuffer> _dummyMatOvBuf;
    id<MTLTexture> _dummySplatTex, _splatOv0Tex, _splatOv1Tex, _edScratchDepthTex;
    char _edRootC[512], _edAssetsC[512], _edBuildC[512], _edCreaturesC[512];
    uint32_t _shotWPt, _shotHPt;
    float _shotDpr, _edLastDpr, _edTimeScale, _lastCpuMs;
    EdHostBridge _edBridge;
    HordeArchSpec _edCodexArchSpecs[HORDE_ARCH_COUNT];
    EdProfilerSnap _edProfSnap;
    EdRetireQueue _edRetire;
    CreaturePack _edCreaturePack;
    BOOL _edHasCreaturePack, _edReady, _edMetalReady, _edBrushReady;
    EdMode _edPrevMode;
    BOOL _edPrevConOpen, _edHasMoodOverride;
    BowEdMood _edMoodOverride;
    BOOL _edLabActive, _edLabStudio;
    HordeLightEnv _edLabEnv;
    EdLabStageGpu _edLabStage;
    BOOL _edTerrDirty, _edTerrStrokeEnded;
    BOOL _edBusMute[ED_MAX_AUDIO_BUSES];
    float _edBusSavedGain[ED_MAX_AUDIO_BUSES];
    HordeDeltaCmd _edPendingDeltas[256];
    uint32_t _edPendingDeltaCount;
    VfxEmitterCmd _edPendingVfx[32];
    uint32_t _edPendingVfxCount;
    HordeArrowSeg _edPendingArrows[16];
    uint32_t _edPendingArrowCount, _edTestArrowSeq;
    BOOL _edOrreryPreview;
    uint32_t _edOrreryTier;
    float _edOrreryHitAge;
    BOOL _slotEdStudio[3];
    BowFrame _edLastFrame;
    EdCursorHint _edLastCursorHint;
    uint64_t _edFrameCounter;
    BOOL _featPrevValid;
    uint32_t _featPrevFreed, _featPrevKills;
    uint32_t _featPrevShrinesMask, _featPrevRelicsMask, _featPrevMode;
    EdReplay _edCliReplay;
    BOOL _edCliReplayActive, _edCliRecordActive, _edPendingCancelDraw;
    uint32_t _edLastSlot;
    BOOL _hasLiveSet, _suppressEdP8, _pendingResResize;
    BOOL _pendingMagnetSync, _hasSeenMagnet, _prevMagnetOn, _sentMagnetEdge;
    EdSettings _liveSet;
    char _gpuNameC[128];
    NSString *_pendingConShotPath;
    id<MTLTexture> _recCapTex;
    uint8_t *_recReadBuf;
    size_t _recReadCap;
    uint64_t _recFrameIdx;
    BOOL _recWasActive;

    BOOL _headless, _quit, _didInitialLock, _didShutdown;

    NSWindow *_window;
    BowView *_view;
    CAMetalLayer *_layer;
    id _link;
    NSTimer *_timer;
    double _lastTarget, _lastTitleTime, _fpsAccum;
    uint32_t _fpsFrames;
    float _fps;
}
- (instancetype)initWithConfig:(const BowConfig *)cfg;
- (BOOL)setup;
- (int32_t)runHeadless;
- (int32_t)runWindowed;
@end

static uint32_t bow_filter_monument_props(BowProp *props, uint32_t count) {
    /* Exclude procedural trees/boulders obstructing hero gates and war tents. */
    static const struct { float x, z, r; } kExcl[4] = {
        { -24.0f, -66.0f, 5.5f }, /* NW eclipse_monolith_gate */
        {  24.0f, -66.0f, 5.5f }, /* NE eclipse_monolith_gate */
        {  16.0f,  42.5f, 4.0f }, /* east dawn_war_tent */
        { -19.5f,  39.0f, 4.0f }, /* west dawn_war_tent */
    };
    uint32_t out = 0u;
    for (uint32_t i = 0u; i < count; ++i) {
        const BowProp *p = &props[i];
        bool blocked = false;
        if (p->kind == PROP_PINE || p->kind == PROP_AUTUMN || p->kind == PROP_BOULDER) {
            for (uint32_t e = 0u; e < 4u; ++e) {
                float dx = p->x - kExcl[e].x;
                float dz = p->z - kExcl[e].z;
                if (dx * dx + dz * dz < kExcl[e].r * kExcl[e].r) {
                    blocked = true;
                    break;
                }
            }
        }
        if (!blocked) props[out++] = *p;
    }
    return out;
}

typedef struct BowMapPreset {
    const char *file;
    const char *label;
} BowMapPreset;

static const BowMapPreset kTitleMaps[5] = {
    { "valley.json",           "SOLEN VALE" },
    { "eclipse_caldera.json",  "ECLIPSE CALDERA" },
    { "dawn_citadel.json",     "DAWN CITADEL" },
    { "autumn_sanctuary.json", "AUTUMN SANCTUARY" },
    { "storm_spires.json",     "STORM SPIRES" },
};
static const uint32_t kTitleMapCount = (uint32_t)(sizeof(kTitleMaps) / sizeof(kTitleMaps[0]));

/* Exact 4 original Solen Vale (valley.json) watchtower-mounted dawn_ballista placements. */
static const float kValleyBallistas[4][6] = {
    /* x,      z,      tower_cx, tower_cz, fallback_h, scale */
    {  11.4f,  21.3f,  13.0f,    23.0f,    5.2f,       0.85f }, /* T1 Spawn-East NW corner */
    {  22.8f,  -1.0f,  21.0f,     1.0f,    6.4f,       0.85f }, /* T3 East Meadow NE corner */
    { -25.5f,  -8.6f, -28.0f,    -7.0f,    6.0f,       0.85f }, /* T4 Pond-West NE corner */
    { -23.4f, -32.6f, -22.0f,   -31.0f,    7.8f,       0.85f }, /* T7 Arch-West NW corner */
};

static void ed_cb_upload_platforms(void *u, const BowPlatform *plats, uint32_t count);

@implementation BowRunner

- (instancetype)initWithConfig:(const BowConfig *)cfg {
    if ((self = [super init])) {
        _cfg = *cfg;
        _drawW = cfg->width ? cfg->width : 1280u;
        _drawH = cfg->height ? cfg->height : 720u;
        _renderW = _drawW;
        _renderH = _drawH;
        if (cfg->shot_path && cfg->shot_path[0]) _shotPath = [NSString stringWithUTF8String:cfg->shot_path];
        if (cfg->shader_path && cfg->shader_path[0]) _shaderHint = [NSString stringWithUTF8String:cfg->shader_path];
        if (cfg->bench_horde_csv && cfg->bench_horde_csv[0]) _benchHordeCsv = [NSString stringWithUTF8String:cfg->bench_horde_csv];
        if (cfg->creatures_path && cfg->creatures_path[0]) _creaturesPath = [NSString stringWithUTF8String:cfg->creatures_path];
        if (cfg->dump_pbr_path && cfg->dump_pbr_path[0]) _dumpPbrPath = [NSString stringWithUTF8String:cfg->dump_pbr_path];
        if (cfg->dump_wav_path && cfg->dump_wav_path[0]) _dumpWavPath = [NSString stringWithUTF8String:cfg->dump_wav_path];
        if (cfg->record_path && cfg->record_path[0]) _recordPath = [NSString stringWithUTF8String:cfg->record_path];
        if (cfg->script_path && cfg->script_path[0]) _scriptPath = [NSString stringWithUTF8String:cfg->script_path];
        if (cfg->editor_shot && cfg->editor_shot[0]) _editorShotTarget = [NSString stringWithUTF8String:cfg->editor_shot];
        if (cfg->shot_out && cfg->shot_out[0]) _shotOutPath = [NSString stringWithUTF8String:cfg->shot_out];
        if (cfg->replay_path && cfg->replay_path[0]) _replayPath = [NSString stringWithUTF8String:cfg->replay_path];
        if (cfg->record_keys_path && cfg->record_keys_path[0]) _recordKeysPath = [NSString stringWithUTF8String:cfg->record_keys_path];
        if (cfg->level_path && cfg->level_path[0]) _levelPath = [NSString stringWithUTF8String:cfg->level_path];
        _shotDpr = (cfg->shot_dpr >= 0.5f && cfg->shot_dpr <= 4.0f) ? cfg->shot_dpr : 1.0f;
        _edLastDpr = _shotDpr;
        _edTimeScale = 1.0f;
        _edPrevMode = ED_MODE_PLAY;
        _edLastCursorHint = ED_CURSOR_ARROW;
        if (cfg->shot_w_pt > 0u && cfg->shot_h_pt > 0u) {
            _shotWPt = cfg->shot_w_pt;
            _shotHPt = cfg->shot_h_pt;
            _drawW = MAX(1u, (uint32_t)llround((double)_shotWPt * (double)_shotDpr));
            _drawH = MAX(1u, (uint32_t)llround((double)_shotHPt * (double)_shotDpr));
            _renderW = _drawW;
            _renderH = _drawH;
        } else {
            _shotWPt = _drawW;
            _shotHPt = _drawH;
        }
        if (_recordPath) {
            /* libx264 yuv420p requires even pixel dimensions. */
            _drawW = MAX(2u, _drawW & ~1u);
            _drawH = MAX(2u, _drawH & ~1u);
            _renderW = _drawW;
            _renderH = _drawH;
        }
        _debugView = MIN(cfg->debug_view, BOW_DBG_VIEW_COUNT - 1u);
        _headless = (cfg->headless || cfg->bench || cfg->demo_orrery || cfg->demo_blast ||
                     _benchHordeCsv != nil || _dumpPbrPath != nil || _dumpWavPath != nil ||
                     _recordPath != nil || _editorShotTarget != nil) ? YES : NO;
        _hideHud = (cfg->hide_hud != 0u);
        _hideBow = (cfg->hide_bow != 0u);
        _clashActive = (cfg->demo_clash != 0u);
        _trailerIntensityOverride = cfg->trailer_intensity;
        _windPulseAge = 99.0f;
        _windPulseSeed = 1u;
        _curMode = BOW_MODE_SANDBOX;
        _prevSavedMode = BOW_MODE_TITLE;
        _vfxBudgetQ = 1.0f;
        _hordeLodBias = 1.0f;
        _lastDoneSlot = UINT32_MAX;
        atomic_init(&_atomicGpuMs, 0.0f);
        atomic_init(&_atomicGpuSeq, 0u);
        _sem = dispatch_semaphore_create(3);
    }
    return self;
}

- (void)computeRenderSizeForDrawW:(uint32_t)dw h:(uint32_t)dh outW:(uint32_t *)ow outH:(uint32_t *)oh {
    dw = MAX(dw, 1u);
    dh = MAX(dh, 1u);
    if ((_headless && _cfg.force_render_cap == 0u) || _cfg.native_res != 0u) {
        *ow = dw;
        *oh = dh;
        return;
    }
    uint32_t capW = BOW_CAP_W, capH = BOW_CAP_H;
    if (!_headless && _hasLiveSet) {
        ed_settings_resolve_res(_liveSet.internal_res, dw, dh, &capW, &capH);
        if (_liveSet.internal_res == ED_RES_NATIVE) {
            *ow = dw;
            *oh = dh;
            return;
        }
    }
    if (dw <= capW && dh <= capH) {
        *ow = dw;
        *oh = dh;
        return;
    }
    double sx = (double)capW / (double)dw;
    double sy = (double)capH / (double)dh;
    double s = sx < sy ? sx : sy;
    *ow = MAX(1u, (uint32_t)llround((double)dw * s));
    *oh = MAX(1u, (uint32_t)llround((double)dh * s));
}

- (NSString *)findMetallibPathNamed:(NSString *)name {
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    NSString *exeDir = [[NSProcessInfo processInfo].arguments.firstObject stringByDeletingLastPathComponent];
    if (exeDir.length) [cands addObject:[exeDir stringByAppendingPathComponent:name]];
    [cands addObject:[@"build" stringByAppendingPathComponent:name]];
    [cands addObject:name];
    NSString *resDir = [[NSBundle mainBundle] resourcePath];
    if (resDir.length) {
        [cands addObject:[[resDir stringByAppendingPathComponent:@"build"] stringByAppendingPathComponent:name]];
        [cands addObject:[resDir stringByAppendingPathComponent:name]];
    }
    for (NSString *p in cands) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    }
    return nil;
}

- (id<MTLLibrary>)loadMetallibNamed:(NSString *)name {
    NSString *p = [self findMetallibPathNamed:name];
    if (p) {
        NSError *err = nil;
        id<MTLLibrary> lib = [_dev newLibraryWithURL:[NSURL fileURLWithPath:p] error:&err];
        if (lib) return lib;
        fprintf(stderr, "bow: failed loading %s: %s\n", p.UTF8String, err.localizedDescription.UTF8String);
    }
    fprintf(stderr, "bow: metallib not found: %s\n", name.UTF8String);
    return nil;
}

- (BOOL)loadShaderPipeline {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *exeDir = [[NSProcessInfo processInfo].arguments.firstObject stringByDeletingLastPathComponent];
    NSString *rootDir = @".";
    NSString *manifestPath = nil;

    if ([fm fileExistsAtPath:@"build/shaders.manifest.json"]) {
        rootDir = @".";
        manifestPath = @"build/shaders.manifest.json";
    } else if (exeDir.length && [fm fileExistsAtPath:[exeDir stringByAppendingPathComponent:@"shaders.manifest.json"]]) {
        manifestPath = [exeDir stringByAppendingPathComponent:@"shaders.manifest.json"];
        NSString *parent = [exeDir stringByDeletingLastPathComponent];
        if ([exeDir.lastPathComponent isEqualToString:@"build"] && parent.length) {
            rootDir = parent;
        } else {
            rootDir = exeDir;
        }
    } else if ([fm fileExistsAtPath:@"shaders.manifest.json"]) {
        rootDir = @".";
        manifestPath = @"shaders.manifest.json";
    } else {
        NSString *resDir = [[NSBundle mainBundle] resourcePath];
        if (resDir.length) {
            NSString *rm = [resDir stringByAppendingPathComponent:@"build/shaders.manifest.json"];
            NSString *rf = [resDir stringByAppendingPathComponent:@"shaders.manifest.json"];
            if ([fm fileExistsAtPath:rm]) { rootDir = resDir; manifestPath = rm; }
            else if ([fm fileExistsAtPath:rf]) { rootDir = resDir; manifestPath = rf; }
        }
    }

    BOOL hasShaderBuild = [fm fileExistsAtPath:[rootDir stringByAppendingPathComponent:@"tools/shader_build.py"]];
    SpConfig sc = sp_default_config();
    sc.root_dir = rootDir.UTF8String;
    sc.manifest_path = manifestPath ? manifestPath.UTF8String : NULL;
    sc.cache_dir = "~/Library/Caches/bow/shaders";
    sc.enable_archive = true;
    sc.enable_hot_reload = (!_headless && _cfg.no_hot_reload == 0u && hasShaderBuild);

    NSError *err = nil;
    _sp = sp_create(_dev, &sc, &err);
    if (!_sp) {
        fprintf(stderr, "bow: [ShaderForge] sp_create failed (%s): %s\n",
                manifestPath ? manifestPath.UTF8String : "build/shaders.manifest.json",
                err ? err.localizedDescription.UTF8String : "unknown error");
        return NO;
    }

    if (_shaderHint) {
        if (![_shaderHint hasSuffix:@".metallib"]) {
            fprintf(stderr, "bow: --shader expects a .metallib when using ShaderForge (got %s)\n", _shaderHint.UTF8String);
            return NO;
        }
        if (!sp_load_library(_sp, "bow", _shaderHint.UTF8String, NULL, &err)) {
            fprintf(stderr, "bow: [ShaderForge] failed loading --shader %s: %s\n",
                    _shaderHint.UTF8String, err ? err.localizedDescription.UTF8String : "unknown error");
            return NO;
        }
    }

    _lib = sp_get_library(_sp, "bow");
    if (!_lib) {
        NSString *bp = [self findMetallibPathNamed:@"bow.metallib"];
        if (bp && sp_load_library(_sp, "bow", bp.UTF8String, NULL, &err)) {
            _lib = sp_get_library(_sp, "bow");
        }
    }
    if (!_lib) {
        fprintf(stderr, "bow: [ShaderForge] missing bow.metallib\n");
        return NO;
    }

    _pbrLib = sp_get_library(_sp, "pbr");
    if (!_pbrLib) {
        NSString *pp = [self findMetallibPathNamed:@"pbr.metallib"];
        if (pp && sp_load_library(_sp, "pbr", pp.UTF8String, NULL, &err)) {
            _pbrLib = sp_get_library(_sp, "pbr");
        }
    }
    if (!_pbrLib) {
        fprintf(stderr, "bow: [ShaderForge] missing pbr.metallib\n");
        return NO;
    }

    _vfxLib = sp_get_library(_sp, "vfx");
    _hordeLib = sp_get_library(_sp, "horde");
    _gameLib = sp_get_library(_sp, "game");
    if (!_gameLib) {
        NSString *gp = [self findMetallibPathNamed:@"game.metallib"];
        if (gp && sp_load_library(_sp, "game", gp.UTF8String, NULL, &err)) {
            _gameLib = sp_get_library(_sp, "game");
        }
    }
    if (!_gameLib) {
        fprintf(stderr, "bow: [ShaderForge] missing game.metallib\n");
        return NO;
    }
    _edRootDir = rootDir;
    _editorLib = sp_get_library(_sp, "editor");
    if (!_editorLib) {
        NSString *ep = [self findMetallibPathNamed:@"editor.metallib"];
        if (ep && sp_load_library(_sp, "editor", ep.UTF8String, NULL, &err)) {
            _editorLib = sp_get_library(_sp, "editor");
        }
    }
    if (!_editorLib) {
        _editorLib = [self loadMetallibNamed:@"editor.metallib"];
    }
    if (!_editorLib && (_cfg.editor_mode != 0u || _editorShotTarget != nil)) {
        fprintf(stderr, "bow: [ShaderForge] missing editor.metallib\n");
        return NO;
    }
    SpStats st = sp_get_stats(_sp);
    _spReloadGen = st.reload_gen;
    _spReloadErrors = st.reload_errors;
    return YES;
}

- (SpPsoHandle)registerRenderPSO:(const char *)label
                             lib:(const char *)lib
                              vs:(const char *)vs
                              fs:(const char *)fs
                           color:(MTLPixelFormat)cfmt
                           depth:(MTLPixelFormat)dfmt
                         samples:(NSUInteger)samples
                           blend:(int)blend
                         rgbOnly:(BOOL)rgbOnly
                    hasDebugView:(BOOL)hasDebugView
                       debugView:(uint32_t)debugView {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.label = [NSString stringWithUTF8String:label];
    d.rasterSampleCount = samples;
    d.depthAttachmentPixelFormat = dfmt;
    d.alphaToCoverageEnabled = NO;
    if (cfmt != MTLPixelFormatInvalid) {
        MTLRenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
        ca.pixelFormat = cfmt;
        if (rgbOnly) {
            ca.writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        }
        if (blend == 1) { // straight alpha
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
            ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        } else if (blend == 2) { // additive
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = MTLBlendFactorOne;
            ca.destinationRGBBlendFactor = MTLBlendFactorOne;
            ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
            ca.destinationAlphaBlendFactor = MTLBlendFactorOne;
        } else if (blend == 3) { // premultiplied alpha (PMA)
            ca.blendingEnabled = YES;
            ca.sourceRGBBlendFactor = MTLBlendFactorOne;
            ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
            ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
            ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        }
    }
    SpConstVal fc = sp_const_u32(BOW_FC_DEBUG_VIEW, debugView);
    SpRenderDesc rd = {
        .label       = label,
        .lib         = lib,
        .vs          = vs,
        .fs          = fs,
        .desc        = d,
        .consts      = hasDebugView ? &fc : NULL,
        .const_count = hasDebugView ? 1u : 0u,
        .fallback    = SP_INVALID_HANDLE,
        .priority    = SP_PRIO_BOOT,
    };
    SpPsoHandle h = sp_register_render(_sp, &rd, false);
    if (h == SP_INVALID_HANDLE) {
        const char *e = sp_last_error(_sp);
        fprintf(stderr, "bow: [ShaderForge] PSO %s (%s::%s/%s dv=%u) failed: %s\n",
                label, lib, vs, fs ? fs : "-", debugView, (e && e[0]) ? e : "unknown");
    }
    return h;
}

- (SpPsoHandle)registerRenderPSO:(const char *)label
                              vs:(const char *)vs
                              fs:(const char *)fs
                           color:(MTLPixelFormat)cfmt
                           depth:(MTLPixelFormat)dfmt
                         samples:(NSUInteger)samples
                           blend:(int)blend
                         rgbOnly:(BOOL)rgbOnly
                    hasDebugView:(BOOL)hasDebugView
                       debugView:(uint32_t)debugView {
    return [self registerRenderPSO:label lib:"bow" vs:vs fs:fs color:cfmt depth:dfmt
                           samples:samples blend:blend rgbOnly:rgbOnly
                      hasDebugView:hasDebugView debugView:debugView];
}

- (SpPsoHandle)registerComputePSO:(const char *)label lib:(const char *)lib fn:(const char *)fn {
    SpComputeDesc cd = {
        .label               = label,
        .lib                 = lib,
        .fn                  = fn,
        .min_tg_size         = 256u,
        .tg_multiple_of_simd = true,
        .priority            = SP_PRIO_BOOT,
    };
    SpPsoHandle h = sp_register_compute(_sp, &cd, false);
    if (h == SP_INVALID_HANDLE) {
        const char *e = sp_last_error(_sp);
        fprintf(stderr, "bow: [ShaderForge] compute PSO %s (%s::%s) failed: %s\n",
                label, lib, fn, (e && e[0]) ? e : "unknown");
    }
    return h;
}

- (BOOL)ensureDebugViewPSOs:(uint32_t)dv {
    if (dv >= BOW_DBG_VIEW_COUNT) return NO;
    const MTLPixelFormat hdr = MTLPixelFormatRGBA16Float;
    const MTLPixelFormat dep = MTLPixelFormatDepth32Float;
    if (!_hSky[dv])     _hSky[dv]     = [self registerRenderPSO:"bow.sky"        vs:"sky_vs"        fs:"sky_fs"        color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hTerrain[dv]) _hTerrain[dv] = [self registerRenderPSO:"bow.terrain"    vs:"terrain_vs"    fs:"terrain_fs"    color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hProp[dv])    _hProp[dv]    = [self registerRenderPSO:"bow.prop_v5"    vs:"prop_v5_vs"    fs:"prop_v5_fs"    color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hFol[dv])     _hFol[dv]     = [self registerRenderPSO:"bow.foliage_v5" vs:"foliage_v5_vs" fs:"foliage_v5_fs" color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hPlat[dv])    _hPlat[dv]    = [self registerRenderPSO:"bow.platform"   vs:"platform_vs"   fs:"platform_fs"   color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hArrow[dv])   _hArrow[dv]   = [self registerRenderPSO:"bow.arrow"      vs:"arrow_vs"      fs:"arrow_fs"      color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hGrass[dv])   _hGrass[dv]   = [self registerRenderPSO:"bow.grass"      vs:"grass_vs"      fs:"grass_fs"      color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hWater[dv])   _hWater[dv]   = [self registerRenderPSO:"bow.water"      vs:"water_vs"      fs:"water_fs"      color:hdr depth:dep samples:4 blend:1 rgbOnly:YES hasDebugView:YES debugView:dv];
    if (!_hVm[dv])      _hVm[dv]      = [self registerRenderPSO:"bow.viewmodel"  vs:"viewmodel_vs"  fs:"viewmodel_fs"  color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:YES debugView:dv];
    if (!_hComp[dv])    _hComp[dv]    = [self registerRenderPSO:"bow.composite"  vs:"fullscreen_vs" fs:"composite_fs"  color:MTLPixelFormatBGRA8Unorm_sRGB depth:MTLPixelFormatInvalid samples:1 blend:0 rgbOnly:NO hasDebugView:YES debugView:dv];
    return _hSky[dv] && _hTerrain[dv] && _hProp[dv] && _hFol[dv] && _hPlat[dv] &&
           _hArrow[dv] && _hGrass[dv] && _hWater[dv] && _hVm[dv] && _hComp[dv];
}

- (void)refreshActivePSOs {
    const uint32_t dv = _debugView;
    _pTerrShadow  = sp_get_render(_sp, _hTerrShadow);
    _pPropShadow  = sp_get_render(_sp, _hPropShadow);
    _pFolShadow   = sp_get_render(_sp, _hFolShadow);
    _pPlatShadow  = sp_get_render(_sp, _hPlatShadow);
    _pArrowShadow = sp_get_render(_sp, _hArrowShadow);
    _pPollen      = sp_get_render(_sp, _hPollen);
    _pTrail       = sp_get_render(_sp, _hTrail);
    _pBurst       = sp_get_render(_sp, _hBurst);
    _pBloomDown   = sp_get_render(_sp, _hBloomDown);
    _pBloomUp     = sp_get_render(_sp, _hBloomUp);

    _pSky     = sp_get_render(_sp, _hSky[dv]);
    _pTerrain = sp_get_render(_sp, _hTerrain[dv]);
    _pProp    = sp_get_render(_sp, _hProp[dv]);
    _pFol     = sp_get_render(_sp, _hFol[dv]);
    _pPlat    = sp_get_render(_sp, _hPlat[dv]);
    _pArrow   = sp_get_render(_sp, _hArrow[dv]);
    _pGrass   = sp_get_render(_sp, _hGrass[dv]);
    _pWater   = sp_get_render(_sp, _hWater[dv]);
    _pVm      = sp_get_render(_sp, _hVm[dv]);
    _pComp    = sp_get_render(_sp, _hComp[dv]);

    _pHeroPropShadow = _hHeroPropShadow ? sp_get_render(_sp, _hHeroPropShadow) : nil;
    _pHeroProp       = _hHeroProp       ? sp_get_render(_sp, _hHeroProp)       : nil;
    _pShrineBeam     = _hShrineBeam     ? sp_get_render(_sp, _hShrineBeam)     : nil;
    _pWindGuide      = _hWindGuide      ? sp_get_render(_sp, _hWindGuide)      : nil;
    _pAllyVolley     = _hAllyVolley     ? sp_get_render(_sp, _hAllyVolley)     : nil;
    _pWeatherMote    = _hWeatherMote    ? sp_get_render(_sp, _hWeatherMote)    : nil;
    _pOrb            = _hOrb            ? sp_get_render(_sp, _hOrb)            : nil;
    _pSealNode       = _hSealNode       ? sp_get_render(_sp, _hSealNode)       : nil;

    id<MTLLibrary> newGame = sp_get_library(_sp, "game");
    if (newGame && newGame != _gameLib) {
        _gameLib = newGame;
        if (_hudReady) (void)bow_hud_set_library(&_hud, _gameLib);
    }

    _pLabSky   = _hLabSky   ? sp_get_render(_sp, _hLabSky)   : nil;
    _pLabDisc  = _hLabDisc  ? sp_get_render(_sp, _hLabDisc)  : nil;
    _pLabSkirt = _hLabSkirt ? sp_get_render(_sp, _hLabSkirt) : nil;
    _pLabLure  = _hLabLure  ? sp_get_render(_sp, _hLabLure)  : nil;

    _pGtaoMain = _hGtaoMain ? sp_get_compute(_sp, _hGtaoMain) : nil;
    _pGtaoBlur = _hGtaoBlur ? sp_get_compute(_sp, _hGtaoBlur) : nil;
    _pVolSun   = _hVolSun   ? sp_get_compute(_sp, _hVolSun)   : nil;
    _pVolBlur  = _hVolBlur  ? sp_get_compute(_sp, _hVolBlur)  : nil;
}

- (BOOL)makeDummies {
    _dummyZeroBuf = [_dev newBufferWithLength:64u options:MTLResourceStorageModeShared];
    _dummyClusterBuf = [_dev newBufferWithLength:BOW_CLUSTER_BYTES options:MTLResourceStorageModeShared];
    if (!_dummyZeroBuf || !_dummyClusterBuf) return NO;
    memset(_dummyZeroBuf.contents, 0, 64u);
    memset(_dummyClusterBuf.contents, 0, BOW_CLUSTER_BYTES);

    // contactAoTex: 1x1 R8Unorm, neutral = 1.0 (lit; 0 = occluded per horde_host.h).
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:1 height:1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    _dummyAoTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyAoTex) return NO;
    const uint8_t aoLit = 255u;
    [_dummyAoTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&aoLit bytesPerRow:1];

    // rippleTex: 1x1 RG16Float, zeroed.
    td.pixelFormat = MTLPixelFormatRG16Float;
    _dummyRippleTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyRippleTex) return NO;
    const uint8_t zero8[8] = {0};
    [_dummyRippleTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero8 bytesPerRow:4];

    // distortTex: 1x1 RGBA16Float, zeroed.
    td.pixelFormat = MTLPixelFormatRGBA16Float;
    _dummyDistortTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyDistortTex) return NO;
    [_dummyDistortTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero8 bytesPerRow:8];

    // gtaoTex fallback: 1x1 RG16Float, neutral = (1.0, 1000.0) in IEEE-754 binary16.
    td.pixelFormat = MTLPixelFormatRG16Float;
    _dummyGtaoTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyGtaoTex) return NO;
    const uint16_t gtaoNeutral[2] = { 0x3C00u, 0x63D0u };
    [_dummyGtaoTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:gtaoNeutral bytesPerRow:4];

    // volSunTex fallback: 1x1 RGBA16Float, neutral = (0, 0, 0, 0).
    td.pixelFormat = MTLPixelFormatRGBA16Float;
    _dummyVolTex = [_dev newTextureWithDescriptor:td];
    if (!_dummyVolTex) return NO;
    [_dummyVolTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero8 bytesPerRow:8];

    // v7 editor PBR override identity buffer (14 * 32 B = 448 B) & 1x1 zero splat dummy.
    {
        EdMatOverride ident[ED_MAT_OVERRIDE_COUNT];
        for (uint32_t i = 0u; i < ED_MAT_OVERRIDE_COUNT; i++) ident[i] = ed_mat_override_default();
        _dummyMatOvBuf = [_dev newBufferWithBytes:ident length:sizeof(ident) options:MTLResourceStorageModeShared];
        if (!_dummyMatOvBuf) return NO;
        td.pixelFormat = MTLPixelFormatRGBA8Unorm;
        _dummySplatTex = [_dev newTextureWithDescriptor:td];
        if (!_dummySplatTex) return NO;
        [_dummySplatTex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zero8 bytesPerRow:4];
    }

    // depthTex fallback: 1x1 Depth32Float, cleared to 1.0.
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:1 height:1 mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _dummyDepthTex = [_dev newTextureWithDescriptor:dd];
    if (!_dummyDepthTex) return NO;
    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.depthAttachment.texture = _dummyDepthTex;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 1.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return YES;
}

- (BOOL)buildGeometry {
    // 1. Terrain 220x220 cells over [-220, 220] m (single source of truth via bow_terrain_height).
    const uint32_t N = 220u, V = N + 1u;
    const float half = 220.0f, step = (half * 2.0f) / (float)N;
    TerrainVert *tv = malloc(sizeof(TerrainVert) * (size_t)V * V);
    uint32_t *ti = malloc(sizeof(uint32_t) * (size_t)N * N * 6u);
    if (!tv || !ti) { free(tv); free(ti); return NO; }
    for (uint32_t iz = 0; iz < V; iz++) {
        float z = -half + (float)iz * step;
        for (uint32_t ix = 0; ix < V; ix++) {
            float x = -half + (float)ix * step;
            float y = bow_terrain_height(x, z);
            float pf = bow_path_factor(x, z);
            tv[iz * V + ix] = (TerrainVert){ x, y, z, 0, 1, 0, pf, 0 };
        }
    }
    for (uint32_t iz = 0; iz < V; iz++) {
        uint32_t zm = iz > 0 ? iz - 1 : 0, zp = iz + 1 < V ? iz + 1 : V - 1;
        for (uint32_t ix = 0; ix < V; ix++) {
            uint32_t xm = ix > 0 ? ix - 1 : 0, xp = ix + 1 < V ? ix + 1 : V - 1;
            float hx = (tv[iz * V + xp].py - tv[iz * V + xm].py) / ((float)(xp - xm) * step);
            float hz = (tv[zp * V + ix].py - tv[zm * V + ix].py) / ((float)(zp - zm) * step);
            V3 n = v3_norm(v3(-hx, 1.0f, -hz));
            tv[iz * V + ix].nx = n.x; tv[iz * V + ix].ny = n.y; tv[iz * V + ix].nz = n.z;
        }
    }
    uint32_t k = 0;
    for (uint32_t iz = 0; iz < N; iz++) {
        for (uint32_t ix = 0; ix < N; ix++) {
            uint32_t i00 = iz * V + ix, i10 = i00 + 1u, i01 = i00 + V, i11 = i01 + 1u;
            ti[k++] = i00; ti[k++] = i01; ti[k++] = i10;
            ti[k++] = i10; ti[k++] = i01; ti[k++] = i11;
        }
    }
    _terrVB = [_dev newBufferWithBytes:tv length:sizeof(TerrainVert) * (size_t)V * V options:MTLResourceStorageModeShared];
    _terrIB = [_dev newBufferWithBytes:ti length:sizeof(uint32_t) * (size_t)k options:MTLResourceStorageModeShared];
    _terrIdxCount = k;
    free(tv); free(ti);

    // 2. Deterministic props from bow_core, bucketed by kind + v5 UV/tangent-framed mesh bank.
    if (!world_meshes_v5_build(_dev, &_worldMesh)) {
        fprintf(stderr, "bow: world_meshes_v5_build failed\n");
        return NO;
    }
    BowProp all[BOW_MAX_PROPS];
    _totalProps = bow_filter_monument_props(all, bow_v3_fill_props(_world, all, BOW_MAX_PROPS));
    BowProp buckets[PROP_KIND_COUNT][BOW_MAX_PROPS];
    uint32_t bcnt[PROP_KIND_COUNT] = {0};
    for (uint32_t i = 0; i < _totalProps; i++) {
        uint32_t kd = all[i].kind;
        if (kd < PROP_KIND_COUNT) buckets[kd][bcnt[kd]++] = all[i];
    }
    for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
        _propInstCount[kd] = bcnt[kd];
        if (bcnt[kd]) _propInst[kd] = [_dev newBufferWithBytes:buckets[kd] length:sizeof(BowProp) * bcnt[kd] options:MTLResourceStorageModeShared];
    }

    // 2b. Elevated ancient limestone & timber archer platforms from bow_core (v4).
    _platCount = bow_v3_fill_platforms(_world, _plats, BOW_MAX_PLATFORMS);
    if (_platCount > BOW_MAX_PLATFORMS) _platCount = BOW_MAX_PLATFORMS;
    if (!platform_mesh_build(_dev, _plats, _platCount, &_platMesh)) {
        fprintf(stderr, "bow: platform_mesh_build failed\n");
        return NO;
    }

    // 3. ~85,000 wind-swaying grass blades, denser near the clearing/path/pond.
    GrassInst *gi = malloc(sizeof(GrassInst) * BOW_GRASS_TARGET);
    if (!gi) return NO;
    uint32_t rng = _cfg.seed ^ 0x67A55EEDu;
    uint32_t gc = 0, tries = 0;
    while (gc < BOW_GRASS_TARGET && tries < BOW_GRASS_TARGET * 7u) {
        tries++;
        float x = 0.0f, z = 0.0f;
        if (gc < 32000u) {
            float r = sqrtf(rng_f32(&rng)) * 42.0f;
            float a = rng_f32(&rng) * BOW_TAU;
            x = cosf(a) * r;
            z = sinf(a) * r + 4.0f;
        } else if (gc < 46000u) {
            /* Extra lush density along the spawn -> pond -> clearing corridor. */
            x = -26.0f + rng_f32(&rng) * 52.0f;
            z = -28.0f + rng_f32(&rng) * 68.0f;
        } else {
            float r = sqrtf(rng_f32(&rng)) * 72.0f;
            float a = rng_f32(&rng) * BOW_TAU;
            x = cosf(a) * r;
            z = sinf(a) * r;
        }
        float y = bow_terrain_height(x, z);
        if (y < 0.45f || y > 16.0f) continue;
        if (bow_path_factor(x, z) > 0.16f) continue;
        if (point_in_platform(x, z, _plats, _platCount, 0.40f)) continue;
        float hx = (bow_terrain_height(x + 0.6f, z) - bow_terrain_height(x - 0.6f, z)) / 1.2f;
        float hz = (bow_terrain_height(x, z + 0.6f) - bow_terrain_height(x, z - 0.6f)) / 1.2f;
        if (hx * hx + hz * hz > 0.18f) continue;
        float h = 0.30f + rng_f32(&rng) * 0.38f;
        float w = 0.080f + rng_f32(&rng) * 0.052f;
        gi[gc++] = (GrassInst){
            x, y - 0.03f, z,
            rng_f32(&rng) * BOW_TAU,
            h, w,
            0.08f + rng_f32(&rng) * 0.22f,
            rng_f32(&rng)
        };
    }
    _grassCount = gc;
    _grassBuf = [_dev newBufferWithBytes:gi length:sizeof(GrassInst) * (size_t)gc options:MTLResourceStorageModeShared];
    free(gi);

    // 3b. ~5,000 meadow wildflowers (FOL_WILDFLOWER, r < 75 m, organic drifts).
    {
        BowProp *wf = malloc(sizeof(BowProp) * BOW_WILDFLOWER_TARGET);
        if (!wf) return NO;
        uint32_t wrng = _cfg.seed ^ 0xF10E25A1u;
        uint32_t wc = 0u, wtries = 0u;
        while (wc < BOW_WILDFLOWER_TARGET && wtries < BOW_WILDFLOWER_TARGET * 14u) {
            wtries++;
            float maxR = (wc < 2600u) ? 46.0f : 75.0f;
            float r = sqrtf(rng_f32(&wrng)) * maxR;
            float a = rng_f32(&wrng) * BOW_TAU;
            float x = cosf(a) * r, z = sinf(a) * r;
            float pdx = x - BOW_POND_X, pdz = z - BOW_POND_Z;
            if (pdx * pdx + pdz * pdz < 15.5f * 15.5f) continue;
            float y = bow_terrain_height(x, z);
            if (y < 0.70f || y > 15.0f) continue;
            if (bow_path_factor(x, z) > 0.14f) continue;
            /* Soft patch mask so flowers gather in natural sunlit meadow drifts. */
            float patch = 0.5f + 0.5f * sinf(x * 0.17f + 0.6f) * cosf(z * 0.15f - 0.4f);
            if (rng_f32(&wrng) > 0.18f + 0.82f * patch * patch) continue;
            if (point_in_platform(x, z, _plats, _platCount, 0.50f)) continue;
            float hx = (bow_terrain_height(x + 0.6f, z) - bow_terrain_height(x - 0.6f, z)) / 1.2f;
            float hz = (bow_terrain_height(x, z + 0.6f) - bow_terrain_height(x, z - 0.6f)) / 1.2f;
            if (hx * hx + hz * hz > 0.16f) continue;
            float sc = 0.65f + rng_f32(&wrng) * 0.70f;
            wf[wc++] = (BowProp){
                .x = x, .y = y - 0.03f, .z = z,
                .scale = sc,
                .yaw = rng_f32(&wrng) * BOW_TAU,
                .kind = FOL_WILDFLOWER,
                .tint = rng_f32(&wrng),
                .radius = 0.35f * sc,
            };
        }
        _scatterCount[WV5_SCATTER_WILDFLOWER] = wc;
        if (wc > 0u) {
            _scatterInst[WV5_SCATTER_WILDFLOWER] = [_dev newBufferWithBytes:wf length:sizeof(BowProp) * (size_t)wc options:MTLResourceStorageModeShared];
        }
        free(wf);
    }

    // 3c. ~2,800 pond-shore reeds & scattered meadow tall-grass tufts (FOL_GRASS_REED).
    {
        BowProp *rd = malloc(sizeof(BowProp) * BOW_REED_TARGET);
        if (!rd) return NO;
        uint32_t rrng = _cfg.seed ^ 0x2EED5B07u;
        uint32_t rc = 0u, rtries = 0u;
        const uint32_t shoreTarget = 2000u;
        while (rc < shoreTarget && rtries < shoreTarget * 18u) {
            rtries++;
            float a = rng_f32(&rrng) * BOW_TAU;
            /* Organic shoreline clumping leaving natural open sightlines to the water. */
            float clump = 0.5f + 0.5f * sinf(a * 5.0f + 0.8f) * cosf(a * 3.0f - 0.3f);
            if (rng_f32(&rrng) > 0.22f + 0.78f * clump) continue;
            float r = 7.0f + rng_f32(&rrng) * 16.0f;
            float x = BOW_POND_X + cosf(a) * r;
            float z = BOW_POND_Z + sinf(a) * r;
            float y = bow_terrain_height(x, z);
            if (y < -0.25f || y > 0.85f) continue;
            if (bow_path_factor(x, z) > 0.20f) continue;
            if (point_in_platform(x, z, _plats, _platCount, 0.35f)) continue;
            float hx = (bow_terrain_height(x + 0.5f, z) - bow_terrain_height(x - 0.5f, z)) / 1.0f;
            float hz = (bow_terrain_height(x, z + 0.5f) - bow_terrain_height(x, z - 0.5f)) / 1.0f;
            if (hx * hx + hz * hz > 0.48f) continue;
            float sc = 0.75f + rng_f32(&rrng) * 0.80f;
            rd[rc++] = (BowProp){
                .x = x, .y = y - 0.04f, .z = z,
                .scale = sc,
                .yaw = rng_f32(&rrng) * BOW_TAU,
                .kind = FOL_GRASS_REED,
                .tint = rng_f32(&rrng),
                .radius = 0.40f * sc,
            };
        }
        rtries = 0u;
        while (rc < BOW_REED_TARGET && rtries < BOW_REED_TARGET * 10u) {
            rtries++;
            float r = sqrtf(rng_f32(&rrng)) * 68.0f;
            float a = rng_f32(&rrng) * BOW_TAU;
            float x = cosf(a) * r, z = sinf(a) * r;
            float y = bow_terrain_height(x, z);
            if (y < 0.55f || y > 14.0f) continue;
            if (bow_path_factor(x, z) > 0.16f) continue;
            if (point_in_platform(x, z, _plats, _platCount, 0.45f)) continue;
            float hx = (bow_terrain_height(x + 0.6f, z) - bow_terrain_height(x - 0.6f, z)) / 1.2f;
            float hz = (bow_terrain_height(x, z + 0.6f) - bow_terrain_height(x, z - 0.6f)) / 1.2f;
            if (hx * hx + hz * hz > 0.20f) continue;
            float sc = 0.65f + rng_f32(&rrng) * 0.60f;
            rd[rc++] = (BowProp){
                .x = x, .y = y - 0.03f, .z = z,
                .scale = sc,
                .yaw = rng_f32(&rrng) * BOW_TAU,
                .kind = FOL_GRASS_REED,
                .tint = rng_f32(&rrng),
                .radius = 0.35f * sc,
            };
        }
        _scatterCount[WV5_SCATTER_REED] = rc;
        if (rc > 0u) {
            _scatterInst[WV5_SCATTER_REED] = [_dev newBufferWithBytes:rd length:sizeof(BowProp) * (size_t)rc options:MTLResourceStorageModeShared];
        }
        free(rd);
    }

    // 4. Subdivided reflective pond water quad covering (-11, -6) basin.
    const uint32_t WN = 64u, WV = WN + 1u;
    const float wx0 = -32.0f, wz0 = -28.0f, ws = 42.0f / (float)WN;
    WaterVert *wv = malloc(sizeof(WaterVert) * (size_t)WV * WV);
    uint32_t *wi = malloc(sizeof(uint32_t) * (size_t)WN * WN * 6u);
    if (!wv || !wi) { free(wv); free(wi); return NO; }
    for (uint32_t iz = 0; iz < WV; iz++) {
        float z = wz0 + (float)iz * ws;
        for (uint32_t ix = 0; ix < WV; ix++) {
            float x = wx0 + (float)ix * ws;
            wv[iz * WV + ix] = (WaterVert){ x, z, bow_terrain_height(x, z), 0.0f };
        }
    }
    uint32_t wk = 0;
    for (uint32_t iz = 0; iz < WN; iz++) {
        for (uint32_t ix = 0; ix < WN; ix++) {
            uint32_t i00 = iz * WV + ix, i10 = i00 + 1u, i01 = i00 + WV, i11 = i01 + 1u;
            wi[wk++] = i00; wi[wk++] = i01; wi[wk++] = i10;
            wi[wk++] = i10; wi[wk++] = i01; wi[wk++] = i11;
        }
    }
    _waterVB = [_dev newBufferWithBytes:wv length:sizeof(WaterVert) * (size_t)WV * WV options:MTLResourceStorageModeShared];
    _waterIB = [_dev newBufferWithBytes:wi length:sizeof(uint32_t) * (size_t)wk options:MTLResourceStorageModeShared];
    _waterIdxCount = wk;
    free(wv); free(wi);

    // 5. Dynamic bow & arrow viewmodel + instanced 3D world arrow mesh.
    MeshBuf vm = build_viewmodel_mesh();
    _vmVertCount = vm.len;
    _vmVB = [_dev newBufferWithBytes:vm.v length:sizeof(MeshVert) * vm.len options:MTLResourceStorageModeShared];
    free(vm.v);

    MeshBuf am = build_arrow_mesh();
    _arrowVertCount = am.len;
    _arrowVB = [_dev newBufferWithBytes:am.v length:sizeof(MeshVert) * am.len options:MTLResourceStorageModeShared];
    free(am.v);

    if (![self buildHeroAndRuinProps]) {
        fprintf(stderr, "bow: buildHeroAndRuinProps failed\n");
        return NO;
    }

    return _terrVB && _terrIB && _grassBuf && _waterVB && _waterIB && _vmVB && _arrowVB;
}

- (BOOL)buildHeroAndRuinProps {
    if (!hero_props_load(_dev, NULL, &_heroProps)) return NO;
    if (_heroProps.totalVertices > 0u && _heroProps.vb) {
        const WorldVertV5 *src = (const WorldVertV5 *)_heroProps.vb.contents;
        size_t nv = (size_t)_heroProps.totalVertices;
        WbHeroPropVert *dst = malloc(sizeof(WbHeroPropVert) * nv);
        if (!dst) return NO;
        for (size_t i = 0u; i < nv; i++) {
            const WorldVertV5 *s = &src[i];
            uint32_t pbrMat = s->meta & 0xFFu;
            uint32_t flags  = (s->meta >> 24u) & 0xFFu;
            uint32_t partId = (flags >> HERO_PROP_PART_SHIFT) & HERO_PROP_PART_MASK;
            BOOL isGlow     = (flags & HERO_PROP_FLAG_GLOW) != 0u;
            float ao        = (float)((s->color_rgba8 >> 24u) & 0xFFu) * (1.0f / 255.0f);
            uint32_t matId = 0u, emU8 = 0u, roughU8 = 205u;
            if (isGlow) {
                matId = 3u;
                emU8 = (uint32_t)clampf_bow(s->uv_scale * 255.0f, 40.0f, 255.0f);
                roughU8 = 64u;
            } else if (pbrMat == (uint32_t)PBR_MAT_FORGED_METAL) {
                matId = 1u; roughU8 = 90u;
            } else if (pbrMat == (uint32_t)PBR_MAT_MOSS) {
                matId = 2u; roughU8 = 230u;
            } else if (pbrMat == (uint32_t)PBR_MAT_CLIFF_ROCK) {
                matId = 4u; roughU8 = 160u;
            }
            dst[i] = (WbHeroPropVert){
                .px = s->px, .py = s->py, .pz = s->pz, .u = s->u,
                .nx = s->nx, .ny = s->ny, .nz = s->nz, .v = s->v,
                .ao = ao,
                .color_rgba8 = (s->color_rgba8 & 0x00FFFFFFu) | (roughU8 << 24u),
                .meta = matId | (partId << 8u) | (emU8 << 16u),
                .pad0 = 0u,
            };
        }
        _heroWbVB = [_dev newBufferWithBytes:dst length:sizeof(WbHeroPropVert) * nv options:MTLResourceStorageModeShared];
        free(dst);
        if (!_heroWbVB) return NO;
    }

    // Optional environmental storytelling ruins (assets/props_ruins/*.pjson; see kRuinFiles).
    WbHeroPropVert *rv[BOW_RUIN_KIND_COUNT] = {0};
    uint32_t *ri[BOW_RUIN_KIND_COUNT] = {0};
    uint32_t rnv[BOW_RUIN_KIND_COUNT] = {0}, rni[BOW_RUIN_KIND_COUNT] = {0};
    uint32_t totV = 0u, totI = 0u;
    for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) {
        NSString *p = find_asset_file(kRuinFiles[k]);
        if (p && load_ruin_pjson(p, &rv[k], &rnv[k], &ri[k], &rni[k])) {
            _ruinSlice[k] = (WorldMeshSliceV5){
                .indexOffset = totI, .indexCount = rni[k],
                .baseVertex = totV, .vertexCount = rnv[k],
            };
            totV += rnv[k];
            totI += rni[k];
        }
    }
    if (totV > 0u && totI > 0u) {
        WbHeroPropVert *allV = malloc(sizeof(WbHeroPropVert) * (size_t)totV);
        uint32_t *allI = malloc(sizeof(uint32_t) * (size_t)totI);
        if (allV && allI) {
            for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) {
                if (rnv[k] > 0u) {
                    memcpy(allV + _ruinSlice[k].baseVertex, rv[k], sizeof(WbHeroPropVert) * rnv[k]);
                    memcpy(allI + _ruinSlice[k].indexOffset, ri[k], sizeof(uint32_t) * rni[k]);
                }
            }
            _ruinVB = [_dev newBufferWithBytes:allV length:sizeof(WbHeroPropVert) * (size_t)totV options:MTLResourceStorageModeShared];
            _ruinIB = [_dev newBufferWithBytes:allI length:sizeof(uint32_t) * (size_t)totI options:MTLResourceStorageModeShared];
        }
        free(allV); free(allI);
    }
    for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) { free(rv[k]); free(ri[k]); }

    memset(_ruinInstCount, 0, sizeof(_ruinInstCount));
    /* 1. Sunken Fourth Ring half-submerged in the Mirror Tarn at (-12.5, -0.35, -7.5). */
    _ruinInst[RUIN_FOURTH_RING][0] = (WbHeroPropInst){
        .px = -12.5f, .py = -0.35f, .pz = -7.5f, .scale = 1.15f,
        .yaw = 0.55f, .purity = 0.65f, .pulse = 0.0f, .pivot_y = 0.0f,
        .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 101u, .pad0 = 0u,
    };
    _ruinInstCount[RUIN_FOURTH_RING] = 1u;

    /* 2. Fallen Watcher Statues near the watchtowers & northern arch. */
    const float watchers[4][4] = {
        { -7.5f, -38.5f,  0.32f, 1.15f },
        {  7.8f, -38.0f, -0.38f, 1.10f },
        { -22.5f, 10.5f,  1.05f, 1.00f },
        {  21.0f,  9.5f, -1.10f, 1.05f },
    };
    for (uint32_t i = 0u; i < 4u; i++) {
        float x = watchers[i][0], z = watchers[i][1];
        _ruinInst[RUIN_WATCHER_STATUE][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.12f, .pz = z, .scale = watchers[i][3],
            .yaw = watchers[i][2], .purity = 0.45f, .pulse = 0.0f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 200u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_WATCHER_STATUE] = 4u;

    /* 3. Broken ruin arches framing the path & shrine approaches. */
    const float arches[4][4] = {
        { -7.2f,  17.0f,  0.38f, 1.15f },
        { 24.5f,  22.0f,  1.15f, 1.05f },
        { 26.0f, -18.5f,  0.95f, 1.10f },
        {-28.0f, -26.0f, -0.85f, 1.10f },
    };
    for (uint32_t i = 0u; i < 4u; i++) {
        float x = arches[i][0], z = arches[i][1];
        _ruinInst[RUIN_ARCH_BROKEN][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.15f, .pz = z, .scale = arches[i][3],
            .yaw = arches[i][2], .purity = 0.50f, .pulse = 0.0f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 300u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_ARCH_BROKEN] = 4u;

    /* 4. Ancient braziers along the overlook path & flanking the 4 shrines. */
    const float braziers[8][3] = {
        { -3.8f,  26.5f, 0.0f },
        {  3.8f,  26.5f, 0.8f },
        { -4.6f, -33.0f, 1.2f },
        {  4.6f, -33.0f, 2.0f },
        { 32.5f,  16.5f, 0.4f },
        { 36.5f, -21.0f, 1.1f },
        { -6.5f, -17.0f, 2.4f },
        {-36.0f, -30.5f, 0.9f },
    };
    for (uint32_t i = 0u; i < 8u; i++) {
        float x = braziers[i][0], z = braziers[i][1];
        _ruinInst[RUIN_ANCIENT_BRAZIER][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.05f, .pz = z, .scale = 1.05f,
            .yaw = braziers[i][2], .purity = 0.72f, .pulse = 0.15f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 400u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_ANCIENT_BRAZIER] = 8u;

    /* 5. Fallen Colossus Skulls: half-buried NW/NE landmarks facing into the valley. */
    const float skulls[2][4] = {
        { -35.0f, -21.0f,  0.78f, 1.15f },
        {  34.0f, -14.5f, -0.82f, 0.95f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = skulls[i][0], z = skulls[i][1];
        _ruinInst[RUIN_FALLEN_COLOSSUS_SKULL][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.25f, .pz = z, .scale = skulls[i][3],
            .yaw = skulls[i][2], .purity = 0.12f, .pulse = 0.10f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 500u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_FALLEN_COLOSSUS_SKULL] = 2u;

    /* 6. Watcher Banners: flanking overlook path, watchtower approaches & Meridian Arch. */
    const float banners[12][4] = {
        {  -5.2f,  28.5f,  0.25f, 1.05f },
        {   5.5f,  28.2f, -0.25f, 1.05f },
        {  -4.2f,  21.5f,  0.30f, 1.00f },
        {   7.0f,  19.5f, -0.35f, 1.00f },
        {  10.0f,  17.8f, -0.55f, 1.05f },
        { -18.6f,  19.5f,  0.55f, 1.05f },
        {  15.2f,   5.2f, -0.75f, 1.00f },
        { -33.8f,  -4.5f,  0.95f, 1.00f },
        {  -5.8f, -42.5f,  0.18f, 1.15f },
        {   5.8f, -42.5f, -0.18f, 1.15f },
        {  -9.5f, -46.0f,  0.35f, 1.10f },
        {   9.5f, -46.0f, -0.35f, 1.10f },
    };
    for (uint32_t i = 0u; i < 12u; i++) {
        float x = banners[i][0], z = banners[i][1];
        _ruinInst[RUIN_WATCHER_BANNER][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.10f, .pz = z, .scale = banners[i][3],
            .yaw = banners[i][2], .purity = 0.85f, .pulse = 0.0f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 600u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_WATCHER_BANNER] = 12u;

    /* 7. Stone Lanterns: warm glowing mossy lanterns along path, Tarn shore & shrine approaches. */
    const float lanterns[12][3] = {
        {  -3.6f,  31.0f,  0.20f },
        {   4.6f,  31.2f, -0.20f },
        {  -3.4f,  13.5f,  0.45f },
        {   8.2f,  12.0f, -0.50f },
        {   3.3f,   4.0f,  0.15f },
        {   9.8f,  -1.0f, -0.35f },
        {   3.4f, -22.0f,  0.30f },
        {   9.5f, -24.0f, -0.40f },
        {  -4.0f,   7.5f,  0.85f },
        { -18.5f, -21.5f,  1.10f },
        {  31.0f,  10.5f, -0.60f },
        {  39.5f, -18.0f, -1.05f },
    };
    for (uint32_t i = 0u; i < 12u; i++) {
        float x = lanterns[i][0], z = lanterns[i][1];
        _ruinInst[RUIN_STONE_LANTERN][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.06f, .pz = z, .scale = 1.05f,
            .yaw = lanterns[i][2], .purity = 0.90f, .pulse = 0.20f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 700u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_STONE_LANTERN] = 12u;

    /* 8. Rift Obelisks: ominous crimson-fissured ring framing the northern sanctum (|x| >= 8). */
    const float obelisks[6][4] = {
        { -12.0f, -52.0f,  0.35f, 1.10f },
        {  12.0f, -52.0f, -0.35f, 1.10f },
        { -26.0f, -45.0f,  0.72f, 1.05f },
        {  26.0f, -45.0f, -0.72f, 1.05f },
        { -36.0f, -58.0f,  0.95f, 1.20f },
        {  36.0f, -58.0f, -0.95f, 1.20f },
    };
    for (uint32_t i = 0u; i < 6u; i++) {
        float x = obelisks[i][0], z = obelisks[i][1];
        _ruinInst[RUIN_RIFT_OBELISK][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.30f, .pz = z, .scale = obelisks[i][3],
            .yaw = obelisks[i][2], .purity = 0.0f, .pulse = 0.35f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 800u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_RIFT_OBELISK] = 6u;

    /* 9. Golden Waygates: framing the east Amber Grove trail & west Tarn Sanctuary approach. */
    const float waygates[2][4] = {
        {  27.5f, 13.0f,  1.42f, 1.05f },
        { -17.5f,  9.5f, -0.68f, 1.05f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = waygates[i][0], z = waygates[i][1];
        _ruinInst[RUIN_GOLDEN_WAYGATE][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.18f, .pz = z, .scale = waygates[i][3],
            .yaw = waygates[i][2], .purity = 0.92f, .pulse = 0.10f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 900u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_GOLDEN_WAYGATE] = 2u;

    /* 10. Watcher Cairns: solemn memorials near overlook, west flank & northern arch. */
    const float cairns[4][4] = {
        {  -6.8f,  33.0f,  0.45f, 1.00f },
        { -33.0f,   4.5f,  1.15f, 1.05f },
        { -12.5f, -36.5f,  0.35f, 1.05f },
        {  12.5f, -36.0f, -0.40f, 1.00f },
    };
    for (uint32_t i = 0u; i < 4u; i++) {
        float x = cairns[i][0], z = cairns[i][1];
        _ruinInst[RUIN_WATCHER_CAIRN][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.12f, .pz = z, .scale = cairns[i][3],
            .yaw = cairns[i][2], .purity = 0.78f, .pulse = 0.05f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1000u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_WATCHER_CAIRN] = 4u;

    /* 11. Obsidian Spire Clusters: jagged volcanic-basalt ring around the northern Rift sanctum. */
    const float spires[8][4] = {
        { -17.5f, -62.0f,  0.40f, 1.15f },
        {  17.5f, -62.0f, -0.45f, 1.15f },
        { -31.0f, -68.0f,  1.10f, 1.25f },
        {  31.0f, -68.0f, -1.05f, 1.25f },
        { -44.0f, -50.0f,  1.45f, 1.15f },
        {  44.0f, -50.0f, -1.40f, 1.15f },
        { -19.0f, -41.0f,  0.60f, 0.95f },
        {  19.0f, -41.0f, -0.60f, 0.95f },
    };
    for (uint32_t i = 0u; i < 8u; i++) {
        float x = spires[i][0], z = spires[i][1];
        _ruinInst[RUIN_OBSIDIAN_SPIRE_CLUSTER][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.35f, .pz = z, .scale = spires[i][3],
            .yaw = spires[i][2], .purity = 0.0f, .pulse = 0.25f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 1100u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_OBSIDIAN_SPIRE_CLUSTER] = 8u;

    /* 12. Ancient Sundials: spawn overlook (off-path) & Pond-West Sanctuary approach. */
    const float sundials[2][4] = {
        {   7.8f, 32.2f, -0.25f, 1.00f },
        { -24.0f,  3.5f,  0.65f, 1.05f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = sundials[i][0], z = sundials[i][1];
        _ruinInst[RUIN_ANCIENT_SUNDIAL][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.12f, .pz = z, .scale = sundials[i][3],
            .yaw = sundials[i][2], .purity = 0.90f, .pulse = 0.10f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1200u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_ANCIENT_SUNDIAL] = 2u;

    /* 13. Dawn Ballistas (4): mounted on forward-facing corners of 4 watchtower decks
     *     at exact platform.top_y, facing north toward the Meridian Arch / Orrery (0, -48),
     *     clear of jump-pad landing zones, steps, relics, and sky-bridge entrances. */
    for (uint32_t i = 0u; i < 4u; i++) {
        float x = kValleyBallistas[i][0], z = kValleyBallistas[i][1];
        float tcx = kValleyBallistas[i][2], tcz = kValleyBallistas[i][3];
        float deck_y = bow_terrain_height(tcx, tcz) + kValleyBallistas[i][4];
        for (uint32_t p = 0u; p < _platCount; p++) {
            if (_plats[p].kind == PLAT_TOWER &&
                fabsf(_plats[p].cx - tcx) < 0.5f &&
                fabsf(_plats[p].cz - tcz) < 0.5f) {
                deck_y = _plats[p].top_y;
                break;
            }
        }
        /* Local +Z is the ballista's forward bow-arm nose; wb_rot_y maps +Z -> (sin, 0, cos). */
        float yaw = atan2f(0.0f - x, -48.0f - z);
        _ruinInst[RUIN_DAWN_BALLISTA][i] = (WbHeroPropInst){
            .px = x, .py = deck_y, .pz = z, .scale = kValleyBallistas[i][5],
            .yaw = yaw, .purity = 0.92f, .pulse = 0.08f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1300u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_DAWN_BALLISTA] = 4u;

    /* 14. Fallen Orrery Gears (3): half-buried shattered golden astrolabe cogwheels (sink 0.30 m). */
    const float gears[3][4] = {
        {  15.0f, -21.0f, -0.52f, 1.00f },
        { -30.5f, -38.0f,  0.68f, 1.05f },
        {  28.5f,  -6.5f, -1.12f, 0.95f },
    };
    for (uint32_t i = 0u; i < 3u; i++) {
        float x = gears[i][0], z = gears[i][1];
        _ruinInst[RUIN_FALLEN_ORRERY_GEAR][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.30f, .pz = z, .scale = gears[i][3],
            .yaw = gears[i][2], .purity = 0.78f, .pulse = 0.10f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1400u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_FALLEN_ORRERY_GEAR] = 3u;

    /* 15. Watcher Bell Frames (2): gilded-bronze sanctuary vigil-bells (east Amber Grove & west Tarn). */
    const float bells[2][4] = {
        {  21.5f, 15.8f, -0.75f, 1.00f },
        { -23.0f, 15.5f,  0.82f, 1.00f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = bells[i][0], z = bells[i][1];
        _ruinInst[RUIN_WATCHER_BELL_FRAME][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.12f, .pz = z, .scale = bells[i][3],
            .yaw = bells[i][2], .purity = 0.88f, .pulse = 0.06f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1500u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_WATCHER_BELL_FRAME] = 2u;

    /* 16. Magma Fissure Vents (6): molten-crimson volcanic vents in the northern Rift sanctum
     *     (z in [-70, -40], |x| in [10, 44], central arch |x| < 9 open, sink 0.25 m). */
    const float vents[6][4] = {
        { -11.5f, -60.0f,  0.35f, 1.00f },
        {  11.5f, -60.0f, -0.40f, 1.00f },
        { -25.0f, -54.5f,  1.15f, 1.10f },
        {  25.0f, -54.5f, -1.05f, 1.05f },
        { -34.5f, -46.5f,  0.72f, 1.00f },
        {  34.5f, -46.5f, -0.80f, 1.05f },
    };
    for (uint32_t i = 0u; i < 6u; i++) {
        float x = vents[i][0], z = vents[i][1];
        _ruinInst[RUIN_MAGMA_FISSURE_VENT][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.25f, .pz = z, .scale = vents[i][3],
            .yaw = vents[i][2], .purity = 0.0f, .pulse = 0.45f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 1600u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_MAGMA_FISSURE_VENT] = 6u;

    /* 17. Titan Sun Arrows (2): 10.5 m monumental golden arrows flanking the valley (sink 0.25 m). */
    const float sunArrows[2][4] = {
        {  11.5f,   8.0f, -0.45f, 1.00f },
        { -12.0f, -28.0f,  0.55f, 1.00f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = sunArrows[i][0], z = sunArrows[i][1];
        _ruinInst[RUIN_TITAN_SUN_ARROW][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.25f, .pz = z, .scale = sunArrows[i][3],
            .yaw = sunArrows[i][2], .purity = 0.95f, .pulse = 0.18f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 1700u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_TITAN_SUN_ARROW] = 2u;

    /* 18. Rift Ribcage Arches (2): walk-through 9x5.8x7.5 m arches framing NW/NE Rift approaches (sink 0.25 m). */
    const float ribArches[2][4] = {
        { -18.0f, -48.5f,  0.35f, 0.95f },
        {  18.0f, -48.5f, -0.35f, 0.95f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = ribArches[i][0], z = ribArches[i][1];
        _ruinInst[RUIN_RIFT_RIBCAGE_ARCH][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.25f, .pz = z, .scale = ribArches[i][3],
            .yaw = ribArches[i][2], .purity = 0.0f, .pulse = 0.30f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 1800u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_RIFT_RIBCAGE_ARCH] = 2u;

    /* 19. Ruined Colonnades (3): mossy broken temple colonnades flanking east & west ridges (sink 0.18 m). */
    const float colonnades[3][4] = {
        {  36.0f,   1.0f,  1.48f, 1.00f },
        { -30.0f,  24.0f, -1.15f, 1.00f },
        {  34.0f, -34.0f,  0.85f, 1.00f },
    };
    for (uint32_t i = 0u; i < 3u; i++) {
        float x = colonnades[i][0], z = colonnades[i][1];
        _ruinInst[RUIN_RUINED_COLONNADE][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.18f, .pz = z, .scale = colonnades[i][3],
            .yaw = colonnades[i][2], .purity = 0.62f, .pulse = 0.0f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1900u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_RUINED_COLONNADE] = 3u;

    /* 20. Sun Altar Daises (2): sacred 8-point sun-compass altars on overlook/sanctuary terraces (sink 0.15 m). */
    const float altars[2][4] = {
        { -12.5f,  32.5f,  0.30f, 1.00f },
        {  18.5f,  33.5f, -0.35f, 1.00f },
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = altars[i][0], z = altars[i][1];
        _ruinInst[RUIN_SUN_ALTAR_DAIS][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.15f, .pz = z, .scale = altars[i][3],
            .yaw = altars[i][2], .purity = 0.92f, .pulse = 0.12f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 2000u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_SUN_ALTAR_DAIS] = 2u;

    /* 21. Oathwood Bow Shrines (2): sacred reliquaries at southern overlook & west Mirror Tarn (sink 0.08 m). */
    const float bowShrines[2][4] = {
        {   6.8f,  37.2f, -2.01f, 1.00f }, /* overlook east, facing spawn (0, 34) */
        { -28.0f,   7.5f,  2.24f, 1.00f }, /* west Mirror Tarn sanctuary, facing Tarn (-11, -6) */
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = bowShrines[i][0], z = bowShrines[i][1];
        _ruinInst[RUIN_OATHWOOD_BOW_SHRINE][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.08f, .pz = z, .scale = bowShrines[i][3],
            .yaw = bowShrines[i][2], .purity = 0.94f, .pulse = 0.14f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 2100u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_OATHWOOD_BOW_SHRINE] = 2u;

    /* 22. Dawn War Tents (2): royal-crimson & ivory command tents flanking southern camp
     *     (z in [30, 44], |x| in [11, 24], local +Z front opening facing inward toward (0, 34), sink 0.12 m). */
    const float warTents[2][4] = {
        { -19.5f,  39.0f,  1.82f, 1.00f }, /* west camp, atan2(19.5, -5.0) */
        {  16.0f,  42.5f, -2.06f, 1.00f }, /* east camp, atan2(-16.0, -8.5) */
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = warTents[i][0], z = warTents[i][1];
        _ruinInst[RUIN_DAWN_WAR_TENT][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.12f, .pz = z, .scale = warTents[i][3],
            .yaw = warTents[i][2], .purity = 0.92f, .pulse = 0.06f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 2200u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_DAWN_WAR_TENT] = 2u;

    /* 23. Ancient Bridge Pylons (4): astrolabe-lantern sentinels flanking Meridian Arch approach
     *     & mid-valley trail (sink 0.12 m). */
    const float bridgePylons[4][4] = {
        { -12.5f, -42.0f,  0.25f, 1.00f }, /* Meridian Arch approach west */
        {  13.0f, -42.0f, -0.25f, 1.00f }, /* Meridian Arch approach east */
        {  -5.8f, -28.5f,  0.25f, 1.00f }, /* mid-north valley trail west */
        {  11.5f,  -4.0f, -0.40f, 1.00f }, /* mid-valley trail east (near Span B) */
    };
    for (uint32_t i = 0u; i < 4u; i++) {
        float x = bridgePylons[i][0], z = bridgePylons[i][1];
        _ruinInst[RUIN_ANCIENT_BRIDGE_PYLON][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.12f, .pz = z, .scale = bridgePylons[i][3],
            .yaw = bridgePylons[i][2], .purity = 0.88f, .pulse = 0.16f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 2300u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_ANCIENT_BRIDGE_PYLON] = 4u;

    /* 24. Eclipse Monolith Gates (2): 7.2x6.8x2.4 m twin-fang obsidian gates (4.07 m clear passage)
     *     framing the far-north NW & NE Rift sanctum (z in [-72, -52], |x| >= 15, sink 0.22 m). */
    const float eclipseGates[2][4] = {
        { -24.0f, -66.0f,  0.93f, 1.00f }, /* NW Rift sanctum, facing (0, -48) */
        {  24.0f, -66.0f, -0.93f, 1.00f }, /* NE Rift sanctum, facing (0, -48) */
    };
    for (uint32_t i = 0u; i < 2u; i++) {
        float x = eclipseGates[i][0], z = eclipseGates[i][1];
        _ruinInst[RUIN_ECLIPSE_MONOLITH_GATE][i] = (WbHeroPropInst){
            .px = x, .py = bow_terrain_height(x, z) - 0.22f, .pz = z, .scale = eclipseGates[i][3],
            .yaw = eclipseGates[i][2], .purity = 0.0f, .pulse = 0.35f, .pivot_y = 0.0f,
            .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 2400u + i, .pad0 = 0u,
        };
    }
    _ruinInstCount[RUIN_ECLIPSE_MONOLITH_GATE] = 2u;
    for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) {
        uint32_t cnt = _ruinInstCount[k];
        if (cnt > 0u && _dev) {
            _ruinInstBuf[k] = [_dev newBufferWithBytes:_ruinInst[k]
                                                length:sizeof(WbHeroPropInst) * (size_t)cnt
                                               options:MTLResourceStorageModeShared];
        }
    }
    return YES;
}

- (BOOL)makeTargetsForDrawW:(uint32_t)dw height:(uint32_t)dh {
    dw = MAX(dw, 1u); dh = MAX(dh, 1u);
    uint32_t rw = dw, rh = dh;
    [self computeRenderSizeForDrawW:dw h:dh outW:&rw outH:&rh];
    _drawW = dw; _drawH = dh;

    if (!_edScratchDepthTex || _edScratchDepthTex.width != dw || _edScratchDepthTex.height != dh) {
        MTLTextureDescriptor *ed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:dw height:dh mipmapped:NO];
        ed.storageMode = MTLStorageModeMemoryless;
        ed.usage = MTLTextureUsageRenderTarget;
        _edScratchDepthTex = [_dev newTextureWithDescriptor:ed];
        if (!_edScratchDepthTex) return NO;
    }
    if (_headless && (!_offTex || _offTex.width != dw || _offTex.height != dh)) {
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:dw height:dh mipmapped:NO];
        od.storageMode = MTLStorageModeShared;
        od.usage = MTLTextureUsageRenderTarget;
        _offTex = [_dev newTextureWithDescriptor:od];
        if (!_offTex) return NO;
    }
    if (_hdrTex && _depthTex && rw == _renderW && rh == _renderH && (!_headless || _offTex)) {
        return YES;
    }
    _renderW = rw; _renderH = rh;

    MTLTextureDescriptor *mc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:rw height:rh mipmapped:NO];
    mc.textureType = MTLTextureType2DMultisample;
    mc.sampleCount = 4;
    mc.storageMode = MTLStorageModeMemoryless;
    mc.usage = MTLTextureUsageRenderTarget;
    _msaaColor = [_dev newTextureWithDescriptor:mc];

    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:rw height:rh mipmapped:NO];
    md.textureType = MTLTextureType2DMultisample;
    md.sampleCount = 4;
    md.storageMode = MTLStorageModeMemoryless;
    md.usage = MTLTextureUsageRenderTarget;
    _msaaDepth = [_dev newTextureWithDescriptor:md];

    // 1x HDR color resolve target (NO ShaderWrite).
    MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:rw height:rh mipmapped:NO];
    hd.storageMode = MTLStorageModePrivate;
    hd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _hdrTex = [_dev newTextureWithDescriptor:hd];

    // 1x Min-resolved depth target (NO ShaderWrite).
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:rw height:rh mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _depthTex = [_dev newTextureWithDescriptor:dd];

    // Half-res GTAO (RG16Float) & quarter-res volumetric sun shafts (RGBA16Float).
    const uint32_t aoW = MAX(rw / 2u, 1u), aoH = MAX(rh / 2u, 1u);
    MTLTextureDescriptor *gd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:aoW height:aoH mipmapped:NO];
    gd.storageMode = MTLStorageModePrivate;
    gd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    _gtaoA = [_dev newTextureWithDescriptor:gd];
    _gtaoB = [_dev newTextureWithDescriptor:gd];
    if (!_gtaoA || !_gtaoB) return NO;

    const uint32_t volW = MAX(rw / 4u, 1u), volH = MAX(rh / 4u, 1u);
    MTLTextureDescriptor *vd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:volW height:volH mipmapped:NO];
    vd.storageMode = MTLStorageModePrivate;
    vd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    _volA = [_dev newTextureWithDescriptor:vd];
    _volB = [_dev newTextureWithDescriptor:vd];
    if (!_volA || !_volB) return NO;

    uint32_t bw = rw, bh = rh;
    for (int i = 0; i < 3; i++) {
        bw = MAX(bw / 2u, 1u); bh = MAX(bh / 2u, 1u);
        MTLTextureDescriptor *bd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:bw height:bh mipmapped:NO];
        bd.storageMode = MTLStorageModePrivate;
        bd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        _bloom[i] = [_dev newTextureWithDescriptor:bd];
        if (!_bloom[i]) return NO;
    }

    if (_headless) {
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB width:dw height:dh mipmapped:NO];
        od.storageMode = MTLStorageModeShared;
        od.usage = MTLTextureUsageRenderTarget;
        _offTex = [_dev newTextureWithDescriptor:od];
        if (!_offTex) return NO;
    }

    if (_vfx && !vfx_resize(_vfx, rw, rh)) {
        fprintf(stderr, "bow: vfx_resize(%u, %u) failed\n", rw, rh);
        return NO;
    }
    if (_horde) {
        horde_resize(_horde, rw, rh);
    }
    for (int i = 0; i < 3; i++) {
        _slotBloomTex[i] = nil;
        _slotDistortTex[i] = nil;
    }
    return _msaaColor && _msaaDepth && _hdrTex && _depthTex;
}

- (void)queueSfx:(uint32_t)cue gain:(float)gain bus:(uint32_t)bus prio:(uint32_t)prio flags:(uint32_t)flags {
    if (_pendingSfxCount >= 8u) return;
    _pendingSfx[_pendingSfxCount++] = (BowAudioEvent){
        .px = 0.0f, .py = 0.0f, .pz = 0.0f, .gain = gain,
        .pitch = 1.0f, .param = 0.0f,
        .cue_id = cue,
        .meta = bow_audio_pack_event_meta(bus, prio, flags | BOW_AE_FLAG_2D, cue),
    };
}

- (void)saveProgress {
    if (_headless || _world == 0u) return;
    BowSaveState sv;
    bow_save_init_defaults(&sv);
    if (bow_v6_export_save(_world, &sv) != 0u) {
        if (_muted) sv.settings_bits |= SAVE_SET_MUTE;
        else        sv.settings_bits &= ~SAVE_SET_MUTE;
        (void)bow_save_write(NULL, &sv);
    }
}

- (void)resetPoseToSpawn {
    float sx = _valley.spawn_x, sz = _valley.spawn_z;
    float syaw = _valley.spawn_yaw, spitch = _valley.spawn_pitch;
    if (!isfinite(sx) || !isfinite(sz) || (sx == 0.0f && sz == 0.0f)) {
        sx = 0.0f; sz = 34.0f; syaw = 0.0f; spitch = -4.0f * (BOW_PI / 180.0f);
    }
    float th = bow_terrain_height(sx, sz);
    float sy = (isfinite(_valley.spawn_y) && _valley.spawn_y > th + 0.05f) ? _valley.spawn_y : th;
    if (_cfg.god_mode != 0u || sy > th + 0.05f) {
        (void)bow_v3_set_pose3(_world, sx, sy, sz, syaw, spitch, (_cfg.god_mode != 0u) ? 1u : 0u);
    } else {
        (void)bow_v3_set_pose(_world, sx, sz, syaw, spitch);
    }
    _hasPrevCam = NO;
}

/* Re-seat (or omit) deck-mounted dawn_ballistas whenever platforms change so zero
 * ballistas float on bonus maps, while restoring all 4 exact valley.json placements
 * when their supporting PLAT_TOWER decks are present (and keeping user-spawned ones). */
- (void)reseatDeckRuins {
    WbHeroPropInst userInst[BOW_RUIN_MAX_INST];
    uint32_t userCnt = 0u;
    uint32_t prevCnt = _ruinInstCount[RUIN_DAWN_BALLISTA];
    for (uint32_t i = 0u; i < prevCnt && i < BOW_RUIN_MAX_INST; i++) {
        if (_ruinInst[RUIN_DAWN_BALLISTA][i].seed >= 10000u) {
            userInst[userCnt++] = _ruinInst[RUIN_DAWN_BALLISTA][i];
        }
    }

    uint32_t outCnt = 0u;
    const float kMargin = 1.2f;
    for (uint32_t i = 0u; i < 4u; i++) {
        float x = kValleyBallistas[i][0], z = kValleyBallistas[i][1];
        BOOL found = NO;
        float bestY = -1e9f;
        for (uint32_t p = 0u; p < _platCount; p++) {
            const BowPlatform *pl = &_plats[p];
            if (pl->kind != PLAT_TOWER) continue;
            if (pl->hx < kMargin || pl->hz < kMargin) continue;
            if (fabsf(x - pl->cx) <= pl->hx - kMargin &&
                fabsf(z - pl->cz) <= pl->hz - kMargin) {
                if (!found || pl->top_y > bestY) {
                    bestY = pl->top_y;
                    found = YES;
                }
            }
        }
        if (found && outCnt < BOW_RUIN_MAX_INST) {
            float yaw = atan2f(0.0f - x, -48.0f - z);
            _ruinInst[RUIN_DAWN_BALLISTA][outCnt++] = (WbHeroPropInst){
                .px = x, .py = bestY, .pz = z, .scale = kValleyBallistas[i][5],
                .yaw = yaw, .purity = 0.92f, .pulse = 0.08f, .pivot_y = 0.0f,
                .kind = WB_PROP_KIND_MONOLITH, .flags = 0u, .seed = 1300u + i, .pad0 = 0u,
            };
        }
    }
    for (uint32_t i = 0u; i < userCnt && outCnt < BOW_RUIN_MAX_INST; i++) {
        _ruinInst[RUIN_DAWN_BALLISTA][outCnt++] = userInst[i];
    }
    _ruinInstCount[RUIN_DAWN_BALLISTA] = outCnt;

    if (_ruinInstBuf[RUIN_DAWN_BALLISTA]) {
        id<MTLResource> oldRes[1] = { _ruinInstBuf[RUIN_DAWN_BALLISTA] };
        if (_edReady) (void)ed_retire_push(&_edRetire, _edFrameCounter, oldRes, 1u);
        _ruinInstBuf[RUIN_DAWN_BALLISTA] = nil;
    }
    if (outCnt > 0u && _dev) {
        _ruinInstBuf[RUIN_DAWN_BALLISTA] = [_dev newBufferWithBytes:_ruinInst[RUIN_DAWN_BALLISTA]
                                                             length:sizeof(WbHeroPropInst) * (size_t)outCnt
                                                            options:MTLResourceStorageModeShared];
    }
}

/* lore_monolith.pjson spans y=[0, 3.6], whereas BowRelic.py is the sim hit-sphere
 * center (+1.2..1.6 m above valley's tower/terrain). Seat each rendered monolith
 * (and its discovery beam) flush on the current map's deck, arch crown, or terrain. */
- (float)seatedMonolithYForRelic:(const BowRelic *)r {
    if (!r) return 0.0f;
    if (r->id == 9u && fabsf(r->px) < 1.5f && fabsf(r->pz + 48.0f) < 1.5f) {
        return 13.96f; /* Meridian Arch crown (14.0 m) */
    }
    const float kMargin = 0.55f;
    BOOL found = NO;
    float bestY = -1e9f;
    for (uint32_t p = 0u; p < _platCount; p++) {
        const BowPlatform *pl = &_plats[p];
        if (pl->kind != PLAT_TOWER && pl->kind != PLAT_STEP) continue;
        if (pl->hx < kMargin || pl->hz < kMargin) continue;
        if (fabsf(r->px - pl->cx) <= pl->hx - kMargin &&
            fabsf(r->pz - pl->cz) <= pl->hz - kMargin) {
            if (!found || pl->top_y > bestY) {
                bestY = pl->top_y;
                found = YES;
            }
        }
    }
    if (found) return bestY - 0.02f;
    return bow_terrain_height(r->px, r->pz) - 0.08f;
}

- (void)syncActiveMapIndexForFile:(const char *)file {
    if (!file || !file[0]) return;
    const char *base = strrchr(file, '/');
    base = base ? (base + 1) : file;
    for (uint32_t i = 0u; i < kTitleMapCount; i++) {
        if (strcmp(base, kTitleMaps[i].file) == 0) {
            _activeMapIdx = i;
            return;
        }
    }
}

- (BOOL)loadLevelFromPath:(NSString *)path applyMood:(BOOL)applyMood movePlayer:(BOOL)movePlayer {
    if (path.length == 0u) return NO;
    NSString *lp = [path stringByExpandingTildeInPath];
    EdDocument *doc = _edReady ? ed_core_get_doc() : NULL;
    void *u = (__bridge void *)self;
    BOOL loaded = (doc && ed_ws_world_load_file(&_edBridge, doc, lp.UTF8String)) ? YES : NO;
    NSString *jsonPath = [[NSFileManager defaultManager] fileExistsAtPath:lp]
        ? lp
        : find_asset_file([@"assets/levels" stringByAppendingPathComponent:lp.lastPathComponent]);
    if (jsonPath.length > 0u) {
        NSData *jdata = [NSData dataWithContentsOfFile:jsonPath];
        id jobj = jdata ? [NSJSONSerialization JSONObjectWithData:jdata options:0 error:nil] : nil;
        if ([jobj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *jroot = (NSDictionary *)jobj;
            if (!loaded && [jroot[@"platforms"] isKindOfClass:[NSArray class]]) {
                NSArray *pa = (NSArray *)jroot[@"platforms"];
                BowPlatform tmp[BOW_MAX_PLATFORMS];
                uint32_t pn = 0u;
                for (id it in pa) {
                    if (![it isKindOfClass:[NSDictionary class]] || pn >= BOW_MAX_PLATFORMS) continue;
                    NSDictionary *pd = (NSDictionary *)it;
                    tmp[pn++] = (BowPlatform){
                        .cx = [pd[@"cx"] floatValue], .top_y = [pd[@"top_y"] floatValue],
                        .cz = [pd[@"cz"] floatValue], .base_y = [pd[@"base_y"] floatValue],
                        .hx = [pd[@"hx"] floatValue], .hz = [pd[@"hz"] floatValue],
                        .deck_thick = [pd[@"deck_thick"] floatValue],
                        .kind = [pd[@"kind"] unsignedIntValue],
                        .launch_vy = [pd[@"launch_vy"] floatValue],
                        .nudge_x = [pd[@"nudge_x"] floatValue],
                        .nudge_z = [pd[@"nudge_z"] floatValue],
                        .flags = [pd[@"flags"] unsignedIntValue],
                    };
                }
                ed_cb_upload_platforms(u, tmp, pn);
                if (doc) {
                    doc->platform_count = pn;
                    if (pn > 0u) memcpy(doc->platforms, tmp, sizeof(BowPlatform) * (size_t)pn);
                }
                loaded = YES;
            }
            if (_world && applyMood) {
                if ([jroot[@"mood"] isKindOfClass:[NSNumber class]]) {
                    int32_t mi = [(NSNumber *)jroot[@"mood"] intValue];
                    if (mi >= 0 && mi <= 4) (void)bow_v6_set_mood_override(_world, mi);
                } else if (![jroot[@"mood"] isKindOfClass:[NSDictionary class]]) {
                    /* valley.json omits "mood": snap back to mood 0 and clear override for Story. */
                    (void)bow_v6_set_mood_override(_world, 0);
                    (void)bow_v6_set_mood_override(_world, -1);
                }
            }
            if ([jroot[@"spawn"] isKindOfClass:[NSDictionary class]]) {
                NSDictionary *sp = (NSDictionary *)jroot[@"spawn"];
                if ([sp[@"x"] isKindOfClass:[NSNumber class]]) _valley.spawn_x = [sp[@"x"] floatValue];
                if ([sp[@"y"] isKindOfClass:[NSNumber class]]) _valley.spawn_y = [sp[@"y"] floatValue];
                if ([sp[@"z"] isKindOfClass:[NSNumber class]]) _valley.spawn_z = [sp[@"z"] floatValue];
                if ([sp[@"yaw_deg"] isKindOfClass:[NSNumber class]])
                    _valley.spawn_yaw = [sp[@"yaw_deg"] floatValue] * (BOW_PI / 180.0f);
                if ([sp[@"pitch_deg"] isKindOfClass:[NSNumber class]])
                    _valley.spawn_pitch = [sp[@"pitch_deg"] floatValue] * (BOW_PI / 180.0f);
                if (_world && movePlayer) {
                    [self resetPoseToSpawn];
                }
            }
        }
    }
    if (loaded) {
        [self syncActiveMapIndexForFile:lp.lastPathComponent.UTF8String];
        [self reseatDeckRuins];
    }
    _edBridge.tmap_platform_count = _platCount;
    return loaded;
}

- (void)cycleTitleMap:(int)delta {
    int n = (int)kTitleMapCount;
    int next = ((int)_activeMapIdx + delta) % n;
    if (next < 0) next += n;
    _activeMapIdx = (uint32_t)next;
    NSString *fname = [NSString stringWithUTF8String:kTitleMaps[_activeMapIdx].file];
    (void)[self loadLevelFromPath:fname applyMood:YES movePlayer:NO];
}

- (void)handleHudAction:(BowHudAction)act {
    if (act == HUD_ACT_NONE) return;
    [self queueSfx:SFX_UI_CLICK gain:0.75f bus:AUDIO_BUS_FEEDBACK prio:AUDIO_PRIO_HIGH flags:BOW_AE_FLAG_DRY];
    switch (act) {
        case HUD_ACT_PLAY_STORY:
            if (_curMode == BOW_MODE_TITLE && !_cfg.has_cam && !_cfg.has_cam3) [self resetPoseToSpawn];
            (void)bow_v6_set_mode(_world, BOW_MODE_STORY);
            _curMode = BOW_MODE_STORY;
            [_view setMenuMode:NO];
            [_view setCursorLocked:YES];
            break;
        case HUD_ACT_PLAY_SANDBOX:
            if (_curMode == BOW_MODE_TITLE && !_cfg.has_cam && !_cfg.has_cam3) [self resetPoseToSpawn];
            (void)bow_v6_set_mode(_world, BOW_MODE_SANDBOX);
            (void)bow_v6_unlock_all(_world);
            _curMode = BOW_MODE_SANDBOX;
            [_view setMenuMode:NO];
            [_view setCursorLocked:YES];
            break;
        case HUD_ACT_RESUME: {
            uint32_t lastSlot = (_frameIdx > 0u) ? ((_frameIdx - 1u) % 3u) : 0u;
            uint32_t pm = _slotHud[lastSlot].prev_mode;
            if (pm != BOW_MODE_STORY && pm != BOW_MODE_SANDBOX) pm = BOW_MODE_SANDBOX;
            (void)bow_v6_set_mode(_world, pm);
            _curMode = pm;
            [_view setMenuMode:NO];
            [_view setCursorLocked:YES];
            break;
        }
        case HUD_ACT_RESTART: {
            uint32_t lastSlot = (_frameIdx > 0u) ? ((_frameIdx - 1u) % 3u) : 0u;
            uint32_t pm = _slotHud[lastSlot].prev_mode;
            if (pm != BOW_MODE_STORY && pm != BOW_MODE_SANDBOX) pm = BOW_MODE_STORY;
            _pendingReset = YES;
            (void)bow_v6_set_mode(_world, pm);
            _curMode = pm;
            [self resetPoseToSpawn];
            [_view setMenuMode:NO];
            [_view setCursorLocked:YES];
            break;
        }
        case HUD_ACT_TOGGLE_MUTE:
            _muted = !_muted;
            if (_audio) audio_mac_set_muted(_audio, _muted ? true : false);
            if (_edReady) {
                EdSettingsState *sst = ed_core_settings();
                if (sst) { sst->cur.audio_muted = (_muted ? true : false); _liveSet.audio_muted = sst->cur.audio_muted; }
            }
            break;
        case HUD_ACT_SETTINGS:
            if (_edReady) {
                ed_core_open_settings(true);
                [_view setCursorLocked:NO];
            }
            break;
        case HUD_ACT_RETURN_TITLE:
            [self saveProgress];
            (void)bow_v6_set_mode(_world, BOW_MODE_TITLE);
            _curMode = BOW_MODE_TITLE;
            [_view setMenuMode:YES];
            break;
        case HUD_ACT_CYCLE_MAP:
            [self cycleTitleMap:+1];
            break;
        case HUD_ACT_QUIT:
            [self saveProgress];
            [self stopLoop];
            break;
        case HUD_ACT_OPEN_EDITOR:
            if (_edReady) {
                if (_curMode == BOW_MODE_TITLE) {
                    if (!_cfg.has_cam && !_cfg.has_cam3) [self resetPoseToSpawn];
                    (void)bow_v6_set_mode(_world, BOW_MODE_SANDBOX);
                    (void)bow_v6_unlock_all(_world);
                    _curMode = BOW_MODE_SANDBOX;
                } else if (_curMode == BOW_MODE_PAUSED) {
                    uint32_t lastSlot = (_frameIdx > 0u) ? ((_frameIdx - 1u) % 3u) : 0u;
                    uint32_t pm = _slotHud[lastSlot].prev_mode;
                    if (pm != BOW_MODE_STORY && pm != BOW_MODE_SANDBOX) pm = BOW_MODE_SANDBOX;
                    (void)bow_v6_set_mode(_world, pm);
                    _curMode = pm;
                }
                [_view setMenuMode:NO];
                [_view cancelBowDraw];
                [_view setCursorLocked:NO];
                _edPendingCancelDraw = YES;
                ed_core_set_mode(ED_MODE_EDIT);
                _edPrevMode = ED_MODE_EDIT;
            }
            break;
        case HUD_ACT_NONE:
        default:
            break;
    }
}

- (BOOL)loadScript:(NSString *)path {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) { fprintf(stderr, "bow: cannot read --script %s\n", path.UTF8String); return NO; }
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSArray class]]) {
        fprintf(stderr, "bow: --script %s must be a JSON array (%s)\n",
                path.UTF8String, err ? err.localizedDescription.UTF8String : "invalid root");
        return NO;
    }
    NSArray *arr = (NSArray *)obj;
    _scriptCount = 0u;
    for (id item in arr) {
        if (![item isKindOfClass:[NSDictionary class]] || _scriptCount >= BOW_MAX_SCRIPT_KEYS) continue;
        NSDictionary *d = (NSDictionary *)item;
        BowScriptKey k;
        memset(&k, 0, sizeof(k));
        k.t = [d[@"t"] isKindOfClass:[NSNumber class]] ? [d[@"t"] doubleValue] : 0.0;
        if ([d[@"cam"] isKindOfClass:[NSArray class]]) {
            NSArray *ca = (NSArray *)d[@"cam"];
            if (ca.count >= 5u) {
                k.has_cam = YES;
                for (NSUInteger j = 0u; j < 5u; j++) k.cam[j] = [ca[j] floatValue];
            }
        }
        if ([d[@"fov"] isKindOfClass:[NSNumber class]])       { k.has_fov = YES; k.fov_deg = [d[@"fov"] floatValue]; }
        if ([d[@"mood"] isKindOfClass:[NSNumber class]])      { k.has_mood = YES; k.mood = [d[@"mood"] intValue]; }
        if ([d[@"horde"] isKindOfClass:[NSNumber class]])     { k.has_horde = YES; k.horde = [d[@"horde"] unsignedIntValue]; }
        if ([d[@"allies"] isKindOfClass:[NSNumber class]])    { k.has_allies = YES; k.allies = [d[@"allies"] unsignedIntValue]; }
        if ([d[@"intensity"] isKindOfClass:[NSNumber class]]) { k.has_intensity = YES; k.intensity = clampf_bow([d[@"intensity"] floatValue], 0.0f, 1.0f); }
        if ([d[@"hide_bow"] isKindOfClass:[NSNumber class]])  { k.has_hide_bow = YES; k.hide_bow = [d[@"hide_bow"] boolValue]; }
        if ([d[@"hide_hud"] isKindOfClass:[NSNumber class]])  { k.has_hide_hud = YES; k.hide_hud = [d[@"hide_hud"] boolValue]; }
        if ([d[@"cut"] isKindOfClass:[NSNumber class]])       { k.cut = [d[@"cut"] boolValue]; }
        if ([d[@"action"] isKindOfClass:[NSString class]]) {
            const char *as = [(NSString *)d[@"action"] UTF8String];
            if (as) snprintf(k.action, sizeof(k.action), "%s", as);
        }
        _scriptKeys[_scriptCount++] = k;
    }
    if (_scriptCount > 1u) qsort(_scriptKeys, _scriptCount, sizeof(BowScriptKey), cmp_script_key);
    _scriptActive = (_scriptCount > 0u);
    return YES;
}

- (void)fireScriptAction:(const char *)act {
    if (!act || !act[0]) return;
    if (strcmp(act, "orrery_hit") == 0) {
        (void)bow_v3_trigger_orrery_hit(_world, 1u);
    } else if (strcmp(act, "draw") == 0) {
        _scriptDrawRemain = 1.2f;
        _scriptReleaseNext = NO;
    } else if (strncmp(act, "shoot_", 6) == 0) {
        uint32_t ak = ARROW_STARLIGHT;
        if (strcmp(act, "shoot_solar") == 0) ak = ARROW_SOLAR;
        else if (strcmp(act, "shoot_vortex") == 0) ak = ARROW_VORTEX;
        else if (strcmp(act, "shoot_volley") == 0) ak = ARROW_GALE;
        else if (strcmp(act, "shoot_storm") == 0) ak = ARROW_STORM;
        else if (strcmp(act, "shoot_rime") == 0) ak = ARROW_RIME;
        (void)bow_v6_unlock_all(_world);
        (void)bow_v3_set_arrow_kind(_world, ak);
        if (_scriptDrawRemain > 0.0f) {
            /* Already drawing: release cleanly on this frame. */
            _scriptDrawRemain = 0.0f;
            _scriptReleaseNext = YES;
        } else {
            _scriptDrawRemain = 0.55f;
            _scriptReleaseNext = YES;
        }
    } else if (strncmp(act, "purify_", 7) == 0) {
        int idx = act[7] - '0';
        if (idx >= 0 && idx <= 3) (void)bow_v6_purify_shrine(_world, (uint32_t)idx);
    } else if (strncmp(act, "boss_", 5) == 0) {
        int ph = act[5] - '0';
        if (ph >= 1 && ph <= 4) (void)bow_v6_trigger_boss_phase(_world, (uint32_t)ph);
    } else if (strcmp(act, "clash") == 0) {
        (void)bow_v3_set_horde_target(_world, 16000u);
        (void)bow_v6_set_ally_target(_world, 4000u);
        _clashActive = YES;
        [self queueSfx:SFX_DAWN_HORN gain:1.0f bus:AUDIO_BUS_SFX prio:AUDIO_PRIO_HERO flags:0u];
    } else if (strcmp(act, "war_horn") == 0) {
        [self queueSfx:SFX_DAWN_HORN gain:1.0f bus:AUDIO_BUS_SFX prio:AUDIO_PRIO_HERO flags:0u];
    } else if (strcmp(act, "dawn") == 0) {
        (void)bow_v6_trigger_boss_phase(_world, 4u);
        (void)bow_v6_set_mood_override(_world, (int32_t)BOW_MOOD_RADIANT_DAWN);
    }
}

- (uint32_t)applyScriptAtTime:(double)t dt:(float)dt {
    if (!_scriptActive || _scriptCount == 0u) return 0u;
    for (uint32_t i = 0u; i < _scriptCount; i++) {
        BowScriptKey *k = &_scriptKeys[i];
        if (!k->fired && t + 1e-6 >= k->t) {
            k->fired = YES;
            if (k->has_mood)     (void)bow_v6_set_mood_override(_world, k->mood);
            if (k->has_horde)    (void)bow_v3_set_horde_target(_world, MIN(k->horde, HORDE_MAX_CAP));
            if (k->has_allies)   { (void)bow_v6_set_ally_target(_world, k->allies); if (k->allies > 20u) _clashActive = YES; }
            if (k->has_hide_bow) _hideBow = k->hide_bow;
            if (k->has_hide_hud) _hideHud = k->hide_hud;
            if (k->cut)          _hasPrevCam = NO;
            if (k->action[0])    [self fireScriptAction:k->action];
        }
    }
    /* Interpolate camera between surrounding cam keyframes (hold before a cut). */
    int prevC = -1, nextC = -1;
    for (uint32_t i = 0u; i < _scriptCount; i++) {
        if (!_scriptKeys[i].has_cam) continue;
        if (_scriptKeys[i].t <= t + 1e-6) prevC = (int)i;
        else { nextC = (int)i; break; }
    }
    if (prevC >= 0) {
        const BowScriptKey *a = &_scriptKeys[prevC];
        float cx = a->cam[0], cy = a->cam[1], cz = a->cam[2], yaw = a->cam[3], pitch = a->cam[4];
        if (nextC >= 0 && !_scriptKeys[nextC].cut && _scriptKeys[nextC].t > a->t + 1e-6) {
            const BowScriptKey *b = &_scriptKeys[nextC];
            float u = clampf_bow((float)((t - a->t) / (b->t - a->t)), 0.0f, 1.0f);
            cx = lerpf_bow(a->cam[0], b->cam[0], u);
            cy = lerpf_bow(a->cam[1], b->cam[1], u);
            cz = lerpf_bow(a->cam[2], b->cam[2], u);
            float dy = b->cam[3] - a->cam[3];
            while (dy > 180.0f)  dy -= 360.0f;
            while (dy < -180.0f) dy += 360.0f;
            yaw = a->cam[3] + dy * u;
            pitch = lerpf_bow(a->cam[4], b->cam[4], u);
        }
        (void)bow_v3_set_pose3(_world, cx, cy, cz, yaw * (BOW_PI / 180.0f), pitch * (BOW_PI / 180.0f), 1u);
    }
    /* Interpolate FOV & trailer intensity. */
    int prevF = -1, nextF = -1, prevI = -1, nextI = -1;
    for (uint32_t i = 0u; i < _scriptCount; i++) {
        if (_scriptKeys[i].has_fov) {
            if (_scriptKeys[i].t <= t + 1e-6) prevF = (int)i;
            else if (nextF < 0) nextF = (int)i;
        }
        if (_scriptKeys[i].has_intensity) {
            if (_scriptKeys[i].t <= t + 1e-6) prevI = (int)i;
            else if (nextI < 0) nextI = (int)i;
        }
    }
    if (prevF >= 0) {
        float fv = _scriptKeys[prevF].fov_deg;
        if (nextF >= 0 && !_scriptKeys[nextF].cut && _scriptKeys[nextF].t > _scriptKeys[prevF].t + 1e-6) {
            float u = clampf_bow((float)((t - _scriptKeys[prevF].t) / (_scriptKeys[nextF].t - _scriptKeys[prevF].t)), 0.0f, 1.0f);
            fv = lerpf_bow(fv, _scriptKeys[nextF].fov_deg, u);
        }
        _scriptFovDeg = clampf_bow(fv, 20.0f, 120.0f);
    }
    if (prevI >= 0) {
        float iv = _scriptKeys[prevI].intensity;
        if (nextI >= 0 && _scriptKeys[nextI].t > _scriptKeys[prevI].t + 1e-6) {
            float u = clampf_bow((float)((t - _scriptKeys[prevI].t) / (_scriptKeys[nextI].t - _scriptKeys[prevI].t)), 0.0f, 1.0f);
            iv = lerpf_bow(iv, _scriptKeys[nextI].intensity, u);
        }
        _trailerIntensityOverride = clampf_bow(iv, 0.0f, 1.0f);
    }
    uint32_t btns = 0u;
    if (_scriptDrawRemain > 0.0f) {
        btns |= BTN_DRAW;
        _scriptDrawRemain -= dt;
        if (_scriptDrawRemain <= 0.0f) _scriptDrawRemain = 0.0f;
    } else if (_scriptReleaseNext) {
        _scriptReleaseNext = NO;
    }
    return btns;
}

- (void)applyInitialWorldConfig {
    /* Determine starting game mode. */
    uint32_t mode = BOW_MODE_TITLE;
    if (_cfg.reserved_v7 >= BOW_MODE_PAUSED && _cfg.reserved_v7 <= BOW_MODE_DEFEAT) {
        mode = _cfg.reserved_v7;
    } else if (_cfg.demo_title != 0u) {
        mode = BOW_MODE_TITLE;
    } else if (_cfg.demo_shrine >= 0 || _cfg.demo_finale > 0u || _cfg.story_mode != 0u) {
        mode = BOW_MODE_STORY;
    } else if (_cfg.sandbox_mode != 0u || _cfg.no_title != 0u || _cfg.demo_clash != 0u ||
               _cfg.editor_mode != 0u || _editorShotTarget != nil || _headless) {
        mode = BOW_MODE_SANDBOX;
    }
    (void)bow_v6_set_mode(_world, mode);
    _curMode = mode;
    if (mode == BOW_MODE_SANDBOX) {
        (void)bow_v6_unlock_all(_world);
    }

    if (_cfg.has_allies != 0u) {
        (void)bow_v6_set_ally_target(_world, _cfg.ally_count);
    }
    if (_cfg.demo_clash != 0u) {
        if (_cfg.has_allies == 0u) (void)bow_v6_set_ally_target(_world, 4000u);
        (void)bow_v3_set_horde_target(_world, _cfg.no_horde ? 0u : MIN(_cfg.horde_count, HORDE_MAX_CAP));
        _clashActive = YES;
    }
    if (_cfg.demo_finale >= 1u && _cfg.demo_finale <= 4u) {
        (void)bow_v6_unlock_all(_world);
        (void)bow_v6_trigger_boss_phase(_world, _cfg.demo_finale);
        if (_cfg.mood_override < 0) {
            int32_t fm = (_cfg.demo_finale == 4u) ? (int32_t)BOW_MOOD_RADIANT_DAWN : (int32_t)BOW_MOOD_BLOOD_ECLIPSE;
            (void)bow_v6_set_mood_override(_world, fm);
        }
    }
    if (_cfg.mood_override >= 0 && _cfg.mood_override < (int32_t)BOW_MOOD_COUNT) {
        (void)bow_v6_set_mood_override(_world, _cfg.mood_override);
    }

    const float yawRad = _cfg.cam_yaw_deg * (BOW_PI / 180.0f);
    const float pitchRad = _cfg.cam_pitch_deg * (BOW_PI / 180.0f);
    if (_cfg.has_cam3) {
        float th = bow_terrain_height(_cfg.cam_x, _cfg.cam_z);
        uint32_t gm = (_cfg.god_mode != 0u || _cfg.cam_y > th + 3.0f) ? 1u : 0u;
        (void)bow_v3_set_pose3(_world, _cfg.cam_x, _cfg.cam_y, _cfg.cam_z, yawRad, pitchRad, gm);
    } else if (_cfg.has_cam) {
        if (_cfg.god_mode != 0u) {
            float th = bow_terrain_height(_cfg.cam_x, _cfg.cam_z);
            (void)bow_v3_set_pose3(_world, _cfg.cam_x, th, _cfg.cam_z, yawRad, pitchRad, 1u);
        } else {
            (void)bow_v3_set_pose(_world, _cfg.cam_x, _cfg.cam_z, yawRad, pitchRad);
        }
    } else if (_cfg.demo_shrine >= 0 && _cfg.demo_shrine < (int32_t)BOW_MAX_SHRINES) {
        BowShrine sh[BOW_MAX_SHRINES];
        memset(sh, 0, sizeof(sh));
        uint32_t ns = bow_v6_fill_shrines(_world, sh, BOW_MAX_SHRINES);
        uint32_t si = (uint32_t)_cfg.demo_shrine;
        float sx = (si < ns) ? sh[si].px : _valley.shrines[si].px;
        float sz = (si < ns) ? sh[si].pz : _valley.shrines[si].pz;
        float sy = (si < ns && sh[si].py != 0.0f) ? sh[si].py : bow_terrain_height(sx, sz);
        /* Step ~16 m back toward valley center (0, 6) for a clean 3/4 hero framing. */
        float vx = 0.0f - sx, vz = 6.0f - sz;
        float vl = sqrtf(vx * vx + vz * vz);
        if (vl > 1e-4f) { vx /= vl; vz /= vl; } else { vx = 0.0f; vz = 1.0f; }
        float cx = sx + vx * 16.5f, cz = sz + vz * 16.5f;
        float cy = fmaxf(bow_terrain_height(cx, cz) + 2.6f, sy + 2.4f);
        float dx = sx - cx, dz = sz - cz;
        float horiz = sqrtf(dx * dx + dz * dz);
        (void)bow_v3_set_pose3(_world, cx, cy, cz, atan2f(dx, -dz), atan2f((sy + 3.2f) - cy, horiz), 1u);
    } else if (_cfg.demo_clash != 0u) {
        const float cx = 18.0f, cz = 34.0f;
        const float cy = fmaxf(bow_terrain_height(cx, cz) + 11.0f, 17.5f);
        const float tx = 0.0f, ty = 3.5f, tz = -12.0f;
        float dx = tx - cx, dz = tz - cz;
        float horiz = sqrtf(dx * dx + dz * dz);
        (void)bow_v3_set_pose3(_world, cx, cy, cz, atan2f(dx, -dz), atan2f(ty - cy, horiz), 1u);
    } else if (_cfg.demo_finale >= 1u && _cfg.demo_finale <= 4u) {
        const float px = 0.0f, pz = 16.0f;
        float ey = bow_terrain_height(px, pz) + 1.72f;
        float dx = VFX_ORRERY_CX - px, dz = VFX_ORRERY_CZ - pz;
        float horiz = sqrtf(dx * dx + dz * dz);
        (void)bow_v3_set_pose(_world, px, pz, atan2f(dx, -dz), atan2f((VFX_ORRERY_CY - 2.0f) - ey, horiz));
    } else if (_cfg.god_mode != 0u) {
        float th = bow_terrain_height(_cfg.cam_x, _cfg.cam_z);
        (void)bow_v3_set_pose3(_world, _cfg.cam_x, th, _cfg.cam_z, yawRad, pitchRad, 1u);
    }
    if (_cfg.arrow_kind > 0u && _cfg.arrow_kind < ARROW_KIND_COUNT_V6) {
        (void)bow_v3_set_arrow_kind(_world, _cfg.arrow_kind);
    }
}

- (BOOL)setup {
    if (bow_abi_version() != 3u) {
        fprintf(stderr, "bow: ABI version mismatch (got %u, expected 3)\n", bow_abi_version());
        return NO;
    }
    (void)bow_lore_load(NULL, &_lore);
    (void)bow_valley_load(NULL, &_valley);

    uint32_t initHorde = _cfg.no_horde ? 0u : MIN(_cfg.horde_count, HORDE_MAX_CAP);
    uint32_t initVfx = _cfg.no_vfx ? 0u : 1u;
    _world = bow_v3_create(_cfg.seed, initHorde, initVfx);
    if (_world == 0u) { fprintf(stderr, "bow: bow_v3_create failed\n"); return NO; }

    if (!_headless && _cfg.demo_clash == 0u && _cfg.demo_shrine < 0 && _cfg.demo_finale == 0u) {
        BowSaveState sv;
        BowSaveStatus sst = BOW_SAVE_MISSING;
        if (bow_save_load(NULL, &sv, &sst)) {
            (void)bow_v6_import_save(_world, &sv);
            _prevShrinesLitMask = sv.shrines_lit;
            if ((sv.settings_bits & SAVE_SET_MUTE) != 0u) _muted = YES;
        }
    }
    [self applyInitialWorldConfig];
    if (_scriptPath && ![self loadScript:_scriptPath]) return NO;

    _dev = MTLCreateSystemDefaultDevice();
    if (!_dev) return NO;
    _queue = [_dev newCommandQueue];
    if (!_queue || ![self loadShaderPipeline]) return NO;

    MTLPixelFormat hdr = MTLPixelFormatRGBA16Float;
    MTLPixelFormat dep = MTLPixelFormatDepth32Float;
    MTLPixelFormat shFmt = MTLPixelFormatDepth16Unorm;
    _hTerrShadow  = [self registerRenderPSO:"bow.terrain_shadow"  vs:"terrain_shadow_vs"    fs:NULL                   color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    _hPropShadow  = [self registerRenderPSO:"bow.prop_v5_shadow"  vs:"prop_v5_shadow_vs"    fs:NULL                   color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    _hFolShadow   = [self registerRenderPSO:"bow.fol_v5_shadow"   vs:"foliage_v5_shadow_vs" fs:"foliage_v5_shadow_fs" color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    _hPlatShadow  = [self registerRenderPSO:"bow.platform_shadow" vs:"platform_shadow_vs"   fs:NULL                   color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    _hArrowShadow = [self registerRenderPSO:"bow.arrow_shadow"    vs:"arrow_shadow_vs"      fs:NULL                   color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    // In-pass transparents write RGB only so _hdrTex.a (+1 viewmodel, -0.7/-1.0 enemy) stays intact.
    _hPollen      = [self registerRenderPSO:"bow.pollen"          vs:"pollen_vs"            fs:"pollen_fs"            color:hdr depth:dep samples:4 blend:2 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hTrail       = [self registerRenderPSO:"bow.trail"           vs:"trail_vs"             fs:"trail_fs"             color:hdr depth:dep samples:4 blend:2 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hBurst       = [self registerRenderPSO:"bow.burst"           vs:"burst_vs"             fs:"burst_fs"             color:hdr depth:dep samples:4 blend:1 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hBloomDown   = [self registerRenderPSO:"bow.bloom_down"      vs:"fullscreen_vs"        fs:"bloom_down_fs"        color:hdr depth:MTLPixelFormatInvalid samples:1 blend:0 rgbOnly:NO hasDebugView:NO debugView:0u];
    _hBloomUp     = [self registerRenderPSO:"bow.bloom_up"        vs:"fullscreen_vs"        fs:"bloom_up_fs"          color:hdr depth:MTLPixelFormatInvalid samples:1 blend:2 rgbOnly:NO hasDebugView:NO debugView:0u];
    if (!_hTerrShadow || !_hPropShadow || !_hFolShadow || !_hPlatShadow || !_hArrowShadow ||
        !_hPollen || !_hTrail || !_hBurst || !_hBloomDown || !_hBloomUp) return NO;
    if (![self ensureDebugViewPSOs:_debugView]) return NO;

    /* v6 (SUNSTRING) game.metallib PSOs (weather_beams.metal). */
    _hHeroPropShadow = [self registerRenderPSO:"game.hero_prop_shadow" lib:"game" vs:"hero_prop_shadow_vs" fs:NULL               color:MTLPixelFormatInvalid depth:shFmt samples:1 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    _hHeroProp       = [self registerRenderPSO:"game.hero_prop"        lib:"game" vs:"hero_prop_vs"        fs:"hero_prop_fs"     color:hdr depth:dep samples:4 blend:0 rgbOnly:NO  hasDebugView:NO debugView:0u];
    _hShrineBeam     = [self registerRenderPSO:"game.shrine_beam"      lib:"game" vs:"shrine_beam_vs"      fs:"shrine_beam_fs"   color:hdr depth:dep samples:4 blend:3 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hWindGuide      = [self registerRenderPSO:"game.wind_guide"       lib:"game" vs:"wind_guide_vs"       fs:"wind_guide_fs"    color:hdr depth:dep samples:4 blend:3 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hAllyVolley     = [self registerRenderPSO:"game.ally_volley"      lib:"game" vs:"ally_volley_vs"      fs:"ally_volley_fs"   color:hdr depth:dep samples:4 blend:3 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hWeatherMote    = [self registerRenderPSO:"game.weather_mote"     lib:"game" vs:"weather_mote_vs"     fs:"weather_mote_fs"  color:hdr depth:dep samples:4 blend:3 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hOrb            = [self registerRenderPSO:"game.orb"              lib:"game" vs:"orb_vs"              fs:"orb_fs"           color:hdr depth:dep samples:4 blend:3 rgbOnly:YES hasDebugView:NO debugView:0u];
    _hSealNode       = [self registerRenderPSO:"game.seal_node"        lib:"game" vs:"seal_node_vs"        fs:"seal_node_fs"     color:hdr depth:dep samples:4 blend:3 rgbOnly:YES hasDebugView:NO debugView:0u];
    if (!_hHeroPropShadow || !_hHeroProp || !_hShrineBeam || !_hWindGuide ||
        !_hAllyVolley || !_hWeatherMote || !_hOrb || !_hSealNode) return NO;

    /* v7 editor.metallib 128 m studio stage PSOs (lab_stage.metal). */
    if (_editorLib && sp_get_library(_sp, "editor")) {
        _hLabSky   = [self registerRenderPSO:"ed.lab_sky"   lib:"editor" vs:"lab_sky_vs"        fs:"lab_sky_fs"        color:hdr depth:dep samples:4 blend:0 rgbOnly:NO hasDebugView:NO debugView:0u];
        _hLabDisc  = [self registerRenderPSO:"ed.lab_disc"  lib:"editor" vs:"lab_disc_vs"       fs:"lab_disc_fs"       color:hdr depth:dep samples:4 blend:0 rgbOnly:NO hasDebugView:NO debugView:0u];
        _hLabSkirt = [self registerRenderPSO:"ed.lab_skirt" lib:"editor" vs:"lab_disc_skirt_vs" fs:"lab_disc_skirt_fs" color:hdr depth:dep samples:4 blend:0 rgbOnly:NO hasDebugView:NO debugView:0u];
        _hLabLure  = [self registerRenderPSO:"ed.lab_lure"  lib:"editor" vs:"lab_lure_vs"       fs:"lab_lure_fs"       color:hdr depth:dep samples:4 blend:0 rgbOnly:NO hasDebugView:NO debugView:0u];
    }

    if (_cfg.no_gtao == 0u) {
        _hGtaoMain = [self registerComputePSO:"bow.gtao_main" lib:"pbr" fn:"gtao_main_cs"];
        _hGtaoBlur = [self registerComputePSO:"bow.gtao_blur" lib:"pbr" fn:"gtao_blur_cs"];
        if (!_hGtaoMain || !_hGtaoBlur) return NO;
    }
    if (_cfg.no_vol == 0u) {
        _hVolSun  = [self registerComputePSO:"bow.vol_sun"  lib:"pbr" fn:"vol_sun_cs"];
        _hVolBlur = [self registerComputePSO:"bow.vol_blur" lib:"pbr" fn:"vol_blur_cs"];
        if (!_hVolSun || !_hVolBlur) return NO;
    }
    [self refreshActivePSOs];
    sp_flush_archives(_sp, false);

    if (!pbr_textures_bake(_dev, _queue, _pbrLib, BOW_SUN_X, BOW_SUN_Y, BOW_SUN_Z, &_pbr)) {
        fprintf(stderr, "bow: pbr_textures_bake failed\n");
        return NO;
    }
    if (_dumpPbrPath) {
        if (!pbr_textures_dump_sheet(_dev, _queue, &_pbr, _dumpPbrPath.UTF8String)) {
            fprintf(stderr, "bow: pbr_textures_dump_sheet(%s) failed\n", _dumpPbrPath.UTF8String);
            return NO;
        }
        printf("pbr_sheet %s\n", _dumpPbrPath.UTF8String);
        fflush(stdout);
    }

    MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
    ds.depthCompareFunction = MTLCompareFunctionLess; ds.depthWriteEnabled = YES;
    _dsWrite = [_dev newDepthStencilStateWithDescriptor:ds];
    ds.depthCompareFunction = MTLCompareFunctionLessEqual; ds.depthWriteEnabled = NO;
    _dsSky = [_dev newDepthStencilStateWithDescriptor:ds];
    ds.depthCompareFunction = MTLCompareFunctionLess; ds.depthWriteEnabled = NO;
    _dsReadOnly = [_dev newDepthStencilStateWithDescriptor:ds];
    ds.depthCompareFunction = MTLCompareFunctionAlways; ds.depthWriteEnabled = NO;
    _dsNone = [_dev newDepthStencilStateWithDescriptor:ds];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    _sampLinear = [_dev newSamplerStateWithDescriptor:sd];
    sd.compareFunction = MTLCompareFunctionLessEqual;
    _sampShadow = [_dev newSamplerStateWithDescriptor:sd];

    MTLTextureDescriptor *shd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:shFmt width:BOW_SHADOW_RES height:BOW_SHADOW_RES mipmapped:NO];
    shd.storageMode = MTLStorageModePrivate;
    shd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _shadowTex = [_dev newTextureWithDescriptor:shd];

    _fHorde = [_dev newFence];
    _fPre   = [_dev newFence];
    _fScene = [_dev newFence];
    _fAoVol = [_dev newFence];
    _fLod4  = [_dev newFence];
    _fVfx   = [_dev newFence];
    if (!_fHorde || !_fPre || !_fScene || !_fAoVol || !_fLod4 || !_fVfx) return NO;

    if (![self makeDummies]) return NO;

    _frameRing = [_dev newBufferWithLength:BOW_FRAME_STRIDE * 3u options:MTLResourceStorageModeShared];
    _arrowRing = [_dev newBufferWithLength:BOW_ARROW_STRIDE * 3u options:MTLResourceStorageModeShared];
    _burstRing = [_dev newBufferWithLength:BOW_BURST_STRIDE * 3u options:MTLResourceStorageModeShared];
    _orbRing   = [_dev newBufferWithLength:BOW_ORB_STRIDE   * 3u options:MTLResourceStorageModeShared];
    if (!_shadowTex || !_frameRing || !_arrowRing || !_burstRing || !_orbRing) return NO;
    memset(_bursts, 0, sizeof(_bursts));
    memset(_burstRing.contents, 0, BOW_BURST_STRIDE * 3u);
    memset(_orbRing.contents, 0, BOW_ORB_STRIDE * 3u);
    if (![self buildGeometry]) return NO;

    NSString *hudCachePath = nil;
    {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *cacheDir = [@"~/Library/Caches/bow" stringByExpandingTildeInPath];
        BOOL dirOk = [fm createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *userCache = [cacheDir stringByAppendingPathComponent:@"hud_atlas.bin"];
        NSString *bundled = @"build/hud_atlas.bin";
        if (![fm fileExistsAtPath:bundled]) {
            NSString *resDir = [[NSBundle mainBundle] resourcePath];
            if (resDir.length) {
                NSString *rb = [resDir stringByAppendingPathComponent:@"build/hud_atlas.bin"];
                if ([fm fileExistsAtPath:rb]) bundled = rb;
            }
        }
        if (dirOk) {
            if (![fm fileExistsAtPath:userCache] && [fm fileExistsAtPath:bundled]) {
                (void)[fm copyItemAtPath:bundled toPath:userCache error:nil];
            }
            hudCachePath = userCache;
        } else if ([fm fileExistsAtPath:bundled]) {
            hudCachePath = bundled;
        }
    }
    if (bow_hud_init(_dev, _gameLib, MTLPixelFormatBGRA8Unorm_sRGB,
                     hudCachePath ? hudCachePath.UTF8String : NULL, &_hud)) {
        _hudReady = YES;
    } else {
        fprintf(stderr, "bow: warning: bow_hud_init failed; HUD disabled\n");
    }

    _audio = audio_mac_create((_headless || _cfg.no_audio != 0u) ? true : false, _cfg.seed);
    if (_audio && _muted) audio_mac_set_muted(_audio, true);

    [self computeRenderSizeForDrawW:_drawW h:_drawH outW:&_renderW outH:&_renderH];

    // Boot VFX subsystem (unless --no-vfx).
    if (!_cfg.no_vfx) {
        if (!_vfxLib) _vfxLib = [self loadMetallibNamed:@"vfx.metallib"];
        if (!_vfxLib) return NO;
        float *hData = malloc(sizeof(float) * (size_t)VFX_HEIGHT_RES * VFX_HEIGHT_RES);
        uint8_t *bData = malloc((size_t)VFX_BIOME_RES * VFX_BIOME_RES * 4u);
        VfxEffectDesc *catalog = calloc(VFX_MAX_EFFECTS, sizeof(VfxEffectDesc));
        if (!hData || !bData || !catalog) { free(hData); free(bData); free(catalog); return NO; }
        uint32_t hOk = bow_v3_bake_heightfield(hData, VFX_HEIGHT_RES, bData, VFX_BIOME_RES);
        uint32_t catCount = bow_v3_fill_vfx_catalog(catalog, VFX_MAX_EFFECTS);
        VfxInitDesc vd = {
            .device = _dev,
            .queue = _queue,
            .vfxLib = _vfxLib,
            .heightFn = bow_terrain_height,
            .heightData = hOk ? hData : NULL,
            .biomeData = hOk ? bData : NULL,
            .effectCatalog = catCount > 0u ? catalog : NULL,
            .effectCount = catCount,
            .a1Cap = _cfg.vfx_showcase ? VFX_A1_MAX_CAP : VFX_A1_CAP,
            .width = _renderW,
            .height = _renderH,
            .colorFormat = hdr,
            .depthFormat = dep,
            .shadowFormat = shFmt,
            .sampleCount = 4u,
            .showcaseMode = (_cfg.vfx_showcase != 0u),
            .enableBloom = true,
        };
        _vfx = vfx_create(&vd);
        free(hData); free(bData); free(catalog);
        if (!_vfx) { fprintf(stderr, "bow: vfx_create failed\n"); return NO; }
    }

    // Boot Horde subsystem (unless --no-horde).
    if (!_cfg.no_horde) {
        if (!_hordeLib) _hordeLib = [self loadMetallibNamed:@"horde.metallib"];
        if (!_hordeLib) return NO;
        _flowBuf = malloc(BOW_FLOW_BYTES);
        float *sdfData = malloc(sizeof(float) * (size_t)HORDE_SDF_DIM * HORDE_SDF_DIM * 4u);
        if (!_flowBuf || !sdfData) { free(sdfData); return NO; }
        uint32_t sdfOk = bow_v3_bake_terrain_sdf(_world, sdfData, HORDE_SDF_DIM);
        HordeInitDesc hd = {
            .device = _dev,
            .queue = _queue,
            .hordeLib = _hordeLib,
            .simLib = nil,
            .maxCap = HORDE_MAX_CAP,
            .width = _renderW,
            .height = _renderH,
            .sampleCount = 4u,
            .colorFormat = hdr,
            .depthFormat = dep,
            .shadowFormat = shFmt,
            .terrainSdfRgba16f = NULL,
            .terrainSdfRgba32f = sdfOk ? sdfData : NULL,
            .archSpecs = NULL,
            .creaturePackPath = _creaturesPath ? _creaturesPath.UTF8String : NULL,
        };
        _horde = horde_create(&hd);
        free(sdfData);
        if (!_horde) { fprintf(stderr, "bow: horde_create failed\n"); return NO; }
    }

    // Wire GPU horde death events directly into VFX P0 death_bridge.
    if (_vfx && _horde) {
        HordeOutputs ho = {0};
        horde_get_outputs(_horde, 0u, &ho);
        vfx_set_death_source(_vfx, ho.deathEventsBuf, ho.deathCountBuf);
    }

    _lastStats.prop_count = _totalProps;
    _lastStats.grass_count = _grassCount;
    _lastStats.pollen_count = BOW_POLLEN_COUNT;

    if (![self setupEditor]) {
        if (_cfg.editor_mode != 0u || _editorShotTarget != nil) {
            fprintf(stderr, "bow: setupEditor failed\n");
            return NO;
        }
    }
    return YES;
}

/* ============================================================================
 * v7 3D Editor & Animation Studio — EdHostBridge & EdConsoleHooks
 * ============================================================================ */

static BowRunner *ed_runner(void *u) { return (__bridge BowRunner *)u; }

static uint32_t ed_story_get_act(void *u, uint32_t *out_ch, uint32_t *out_cnt) {
    BowRunner *r = ed_runner(u);
    uint32_t s = (r->_frameIdx > 0u) ? ((r->_frameIdx - 1u) % 3u) : 0u;
    uint32_t ch = r->_slotHud[s].chapter;
    if (ch < 1u) ch = 1u;
    if (out_ch) *out_ch = ch;
    if (out_cnt) *out_cnt = 5u;
    return ch;
}
static void ed_story_set_act(void *u, uint32_t act, uint32_t chapter) {
    BowRunner *r = ed_runner(u);
    uint32_t ch = chapter >= 1u ? chapter : (act >= 1u ? act : 1u);
    if (ch > 5u) ch = 5u;
    if (r->_world) (void)bow_v6_jump_chapter(r->_world, ch);
}
static uint32_t ed_story_get_shrine_mask(void *u) {
    BowRunner *r = ed_runner(u);
    uint32_t s = (r->_frameIdx > 0u) ? ((r->_frameIdx - 1u) % 3u) : 0u;
    return r->_slotHud[s].shrines_lit_mask;
}
static void ed_story_set_shrine_lit(void *u, uint32_t idx, bool lit) {
    BowRunner *r = ed_runner(u);
    if (r && r->_world && idx < BOW_MAX_SHRINES) {
        (void)bow_v6_set_shrine_lit(r->_world, idx, lit ? 1u : 0u);
    }
}
static uint32_t ed_story_get_relic_mask(void *u, uint32_t *out_total) {
    BowRunner *r = ed_runner(u);
    uint32_t s = (r->_frameIdx > 0u) ? ((r->_frameIdx - 1u) % 3u) : 0u;
    if (out_total) *out_total = r->_slotRelicCount[s] > 0u ? r->_slotRelicCount[s] : 10u;
    return r->_slotHud[s].relics_mask;
}
static void ed_story_set_relic_found(void *u, uint32_t idx, bool found) {
    BowRunner *r = ed_runner(u);
    if (r && r->_world && idx < BOW_MAX_RELICS) {
        (void)bow_v6_set_relic_found(r->_world, idx, found ? 1u : 0u);
    }
}
static void ed_story_trigger_cheat(void *u, uint32_t cheat_id, float val) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return;
    switch (cheat_id) {
        case 0u: (void)bow_v6_unlock_all(r->_world); break;
        case 1u:
            for (uint32_t i = 0u; i < BOW_MAX_SHRINES; i++) (void)bow_v6_purify_shrine(r->_world, i);
            break;
        case 2u: {
            uint32_t ph = (uint32_t)clampf_bow(val, 1.0f, 4.0f);
            (void)bow_v6_trigger_boss_phase(r->_world, ph);
            break;
        }
        case 3u: (void)bow_v3_trigger_orrery_hit(r->_world, 1u); break;
        case 4u: (void)bow_v6_set_mood_override(r->_world, (int32_t)BOW_MOOD_RADIANT_DAWN); break;
        default: break;
    }
}
static void ed_story_get_director(void *u, uint32_t *out_phase, float *out_int,
                                  float *out_time_s, uint32_t *out_wave) {
    BowRunner *r = ed_runner(u);
    uint32_t s = (r->_frameIdx > 0u) ? ((r->_frameIdx - 1u) % 3u) : 0u;
    if (out_phase) *out_phase = r->_slotHud[s].boss_phase;
    if (out_int) {
        *out_int = r->_trailerIntensityOverride >= 0.0f
            ? r->_trailerIntensityOverride
            : r->_slotAudioFrame[s].trailer_intensity;
    }
    if (out_time_s) *out_time_s = r->_slotHud[s].elapsed_s;
    if (out_wave) *out_wave = r->_slotHud[s].chapter;
}
static void ed_story_set_director_intensity(void *u, float intensity) {
    BowRunner *r = ed_runner(u);
    r->_trailerIntensityOverride = intensity < 0.0f ? -1.0f : clampf_bow(intensity, 0.0f, 1.0f);
}
static const char *ed_story_get_lore_text(void *u, uint32_t entry_id, const char **out_title) {
    BowRunner *r = ed_runner(u);
    const BowLoreEntry *e = bow_lore_find(&r->_lore, entry_id);
    if (!e && entry_id < r->_lore.entry_count) e = &r->_lore.entries[entry_id];
    if (!e) { if (out_title) *out_title = NULL; return NULL; }
    if (out_title) *out_title = e->title;
    return e->line;
}
static void ed_story_preview_lore(void *u, uint32_t entry_id) {
    BowRunner *r = ed_runner(u);
    const BowLoreEntry *e = bow_lore_find(&r->_lore, entry_id);
    if (e) ed_core_log(ED_CON_LVL_INFO, ED_CON_CAT_GEN, "Lore [%u] %s: %s", entry_id, e->title, e->line);
}
static void ed_cb_apply_settings(const EdSettings *s, uint32_t act_mask, void *u) {
    BowRunner *r = ed_runner(u);
    if (!r || !s) return;
    r->_liveSet = *s;
    r->_hasLiveSet = YES;
    if ((act_mask & (ED_SET_ACT_AUDIO | ED_SET_ACT_RELOADED | ED_SET_ACT_RESET)) != 0u) {
        r->_edBusSavedGain[ED_BUS_MASTER] = s->audio_master;
        r->_edBusSavedGain[ED_BUS_SFX]    = s->audio_sfx;
        r->_edBusSavedGain[ED_BUS_MUSIC]  = s->audio_music;
        r->_edBusSavedGain[ED_BUS_AMB]    = s->audio_ambience;
        r->_edBusSavedGain[ED_BUS_REVERB] = s->audio_reverb;
        r->_muted = s->audio_muted ? YES : NO;
        r->_edBusMute[ED_BUS_MASTER] = r->_muted;
        if (r->_audio) {
            BowAudioMix m = audio_mix_default();
            audio_mac_get_mix(r->_audio, &m);
            m.master   = s->audio_master;
            m.sfx      = r->_edBusMute[ED_BUS_SFX]    ? 0.0f : s->audio_sfx;
            m.music    = r->_edBusMute[ED_BUS_MUSIC]  ? 0.0f : s->audio_music;
            m.ambience = r->_edBusMute[ED_BUS_AMB]    ? 0.0f : s->audio_ambience;
            m.reverb   = r->_edBusMute[ED_BUS_REVERB] ? 0.0f : s->audio_reverb;
            audio_mac_set_mix(r->_audio, &m);
            audio_mac_set_muted(r->_audio, s->audio_muted);
        }
    }
    if (s->budget_q_lock) {
        r->_vfxBudgetQ = clampf_bow(s->budget_q, ED_SET_BUDGET_Q_MIN, ED_SET_BUDGET_Q_MAX);
    }
    if (r->_layer && (act_mask & (ED_SET_ACT_GRAPHICS | ED_SET_ACT_RELOADED | ED_SET_ACT_RESET)) != 0u) {
        r->_layer.displaySyncEnabled = s->vsync ? YES : NO;
    }
    if (!r->_headless && (act_mask & (ED_SET_ACT_RES_CHANGED | ED_SET_ACT_GRAPHICS | ED_SET_ACT_RELOADED | ED_SET_ACT_RESET)) != 0u) {
        if ((act_mask & ED_SET_ACT_RES_CHANGED) != 0u) r->_cfg.native_res = 0u;
        r->_pendingResResize = YES;
    }
    if (r->_sp && !r->_headless && r->_cfg.no_hot_reload == 0u &&
        (act_mask & (ED_SET_ACT_EDITOR | ED_SET_ACT_RELOADED | ED_SET_ACT_RESET)) != 0u) {
        sp_set_hot_reload(r->_sp, s->shader_hot_reload);
    }
    if ((act_mask & (ED_SET_ACT_CONTROLS | ED_SET_ACT_RELOADED | ED_SET_ACT_RESET)) != 0u) {
        r->_pendingMagnetSync = YES;
        if (r->_world) {
            uint32_t want = (s->difficulty < ED_DIFF_COUNT) ? s->difficulty : ED_DIFF_WATCHER;
            if (bow_v6_get_difficulty(r->_world) != want) {
                (void)bow_v6_set_difficulty(r->_world, want);
            }
            r->_liveSet.difficulty = bow_v6_get_difficulty(r->_world);
        }
    }
}

static float bow_tune_ratio(float cur, float base) {
    if (!isfinite(cur) || !isfinite(base)) return 1.0f;
    if (base <= 1e-4f) {
        return (cur <= 1e-4f) ? 1.0f : clampf_bow(1.0f + cur, 0.1f, 5.0f);
    }
    if (cur == base) return 1.0f;
    return clampf_bow(cur / base, 0.1f, 5.0f);
}

static void ed_cb_apply_bow_tuning(const EdBowTuningSet *tuning,
                                   uint32_t changed_arrow_mask,
                                   void *u) {
    BowRunner *r = ed_runner(u);
    if (!r || !r->_world || !tuning) return;
    EdBowTuningSet bal;
    ed_bow_tuning_fill_preset(&bal, ED_BOW_PRESET_BALANCED);
    float baseGravRatio = bow_tune_ratio(tuning->base_gravity, bal.base_gravity);
    bool allIdentity = true;
    float scales[ED_BOW_ARROW_COUNT][6];
    for (uint32_t i = 0u; i < ED_BOW_ARROW_COUNT; i++) {
        const EdArrowTuning *c = &tuning->arrows[i];
        const EdArrowTuning *b = &bal.arrows[i];
        float sp = bow_tune_ratio(c->max_speed_mps, b->max_speed_mps);
        float gr = (baseGravRatio == 1.0f)
            ? bow_tune_ratio(c->gravity_scale, b->gravity_scale)
            : clampf_bow(bow_tune_ratio(c->gravity_scale, b->gravity_scale) * baseGravRatio, 0.1f, 5.0f);
        float dm = bow_tune_ratio(c->base_damage, b->base_damage);
        float ao = bow_tune_ratio(c->aoe_radius_m, b->aoe_radius_m);
        float cd = bow_tune_ratio(c->cooldown_s, b->cooldown_s);
        float dr = bow_tune_ratio(c->draw_time_s, b->draw_time_s);
        scales[i][0] = sp; scales[i][1] = gr; scales[i][2] = dm;
        scales[i][3] = ao; scales[i][4] = cd; scales[i][5] = dr;
        if (sp != 1.0f || gr != 1.0f || dm != 1.0f || ao != 1.0f || cd != 1.0f || dr != 1.0f) {
            allIdentity = false;
        }
    }
    if (allIdentity) {
        (void)bow_ed_reset_arrow_tuning(r->_world);
        return;
    }
    uint32_t mask = (changed_arrow_mask & BOW_ARROW_MASK_ALL);
    if (mask == 0u) mask = BOW_ARROW_MASK_ALL;
    for (uint32_t i = 0u; i < ED_BOW_ARROW_COUNT; i++) {
        if ((mask & (1u << i)) == 0u) continue;
        (void)bow_ed_set_arrow_tuning(r->_world, i,
                                      scales[i][0], scales[i][1], scales[i][2],
                                      scales[i][3], scales[i][4], scales[i][5]);
    }
}

static BOOL convert_ppm_p6_to_png(NSString *ppmPath, NSString *pngPath) {
    NSData *d = [NSData dataWithContentsOfFile:ppmPath];
    if (!d || d.length < 12u) return NO;
    const uint8_t *b = (const uint8_t *)d.bytes;
    size_t len = (size_t)d.length, i = 0u;
    if (b[0] != 'P' || b[1] != '6') return NO;
    i = 2u;
    uint32_t vals[3] = {0, 0, 0};
    for (int vi = 0; vi < 3; vi++) {
        while (i < len) {
            if (b[i] == '#') { while (i < len && b[i] != '\n') i++; }
            else if (b[i] == ' ' || b[i] == '\t' || b[i] == '\r' || b[i] == '\n') i++;
            else break;
        }
        uint64_t acc = 0u;
        BOOL got = NO;
        while (i < len && b[i] >= '0' && b[i] <= '9') {
            acc = acc * 10u + (uint64_t)(b[i] - '0');
            if (acc > 16384u) return NO;
            got = YES;
            i++;
        }
        if (!got) return NO;
        vals[vi] = (uint32_t)acc;
    }
    if (i >= len || vals[0] == 0u || vals[1] == 0u || vals[2] != 255u) return NO;
    i++; /* single whitespace byte after maxval */
    uint32_t w = vals[0], h = vals[1];
    size_t rgbBytes = (size_t)w * (size_t)h * 3u;
    if (len - i < rgbBytes) return NO;
    size_t bpr = (size_t)w * 4u;
    uint8_t *bgra = (uint8_t *)malloc(bpr * (size_t)h);
    if (!bgra) return NO;
    const uint8_t *src = b + i;
    size_t npx = (size_t)w * (size_t)h;
    for (size_t px = 0u; px < npx; px++) {
        bgra[px * 4u + 0u] = src[px * 3u + 2u];
        bgra[px * 4u + 1u] = src[px * 3u + 1u];
        bgra[px * 4u + 2u] = src[px * 3u + 0u];
        bgra[px * 4u + 3u] = 255u;
    }
    BOOL ok = write_bgra_png(pngPath, bgra, w, h, bpr);
    free(bgra);
    return ok;
}

static void ed_cb_mat_rebake(void *u) {
    BowRunner *r = ed_runner(u);
    if (!r || !r->_dev || !r->_queue) return;
    id<MTLCommandBuffer> cb = [r->_queue commandBuffer];
    [cb commit];
    [cb waitUntilCompleted];
    if (r->_sp) {
        id<MTLLibrary> fresh = sp_get_library(r->_sp, "pbr");
        if (fresh) r->_pbrLib = fresh;
    }
    if (!r->_pbrLib) {
        ed_ui_toast(ED_TOAST_ERR, "PBR re-bake failed: missing pbr library");
        return;
    }
    PbrTexBank nb = {0};
    if (!pbr_textures_bake(r->_dev, r->_queue, r->_pbrLib, BOW_SUN_X, BOW_SUN_Y, BOW_SUN_Z, &nb)) {
        ed_ui_toast(ED_TOAST_ERR, "PBR re-bake failed");
        return;
    }
    pbr_textures_release(&r->_pbr);
    r->_pbr = nb;
    ed_ui_toast(ED_TOAST_OK, "PBR re-baked (%.1f ms)", nb.bakeWallMs);
}

static void ed_cb_mat_export_sheet(void *u, const char *png_path) {
    BowRunner *r = ed_runner(u);
    if (!r || !r->_dev || !r->_queue) return;
    BOOL inApp = [[NSBundle mainBundle].bundlePath hasSuffix:@".app"];
    NSString *outPath = nil;
    if (inApp) {
        outPath = [@"~/Desktop/sunstring_pbr_sheet.png" stringByExpandingTildeInPath];
    } else if (png_path && png_path[0] == '/') {
        outPath = [NSString stringWithUTF8String:png_path];
    } else {
        outPath = @"build/pbr_contact_sheet.png";
    }
    if ([outPath.pathExtension.lowercaseString isEqualToString:@"ppm"]) {
        BOOL ok = pbr_textures_dump_sheet(r->_dev, r->_queue, &r->_pbr, outPath.UTF8String);
        ed_ui_toast(ok ? ED_TOAST_OK : ED_TOAST_ERR,
                    ok ? "Exported %s" : "Export failed: %s", outPath.UTF8String);
        return;
    }
    NSString *tmpPpm = [NSTemporaryDirectory() stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"sunstring_pbr_sheet_%d.ppm", (int)getpid()]];
    BOOL ok = pbr_textures_dump_sheet(r->_dev, r->_queue, &r->_pbr, tmpPpm.UTF8String);
    if (ok) ok = convert_ppm_p6_to_png(tmpPpm, outPath);
    [[NSFileManager defaultManager] removeItemAtPath:tmpPpm error:nil];
    ed_ui_toast(ok ? ED_TOAST_OK : ED_TOAST_ERR,
                ok ? "Exported %s" : "Export failed: %s", outPath.UTF8String);
}

static void ed_story_teleport_player(void *u, const float pos[4], float yaw_rad) {
    BowRunner *r = ed_runner(u);
    if (!r->_world || !pos) return;
    uint32_t gm = (r->_edLastFrame.flags & FLAG_GOD_MODE) ? 1u : 0u;
    (void)bow_v3_set_pose3(r->_world, pos[0], pos[1], pos[2], yaw_rad, 0.0f, gm);
    r->_hasPrevCam = NO;
}

static float *ed_mix_field(BowAudioMix *m, EdAudioBus bus) {
    switch (bus) {
        case ED_BUS_MASTER: return &m->master;
        case ED_BUS_SFX:    return &m->sfx;
        case ED_BUS_MUSIC:  return &m->music;
        case ED_BUS_AMB:    return &m->ambience;
        case ED_BUS_REVERB: return &m->reverb;
        default:            return &m->master;
    }
}
static float ed_audio_get_gain(void *u, EdAudioBus bus) {
    BowRunner *r = ed_runner(u);
    BowAudioMix m = audio_mix_default();
    if (r->_audio) audio_mac_get_mix(r->_audio, &m);
    if ((uint32_t)bus < ED_MAX_AUDIO_BUSES && r->_edBusMute[bus]) return r->_edBusSavedGain[bus];
    return *ed_mix_field(&m, bus);
}
static void ed_audio_set_gain(void *u, EdAudioBus bus, float gain01) {
    BowRunner *r = ed_runner(u);
    float g = clampf_bow(gain01, 0.0f, 2.0f);
    if ((uint32_t)bus < ED_MAX_AUDIO_BUSES) {
        r->_edBusSavedGain[bus] = g;
        if (r->_edBusMute[bus]) return;
    }
    if (!r->_audio) return;
    BowAudioMix m = audio_mix_default();
    audio_mac_get_mix(r->_audio, &m);
    *ed_mix_field(&m, bus) = g;
    audio_mac_set_mix(r->_audio, &m);
}
static bool ed_audio_get_mute(void *u, EdAudioBus bus) {
    BowRunner *r = ed_runner(u);
    if (bus == ED_BUS_MASTER) return r->_muted ? true : false;
    return ((uint32_t)bus < ED_MAX_AUDIO_BUSES) ? (r->_edBusMute[bus] ? true : false) : false;
}
static void ed_audio_set_mute(void *u, EdAudioBus bus, bool mute) {
    BowRunner *r = ed_runner(u);
    if ((uint32_t)bus >= ED_MAX_AUDIO_BUSES) return;
    if (bus == ED_BUS_MASTER) {
        r->_muted = mute ? YES : NO;
        r->_edBusMute[0] = r->_muted;
        if (r->_audio) audio_mac_set_muted(r->_audio, mute);
        return;
    }
    if (!r->_audio) { r->_edBusMute[bus] = mute ? YES : NO; return; }
    BowAudioMix m = audio_mix_default();
    audio_mac_get_mix(r->_audio, &m);
    float *fp = ed_mix_field(&m, bus);
    if (mute && !r->_edBusMute[bus]) {
        r->_edBusSavedGain[bus] = *fp;
        *fp = 0.0f;
    } else if (!mute && r->_edBusMute[bus]) {
        *fp = r->_edBusSavedGain[bus] > 0.0f ? r->_edBusSavedGain[bus] : 0.85f;
    }
    r->_edBusMute[bus] = mute ? YES : NO;
    audio_mac_set_mix(r->_audio, &m);
}
static void ed_audio_get_meters(void *u, EdAudioBus bus, float *out_l, float *out_r) {
    BowRunner *r = ed_runner(u);
    BowAudioMeters mt;
    memset(&mt, 0, sizeof(mt));
    if (r->_audio) audio_mac_get_meters(r->_audio, &mt);
    uint32_t bi = MIN((uint32_t)bus, (uint32_t)(BOW_MIX_COUNT - 1));
    if (out_l) *out_l = mt.peak_l[bi];
    if (out_r) *out_r = mt.peak_r[bi];
}
static void ed_audio_play_sfx(void *u, uint32_t sfx_id, float gain, float pitch) {
    BowRunner *r = ed_runner(u);
    if (!r->_audio) return;
    BowAudioEvent ev = {
        .px = 0.0f, .py = 0.0f, .pz = 0.0f,
        .gain = clampf_bow(gain, 0.0f, 2.0f),
        .pitch = pitch > 0.05f ? clampf_bow(pitch, 0.25f, 4.0f) : 1.0f,
        .param = 0.0f,
        .cue_id = sfx_id,
        .meta = bow_audio_pack_event_meta(AUDIO_BUS_SFX, AUDIO_PRIO_HIGH, BOW_AE_FLAG_2D, sfx_id),
    };
    (void)audio_mac_push_events(r->_audio, &ev, 1u);
}
static void ed_audio_stop_all(void *u) {
    BowRunner *r = ed_runner(u);
    if (r->_audio) {
        audio_mac_request_reset(r->_audio);
    }
}
static const char *ed_audio_sfx_name(void *u, uint32_t sfx_id) {
    (void)u;
    static const char *const kNames[] = {
        "None", "Bow Draw", "Bow Loose", "Perfect Glint", "Arrow Whoosh", "Hit Dirt",
        "Hit Stone", "Hit Wood", "Hit Flesh", "Hit Crit", "Bullseye", "Solar Blast",
        "Vortex Hum", "Gale Volley", "Storm Arc", "Rime Freeze", "Orrery Ring", "Orrery Core",
        "Shrine Chime", "Shrine Purify", "Relic Pickup", "Dash", "UI Hover", "UI Click"
    };
    uint32_t n = (uint32_t)(sizeof(kNames) / sizeof(kNames[0]));
    return sfx_id < n ? kNames[sfx_id] : "SFX";
}
static uint32_t ed_audio_active_voices(void *u) {
    BowRunner *r = ed_runner(u);
    BowAudioMeters mt;
    memset(&mt, 0, sizeof(mt));
    if (r->_audio) audio_mac_get_meters(r->_audio, &mt);
    return mt.active_voices;
}

static void ed_cb_set_cursor_locked(void *u, bool locked) {
    BowRunner *r = ed_runner(u);
    if (r->_headless || !r->_view) return;
    if (!locked) {
        [r->_view cancelBowDraw];
        r->_edPendingCancelDraw = YES;
        [r->_view setCursorLocked:NO];
    } else if (!is_menu_mode(r->_curMode) && ed_core_should_lock_cursor()) {
        [r->_view setCursorLocked:YES];
    }
}
static void ed_cb_set_cursor_hint(void *u, EdCursorHint hint) {
    BowRunner *r = ed_runner(u);
    if (r->_headless || hint == r->_edLastCursorHint) return;
    r->_edLastCursorHint = hint;
    NSCursor *c = [NSCursor arrowCursor];
    switch (hint) {
        case ED_CURSOR_IBEAM:     c = [NSCursor IBeamCursor]; break;
        case ED_CURSOR_HAND:      c = [NSCursor pointingHandCursor]; break;
        case ED_CURSOR_RESIZE_EW: c = [NSCursor resizeLeftRightCursor]; break;
        case ED_CURSOR_RESIZE_NS: c = [NSCursor resizeUpDownCursor]; break;
        case ED_CURSOR_CROSSHAIR: c = [NSCursor crosshairCursor]; break;
        case ED_CURSOR_ARROW:
        default:                  c = [NSCursor arrowCursor]; break;
    }
    [c set];
}
static void ed_cb_set_debug_view(void *u, uint32_t view_idx) {
    BowRunner *r = ed_runner(u);
    uint32_t dv = MIN(view_idx, BOW_DBG_VIEW_COUNT - 1u);
    if (dv != r->_debugView && [r ensureDebugViewPSOs:dv]) {
        r->_debugView = dv;
        [r refreshActivePSOs];
    }
}
static void ed_cb_apply_mood(void *u, const BowEdMood *mood) {
    BowRunner *r = ed_runner(u);
    if (!mood) { r->_edHasMoodOverride = NO; return; }
    r->_edMoodOverride = *mood;
    r->_edHasMoodOverride = YES;
}
static void ed_cb_set_orrery_preview(void *u, uint32_t tier, float hit_age_s, bool erupt) {
    BowRunner *r = ed_runner(u);
    r->_edOrreryPreview = YES;
    r->_edOrreryTier = MIN(tier, 3u);
    r->_edOrreryHitAge = hit_age_s;
    if (erupt && r->_world) (void)bow_v3_trigger_orrery_hit(r->_world, tier >= 2u ? 1u : 0u);
}
static void ed_cb_spawn_vfx_hero(void *u, uint32_t fx_id, const float pos[4],
                                 const float dir[4], float scale) {
    BowRunner *r = ed_runner(u);
    if (!pos || r->_edPendingVfxCount >= 32u) return;
    VfxEmitterCmd c;
    memset(&c, 0, sizeof(c));
    c.p0x = c.p1x = pos[0];
    c.p0y = c.p1y = pos[1];
    c.p0z = c.p1z = pos[2];
    c.radius = 0.25f;
    c.scale = scale > 0.01f ? scale : 1.0f;
    if (dir) { c.vx = dir[0] * 6.0f; c.vy = dir[1] * 6.0f; c.vz = dir[2] * 6.0f; }
    c.speed_scale = 1.0f;
    c.meta = (fx_id & 0xFFu) | (127u << 25);
    c.count = 64u;
    c.seed = (uint32_t)(r->_edFrameCounter * 2654435761u) ^ fx_id;
    r->_edPendingVfx[r->_edPendingVfxCount++] = c;
}
static void ed_cb_upload_vfx_catalog(void *u, const VfxEffectDesc *descs, uint32_t count) {
    BowRunner *r = ed_runner(u);
    if (r->_vfx && descs && count > 0u) {
        (void)vfx_update_catalog(r->_vfx, descs, count);
    }
}
static void ed_cb_mark_terrain_dirty(void *u, uint32_t tx0, uint32_t tz0,
                                     uint32_t tx1, uint32_t tz1, bool stroke_ended) {
    (void)tx0; (void)tz0; (void)tx1; (void)tz1;
    BowRunner *r = ed_runner(u);
    r->_edTerrDirty = YES;
    if (stroke_ended) r->_edTerrStrokeEnded = YES;
}
static void ed_cb_upload_splat(void *u, const uint8_t *rgba, uint32_t dim, uint32_t layers) {
    BowRunner *r = ed_runner(u);
    if (!rgba || dim == 0u || layers == 0u || !r->_dev) return;
    const size_t sliceBytes = (size_t)dim * (size_t)dim * 4u;
    const NSUInteger bpr = (NSUInteger)dim * 4u;
    if (!r->_splatOv0Tex || r->_splatOv0Tex.width != dim || r->_splatOv0Tex.height != dim) {
        if (r->_splatOv0Tex) {
            id<MTLResource> old = r->_splatOv0Tex;
            (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, &old, 1u);
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:dim height:dim mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        r->_splatOv0Tex = [r->_dev newTextureWithDescriptor:td];
    }
    if (r->_splatOv0Tex) {
        [r->_splatOv0Tex replaceRegion:MTLRegionMake2D(0, 0, dim, dim) mipmapLevel:0 withBytes:rgba bytesPerRow:bpr];
    }
    if (layers >= 2u) {
        if (!r->_splatOv1Tex || r->_splatOv1Tex.width != dim || r->_splatOv1Tex.height != dim) {
            if (r->_splatOv1Tex) {
                id<MTLResource> old = r->_splatOv1Tex;
                (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, &old, 1u);
            }
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:dim height:dim mipmapped:NO];
            td.storageMode = MTLStorageModeShared;
            td.usage = MTLTextureUsageShaderRead;
            r->_splatOv1Tex = [r->_dev newTextureWithDescriptor:td];
        }
        if (r->_splatOv1Tex) {
            [r->_splatOv1Tex replaceRegion:MTLRegionMake2D(0, 0, dim, dim) mipmapLevel:0 withBytes:(rgba + sliceBytes) bytesPerRow:bpr];
        }
    }
}
static void ed_cb_upload_scatter(void *u, const EdScatterInstGpu *insts, uint32_t count) {
    BowRunner *r = ed_runner(u);
    if (!r || !r->_dev) return;
    uint32_t n = (insts && count > 0u) ? MIN(count, ED_MAX_SCATTER) : 0u;
    if (n == 0u) {
        id<MTLResource> oldP[PROP_KIND_COUNT] = {nil};
        uint32_t oldPC = 0u;
        for (uint32_t kd = 0u; kd < PROP_KIND_COUNT; kd++) {
            if (r->_edScatterPropBuf[kd]) oldP[oldPC++] = r->_edScatterPropBuf[kd];
            r->_edScatterPropBuf[kd] = nil;
            r->_edScatterPropCount[kd] = 0u;
        }
        if (oldPC > 0u) (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldP, oldPC);
        id<MTLResource> oldX[2] = {nil, nil};
        uint32_t oldXC = 0u;
        if (r->_edScatterWfBuf) { oldX[oldXC++] = r->_edScatterWfBuf; r->_edScatterWfBuf = nil; }
        if (r->_edScatterLanternBuf) { oldX[oldXC++] = r->_edScatterLanternBuf; r->_edScatterLanternBuf = nil; }
        r->_edScatterWfCount = 0u;
        r->_edScatterLanternCount = 0u;
        if (oldXC > 0u) (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldX, oldXC);
        return;
    }
    BowProp *buckets = (BowProp *)malloc(sizeof(BowProp) * (size_t)PROP_KIND_COUNT * (size_t)n);
    BowProp *wf = (BowProp *)malloc(sizeof(BowProp) * (size_t)n);
    WbHeroPropInst *lan = (WbHeroPropInst *)malloc(sizeof(WbHeroPropInst) * (size_t)n);
    if (!buckets || !wf || !lan) { free(buckets); free(wf); free(lan); return; }
    uint32_t bcnt[PROP_KIND_COUNT] = {0};
    uint32_t wfCnt = 0u, lanCnt = 0u;
    BOOL hasLanternMesh = (r->_ruinVB && r->_ruinIB && r->_ruinSlice[RUIN_STONE_LANTERN].indexCount > 0u);
    for (uint32_t i = 0u; i < n; i++) {
        const EdScatterInstGpu *si = &insts[i];
        uint32_t preset = si->kind_tint & 0xFFu;
        uint32_t seed8  = (si->kind_tint >> 8u) & 0xFFu;
        float tint      = (float)((si->kind_tint >> 16u) & 0xFFu) / 255.0f;
        float sc        = (isfinite(si->pos_scale[3]) && si->pos_scale[3] > 0.01f) ? si->pos_scale[3] : 1.0f;
        if (preset == ED_SCAT_WILDFLOWER) {
            wf[wfCnt++] = (BowProp){
                .x = si->pos_scale[0], .y = si->pos_scale[1], .z = si->pos_scale[2],
                .scale = sc, .yaw = si->yaw_rad, .kind = PROP_AUTUMN, .tint = tint, .radius = 0.35f * sc,
            };
        } else if (preset == ED_SCAT_LANTERN && hasLanternMesh) {
            lan[lanCnt++] = (WbHeroPropInst){
                .px = si->pos_scale[0], .py = si->pos_scale[1], .pz = si->pos_scale[2], .scale = sc,
                .yaw = si->yaw_rad, .purity = 0.90f, .pulse = 0.20f, .pivot_y = 0.0f,
                .kind = WB_PROP_KIND_MONOLITH, .flags = WB_PROP_FLAG_ACTIVE, .seed = 9000u + seed8 + i, .pad0 = 0u,
            };
        } else {
            uint32_t kd = PROP_STONE;
            switch (preset) {
                case ED_SCAT_PINE:    kd = PROP_PINE;    break;
                case ED_SCAT_BIRCH:   kd = PROP_AUTUMN;  break;
                case ED_SCAT_BOULDER: kd = PROP_BOULDER; break;
                case ED_SCAT_STONE:   kd = PROP_STONE;   break;
                case ED_SCAT_TARGET:  kd = PROP_TARGET;  break;
                default:              kd = PROP_STONE;   break;
            }
            buckets[(size_t)kd * (size_t)n + bcnt[kd]++] = (BowProp){
                .x = si->pos_scale[0], .y = si->pos_scale[1], .z = si->pos_scale[2],
                .scale = sc, .yaw = si->yaw_rad, .kind = kd, .tint = tint, .radius = 0.5f * sc,
            };
        }
    }
    id<MTLResource> oldP[PROP_KIND_COUNT] = {nil};
    uint32_t oldPC = 0u;
    for (uint32_t kd = 0u; kd < PROP_KIND_COUNT; kd++) {
        if (r->_edScatterPropBuf[kd]) oldP[oldPC++] = r->_edScatterPropBuf[kd];
        r->_edScatterPropCount[kd] = bcnt[kd];
        r->_edScatterPropBuf[kd] = (bcnt[kd] > 0u)
            ? [r->_dev newBufferWithBytes:&buckets[(size_t)kd * (size_t)n]
                                   length:sizeof(BowProp) * (size_t)bcnt[kd]
                                  options:MTLResourceStorageModeShared]
            : nil;
    }
    if (oldPC > 0u) (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldP, oldPC);
    id<MTLResource> oldX[2] = {nil, nil};
    uint32_t oldXC = 0u;
    if (r->_edScatterWfBuf) oldX[oldXC++] = r->_edScatterWfBuf;
    if (r->_edScatterLanternBuf) oldX[oldXC++] = r->_edScatterLanternBuf;
    r->_edScatterWfCount = wfCnt;
    r->_edScatterWfBuf = (wfCnt > 0u)
        ? [r->_dev newBufferWithBytes:wf length:sizeof(BowProp) * (size_t)wfCnt options:MTLResourceStorageModeShared]
        : nil;
    r->_edScatterLanternCount = lanCnt;
    r->_edScatterLanternBuf = (lanCnt > 0u)
        ? [r->_dev newBufferWithBytes:lan length:sizeof(WbHeroPropInst) * (size_t)lanCnt options:MTLResourceStorageModeShared]
        : nil;
    if (oldXC > 0u) (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldX, oldXC);
    free(buckets); free(wf); free(lan);
}
static void ed_cb_spawn_ruin(void *u, const char *name, float x, float y, float z, float yaw, float scale) {
    BowRunner *r = ed_runner(u);
    if (!r || !r->_dev || !name || !name[0] || !isfinite(x) || !isfinite(z)) return;
    NSString *req = [[NSString stringWithUTF8String:name] lastPathComponent];
    NSString *reqStem = [req stringByDeletingPathExtension].lowercaseString;
    if (!reqStem.length) return;
    int32_t matchK = -1;
    for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) {
        NSString *stem = [[kRuinFiles[k] lastPathComponent] stringByDeletingPathExtension].lowercaseString;
        if ([stem isEqualToString:reqStem]) { matchK = (int32_t)k; break; }
    }
    if (matchK < 0) {
        ed_ui_toast(ED_TOAST_WARN, "Unknown ruin: %s", name);
        return;
    }
    uint32_t k = (uint32_t)matchK;
    if (r->_ruinSlice[k].indexCount == 0u) {
        ed_ui_toast(ED_TOAST_WARN, "Ruin mesh not loaded: %s", reqStem.UTF8String);
        return;
    }
    uint32_t cnt = r->_ruinInstCount[k];
    if (cnt >= BOW_RUIN_MAX_INST) {
        ed_ui_toast(ED_TOAST_WARN, "Ruin cap (%u) reached for %s", BOW_RUIN_MAX_INST, reqStem.UTF8String);
        return;
    }
    float ty = bow_terrain_height(x, z);
    float py = (!isfinite(y) || (y == 0.0f && fabsf(ty) > 0.25f) || fabsf(y - ty) < 0.05f)
        ? (ty - 0.08f) : y;
    float sc = (isfinite(scale) && scale > 0.05f) ? clampf_bow(scale, 0.05f, 20.0f) : 1.0f;
    float yw = isfinite(yaw) ? yaw : 0.0f;
    WbHeroPropInst inst = (cnt > 0u) ? r->_ruinInst[k][0] : (WbHeroPropInst){
        .purity = 0.50f, .pulse = 0.0f, .pivot_y = 0.0f,
        .kind = WB_PROP_KIND_MONOLITH, .flags = 0u,
    };
    inst.px = x; inst.py = py; inst.pz = z;
    inst.scale = sc; inst.yaw = yw;
    inst.seed = 10000u + k * BOW_RUIN_MAX_INST + cnt;
    inst.pad0 = 0u;
    r->_ruinInst[k][cnt] = inst;
    r->_ruinInstCount[k] = cnt + 1u;
    id<MTLBuffer> nb = [r->_dev newBufferWithBytes:r->_ruinInst[k]
                                            length:sizeof(WbHeroPropInst) * (size_t)(cnt + 1u)
                                           options:MTLResourceStorageModeShared];
    if (nb) {
        if (r->_ruinInstBuf[k]) {
            id<MTLResource> oldRes[1] = { r->_ruinInstBuf[k] };
            (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldRes, 1u);
        }
        r->_ruinInstBuf[k] = nb;
    }
}
static void ed_cb_upload_props(void *u, const BowProp *props, uint32_t count) {
    BowRunner *r = ed_runner(u);
    if (!r->_dev) return;
    uint32_t n = MIN(count, ED_MAX_PROPS);
    BowProp *buckets = (BowProp *)malloc(sizeof(BowProp) * (size_t)PROP_KIND_COUNT * (size_t)MAX(n, 1u));
    if (!buckets) return;
    uint32_t bcnt[PROP_KIND_COUNT] = {0};
    for (uint32_t i = 0u; i < n && props; i++) {
        uint32_t kd = props[i].kind;
        if (kd < PROP_KIND_COUNT) {
            buckets[(size_t)kd * (size_t)MAX(n, 1u) + bcnt[kd]++] = props[i];
        }
    }
    id<MTLResource> oldRes[PROP_KIND_COUNT] = {nil};
    uint32_t oldCnt = 0u;
    for (uint32_t kd = 0u; kd < PROP_KIND_COUNT; kd++) {
        if (r->_propInst[kd]) oldRes[oldCnt++] = r->_propInst[kd];
        r->_propInstCount[kd] = bcnt[kd];
        if (bcnt[kd] > 0u) {
            r->_propInst[kd] = [r->_dev newBufferWithBytes:&buckets[(size_t)kd * (size_t)MAX(n, 1u)]
                                                    length:sizeof(BowProp) * (size_t)bcnt[kd]
                                                   options:MTLResourceStorageModeShared];
        } else {
            r->_propInst[kd] = nil;
        }
    }
    if (oldCnt > 0u) (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldRes, oldCnt);
    free(buckets);
    r->_totalProps = n;
    r->_lastStats.prop_count = n;
    if (r->_world && props) {
        (void)bow_ed_props_replace(r->_world, props, MIN(n, BOW_MAX_PROPS));
    }
}
static void ed_cb_upload_platforms(void *u, const BowPlatform *plats, uint32_t count) {
    BowRunner *r = ed_runner(u);
    if (!r->_dev) return;
    uint32_t n = MIN(count, BOW_MAX_PLATFORMS);
    if (n > 0u && plats) memcpy(r->_plats, plats, sizeof(BowPlatform) * (size_t)n);
    r->_platCount = n;
    PlatformMeshBank nb = {0};
    if (platform_mesh_build(r->_dev, r->_plats, n, &nb)) {
        id<MTLResource> oldRes[2] = { r->_platMesh.vb, r->_platMesh.ib };
        (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldRes, 2u);
        r->_platMesh = nb;
    }
    if (r->_world) {
        (void)bow_ed_platforms_replace(r->_world, r->_plats, n);
    }
    r->_edBridge.tmap_platform_count = n;
    [r reseatDeckRuins];
}
static void ed_cb_set_level_spawn(void *u, const char *level_file,
                                  float x, float y, float z, float yaw_rad, float pitch_rad) {
    BowRunner *r = ed_runner(u);
    if (!r) return;
    if (isfinite(x)) r->_valley.spawn_x = x;
    if (isfinite(y)) r->_valley.spawn_y = y;
    if (isfinite(z)) r->_valley.spawn_z = z;
    if (isfinite(yaw_rad)) r->_valley.spawn_yaw = yaw_rad;
    if (isfinite(pitch_rad)) r->_valley.spawn_pitch = pitch_rad;
    [r syncActiveMapIndexForFile:level_file];
    if (r->_world && r->_curMode != BOW_MODE_TITLE &&
        !r->_cfg.has_cam && !r->_cfg.has_cam3 &&
        r->_cfg.demo_shrine < 0 && r->_cfg.demo_clash == 0u && r->_cfg.demo_finale == 0u) {
        [r resetPoseToSpawn];
    }
}
static bool ed_cb_sample_depth_cpu(void *u, float uv_u, float uv_v, float *out_d) {
    BowRunner *r = ed_runner(u);
    if (!r || !out_d || !isfinite(uv_u) || !isfinite(uv_v)) return false;
    if (uv_u < 0.0f || uv_u > 1.0f || uv_v < 0.0f || uv_v > 1.0f) return false;
    const float *ivp = r->_edLastFrame.inv_view_proj;
    const float *vp  = r->_edLastFrame.view_proj;
    float nx = 2.0f * uv_u - 1.0f, ny = 1.0f - 2.0f * uv_v;
    /* Unproject near (z=0) and mid-far (z=0.95) points (column-major 4x4). */
    float p0[4] = {
        ivp[0]*nx + ivp[4]*ny + ivp[12],
        ivp[1]*nx + ivp[5]*ny + ivp[13],
        ivp[2]*nx + ivp[6]*ny + ivp[14],
        ivp[3]*nx + ivp[7]*ny + ivp[15],
    };
    float p1[4] = {
        p0[0] + ivp[8]*0.95f,  p0[1] + ivp[9]*0.95f,
        p0[2] + ivp[10]*0.95f, p0[3] + ivp[11]*0.95f,
    };
    if (fabsf(p0[3]) < 1e-6f || fabsf(p1[3]) < 1e-6f) return false;
    float ox = p0[0]/p0[3], oy = p0[1]/p0[3], oz = p0[2]/p0[3];
    float dx = p1[0]/p1[3] - ox, dy = p1[1]/p1[3] - oy, dz = p1[2]/p1[3] - oz;
    float len = sqrtf(dx*dx + dy*dy + dz*dz);
    if (!(len > 1e-4f) || !isfinite(len)) return false;
    dx /= len; dy /= len; dz /= len;
    /* Coarse terrain-height raymarch + 6-step bisection. */
    float tPrev = 0.5f;
    float hPrev = (oy + dy * tPrev) - bow_terrain_height(ox + dx * tPrev, oz + dz * tPrev);
    if (hPrev <= 0.0f) return false;
    float tHit = -1.0f;
    for (int i = 1; i <= 48; ++i) {
        float t = tPrev + (tPrev < 30.0f ? 2.0f : 6.0f);
        float px = ox + dx * t, py = oy + dy * t, pz = oz + dz * t;
        if (fabsf(px) > 160.0f || fabsf(pz) > 160.0f) break;
        float h = py - bow_terrain_height(px, pz);
        if (h <= 0.0f) {
            float lo = tPrev, hi = t;
            for (int b = 0; b < 6; ++b) {
                float mid = 0.5f * (lo + hi);
                float hm = (oy + dy * mid) - bow_terrain_height(ox + dx * mid, oz + dz * mid);
                if (hm > 0.0f) lo = mid; else hi = mid;
            }
            tHit = 0.5f * (lo + hi);
            break;
        }
        tPrev = t;
    }
    if (tHit <= 0.0f) return false;
    float hx = ox + dx * tHit, hy = oy + dy * tHit, hz = oz + dz * tHit;
    float cz = vp[2]*hx + vp[6]*hy + vp[10]*hz + vp[14];
    float cw = vp[3]*hx + vp[7]*hy + vp[11]*hz + vp[15];
    if (fabsf(cw) < 1e-6f) return false;
    float zNdc = cz / cw;
    if (!(zNdc >= 0.0f && zNdc < 1.0f)) return false;
    *out_d = ED_WORLD_Z0 + zNdc * ED_WORLD_Z_SPAN;
    return true;
}
static void ed_cb_push_horde_delta(void *u, const HordeDeltaCmd *cmd) {
    BowRunner *r = ed_runner(u);
    if (!cmd || r->_edPendingDeltaCount >= 256u) return;
    r->_edPendingDeltas[r->_edPendingDeltaCount++] = *cmd;
}
static void ed_cb_upload_arch_specs(void *u, const HordeArchSpec *specs,
                                    const HordeArchVisual *vis, uint32_t count) {
    (void)vis;
    BowRunner *r = ed_runner(u);
    if (r->_horde && specs && count > 0u) {
        horde_update_arch_specs(r->_horde, specs, count);
    }
}
static bool ed_cb_horde_hot_patch_bat(void *u, uint32_t arch, uint32_t clip_idx,
                                      const uint16_t *f16_mats, uint32_t mat_count) {
    BowRunner *r = ed_runner(u);
    if (!r->_horde || !f16_mats || mat_count == 0u) return false;
    if (!r->_edHasCreaturePack || arch >= HORDE_ARCH_COUNT || clip_idx >= BCR_CLIP_COUNT) return false;
    uint32_t firstMat = r->_edCreaturePack.archMeta[arch].clips[clip_idx].first_mat;
    return horde_hot_swap_bat(r->_horde, arch, f16_mats, (size_t)mat_count * BCR_BONE_MAT_BYTES, firstMat);
}
static bool ed_cb_horde_hot_swap_pack(void *u, const void *bcr_bytes, size_t bcr_len,
                                      uint32_t dirty_arch_mask, bool rebake_impostors) {
    (void)rebake_impostors;
    BowRunner *r = ed_runner(u);
    if (!r->_horde) return false;
    const char *path = r->_edCreaturesC[0] ? r->_edCreaturesC : "build/creatures.bcr";
    if (bcr_bytes && bcr_len > 0u) {
        char err[128] = {0};
        if (!ed_persist_write_atomic(path, bcr_bytes, bcr_len, false, NULL, err, sizeof(err))) {
            ed_core_log(ED_CON_LVL_ERR, ED_CON_CAT_GEN, "BCR write failed: %s", err);
            return false;
        }
    }
    bool ok = horde_hot_swap_pack(r->_horde, path, dirty_arch_mask);
    if (ok && r->_dev) {
        CreaturePack np = {0};
        if (creature_pack_load(r->_dev, path, &np)) {
            if (r->_edHasCreaturePack) {
                id<MTLResource> oldRes[4] = {
                    r->_edCreaturePack.vb, r->_edCreaturePack.ib,
                    r->_edCreaturePack.batBuf, r->_edCreaturePack.archMetaBuf
                };
                (void)ed_retire_push(&r->_edRetire, r->_edFrameCounter, oldRes, 4u);
            }
            r->_edCreaturePack = np;
            r->_edHasCreaturePack = YES;
        }
    }
    return ok;
}
static void ed_cb_set_lab_active(void *u, bool active, bool studio_mode,
                                 const HordeLightEnv *env, const EdLabStageGpu *stage) {
    BowRunner *r = ed_runner(u);
    r->_edLabActive = active ? YES : NO;
    r->_edLabStudio = studio_mode ? YES : NO;
    if (env) r->_edLabEnv = *env;
    if (stage) {
        r->_edLabStage = *stage;
        if (r->_horde) {
            uint32_t fl = (stage->flags >> 8u) & 0x7u;
            horde_set_force_lod(r->_horde, (active && fl >= 1u && fl <= 4u) ? (int32_t)(fl - 1u) : -1);
        }
    } else if (!active && r->_horde) {
        horde_set_force_lod(r->_horde, -1);
    }
}
static void ed_cb_fire_test_arrow(void *u, uint32_t arrow_kind, const float orig[4],
                                  const float dir[4], bool aim_weakpoint) {
    BowRunner *r = ed_runner(u);
    if (!orig || !dir || r->_edPendingArrowCount >= 16u) return;
    HordeArrowSeg seg;
    memset(&seg, 0, sizeof(seg));
    seg.px = orig[0]; seg.py = orig[1]; seg.pz = orig[2];
    seg.r_body_pad = aim_weakpoint ? 0.05f : 0.14f;
    seg.dx = dir[0] * 48.0f; seg.dy = dir[1] * 48.0f; seg.dz = dir[2] * 48.0f;
    seg.aoe_radius = (arrow_kind == 1u) ? 5.5f : 0.0f;
    seg.arrow_id = 0x70000000u + (++r->_edTestArrowSeq);
    seg.flags_pierce = (arrow_kind & 0xFu) | (4u << 4) | (aim_weakpoint ? (1u << 12) : 0u);
    seg.damage = 120;
    seg.knockback = 12.0f;
    for (int i = 0; i < 4; i++) seg.recent_hits[i] = 0xFFFFFFFFu;
    r->_edPendingArrows[r->_edPendingArrowCount++] = seg;
}
static uint64_t ed_cb_pie_create_world(void *u, uint32_t seed) {
    BowRunner *r = ed_runner(u);
    uint32_t initHorde = r->_cfg.no_horde ? 0u : MIN(r->_cfg.horde_count, HORDE_MAX_CAP);
    uint32_t initVfx = r->_cfg.no_vfx ? 0u : 1u;
    uint64_t h = bow_v3_create(seed ? seed : r->_cfg.seed, initHorde, initVfx);
    if (h) {
        (void)bow_v6_set_mode(h, BOW_MODE_SANDBOX);
        (void)bow_v6_unlock_all(h);
    }
    return h;
}
static void ed_cb_pie_destroy_world(void *u, uint64_t handle) {
    (void)u;
    if (handle) bow_v3_destroy(handle);
}
static void ed_cb_pie_reset_gpu_pools(void *u) {
    BowRunner *r = ed_runner(u);
    r->_forceHordeClear = YES;
    r->_forceVfxReset = YES;
    r->_hasPrevCam = NO;
}
static void ed_cb_drain_gpu(void *u) {
    BowRunner *r = ed_runner(u);
    if (!r->_queue) return;
    id<MTLCommandBuffer> cb = [r->_queue commandBuffer];
    [cb commit];
    [cb waitUntilCompleted];
}
static void ed_cb_request_quit(void *u) {
    BowRunner *r = ed_runner(u);
    [r saveProgress];
    [r stopLoop];
}

/* ---- EdConsoleHooks (all 30 built-in console commands) ---- */

static uint32_t ed_parse_arch_name(const char *s) {
    if (!s || !s[0]) return 0u;
    if (s[0] >= '0' && s[0] <= '7' && s[1] == '\0') return (uint32_t)(s[0] - '0');
    if (strcasestr(s, "wolf"))     return 0u;
    if (strcasestr(s, "wendigo"))  return 1u;
    if (strcasestr(s, "wyvern"))   return 2u;
    if (strcasestr(s, "beetle"))   return 3u;
    if (strcasestr(s, "behemoth")) return 4u;
    if (strcasestr(s, "sentinel")) return 5u;
    if (strcasestr(s, "stag"))     return 6u;
    if (strcasestr(s, "archon"))   return 7u;
    return 0u;
}
static bool ed_con_spawn(void *u, const char *arch_or_id, uint32_t count, float dist_m) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    uint32_t arch = ed_parse_arch_name(arch_or_id);
    uint32_t n = MIN(MAX(count, 1u), 128u);
    float d = dist_m > 0.5f ? dist_m : 10.0f;
    float cx = r->_edLastFrame.cam_x + sinf(r->_edLastFrame.yaw) * d;
    float cz = r->_edLastFrame.cam_z - cosf(r->_edLastFrame.yaw) * d;
    HordeEntityId nilId = { 0xFFFFFFFFu, 0u };
    for (uint32_t i = 0u; i < n; i++) {
        float ang = (float)i * 2.3999632f;
        float rad = (n > 1u) ? sqrtf((float)i) * 1.4f : 0.0f;
        float px = cx + cosf(ang) * rad;
        float pz = cz + sinf(ang) * rad;
        float py = bow_terrain_height(px, pz);
        HordeTrs32 trs = { px, py, pz, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f };
        HordeEntityId outId = {0, 0};
        (void)bow_ed_entity_spawn(r->_world, arch, 0u, nilId, &trs, &outId);
    }
    return true;
}
static bool ed_con_horde(void *u, uint32_t count) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    return bow_v3_set_horde_target(r->_world, MIN(count, HORDE_MAX_CAP)) != 0u;
}
static bool ed_con_allies(void *u, uint32_t count) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    return bow_v6_set_ally_target(r->_world, MIN(count, HORDE_MAX_CAP)) != 0u;
}
static bool ed_con_clash(void *u, int32_t toggle_or_count) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    if (toggle_or_count < 0) r->_clashActive = !r->_clashActive;
    else r->_clashActive = (toggle_or_count > 0);
    if (r->_clashActive) {
        uint32_t allies = toggle_or_count > 1 ? (uint32_t)toggle_or_count : 4000u;
        (void)bow_v6_set_ally_target(r->_world, allies);
        (void)bow_v3_set_horde_target(r->_world, MIN(allies * 4u, HORDE_MAX_CAP));
    } else {
        (void)bow_v6_set_ally_target(r->_world, 0u);
    }
    return true;
}
static bool ed_con_killall(void *u) {
    BowRunner *r = ed_runner(u);
    if (r->_world) {
        (void)bow_v3_set_horde_target(r->_world, 0u);
        (void)bow_v6_set_ally_target(r->_world, 0u);
    }
    r->_forceHordeClear = YES;
    return true;
}
static bool ed_con_god(void *u, int32_t mode) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    uint32_t cur = (r->_edLastFrame.flags & FLAG_GOD_MODE) ? 1u : 0u;
    uint32_t next = (mode < 0) ? (cur ^ 1u) : (mode ? 1u : 0u);
    (void)bow_v3_set_pose3(r->_world, r->_edLastFrame.player_x, r->_edLastFrame.player_y,
                           r->_edLastFrame.player_z, r->_edLastFrame.yaw, r->_edLastFrame.pitch, next);
    return true;
}
static bool ed_con_tp(void *u, float x, float y, float z, bool has_y) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    float py = has_y ? y : bow_terrain_height(x, z);
    uint32_t gm = (has_y || (r->_edLastFrame.flags & FLAG_GOD_MODE)) ? 1u : 0u;
    (void)bow_v3_set_pose3(r->_world, x, py, z, r->_edLastFrame.yaw, r->_edLastFrame.pitch, gm);
    r->_hasPrevCam = NO;
    return true;
}
static bool ed_con_mood(void *u, int32_t mood_idx) {
    BowRunner *r = ed_runner(u);
    r->_edHasMoodOverride = NO;
    if (!r->_world) return false;
    return bow_v6_set_mood_override(r->_world, mood_idx) != 0u;
}
static bool ed_con_chapter(void *u, uint32_t ch) {
    BowRunner *r = ed_runner(u);
    if (!r->_world || ch < 1u || ch > 5u) return false;
    return bow_v6_jump_chapter(r->_world, ch) != 0u;
}
static bool ed_con_purify(void *u, int32_t idx) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    if (idx < 0) {
        for (uint32_t i = 0u; i < BOW_MAX_SHRINES; i++) (void)bow_v6_purify_shrine(r->_world, i);
        return true;
    }
    return (idx < (int32_t)BOW_MAX_SHRINES) && (bow_v6_purify_shrine(r->_world, (uint32_t)idx) != 0u);
}
static bool ed_con_unlock(void *u) {
    BowRunner *r = ed_runner(u);
    return r->_world && bow_v6_unlock_all(r->_world) != 0u;
}
static bool ed_con_boss(void *u, uint32_t ph) {
    BowRunner *r = ed_runner(u);
    return r->_world && ph >= 1u && ph <= 4u && bow_v6_trigger_boss_phase(r->_world, ph) != 0u;
}
static bool ed_con_dawn(void *u) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    r->_edHasMoodOverride = NO;
    (void)bow_v6_trigger_boss_phase(r->_world, 4u);
    (void)bow_v6_set_mood_override(r->_world, (int32_t)BOW_MOOD_RADIANT_DAWN);
    return true;
}
static bool ed_con_orrery(void *u, int32_t tier_or_core) {
    BowRunner *r = ed_runner(u);
    if (!r->_world) return false;
    return bow_v3_trigger_orrery_hit(r->_world, (tier_or_core < 0 || tier_or_core >= 2) ? 1u : 0u) != 0u;
}
static bool ed_con_timescale(void *u, float scale) {
    BowRunner *r = ed_runner(u);
    r->_edTimeScale = clampf_bow(scale, 0.0f, 4.0f);
    if (r->_world) (void)bow_ed_set_ctrl(r->_world, 0xFFFFFFFFu, r->_edTimeScale, 0u);
    return true;
}
static bool ed_con_debugview(void *u, uint32_t dv) {
    ed_cb_set_debug_view(u, dv);
    return true;
}
static bool ed_con_reload_shaders(void *u) {
    BowRunner *r = ed_runner(u);
    if (!r->_sp) return false;
    sp_trigger_reload(r->_sp, NULL);
    return true;
}
static bool ed_con_reload_creatures(void *u) {
    return ed_cb_horde_hot_swap_pack(u, NULL, 0u, 0u, true);
}
static bool ed_con_save(void *u, const char *path_or_null) {
    (void)path_or_null;
    BowRunner *r = ed_runner(u);
    [r saveProgress];
    EdDocument *doc = ed_core_get_doc();
    return doc ? ed_persist_save_all(&r->_edBridge, doc, true) : true;
}
static bool ed_con_load(void *u, const char *path_or_null) {
    (void)path_or_null;
    BowRunner *r = ed_runner(u);
    EdDocument *doc = ed_core_get_doc();
    return doc ? ed_persist_load_all(&r->_edBridge, doc) : false;
}
static bool ed_con_shot(void *u, const char *path_or_null) {
    BowRunner *r = ed_runner(u);
    BOOL inApp = [[NSBundle mainBundle].bundlePath hasSuffix:@".app"];
    NSString *p = (path_or_null && path_or_null[0])
        ? [[NSString stringWithUTF8String:path_or_null] stringByExpandingTildeInPath]
        : (inApp ? [@"~/Desktop/sunstring_shot.png" stringByExpandingTildeInPath]
                 : @"build/console_shot.png");
    if (!r->_headless) {
        r->_pendingConShotPath = p;
        return true;
    }
    if (!r->_offTex) return false;
    NSUInteger bpr = (((NSUInteger)r->_drawW * 4u) + 255u) & ~(NSUInteger)255u;
    uint8_t *px = (uint8_t *)malloc(bpr * (NSUInteger)r->_drawH);
    if (!px) return false;
    [r->_offTex getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, r->_drawW, r->_drawH) mipmapLevel:0];
    BOOL ok = write_bgra_png(p, px, r->_drawW, r->_drawH, bpr);
    free(px);
    return ok ? true : false;
}
static bool ed_con_record(void *u, const char *sub_or_path, uint32_t fps) {
    BowRunner *r = ed_runner(u);
    if (!sub_or_path || strcmp(sub_or_path, "stop") == 0) {
        return ed_camseq_is_recording() ? ed_camseq_record_end() : false;
    }
    return ed_camseq_record_begin(sub_or_path, r->_drawW, r->_drawH, fps > 0u ? (float)fps : 60.0f);
}
static bool ed_con_replay(void *u, const char *sub, const char *arg) {
    BowRunner *r = ed_runner(u);
    EdReplay *rp = ed_ws_ecs_get_replay();
    if (!rp) rp = &r->_edCliReplay;
    if (!sub) return false;
    char err[128] = {0};
    if (strcmp(sub, "rec") == 0) {
        EdReplayMeta m = {
            .abi_version = bow_abi_version(), .seed = r->_cfg.seed,
            .initial_horde = r->_cfg.horde_count, .flags = 0u,
            .ckpt_interval = ED_REPLAY_CKPT_INTERVAL, .fixed_hz = 60u,
            .initial_digest = r->_world ? bow_v3_digest(r->_world) : 0u,
        };
        return ed_replay_record_begin(rp, &m);
    } else if (strcmp(sub, "stop") == 0) {
        if (rp->mode == ED_REPLAY_RECORDING) ed_replay_record_end(rp, r->_world ? bow_v3_digest(r->_world) : 0u);
        else ed_replay_play_stop(rp);
        return true;
    } else if (strcmp(sub, "play") == 0) {
        if (arg && arg[0] && !ed_replay_load(rp, arg, err, sizeof(err))) return false;
        return ed_replay_play_begin(rp, r->_world ? bow_v3_digest(r->_world) : 0u);
    } else if (strcmp(sub, "load") == 0 && arg && arg[0]) {
        return ed_replay_load(rp, arg, err, sizeof(err));
    } else if (strcmp(sub, "save") == 0 && arg && arg[0]) {
        return ed_replay_save(rp, arg, err, sizeof(err));
    } else if (strcmp(sub, "pause") == 0) {
        ed_replay_set_paused(rp, !rp->paused);
        return true;
    }
    return false;
}
static bool ed_con_stats(void *u, EdConsole *con) {
    BowRunner *r = ed_runner(u);
    double vramMb = r->_dev ? ((double)r->_dev.currentAllocatedSize / (1024.0 * 1024.0)) : 0.0;
    ed_console_log(con, ED_CON_LVL_INFO, ED_CON_CAT_GEN,
                   "fps=%.1f cpu=%.2fms gpu=%.2fms vram=%.1fMB draw=%ux%u render=%ux%u alive=%u q=%.2f lod=%.2f",
                   (double)r->_lastStats.fps, (double)r->_lastCpuMs, (double)r->_lastStats.gpu_ms,
                   vramMb, r->_drawW, r->_drawH, r->_renderW, r->_renderH,
                   r->_edLastFrame.horde_alive, (double)r->_vfxBudgetQ, (double)r->_hordeLodBias);
    return true;
}

- (EdMetalCtx)makeEdMetalCtx {
    EdMetalCtx mctx;
    mctx.device = _dev;
    mctx.ui_lib = _editorLib;
    mctx.gizmo_lib = _editorLib;
    mctx.anim_lib = _editorLib;
    mctx.depth_tex = _depthTex ? _depthTex : _dummyDepthTex;
    mctx.scratch_depth_tex = _edScratchDepthTex;
    mctx.creature_pack = _edHasCreaturePack ? &_edCreaturePack : NULL;
    mctx.mat_lib = _editorLib;
    mctx.pbr_bank = &_pbr;
    return mctx;
}

- (BOOL)setupEditor {
    NSString *root = _edRootDir.length ? _edRootDir : @".";
    NSString *assets = [root stringByAppendingPathComponent:@"assets"];
    NSString *build = [root stringByAppendingPathComponent:@"build"];
    NSString *creatures = _creaturesPath.length ? _creaturesPath : [build stringByAppendingPathComponent:@"creatures.bcr"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:creatures]) {
        NSString *alt = [assets stringByAppendingPathComponent:@"creatures.bcr"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:alt]) creatures = alt;
    }
    snprintf(_edRootC, sizeof(_edRootC), "%s", root.UTF8String);
    snprintf(_edAssetsC, sizeof(_edAssetsC), "%s", assets.UTF8String);
    snprintf(_edBuildC, sizeof(_edBuildC), "%s", build.UTF8String);
    snprintf(_edCreaturesC, sizeof(_edCreaturesC), "%s", creatures.UTF8String);

    _edCreaturePack = (CreaturePack){0};
    _edHasCreaturePack = creature_pack_load(_dev, creatures.length ? creatures.UTF8String : NULL, &_edCreaturePack) ? YES : NO;
    if (_edHasCreaturePack && _edCreaturePack.loadedPath[0]) {
        snprintf(_edCreaturesC, sizeof(_edCreaturesC), "%s", _edCreaturePack.loadedPath);
    }

    BowAudioMix defMix = audio_mix_default();
    _edBusSavedGain[ED_BUS_MASTER] = defMix.master;
    _edBusSavedGain[ED_BUS_SFX]    = defMix.sfx;
    _edBusSavedGain[ED_BUS_MUSIC]  = defMix.music;
    _edBusSavedGain[ED_BUS_AMB]    = defMix.ambience;
    _edBusSavedGain[ED_BUS_REVERB] = defMix.reverb;

    void *u = (__bridge void *)self;
    memset(&_edBridge, 0, sizeof(_edBridge));
    _edBridge.user = u;
    _edBridge.root_dir = _edRootC;
    _edBridge.assets_dir = _edAssetsC;
    _edBridge.build_dir = _edBuildC;
    _edBridge.creatures_path = _edCreaturesC;
    _edBridge.world_handle = _world;
    _edBridge.frame_idx = 0u;
    _edBridge.frame = &_edLastFrame;
    _edBridge.stats = &_lastStats;
    _edBridge.profiler = &_edProfSnap;
    _edBridge.shaders = _sp;

    _edBridge.story = (EdStoryHooks){
        .user = u,
        .get_act = ed_story_get_act,
        .set_act = ed_story_set_act,
        .get_shrine_mask = ed_story_get_shrine_mask,
        .set_shrine_lit = ed_story_set_shrine_lit,
        .get_relic_mask = ed_story_get_relic_mask,
        .set_relic_found = ed_story_set_relic_found,
        .trigger_cheat = ed_story_trigger_cheat,
        .get_director = ed_story_get_director,
        .set_director_intensity = ed_story_set_director_intensity,
        .get_lore_text = ed_story_get_lore_text,
        .preview_lore = ed_story_preview_lore,
        .teleport_player = ed_story_teleport_player,
    };
    _edBridge.audio = (EdAudioHooks){
        .user = u,
        .get_bus_gain = ed_audio_get_gain,
        .set_bus_gain = ed_audio_set_gain,
        .get_bus_mute = ed_audio_get_mute,
        .set_bus_mute = ed_audio_set_mute,
        .get_bus_meters = ed_audio_get_meters,
        .play_sfx = ed_audio_play_sfx,
        .stop_all = ed_audio_stop_all,
        .sfx_name = ed_audio_sfx_name,
        .active_voices = ed_audio_active_voices,
    };
    _edBridge.set_cursor_locked = ed_cb_set_cursor_locked;
    _edBridge.set_cursor_hint = ed_cb_set_cursor_hint;
    _edBridge.set_debug_view = ed_cb_set_debug_view;
    _edBridge.apply_mood = ed_cb_apply_mood;
    _edBridge.set_orrery_preview = ed_cb_set_orrery_preview;
    _edBridge.spawn_vfx_hero = ed_cb_spawn_vfx_hero;
    _edBridge.upload_vfx_catalog = ed_cb_upload_vfx_catalog;
    _edBridge.mark_terrain_dirty = ed_cb_mark_terrain_dirty;
    _edBridge.upload_splat = ed_cb_upload_splat;
    _edBridge.upload_scatter = ed_cb_upload_scatter;
    _edBridge.upload_props = ed_cb_upload_props;
    _edBridge.upload_platforms = ed_cb_upload_platforms;
    _edBridge.set_level_spawn = ed_cb_set_level_spawn;
    _edBridge.spawn_ruin = ed_cb_spawn_ruin;
    _edBridge.sample_depth_cpu = ed_cb_sample_depth_cpu;
    _edBridge.push_horde_delta = ed_cb_push_horde_delta;
    _edBridge.upload_arch_specs = ed_cb_upload_arch_specs;
    _edBridge.horde_hot_patch_bat = ed_cb_horde_hot_patch_bat;
    _edBridge.horde_hot_swap_pack = ed_cb_horde_hot_swap_pack;
    _edBridge.set_lab_active = ed_cb_set_lab_active;
    _edBridge.fire_test_arrow = ed_cb_fire_test_arrow;
    _edBridge.pie_create_world = ed_cb_pie_create_world;
    _edBridge.pie_destroy_world = ed_cb_pie_destroy_world;
    _edBridge.pie_reset_gpu_pools = ed_cb_pie_reset_gpu_pools;
    _edBridge.drain_gpu = ed_cb_drain_gpu;
    _edBridge.request_quit = ed_cb_request_quit;
    _edBridge.headless = _headless ? true : false;
    _edBridge.in_game_menu = is_menu_mode(_curMode) ? true : false;
    snprintf(_gpuNameC, sizeof(_gpuNameC), "%s", (_dev && _dev.name) ? _dev.name.UTF8String : "Apple GPU");
    _edBridge.gpu_name = _gpuNameC;
    _edBridge.tmap_platforms = _plats;
    _edBridge.tmap_platform_count = _platCount;

    if (!ed_core_init(&_edBridge)) {
        fprintf(stderr, "bow: ed_core_init failed\n");
        return NO;
    }
    _edReady = YES;
    {
        EdSettingsState *sst = ed_core_settings();
        if (sst) {
            sst->auto_persist = !_headless;
            ed_settings_set_apply_cb(sst, ed_cb_apply_settings, u);
            ed_cb_apply_settings(&sst->cur,
                                 ED_SET_ACT_CHANGED | ED_SET_ACT_GRAPHICS |
                                 ED_SET_ACT_CONTROLS | ED_SET_ACT_AUDIO |
                                 ED_SET_ACT_EDITOR, u);
        }
        EdBowTuner *bt = ed_ws_lab_get_bow_tuner();
        if (bt) {
            ed_bow_tuner_set_apply_cb(bt, ed_cb_apply_bow_tuning, u);
            EdBowTuningSet defTuning;
            memset(&defTuning, 0, sizeof(defTuning));
            ed_bow_tuning_fill_preset(&defTuning, ED_BOW_PRESET_BALANCED);
            if (memcmp(&bt->tuning, &defTuning, sizeof(EdBowTuningSet)) != 0) {
                ed_cb_apply_bow_tuning(&bt->tuning, BOW_ARROW_MASK_ALL, u);
            }
        }
        EdMatStudio *ms = ed_ws_vfx_get_mat_studio();
        if (ms) {
            EdMatStudioCallbacks mcb = {
                .on_rebake = ed_cb_mat_rebake,
                .on_export_sheet = ed_cb_mat_export_sheet,
                .on_override_changed = NULL,
                .user = u,
            };
            ed_mat_studio_set_callbacks(ms, mcb);
        }
        EdFeats *ft = ed_core_feats();
        if (ft) {
            BOOL quiet = (_headless || _shotPath != nil || _editorShotTarget != nil ||
                          _cfg.bench != 0u || _benchHordeCsv != nil);
            ft->auto_persist = !quiet;
            ft->suppress_toasts = quiet ? true : false;
            if (quiet) ed_feats_clear_toasts(ft);
        }
    }

    /* Seed initial document props/platforms/arch_specs if empty. */
    EdDocument *doc = ed_core_get_doc();
    if (doc) {
        doc->base_seed = _cfg.seed;
        if (doc->prop_count == 0u && _world) {
            doc->prop_count = bow_filter_monument_props(
                doc->props, bow_v3_fill_props(_world, doc->props, BOW_MAX_PROPS));
            for (uint32_t i = 0u; i < doc->prop_count; i++) {
                if (doc->prop_uids[i] == 0u) doc->prop_uids[i] = ed_uid_alloc(doc);
            }
        }
        if (doc->platform_count == 0u && _platCount > 0u) {
            doc->platform_count = _platCount;
            memcpy(doc->platforms, _plats, sizeof(BowPlatform) * (size_t)_platCount);
            for (uint32_t i = 0u; i < _platCount; i++) {
                if (doc->platform_uids[i] == 0u) doc->platform_uids[i] = ed_uid_alloc(doc);
            }
        }
        if (_horde) {
            horde_get_arch_specs(_horde, doc->arch_specs, ED_MAX_ARCHES);
        }
        if (_edHasCreaturePack) {
            doc->arch_present_mask = _edCreaturePack.presentMask;
        }
    }

    EdConsoleHooks ch = {
        .user = u,
        .spawn = ed_con_spawn,
        .horde = ed_con_horde,
        .allies = ed_con_allies,
        .clash = ed_con_clash,
        .killall = ed_con_killall,
        .god = ed_con_god,
        .tp = ed_con_tp,
        .mood = ed_con_mood,
        .chapter = ed_con_chapter,
        .purify = ed_con_purify,
        .unlock = ed_con_unlock,
        .boss = ed_con_boss,
        .dawn = ed_con_dawn,
        .orrery = ed_con_orrery,
        .timescale = ed_con_timescale,
        .debugview = ed_con_debugview,
        .reload_shaders = ed_con_reload_shaders,
        .reload_creatures = ed_con_reload_creatures,
        .save = ed_con_save,
        .load = ed_con_load,
        .shot = ed_con_shot,
        .record = ed_con_record,
        .replay = ed_con_replay,
        .stats = ed_con_stats,
        .on_unknown = NULL,
    };
    ed_console_set_hooks(ed_core_console(), &ch);

    if (_editorLib) {
        EdMetalCtx mctx = [self makeEdMetalCtx];
        _edMetalReady = ed_core_init_metal(&mctx, _edLastDpr) ? YES : NO;
        _edBrushReady = ed_terrain_brush_init_metal(_dev, _editorLib,
                                                    MTLPixelFormatBGRA8Unorm_sRGB,
                                                    MTLPixelFormatDepth32Float) ? YES : NO;
        ed_profiler_set_metal_target(ed_core_profiler(), _dev, _queue);
    }

    /* Optional CLI --level <path> */
    if (_levelPath.length > 0u) {
        BOOL moveP = (!_cfg.has_cam && !_cfg.has_cam3 &&
                      _cfg.demo_shrine < 0 && _cfg.demo_clash == 0u && _cfg.demo_finale == 0u);
        BOOL loaded = [self loadLevelFromPath:_levelPath applyMood:(_cfg.mood_override < 0) movePlayer:moveP];
        if (_world && _cfg.mood_override >= 0) {
            (void)bow_v6_set_mood_override(_world, _cfg.mood_override);
        }
        if (!loaded) {
            fprintf(stderr, "bow: --level failed to load %s\n", _levelPath.UTF8String);
        }
    }

    /* Optional CLI --replay / --record-keys */
    if (_replayPath || _recordKeysPath) {
        NSString *rdir = [assets stringByAppendingPathComponent:@"replays"];
        ed_replay_init(&_edCliReplay, rdir.UTF8String);
        if (_replayPath) {
            char err[128] = {0};
            if (ed_replay_load(&_edCliReplay, _replayPath.UTF8String, err, sizeof(err)) &&
                ed_replay_play_begin(&_edCliReplay, bow_v3_digest(_world))) {
                _edCliReplayActive = YES;
            } else {
                fprintf(stderr, "bow: --replay failed (%s): %s\n", _replayPath.UTF8String, err);
            }
        } else if (_recordKeysPath) {
            EdReplayMeta m = {
                .abi_version = bow_abi_version(), .seed = _cfg.seed,
                .initial_horde = _cfg.horde_count, .flags = 0u,
                .ckpt_interval = ED_REPLAY_CKPT_INTERVAL, .fixed_hz = 60u,
                .initial_digest = bow_v3_digest(_world),
            };
            _edCliRecordActive = ed_replay_record_begin(&_edCliReplay, &m) ? YES : NO;
        }
    }

    if (_cfg.editor_mode != 0u) {
        ed_core_set_mode(ED_MODE_EDIT);
        _edPrevMode = ED_MODE_EDIT;
        if (_cfg.editor_mode == 2u)      ed_core_set_workspace(ED_WS_ANIMATE);
        else if (_cfg.editor_mode == 3u) ed_core_set_workspace(ED_WS_PLAYGROUND);
        else                             ed_core_set_workspace(ED_WS_WORLD);
    }
    audio_mac_set_pcm_tap(bow_audio_viz_pcm_tap, ed_ws_story_get_audio_viz());
    return (_editorLib == nil) ? YES : _edMetalReady;
}

- (void)syncEditorTerrainIfDirty {
    ed_retire_drain(&_edRetire, _edFrameCounter);
    if (!_edReady) return;
    EdTerrain *et = ed_ws_world_get_terrain();
    if (_edTerrDirty) {
        _edTerrDirty = NO;
        const uint32_t V = 221u;
        const size_t vbBytes = sizeof(TerrainVert) * (size_t)V * (size_t)V;
        id<MTLBuffer> newVB = nil;
        if (et && et->initialized && et->verts) {
            newVB = [_dev newBufferWithBytes:et->verts length:vbBytes options:MTLResourceStorageModeShared];
        } else {
            EdDocument *doc = ed_core_get_doc();
            if (doc && doc->terrain_delta) {
                TerrainVert *tv = (TerrainVert *)malloc(vbBytes);
                if (tv) {
                    const float half = 220.0f, step = (half * 2.0f) / 220.0f;
                    for (uint32_t iz = 0u; iz < V; iz++) {
                        float z = -half + (float)iz * step;
                        for (uint32_t ix = 0u; ix < V; ix++) {
                            float x = -half + (float)ix * step;
                            float y = bow_terrain_height(x, z) + doc->terrain_delta[iz * V + ix];
                            tv[iz * V + ix] = (TerrainVert){ x, y, z, 0, 1, 0, bow_path_factor(x, z), 0 };
                        }
                    }
                    for (uint32_t iz = 0u; iz < V; iz++) {
                        uint32_t zm = iz > 0u ? iz - 1u : 0u, zp = iz + 1u < V ? iz + 1u : V - 1u;
                        for (uint32_t ix = 0u; ix < V; ix++) {
                            uint32_t xm = ix > 0u ? ix - 1u : 0u, xp = ix + 1u < V ? ix + 1u : V - 1u;
                            float hx = (tv[iz * V + xp].py - tv[iz * V + xm].py) / ((float)(xp - xm) * step);
                            float hz = (tv[zp * V + ix].py - tv[zm * V + ix].py) / ((float)(zp - zm) * step);
                            V3 n = v3_norm(v3(-hx, 1.0f, -hz));
                            tv[iz * V + ix].nx = n.x; tv[iz * V + ix].ny = n.y; tv[iz * V + ix].nz = n.z;
                        }
                    }
                    newVB = [_dev newBufferWithBytes:tv length:vbBytes options:MTLResourceStorageModeShared];
                    free(tv);
                }
            }
        }
        if (newVB) {
            if (_terrVB) {
                id<MTLResource> old = _terrVB;
                (void)ed_retire_push(&_edRetire, _edFrameCounter, &old, 1u);
            }
            _terrVB = newVB;
        }
    }
    if (_edTerrStrokeEnded) {
        _edTerrStrokeEnded = NO;
        if (_vfx && et && et->initialized) {
            float *h512 = (float *)malloc(sizeof(float) * (size_t)VFX_HEIGHT_RES * VFX_HEIGHT_RES);
            if (h512) {
                ed_terrain_bake_height_f32(et, h512, VFX_HEIGHT_RES);
                vfx_update_heightfield(_vfx, h512);
                free(h512);
            }
        }
        if (_world) {
            (void)bow_ed_rebuild_dirty(_world, ED_REBUILD_TERRAIN | ED_REBUILD_SDF | ED_REBUILD_FLOW);
        }
        if (_horde && _world) {
            float *sdf = (float *)malloc(sizeof(float) * (size_t)HORDE_SDF_DIM * HORDE_SDF_DIM * 4u);
            if (sdf) {
                if (bow_v3_bake_terrain_sdf(_world, sdf, HORDE_SDF_DIM)) {
                    horde_update_terrain_sdf(_horde, sdf);
                }
                free(sdf);
            }
        }
    }
    if (et && et->initialized) {
        EdTerrRect sr = ed_terr_rect_empty();
        uint32_t sf = ed_terrain_pop_staggered_sync(et, &sr);
        if ((sf & ED_TERR_SYNC_FLOW_FIELD) && _horde && _flowBuf && _world) {
            if (bow_v3_fill_flow(_world, _flowBuf, BOW_FLOW_BYTES) == BOW_FLOW_BYTES) {
                horde_upload_flow(_horde, _flowBuf, HORDE_FLOW_DIM);
            }
        }
    }
}

- (void)pushEditorProfilerWithCpuMs:(float)cpuMs {
    if (!_edReady) return;
    _lastCpuMs = cpuMs;
    float gpuMs = _lastStats.gpu_ms;
    uint64_t vramUsed = _dev ? (uint64_t)_dev.currentAllocatedSize : 0u;
    uint64_t vramMax  = _dev ? (uint64_t)_dev.recommendedMaxWorkingSetSize : 0u;

    EdProfMemory mem;
    memset(&mem, 0, sizeof(mem));
    uint64_t slcHot = ed_profiler_estimate_bow_slc(_renderW, _renderH,
                                                   _edLastFrame.horde_alive,
                                                   _vfx ? 65536u : 0u,
                                                   true, &mem);
    mem.device_allocated_bytes = vramUsed;
    mem.device_recommended_max_bytes = vramMax;

    EdProfiler *prof = ed_core_profiler();
    if (prof) {
        ed_profiler_set_memory(prof, &mem);
        EdProfFrame pf;
        memset(&pf, 0, sizeof(pf));
        pf.frame_idx = _edFrameCounter;
        pf.cpu_ms = cpuMs;
        pf.gpu_ms = gpuMs;
        pf.frame_ms = fmaxf(cpuMs, gpuMs);
        pf.alive_entities = _edLastFrame.horde_alive;
        ed_profiler_push_frame(prof, &pf);
    }

    uint32_t rh = _edProfSnap.ring_head % ED_PROF_RING;
    _edProfSnap.frame_ms[rh] = fmaxf(cpuMs, gpuMs);
    _edProfSnap.gpu_ms[rh] = gpuMs;
    _edProfSnap.ring_head = (rh + 1u) % ED_PROF_RING;
    _edProfSnap.cpu_wall_ms = cpuMs;
    _edProfSnap.gpu_wall_ms = gpuMs;
    _edProfSnap.vfx_budget_q = _vfxBudgetQ;
    _edProfSnap.horde_lod_bias = _hordeLodBias;
    _edProfSnap.vram_used_bytes = vramUsed;
    _edProfSnap.vram_budget_bytes = vramMax;
    _edProfSnap.slc_hot_bytes = slcHot;
}

- (void)syncEdBridgeSnapshot {
    uint32_t s = _edLastSlot % 3u;
    _edBridge.tmap_platforms      = _plats;
    _edBridge.tmap_platform_count = _platCount;
    _edBridge.tmap_shrines        = _slotShrines[s];
    _edBridge.tmap_shrine_count   = _slotShrineCount[s];
    _edBridge.tmap_relics         = _slotRelics[s];
    _edBridge.tmap_relic_count    = _slotRelicCount[s];
    _edBridge.tmap_flow_rg8       = (const int8_t *)_flowBuf;
    _edBridge.tmap_flow_dim       = _flowBuf ? HORDE_FLOW_DIM : 0u;
    _edBridge.tmap_ally_alive     = MAX(_slotHud[s].ally_count, _slotAudioFrame[s].ally_alive);
    _edBridge.tmap_can_teleport   = (_curMode == BOW_MODE_SANDBOX) ||
                                    ((_edLastFrame.flags & FLAG_GOD_MODE) != 0u) ||
                                    (_cfg.god_mode != 0u);
    _edBridge.headless            = _headless ? true : false;
    _edBridge.in_game_menu        = is_menu_mode(_curMode) ? true : false;
    _edBridge.gpu_name            = _gpuNameC;
    _edBridge.codex_hud           = &_slotHud[s];
    if (_horde && ed_core_is_codex_open()) {
        horde_get_arch_specs(_horde, _edCodexArchSpecs, HORDE_ARCH_COUNT);
        _edBridge.codex_arch_specs      = _edCodexArchSpecs;
        _edBridge.codex_arch_spec_count = HORDE_ARCH_COUNT;
    } else {
        _edBridge.codex_arch_specs      = NULL;
        _edBridge.codex_arch_spec_count = 0u;
    }
    _edBridge.codex_is_sandbox    = (_curMode == BOW_MODE_SANDBOX);
    _edBridge.codex_strict_story  = (_curMode == BOW_MODE_STORY);
}

- (void)feedGpuMs:(float)ms {
    if (!(ms > 0.0f && ms < 1000.0f)) return;
    _lastStats.gpu_ms = ms;
    if (_vfx) {
        if (_hasLiveSet && _liveSet.budget_q_lock) {
            _vfxBudgetQ = clampf_bow(_liveSet.budget_q, ED_SET_BUDGET_Q_MIN, ED_SET_BUDGET_Q_MAX);
        } else {
            _vfxBudgetQ = vfx_update_governor(_vfx, ms);
        }
    }
    if (_horde) _hordeLodBias = horde_update_governor(_horde, ms);
}

- (void)drainGpuTelemetry {
    uint32_t seq = atomic_load_explicit(&_atomicGpuSeq, memory_order_acquire);
    if (seq != _seenGpuSeq) {
        _seenGpuSeq = seq;
        float ms = atomic_load_explicit(&_atomicGpuMs, memory_order_relaxed);
        [self feedGpuMs:ms];
    }
}

- (void)syncDynamicForSlot:(NSUInteger)slot frame:(const BowFrame *)frame {
    if (frame->flags & FLAG_RESET) {
        memset(_bursts, 0, sizeof(_bursts));
        _burstHead = 0u;
    }
    if (frame->event_count > 0u) {
        BowEvent evs[BOW_MAX_EVENTS];
        uint32_t ne = bow_v3_fill_events(_world, evs, BOW_MAX_EVENTS);
        for (uint32_t i = 0; i < ne; i++) {
            _burstSeq = (_burstSeq + 1u) & 0x00FFFFFFu;
            _bursts[_burstHead] = (BowBurst){
                evs[i].x, evs[i].y, evs[i].z, frame->time,
                evs[i].nx, evs[i].ny, evs[i].nz,
                (evs[i].kind & 0xFFu) | (_burstSeq << 8u),
            };
            _burstHead = (_burstHead + 1u) % BOW_MAX_BURSTS;
        }
    }
    BowArrow *adst = (BowArrow *)((uint8_t *)_arrowRing.contents + slot * BOW_ARROW_STRIDE);
    _slotArrowCount[slot] = bow_v3_fill_arrows(_world, adst, BOW_MAX_ARROWS);
    memcpy((uint8_t *)_burstRing.contents + slot * BOW_BURST_STRIDE, _bursts, sizeof(_bursts));
}

- (BowFrame *)stepWorldForSlot:(uint32_t)slot input:(const BowInput *)in {
    [self drainGpuTelemetry];

    // Zero-stall readback from a guaranteed-completed ring slot.
    HordeCombatReadback combat;
    memset(&combat, 0, sizeof(combat));
    const HordeHitEvent *hits = NULL;
    uint32_t hitCount = 0u;
    bool hasCombat = false;
    if (_edReady && _edBridge.world_handle != 0u && _edBridge.world_handle != _world) {
        _world = _edBridge.world_handle;
    }
    bool skipRb = _edReady ? ed_core_consume_skip_rb() : false;
    uint32_t readSlot = _headless ? _lastDoneSlot : (_slotSubmitted[slot] ? slot : UINT32_MAX);
    if (readSlot != UINT32_MAX && !skipRb) {
        if (_horde) {
            hasCombat = horde_read_combat(_horde, readSlot, &combat, &hits, &hitCount);
        }
        if (_vfx) {
            (void)vfx_read_stats(_vfx, readSlot, &_lastVfxStats);
        }
    }

    /* Live sweeping 48 s orbit camera on the TITLE screen (unless explicitly posed/scripted). */
    if (_curMode == BOW_MODE_TITLE && !_cfg.has_cam && !_cfg.has_cam3 && !_scriptActive) {
        float ang = (float)fmod(_titleOrbitT, 48.0) * (BOW_TAU / 48.0f);
        float cx = sinf(ang) * 46.0f;
        float cz = -14.0f + cosf(ang) * 52.0f;
        float cy = fmaxf(bow_terrain_height(cx, cz) + 8.5f, 16.5f + 4.5f * sinf(ang * 2.0f));
        float dx = 0.0f - cx, dz = -34.0f - cz;
        float horiz = sqrtf(dx * dx + dz * dz);
        (void)bow_v3_set_pose3(_world, cx, cy, cz, atan2f(dx, -dz), atan2f(14.0f - cy, horiz), 1u);
        _titleOrbitT += (double)(in->dt_raw > 0.0f ? in->dt_raw : (1.0f / 60.0f));
    }

    BowInput stepIn = *in;
    EdReplay *ecsRp = _edReady ? ed_ws_ecs_get_replay() : NULL;
    EdReplay *playRp = _edCliReplayActive ? &_edCliReplay
                     : ((ecsRp && ecsRp->mode == ED_REPLAY_PLAYING && !ecsRp->paused) ? ecsRp : NULL);
    BOOL playedReplayTick = NO;
    if (playRp) {
        BowInput repIn;
        uint32_t keepQuit = stepIn.buttons & BTN_QUIT;
        if (ed_replay_play_next(playRp, &repIn)) {
            repIn.width = stepIn.width;
            repIn.height = stepIn.height;
            repIn.buttons |= keepQuit;
            stepIn = repIn;
            playedReplayTick = YES;
        } else if (playRp == &_edCliReplay) {
            _edCliReplayActive = NO;
        }
    }
    if (_edPendingCancelDraw) {
        stepIn.buttons = (stepIn.buttons & ~BTN_DRAW) | BTN_CANCEL;
        _edPendingCancelDraw = NO;
    }
    if (_edTimeScale != 1.0f) {
        stepIn.dt_raw *= _edTimeScale;
    }
    EdPhotoState *photoPre = _edReady ? ed_core_photo() : NULL;
    const BOOL photoActive = (photoPre && photoPre->active) ? YES : NO;
    const float photoScale = photoActive ? ed_photo_time_scale(photoPre) : 1.0f;
    if (photoActive) {
        stepIn.dt_raw *= photoScale;
    }
    if (_pendingReset) {
        stepIn.buttons |= BTN_RESET;
        _pendingReset = NO;
    }
    BOOL injectedMagnet = NO;
    if (_pendingMagnetSync && _hasLiveSet && _hasSeenMagnet) {
        BOOL wantMag = _liveSet.weakpoint_magnetism ? YES : NO;
        if (wantMag == _prevMagnetOn) {
            _pendingMagnetSync = NO;
        } else if (!is_menu_mode(_curMode) && !_sentMagnetEdge && (stepIn.buttons & BTN_MAGNET) == 0u) {
            stepIn.buttons |= BTN_MAGNET;
            injectedMagnet = YES;
        }
    }
    _sentMagnetEdge = injectedMagnet;
    if ((stepIn.buttons & BTN_WIND_GUIDE) != 0u) {
        _windPulseAge = 0.0f;
        _windPulseSeed++;
    } else {
        _windPulseAge = fminf(_windPulseAge + fmaxf(stepIn.dt_raw, 0.0f), 99.0f);
    }

    VfxBatch *vfxBatch = _vfx ? vfx_begin_slot(_vfx, slot) : NULL;
    HordeBatch *hordeBatch = _horde ? horde_begin_slot(_horde, slot) : NULL;
    BowFrame *frame = (BowFrame *)((uint8_t *)_frameRing.contents + (NSUInteger)slot * BOW_FRAME_STRIDE);

    (void)bow_v3_step(_world,
                      &stepIn,
                      &_lastStats,
                      hasCombat ? &combat : NULL,
                      hasCombat ? hits : NULL,
                      hasCombat ? hitCount : 0u,
                      _vfxBudgetQ,
                      _hordeLodBias,
                      frame,
                      vfxBatch,
                      hordeBatch);

    {
        BOOL curMag = (frame->magnet_on != 0u) ? YES : NO;
        if (_pendingMagnetSync && _hasLiveSet && curMag == (_liveSet.weakpoint_magnetism ? YES : NO)) {
            _pendingMagnetSync = NO;
        } else if (!_pendingMagnetSync && _hasSeenMagnet && curMag != _prevMagnetOn && _edReady) {
            EdSettingsState *sst = ed_core_settings();
            if (sst) {
                sst->cur.weakpoint_magnetism = (curMag ? true : false);
                _liveSet.weakpoint_magnetism = sst->cur.weakpoint_magnetism;
            }
        }
        _prevMagnetOn = curMag;
        _hasSeenMagnet = YES;
    }
    if (photoActive && photoScale <= 0.0f) {
        frame->sim_dt = 0.0f;
        if (hordeBatch) hordeBatch->header.flags |= HORDE_BATCH_PAUSE_SIM;
    }
    if (_hasLiveSet) {
        float bobK = _liveSet.head_bob ? _liveSet.head_bob_scale : 0.0f;
        frame->bob_x *= bobK;
        frame->bob_y *= bobK;
        float shakeK = _liveSet.screen_shake ? _liveSet.screen_shake_scale : 0.0f;
        frame->tremor *= shakeK;
    }

    /* Optional Photo Mode / --script / Settings base FOV & Photo roll (RH-ZO forward-Z). */
    if (frame->aspect > 1e-4f) {
        BOOL rebuildProj = NO;
        float fovRad = frame->fov_rad;
        if (photoActive) {
            fovRad = clampf_bow(photoPre->fov_deg, ED_PHOTO_FOV_MIN_DEG, ED_PHOTO_FOV_MAX_DEG) * (BOW_PI / 180.0f);
            if (fabsf(photoPre->roll_deg) > 1e-3f) {
                float rm[16], vm[16];
                ed_photo_build_roll_mat4(photoPre->roll_deg, rm);
                mat4_mul_col(rm, frame->view_mat, vm);
                memcpy(frame->view_mat, vm, sizeof(vm));
            }
            rebuildProj = YES;
        } else if (_scriptFovDeg > 1.0f) {
            fovRad = _scriptFovDeg * (BOW_PI / 180.0f);
            rebuildProj = YES;
        } else if (_hasLiveSet && fabsf(_liveSet.base_fov_deg - 72.0f) > 0.05f) {
            fovRad = clampf_bow(frame->fov_rad * (_liveSet.base_fov_deg / 72.0f),
                                20.0f * (BOW_PI / 180.0f), 110.0f * (BOW_PI / 180.0f));
            rebuildProj = YES;
        }
        if (rebuildProj) {
            float f = 1.0f / tanf(fovRad * 0.5f);
            const float zn = VFX_NEAR_Z, zf = VFX_FAR_Z;
            float pm[16] = {0};
            pm[0] = f / frame->aspect;
            pm[5] = f;
            pm[10] = zf / (zn - zf);
            pm[11] = -1.0f;
            pm[14] = (zn * zf) / (zn - zf);
            float vp[16], ivp[16];
            mat4_mul_col(pm, frame->view_mat, vp);
            if (mat4_inv_col(vp, ivp)) {
                frame->fov_rad = fovRad;
                memcpy(frame->proj_mat, pm, sizeof(pm));
                memcpy(frame->view_proj, vp, sizeof(vp));
                memcpy(frame->inv_view_proj, ivp, sizeof(ivp));
            }
        }
    }

    if (_edCliRecordActive) {
        (void)ed_replay_record_tick(&_edCliReplay, &stepIn, bow_v3_digest(_world));
    } else if (ecsRp && ecsRp->mode == ED_REPLAY_RECORDING) {
        (void)ed_replay_record_tick(ecsRp, &stepIn, bow_v3_digest(_world));
    } else if (playedReplayTick && playRp) {
        (void)ed_replay_play_verify(playRp, bow_v3_digest(_world));
    }

    /* In Playground 128 m studio mode, isolate the GPU horde from valley spawns & terrain SDF. */
    const BOOL edLabStudioNow = _edReady && (ed_core_get_mode() != ED_MODE_PLAY) &&
                                (ed_core_get_workspace() == ED_WS_PLAYGROUND) &&
                                _edLabActive && _edLabStudio;
    if (hordeBatch && edLabStudioNow) {
        hordeBatch->header.delta_count = 0u;
        hordeBatch->header.bulk_seed_count = 0u;
        hordeBatch->header.bulk_ally_count = 0u;
        hordeBatch->header.target_count = 0u;
        hordeBatch->header.flags &= ~(HORDE_BATCH_BULK_SEED | HORDE_BATCH_SPAWN_ALLIES);
        if (!ed_ws_lab_is_jump_in()) {
            hordeBatch->header.flags |= HORDE_BATCH_PAUSE_SIM;
        }
        if (hordeBatch->header.active_cap < 256u) {
            hordeBatch->header.active_cap = 256u;
        }
    }

    /* Flush editor-queued horde deltas, test arrows, and hero VFX cmds. */
    if (hordeBatch && _edPendingDeltaCount > 0u) {
        for (uint32_t i = 0u; i < _edPendingDeltaCount && hordeBatch->header.delta_count < HORDE_MAX_DELTAS; i++) {
            if (_edPendingDeltas[i].op == DELTA_OP_CLEAR_ALL) {
                hordeBatch->header.flags |= HORDE_BATCH_CLEAR_ALL;
            }
            if (_edPendingDeltas[i].op == DELTA_OP_SPAWN &&
                hordeBatch->header.active_cap <= _edPendingDeltas[i].slot) {
                hordeBatch->header.active_cap = _edPendingDeltas[i].slot + 1u;
            }
            hordeBatch->deltas[hordeBatch->header.delta_count++] = _edPendingDeltas[i];
        }
        _edPendingDeltaCount = 0u;
    }
    if (hordeBatch && _edPendingArrowCount > 0u) {
        for (uint32_t i = 0u; i < _edPendingArrowCount && hordeBatch->header.arrow_count < HORDE_MAX_ARROW_SEGS; i++) {
            hordeBatch->arrows[hordeBatch->header.arrow_count++] = _edPendingArrows[i];
        }
        _edPendingArrowCount = 0u;
    }
    if (vfxBatch && _edPendingVfxCount > 0u) {
        for (uint32_t i = 0u; i < _edPendingVfxCount && vfxBatch->header.cmd_count < VFX_MAX_CMDS; i++) {
            vfxBatch->cmds[vfxBatch->header.cmd_count++] = _edPendingVfx[i];
        }
        _edPendingVfxCount = 0u;
    }
    if (vfxBatch && _edOrreryPreview && _edReady && ed_core_get_mode() != ED_MODE_PLAY) {
        vfxBatch->orrery.tier_seed = (vfxBatch->orrery.tier_seed & ~0xFu) | (_edOrreryTier & 0xFu);
        vfxBatch->orrery.hit_age = _edOrreryHitAge;
    }

    /* v7 Editor 3D camera override & Studio Stage detection. */
    BOOL edInEdit = _edReady && (ed_core_get_mode() != ED_MODE_PLAY);
    EdWorkspace edWs = _edReady ? ed_core_get_workspace() : ED_WS_WORLD;
    BOOL edJumpIn = edInEdit && (edWs == ED_WS_PLAYGROUND) && ed_ws_lab_is_jump_in();
    BOOL edStudio = edInEdit && _pLabSky && _pLabDisc &&
                    ((edWs == ED_WS_PLAYGROUND && _edLabActive && _edLabStudio) || (edWs == ED_WS_ANIMATE));
    _slotEdStudio[slot] = edStudio;
    if (vfxBatch && _edReady && vfxBatch->header.light_count < VFX_MAX_LIGHTS) {
        const EdLightRig *rig = ed_ws_world_get_light_rig();
        if (rig) {
            uint32_t room = VFX_MAX_LIGHTS - vfxBatch->header.light_count;
            if (edStudio && rig->studio.enabled) {
                const float targetWs[4] = { 0.0f, 1.2f, 0.0f, 1.0f };
                uint32_t added = ed_light_rig_eval_studio_proxy(
                    rig, targetWs, 0.0f,
                    &vfxBatch->lights[vfxBatch->header.light_count], room);
                vfxBatch->header.light_count += MIN(added, room);
            } else if (rig->enabled && rig->count > 0u) {
                uint32_t added = ed_light_rig_eval(
                    rig, frame->time,
                    &vfxBatch->lights[vfxBatch->header.light_count], room);
                vfxBatch->header.light_count += MIN(added, room);
            }
        }
    }
    if (edInEdit && !edJumpIn) {
        EdCam *ec = ed_core_get_cam();
        if (ec) {
            float aspect = (float)_renderW / (float)MAX(_renderH, 1u);
            ed_gizmo_cam_build_matrices(ec, aspect, frame->view_mat, frame->proj_mat,
                                        frame->view_proj, frame->inv_view_proj);
            frame->cam_x = ec->pos[0];
            frame->cam_y = ec->pos[1];
            frame->cam_z = ec->pos[2];
            frame->yaw = ec->yaw;
            frame->pitch = ec->pitch;
            frame->fov_rad = ec->fov_deg * (BOW_PI / 180.0f);
            frame->aspect = aspect;
        }
    }

    /* Pull v6 HUD, BowMood (384 B), Boss, world items, and procedural audio. */
    memset(&_slotHud[slot], 0, sizeof(BowHudState));
    memset(&_slotMood[slot], 0, sizeof(BowMood));
    memset(&_slotBoss[slot], 0, sizeof(BowBossState));
    (void)bow_v6_fill_hud(_world, &_slotHud[slot], &_slotMood[slot], &_slotBoss[slot]);
    _curMode = _slotHud[slot].mode;
    if ((_slotHud[slot].hud_flags & HUD_FLAG_WIND_ACTIVE) != 0u && _windPulseAge > 2.6f) {
        _windPulseAge = 0.0f;
        _windPulseSeed++;
    }

    memset(_slotShrines[slot], 0, sizeof(_slotShrines[slot]));
    memset(_slotNodes[slot], 0, sizeof(_slotNodes[slot]));
    memset(_slotRelics[slot], 0, sizeof(_slotRelics[slot]));
    memset(_slotPopups[slot], 0, sizeof(_slotPopups[slot]));
    BowOrb *orbDst = (BowOrb *)((uint8_t *)_orbRing.contents + (NSUInteger)slot * BOW_ORB_STRIDE);
    memset(orbDst, 0, BOW_ORB_STRIDE);
    _slotShrineCount[slot] = MIN(bow_v6_fill_shrines(_world, _slotShrines[slot], BOW_MAX_SHRINES), BOW_MAX_SHRINES);
    _slotNodeCount[slot]   = MIN(bow_v6_fill_nodes(_world, _slotNodes[slot], BOW_MAX_SHRINE_NODES), BOW_MAX_SHRINE_NODES);
    _slotRelicCount[slot]  = MIN(bow_v6_fill_relics(_world, _slotRelics[slot], BOW_MAX_RELICS), BOW_MAX_RELICS);
    for (uint32_t ri = 0u; ri < _slotRelicCount[slot]; ri++) {
        _slotRelics[slot][ri].py = [self seatedMonolithYForRelic:&_slotRelics[slot][ri]];
    }
    _slotOrbCount[slot]    = MIN(bow_v6_fill_orbs(_world, orbDst, BOW_MAX_ORBS), BOW_MAX_ORBS);
    _slotPopupCount[slot]  = MIN(bow_v6_fill_popups(_world, _slotPopups[slot], BOW_MAX_POPUPS), BOW_MAX_POPUPS);
    if (_hasLiveSet) {
        if (_liveSet.damage_popups == ED_POPUP_OFF) {
            _slotPopupCount[slot] = 0u;
        } else if (_liveSet.damage_popups == ED_POPUP_CRITS) {
            uint32_t keep = 0u;
            for (uint32_t pi = 0u; pi < _slotPopupCount[slot]; pi++) {
                if (_slotPopups[slot][pi].kind != POPUP_KIND_DAMAGE) {
                    _slotPopups[slot][keep++] = _slotPopups[slot][pi];
                }
            }
            _slotPopupCount[slot] = keep;
        }
    }

    /* Atomic save on shrine purify, victory, or explicit SAVE_DIRTY. */
    if (!_headless) {
        uint32_t lit = _slotHud[slot].shrines_lit_mask;
        BOOL newShrine = (lit & ~_prevShrinesLitMask) != 0u;
        BOOL newVictory = (_curMode == BOW_MODE_VICTORY && _prevSavedMode != BOW_MODE_VICTORY);
        BOOL dirty = (_slotHud[slot].run_flags & RUN_FLAG_SAVE_DIRTY) != 0u;
        if (newShrine || newVictory || dirty) [self saveProgress];
        _prevShrinesLitMask = lit;
        _prevSavedMode = _curMode;
    }

    memset(&_slotAudioFrame[slot], 0, sizeof(BowAudioFrame));
    uint32_t nAe = MIN(bow_v6_fill_audio(_world, &_slotAudioFrame[slot], _slotAudioEvts[slot], BOW_MAX_AUDIO_EVENTS),
                       BOW_MAX_AUDIO_EVENTS);
    const uint32_t nAeSim = nAe;
    for (uint32_t pi = 0u; pi < _pendingSfxCount && nAe < BOW_MAX_AUDIO_EVENTS; pi++) {
        _slotAudioEvts[slot][nAe++] = _pendingSfx[pi];
    }
    _pendingSfxCount = 0u;
    if (_trailerIntensityOverride >= 0.0f) {
        _slotAudioFrame[slot].trailer_intensity = clampf_bow(_trailerIntensityOverride, 0.0f, 1.0f);
    }
    _slotAudioEvtCount[slot] = nAe;
    if (_audio && !_recording && !_headless) {
        audio_mac_submit(_audio, &_slotAudioFrame[slot], _slotAudioEvts[slot], nAe);
    }
    if (_edReady && _editorShotTarget == nil) {
        EdFeats *ft = ed_core_feats();
        const BowHudState *fh = &_slotHud[slot];
        if (ft) {
            BOOL quiet = (_headless || _shotPath != nil || _cfg.bench != 0u || _benchHordeCsv != nil);
            if (quiet) {
                ft->auto_persist = false;
                ft->suppress_toasts = true;
            }
            if (!_featPrevValid) {
                _featPrevFreed       = fh->freed_count;
                _featPrevKills       = frame->kills;
                _featPrevShrinesMask = fh->shrines_lit_mask;
                _featPrevRelicsMask  = fh->relics_mask;
                _featPrevMode        = _curMode;
                _featPrevValid       = YES;
            }
            BOOL inPlay = !edInEdit &&
                          (_curMode == BOW_MODE_STORY || _curMode == BOW_MODE_SANDBOX ||
                           _curMode == BOW_MODE_VICTORY);
            if (inPlay) {
                uint32_t arrows = 0u, crits = 0u;
                for (uint32_t ai = 0u; ai < nAeSim; ai++) {
                    uint32_t cue = _slotAudioEvts[slot][ai].cue_id;
                    if (cue == SFX_BOW_LOOSE) arrows++;
                    else if (cue == SFX_CRIT_PING) crits++;
                    else if (cue == SFX_SOLAR_COLLAPSE) ed_feats_record_combo(ft, true);
                    else if (cue == SFX_COMBO_GEN) ed_feats_record_combo(ft, false);
                }
                if (arrows > 0u) ed_feats_record_arrow(ft, arrows);
                if (crits > 0u) ed_feats_record_crit(ft, crits);

                uint32_t freedDelta = (fh->freed_count > _featPrevFreed) ? (fh->freed_count - _featPrevFreed) : 0u;
                uint32_t killDelta  = (frame->kills > _featPrevKills) ? (frame->kills - _featPrevKills) : 0u;
                if (freedDelta > 0u) ed_feats_record_freed(ft, freedDelta);
                if (freedDelta > 0u || killDelta > 0u) {
                    bool fromTower = ((frame->flags & FLAG_ON_PLATFORM) != 0u) &&
                                     (frame->player_y > bow_terrain_height(frame->player_x, frame->player_z) + 2.5f);
                    bool midairFocus = ((frame->flags & FLAG_GROUNDED) == 0u) &&
                                       ((frame->flags & FLAG_GOD_MODE) == 0u) &&
                                       (fh->focus_time_blend > 0.25f);
                    ed_feats_record_kill(ft, fromTower, midairFocus);
                }

                uint32_t litMask = fh->shrines_lit_mask;
                uint32_t newLit  = (uint32_t)__builtin_popcount(litMask & ~_featPrevShrinesMask);
                if (litMask != _featPrevShrinesMask || newLit > 0u) {
                    ed_feats_record_shrine(ft, (uint32_t)__builtin_popcount(litMask), newLit);
                }
                if (fh->relics_mask != _featPrevRelicsMask) {
                    ed_feats_record_relics(ft, (uint32_t)__builtin_popcount(fh->relics_mask));
                }
                uint32_t allies = MAX(fh->ally_count, _slotAudioFrame[slot].ally_alive);
                if (allies > 0u) ed_feats_record_allies(ft, allies);

                if (_curMode == BOW_MODE_VICTORY && _featPrevMode != BOW_MODE_VICTORY) {
                    const char *gs = "";
                    switch (fh->grade) {
                        case BOW_GRADE_S: gs = "S"; break;
                        case BOW_GRADE_A: gs = "A"; break;
                        case BOW_GRADE_B: gs = "B"; break;
                        case BOW_GRADE_C: gs = "C"; break;
                        default: break;
                    }
                    uint32_t diff = _world ? bow_v6_get_difficulty(_world)
                                           : (_hasLiveSet ? _liveSet.difficulty : ED_DIFF_WATCHER);
                    ed_feats_record_victory(ft, (double)fh->elapsed_s, gs, diff == ED_DIFF_ECLIPSE);
                }
            }
            _featPrevFreed       = fh->freed_count;
            _featPrevKills       = frame->kills;
            _featPrevShrinesMask = fh->shrines_lit_mask;
            _featPrevRelicsMask  = fh->relics_mask;
            _featPrevMode        = _curMode;
        }
    }
    if (edInEdit && _edHasMoodOverride) {
        BowMood *bm = &_slotMood[slot];
        const BowEdMood *em = &_edMoodOverride;
        float ce = cosf(em->sun_el_rad);
        bm->sun_dir_disc[0] = sinf(em->sun_az_rad) * ce;
        bm->sun_dir_disc[1] = sinf(em->sun_el_rad);
        bm->sun_dir_disc[2] = -cosf(em->sun_az_rad) * ce;
        bm->sun_col_eclipse[0] = em->sun_r * em->sun_intensity;
        bm->sun_col_eclipse[1] = em->sun_g * em->sun_intensity;
        bm->sun_col_eclipse[2] = em->sun_b * em->sun_intensity;
        bm->sky_zenith_star[0] = em->zenith_r; bm->sky_zenith_star[1] = em->zenith_g;
        bm->sky_zenith_star[2] = em->zenith_b; bm->sky_zenith_star[3] = em->star_vis;
        bm->sky_hor_warm_oz[0] = em->horizon_r; bm->sky_hor_warm_oz[1] = em->horizon_g;
        bm->sky_hor_warm_oz[2] = em->horizon_b;
        bm->fog_tint_start[0] = em->fog_r; bm->fog_tint_start[1] = em->fog_g; bm->fog_tint_start[2] = em->fog_b;
        bm->fog_params[0] = em->fog_density;
        bm->fog_params[1] = em->fog_height_falloff;
        bm->vol_params[3] = em->vol_scatter;
        bm->amb_sky_gtao[3] = em->gtao_str;
        bm->post_params[0] = exp2f(em->exposure_ev);
        bm->post_params[2] = em->bloom_str;
        bm->wind_params[2] = em->wind_speed;
        bm->wind_params[3] = em->wind_gust;
    }
    if (_edReady) {
        EdAtmosState *atmos = ed_ws_vfx_get_atmos();
        if (atmos) {
            if (atmos->animate_cycle) {
                ed_atmos_tick(atmos, stepIn.dt_raw);
            }
            if (!ed_atmos_is_identity(atmos)) {
                ed_atmos_apply_to_mood(atmos, &_slotMood[slot]);
            }
        }
    }
    EdPhotoState *photo = _edReady ? ed_core_photo() : NULL;
    BOOL photoHideHud = (photo && ed_photo_should_hide_hud(photo)) ? YES : NO;
    if (photo && photo->active) {
        if (photo->mood_override) {
            (void)bow_v6_set_mood_override(_world, (int32_t)photo->mood_idx);
        }
        ed_photo_apply_mood(photo, &_slotMood[slot]);
    }
    if (_hasLiveSet && !_liveSet.bloom) {
        _slotMood[slot].post_params[2] = 0.0f;
    }
    _slotDt[slot] = stepIn.dt_raw;
    _slotHideHud[slot] = _hideHud || photoHideHud || (edInEdit && !edJumpIn);
    _slotHideBow[slot] = _hideBow || is_menu_mode(_curMode) ||
                         (_edReady && ed_core_should_hide_viewmodel() && !edJumpIn);

    if (_forceHordeClear && hordeBatch) {
        hordeBatch->header.flags |= HORDE_BATCH_CLEAR_ALL;
        _forceHordeClear = NO;
    }

    if (_horde && _flowBuf && (frame->flags & FLAG_FLOW_DIRTY)) {
        uint32_t written = bow_v3_fill_flow(_world, _flowBuf, BOW_FLOW_BYTES);
        if (written == BOW_FLOW_BYTES) {
            horde_upload_flow(_horde, _flowBuf, HORDE_FLOW_DIM);
        }
    }

    /* Keep the directional shadow frustum anchored on the valley floor when flying high in God Mode. */
    float shadowHalf = HORDE_SHADOW_HALF_DEFAULT;
    if ((frame->flags & FLAG_GOD_MODE) != 0u) {
        float gndBelow = bow_terrain_height(frame->player_x, frame->player_z);
        float alt = frame->cam_y - gndBelow;
        if (alt > 12.0f) {
            float cp = cosf(frame->pitch);
            float adx = sinf(frame->yaw) * cp;
            float ady = sinf(frame->pitch);
            float adz = -cosf(frame->yaw) * cp;
            float fx = frame->player_x + sinf(frame->yaw) * 26.0f;
            float fz = frame->player_z - cosf(frame->yaw) * 26.0f;
            if (ady < -0.15f) {
                float t = (2.0f - frame->cam_y) / ady;
                if (t < 0.0f) t = 0.0f;
                if (t > 140.0f) t = 140.0f;
                fx = frame->cam_x + adx * t;
                fz = frame->cam_z + adz * t;
            }
            if (fx < -95.0f) fx = -95.0f;
            if (fx >  95.0f) fx =  95.0f;
            if (fz < -95.0f) fz = -95.0f;
            if (fz >  95.0f) fz =  95.0f;
            float fy = bow_terrain_height(fx, fz);
            float s = (alt - 25.0f) / 110.0f;
            if (s < 0.0f) s = 0.0f;
            if (s > 1.0f) s = 1.0f;
            shadowHalf = HORDE_SHADOW_HALF_DEFAULT + s * (130.0f - HORDE_SHADOW_HALF_DEFAULT);
            build_ground_light_vp(frame->sun_x, frame->sun_y, frame->sun_z,
                                  fx, fy, fz, shadowHalf, frame->light_view_proj);
        }
    }

    [self syncDynamicForSlot:slot frame:frame];

    float yawDelta = _hasPrevCam ? wrap_angle_rad(frame->yaw - _prevYaw) : 0.0f;
    float pitchDelta = _hasPrevCam ? (frame->pitch - _prevPitch) : 0.0f;
    const float flickRad = 8.0f * (BOW_PI / 180.0f);
    BOOL camFlick = _hasPrevCam && (fabsf(yawDelta) > flickRad || fabsf(pitchDelta) > flickRad);
    float simDt = frame->sim_dt >= 0.0f ? frame->sim_dt : stepIn.dt_raw;
    if (photoActive && photoScale <= 0.0f) simDt = 0.0f;

    BOOL vfxOn = (_vfx != NULL) && ((frame->flags & FLAG_VFX_ON) != 0u) &&
                 (!_hasLiveSet || _liveSet.vfx);
    BOOL hordeOn = (_horde != NULL) && (
        ((frame->flags & FLAG_HORDE_ON) != 0u) ||
        frame->horde_target > 0u ||
        frame->horde_alive > 0u ||
        (hordeBatch && (hordeBatch->header.active_cap > 0u || hordeBatch->header.bulk_seed_count > 0u))
    );
    _slotVfxOn[slot] = vfxOn;
    _slotHordeOn[slot] = hordeOn;
    _slotHordeRunSim[slot] = (_horde != NULL);

    /* Always populate VfxFrameGpu (also consumed by weather_beams.metal even when --no-vfx). */
    {
        VfxFrameGpu vf;
        memset(&vf, 0, sizeof(vf));
        memcpy(vf.view_proj, frame->view_proj, sizeof(vf.view_proj));
        memcpy(vf.inv_view_proj, frame->inv_view_proj, sizeof(vf.inv_view_proj));
        memcpy(vf.prev_inv_view_proj, _hasPrevCam ? _prevInvViewProj : frame->inv_view_proj, sizeof(vf.prev_inv_view_proj));
        memcpy(vf.light_view_proj, frame->light_view_proj, sizeof(vf.light_view_proj));
        memcpy(vf.view_mat, frame->view_mat, sizeof(vf.view_mat));
        memcpy(vf.proj_mat, frame->proj_mat, sizeof(vf.proj_mat));
        vf.cam_x = frame->cam_x; vf.cam_y = frame->cam_y; vf.cam_z = frame->cam_z; vf.time = frame->time;
        vf.sun_x = frame->sun_x; vf.sun_y = frame->sun_y; vf.sun_z = frame->sun_z; vf.dt = simDt;
        vf.width = _renderW; vf.height = _renderH;
        vf.half_w = MAX(1u, _renderW / 2u); vf.half_h = MAX(1u, _renderH / 2u);
        vf.tiles_x = (_renderW + VFX_TILE_SIZE - 1u) / VFX_TILE_SIZE;
        vf.tiles_y = (_renderH + VFX_TILE_SIZE - 1u) / VFX_TILE_SIZE;
        vf.tick = frame->tick;
        vf.flags = VFX_FRAME_BLOOM_ENABLE;
        if (_horde) vf.flags |= VFX_FRAME_HAS_DEATH_SRC;
        if (_hasPrevCam) vf.flags |= VFX_FRAME_HAS_PREV_VP;
        if (_cfg.vfx_showcase) vf.flags |= VFX_FRAME_SHOWCASE;
        if (_forceVfxReset || (frame->flags & FLAG_RESET)) vf.flags |= VFX_FRAME_RESET;
        vf.fov_rad = frame->fov_rad; vf.aspect = frame->aspect;
        vf.draw = frame->draw; vf.budget_q = _vfxBudgetQ;
        vf.a0_count = 0u; // distance- and governor-scaled inside vfx_mac
        vf.a1_cap = _cfg.vfx_showcase ? VFX_A1_MAX_CAP : VFX_A1_CAP;
        vf.yaw_delta = yawDelta;
        vf.exposure = 1.0f;
        vf.orrery_cx = VFX_ORRERY_CX; vf.orrery_cy = VFX_ORRERY_CY; vf.orrery_cz = VFX_ORRERY_CZ;
        vf.water_y = frame->water_y;
        vf.near_z = VFX_NEAR_Z; vf.far_z = VFX_FAR_Z;
        _slotVfxFrame[slot] = vf;
    }

    if (edStudio) {
        if (edWs == ED_WS_ANIMATE || !_edLabActive) {
            ed_default_studio_stage(frame->view_proj, &_edLabStage, &_edLabEnv);
        } else {
            memcpy(_edLabStage.view_proj, frame->view_proj, sizeof(_edLabStage.view_proj));
        }
        shadowHalf = 24.0f;
        build_ground_light_vp(_edLabStage.sun_dir_int[0], _edLabStage.sun_dir_int[1],
                              _edLabStage.sun_dir_int[2], 0.0f, 0.0f, 0.0f,
                              shadowHalf, frame->light_view_proj);
        memcpy(_slotVfxFrame[slot].light_view_proj, frame->light_view_proj, sizeof(frame->light_view_proj));
    }

    if (_horde || edStudio) {
        HordeFrameGpu hf;
        memset(&hf, 0, sizeof(hf));
        memcpy(hf.view_proj, frame->view_proj, sizeof(hf.view_proj));
        memcpy(hf.inv_view_proj, frame->inv_view_proj, sizeof(hf.inv_view_proj));
        memcpy(hf.light_view_proj, frame->light_view_proj, sizeof(hf.light_view_proj));
        memcpy(hf.view_mat, frame->view_mat, sizeof(hf.view_mat));
        memcpy(hf.proj_mat, frame->proj_mat, sizeof(hf.proj_mat));
        extract_frustum_planes(frame->view_proj, hf.frustum_planes);
        extract_frustum_planes(frame->light_view_proj, hf.shadow_planes);
        hf.cam_x = frame->cam_x; hf.cam_y = frame->cam_y; hf.cam_z = frame->cam_z; hf.time = frame->time;
        if (edStudio) {
            hf.sun_x = _edLabStage.sun_dir_int[0];
            hf.sun_y = _edLabStage.sun_dir_int[1];
            hf.sun_z = _edLabStage.sun_dir_int[2];
        } else {
            hf.sun_x = frame->sun_x; hf.sun_y = frame->sun_y; hf.sun_z = frame->sun_z;
        }
        hf.dt = simDt;
        hf.player_x = frame->player_x; hf.player_y = frame->player_y; hf.player_z = frame->player_z;
        hf.water_y = frame->water_y;
        float cp = cosf(frame->pitch);
        hf.aim_dx = sinf(frame->yaw) * cp;
        hf.aim_dy = sinf(frame->pitch);
        hf.aim_dz = -cosf(frame->yaw) * cp;
        hf.lod_bias = _hordeLodBias;
        hf.width = _renderW; hf.height = _renderH;
        hf.tick = frame->tick;
        hf.flags = hordeOn ? (HORDE_FRAME_ENABLE_LOD4 | HORDE_FRAME_ENABLE_AO | HORDE_FRAME_ENABLE_SHADOW) : 0u;
        if (camFlick) hf.flags |= HORDE_FRAME_CAM_FLICK;
        hf.active_cap = hordeBatch ? hordeBatch->header.active_cap : 0u;
        hf.magnet_on = frame->magnet_on;
        hf.seed = _cfg.seed;
        hf.orrery_cx = HORDE_ORRERY_CX; hf.orrery_cy = HORDE_ORRERY_CY; hf.orrery_cz = HORDE_ORRERY_CZ;
        hf.orrery_shock_r = frame->shock_r;
        hf.orrery_shock_str = frame->shock_str;
        hf.near_z = HORDE_NEAR_Z; hf.far_z = HORDE_FAR_Z;
        hf.shadow_half = shadowHalf;
        _slotHordeFrame[slot] = hf;
    }

    memcpy(_prevInvViewProj, frame->inv_view_proj, sizeof(_prevInvViewProj));
    _prevYaw = frame->yaw;
    _prevPitch = frame->pitch;
    _hasPrevCam = YES;
    _forceVfxReset = NO;
    _edLastFrame = *frame;
    _edLastSlot = (uint32_t)slot;
    return frame;
}

- (void)bindSceneSlots:(id<MTLRenderCommandEncoder>)enc
           frameOffset:(NSUInteger)foff
                 shade:(const BowV3ShadeParams *)shade
              lightBuf:(id<MTLBuffer>)lightBuf
           lightOffset:(NSUInteger)lightOff
            clusterBuf:(id<MTLBuffer>)clusterBuf
                orrery:(const VfxOrreryState *)orrery
                  mood:(const BowMood *)mood
          contactAoTex:(id<MTLTexture>)aoTex
             rippleTex:(id<MTLTexture>)rippleTex {
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setVertexBuffer:_frameRing offset:foff atIndex:0];
    [enc setFragmentBuffer:_frameRing offset:foff atIndex:0];
    [enc setFragmentTexture:_shadowTex atIndex:0];
    [enc setFragmentSamplerState:_sampShadow atIndex:0];

    [enc setVertexBytes:shade length:sizeof(*shade) atIndex:8];
    [enc setFragmentBytes:shade length:sizeof(*shade) atIndex:8];
    [enc setVertexBuffer:lightBuf offset:lightOff atIndex:9];
    [enc setFragmentBuffer:lightBuf offset:lightOff atIndex:9];
    [enc setVertexBuffer:clusterBuf offset:0 atIndex:10];
    [enc setFragmentBuffer:clusterBuf offset:0 atIndex:10];
    [enc setFragmentBytes:orrery length:sizeof(*orrery) atIndex:11];
    [enc setVertexBytes:mood length:sizeof(BowMood) atIndex:12];
    [enc setFragmentBytes:mood length:sizeof(BowMood) atIndex:12];
    [enc setFragmentTexture:aoTex atIndex:4];
    [enc setFragmentTexture:rippleTex atIndex:5];

    // Locked bow v5 PBR & IBL slots (texture 6..12, sampler 2..3).
    [enc setFragmentTexture:_pbr.pbrAlbedoAo atIndex:6];
    [enc setFragmentTexture:_pbr.pbrNrmRh    atIndex:7];
    [enc setFragmentTexture:_pbr.folAlbedoA  atIndex:8];
    [enc setFragmentTexture:_pbr.folNrmRt    atIndex:9];
    [enc setFragmentTexture:_pbr.detailNrm   atIndex:10];
    [enc setFragmentTexture:_pbr.brdfLut     atIndex:11];
    [enc setFragmentTexture:_pbr.skyIbl      atIndex:12];
    [enc setFragmentSamplerState:_pbr.anisoSampler atIndex:2];
    [enc setFragmentSamplerState:_pbr.clampSampler atIndex:3];

    // v7 live PBR EdMatOverride[14] (448 B, buffer 13) & terrain splatOv0/1 (texture 13..14).
    id<MTLBuffer> matOvBuf = _dummyMatOvBuf;
    if (_edReady) {
        EdMatStudio *ms = ed_ws_vfx_get_mat_studio();
        if (ms) {
            id<MTLBuffer> liveBuf = ed_mat_studio_override_buffer(ms);
            if (liveBuf) matOvBuf = liveBuf;
        }
    }
    [enc setFragmentBuffer:matOvBuf offset:0 atIndex:13];
    [enc setFragmentTexture:(_splatOv0Tex ? _splatOv0Tex : _dummySplatTex) atIndex:13];
    [enc setFragmentTexture:(_splatOv1Tex ? _splatOv1Tex : _dummySplatTex) atIndex:14];
}

- (void)encodeHeroProps:(id<MTLRenderCommandEncoder>)enc slot:(NSUInteger)slot shadow:(BOOL)shadow {
    id<MTLRenderPipelineState> pso = shadow ? _pHeroPropShadow : _pHeroProp;
    if (!pso) return;
    const VfxFrameGpu *vf = &_slotVfxFrame[slot];
    const BowMood *mood = &_slotMood[slot];
    [enc setFrontFacingWinding:MTLWindingCounterClockwise];
    [enc setCullMode:MTLCullModeBack];
    [enc setDepthStencilState:_dsWrite];
    [enc setRenderPipelineState:pso];
    [enc setVertexBytes:vf length:sizeof(VfxFrameGpu) atIndex:0];
    if (!shadow) {
        [enc setFragmentBytes:vf length:sizeof(VfxFrameGpu) atIndex:0];
        [enc setFragmentBytes:mood length:sizeof(BowMood) atIndex:1];
        [enc setFragmentTexture:_shadowTex atIndex:0];
    }

    if (_heroWbVB && _heroProps.ib) {
        [enc setVertexBuffer:_heroWbVB offset:0 atIndex:1];

        /* 1. Leyline Shrines (0..3) */
        uint32_t ns = _slotShrineCount[slot];
        WorldMeshSliceV5 slS = _heroProps.slices[HERO_PROP_LEYLINE_SHRINE];
        if (ns > 0u && slS.indexCount > 0u) {
            WbHeroPropInst inst[BOW_MAX_SHRINES];
            for (uint32_t i = 0u; i < ns; i++) {
                const BowShrine *s = &_slotShrines[slot][i];
                uint32_t fl = (s->phase == SHRINE_PHASE_RITUAL || s->phase == SHRINE_PHASE_PURIFYING) ? WB_PROP_FLAG_ACTIVE : 0u;
                float pulse = (s->phase == SHRINE_PHASE_PURIFYING) ? 1.25f : (s->overdrive_s > 0.0f ? 0.6f : 0.0f);
                inst[i] = (WbHeroPropInst){
                    .px = s->px, .py = s->py, .pz = s->pz, .scale = 1.0f,
                    .yaw = s->yaw, .purity = clampf_bow(s->purity, 0.0f, 1.0f),
                    .pulse = pulse, .pivot_y = 0.0f,
                    .kind = WB_PROP_KIND_SHRINE, .flags = fl, .seed = s->id + 1u, .pad0 = 0u,
                };
            }
            [enc setVertexBytes:inst length:sizeof(WbHeroPropInst) * ns atIndex:2];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:slS.indexCount
                             indexType:MTLIndexTypeUInt32 indexBuffer:_heroProps.ib
                     indexBufferOffset:(NSUInteger)slS.indexOffset * sizeof(uint32_t)
                         instanceCount:ns baseVertex:(NSInteger)slS.baseVertex baseInstance:0];
        }

        /* 2. Lore Monoliths / Relics (0..9) */
        uint32_t nr = _slotRelicCount[slot];
        WorldMeshSliceV5 slM = _heroProps.slices[HERO_PROP_LORE_MONOLITH];
        if (nr > 0u && slM.indexCount > 0u) {
            WbHeroPropInst inst[BOW_MAX_RELICS];
            for (uint32_t i = 0u; i < nr; i++) {
                const BowRelic *r = &_slotRelics[slot][i];
                BOOL col = (r->flags & RELIC_FLAG_COLLECTED) != 0u;
                inst[i] = (WbHeroPropInst){
                    .px = r->px, .py = r->py, .pz = r->pz, .scale = 1.0f,
                    .yaw = r->yaw, .purity = col ? 1.0f : 0.35f,
                    .pulse = clampf_bow(r->glow, 0.0f, 1.0f), .pivot_y = 0.0f,
                    .kind = WB_PROP_KIND_MONOLITH,
                    .flags = col ? WB_PROP_FLAG_COLLECTED : 0u,
                    .seed = r->id + 17u, .pad0 = 0u,
                };
            }
            [enc setVertexBytes:inst length:sizeof(WbHeroPropInst) * nr atIndex:2];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:slM.indexCount
                             indexType:MTLIndexTypeUInt32 indexBuffer:_heroProps.ib
                     indexBufferOffset:(NSUInteger)slM.indexOffset * sizeof(uint32_t)
                         instanceCount:nr baseVertex:(NSInteger)slM.baseVertex baseInstance:0];
        }

        /* 3. Resonance Pylons / Shrine Nodes (0..15) */
        uint32_t nn = _slotNodeCount[slot];
        WorldMeshSliceV5 slP = _heroProps.slices[HERO_PROP_RESONANCE_PYLON];
        if (nn > 0u && slP.indexCount > 0u) {
            WbHeroPropInst inst[BOW_MAX_SHRINE_NODES];
            for (uint32_t i = 0u; i < nn; i++) {
                const BowShrineNode *nd = &_slotNodes[slot][i];
                uint32_t kd = (nd->meta >> SNODE_KIND_SHIFT) & SNODE_KIND_MASK;
                uint32_t st = (nd->meta >> SNODE_STATE_SHIFT) & SNODE_STATE_MASK;
                uint32_t fl = 0u;
                if (st == SNODE_STATE_CHARGED) fl |= WB_PROP_FLAG_ACTIVE;
                if (st == SNODE_STATE_BROKEN)  fl |= WB_PROP_FLAG_BROKEN;
                float pur = (st == SNODE_STATE_LIT) ? 1.0f : ((st == SNODE_STATE_CHARGED) ? 0.75f : 0.0f);
                /* resonance_pylon mesh spans y=[0, 2.8] (orb ~2.1); nd->py is the hit-sphere center. */
                float py = nd->py;
                if (py > -50.0f) {
                    if (kd == SNODE_KIND_LANTERN || kd == SNODE_KIND_BRAZIER || kd == SNODE_KIND_NAIL) {
                        py = bow_terrain_height(nd->px, nd->pz) - 0.08f;
                    } else if (kd == SNODE_KIND_PYLON) {
                        py = nd->py - 1.15f;
                    } else if (kd == SNODE_KIND_CHIME) {
                        py = nd->py - 1.40f;
                    }
                }
                inst[i] = (WbHeroPropInst){
                    .px = nd->px, .py = py, .pz = nd->pz, .scale = 1.0f,
                    .yaw = nd->yaw, .purity = pur,
                    .pulse = (st == SNODE_STATE_CHARGED) ? 0.8f : 0.0f, .pivot_y = 0.0f,
                    .kind = WB_PROP_KIND_PYLON, .flags = fl, .seed = i + 41u, .pad0 = 0u,
                };
            }
            [enc setVertexBytes:inst length:sizeof(WbHeroPropInst) * nn atIndex:2];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:slP.indexCount
                             indexType:MTLIndexTypeUInt32 indexBuffer:_heroProps.ib
                     indexBufferOffset:(NSUInteger)slP.indexOffset * sizeof(uint32_t)
                         instanceCount:nn baseVertex:(NSInteger)slP.baseVertex baseInstance:0];
        }
    }

    /* 4. Optional environmental ruins (Sunken Fourth Ring, Watchers, Broken Arches, Braziers). */
    if (_ruinVB && _ruinIB) {
        [enc setVertexBuffer:_ruinVB offset:0 atIndex:1];
        for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) {
            WorldMeshSliceV5 sl = _ruinSlice[k];
            uint32_t cnt = _ruinInstCount[k];
            if (sl.indexCount == 0u || cnt == 0u) continue;
            if (_ruinInstBuf[k]) {
                [enc setVertexBuffer:_ruinInstBuf[k] offset:0 atIndex:2];
            } else if (sizeof(WbHeroPropInst) * (size_t)cnt <= 4096u) {
                [enc setVertexBytes:_ruinInst[k] length:sizeof(WbHeroPropInst) * cnt atIndex:2];
            } else {
                continue;
            }
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:sl.indexCount
                             indexType:MTLIndexTypeUInt32 indexBuffer:_ruinIB
                     indexBufferOffset:(NSUInteger)sl.indexOffset * sizeof(uint32_t)
                         instanceCount:cnt baseVertex:(NSInteger)sl.baseVertex baseInstance:0];
        }
        if (_edScatterLanternBuf && _edScatterLanternCount > 0u) {
            WorldMeshSliceV5 slL = _ruinSlice[RUIN_STONE_LANTERN];
            if (slL.indexCount > 0u) {
                [enc setVertexBuffer:_edScatterLanternBuf offset:0 atIndex:2];
                [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:slL.indexCount
                                 indexType:MTLIndexTypeUInt32 indexBuffer:_ruinIB
                         indexBufferOffset:(NSUInteger)slL.indexOffset * sizeof(uint32_t)
                             instanceCount:_edScatterLanternCount baseVertex:(NSInteger)slL.baseVertex baseInstance:0];
            }
        }
    }
}

- (void)encodeWeatherAndBeams:(id<MTLRenderCommandEncoder>)enc slot:(NSUInteger)slot {
    const VfxFrameGpu *vf = &_slotVfxFrame[slot];
    const BowMood *mood = &_slotMood[slot];
    const BowHudState *hud = &_slotHud[slot];
    const BowBossState *boss = &_slotBoss[slot];
    const BowFrame *fr = (const BowFrame *)((const uint8_t *)_frameRing.contents + slot * BOW_FRAME_STRIDE);

    [enc setCullMode:MTLCullModeNone];
    [enc setDepthStencilState:_dsSky]; /* LessEqual, depthWrite = NO */
    [enc setVertexBytes:vf length:sizeof(VfxFrameGpu) atIndex:0];
    [enc setVertexBytes:mood length:sizeof(BowMood) atIndex:1];
    [enc setFragmentBytes:vf length:sizeof(VfxFrameGpu) atIndex:0];
    [enc setFragmentBytes:mood length:sizeof(BowMood) atIndex:1];

    /* 1. Shrine sky-beams, Orrery tether chains & relic discovery pillars. */
    if (_pShrineBeam && _slotShrineCount[slot] > 0u) {
        const BOOL isVictory = (hud->mode == BOW_MODE_VICTORY);
        BOOL eclipseLock = !isVictory && (boss->phase >= BOSS_PHASE_ECLIPSE && boss->phase <= BOSS_PHASE_FINAL_SHOT);
        float flare = (_windPulseAge < 2.6f) ? clampf_bow(1.0f - _windPulseAge / 2.6f, 0.0f, 1.0f) : 0.0f;
        BowShrine beamShrines[BOW_MAX_SHRINES];
        const BowShrine *shrineSrc = _slotShrines[slot];
        if (isVictory) {
            memcpy(beamShrines, _slotShrines[slot], sizeof(beamShrines));
            for (uint32_t si = 0u; si < BOW_MAX_SHRINES; si++) {
                beamShrines[si].phase  = SHRINE_PHASE_LIT;
                beamShrines[si].purity = 1.0f;
                beamShrines[si].beam_t = 1.0f;
            }
            shrineSrc = beamShrines;
        }
        WbBeamParams bp = {
            .intensity = 1.0f,
            .wind_flare = flare,
            .orrery_cy = VFX_ORRERY_CY,
            .eclipse_lock = eclipseLock ? 1.0f : 0.0f,
            .flare_shrine_idx = hud->active_shrine_idx,
            .beam_segs = 24u,
            .flags = (eclipseLock ? WB_BEAM_FLAG_ECLIPSE_LOCK : 0u) |
                     ((_slotRelicCount[slot] == 0u) ? WB_BEAM_FLAG_HIDE_RELICS : 0u),
            .pad0 = 0u,
        };
        [enc setRenderPipelineState:_pShrineBeam];
        [enc setVertexBytes:shrineSrc length:sizeof(BowShrine) * BOW_MAX_SHRINES atIndex:2];
        [enc setVertexBytes:_slotRelics[slot] length:sizeof(BowRelic) * BOW_MAX_RELICS atIndex:3];
        [enc setVertexBytes:&bp length:sizeof(bp) atIndex:4];
        NSUInteger instCnt = (_slotRelicCount[slot] > 0u) ? 18u : 8u;
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:50 instanceCount:instCnt];
    }

    /* 2. Guiding-wind ribbons (strong pulse on Z, subtle continuous breeze in Story). */
    if (_pWindGuide) {
        BOOL pulsing = (_windPulseAge < 2.8f);
        BOOL storyBreeze = (hud->mode == BOW_MODE_STORY && hud->wp_dist > 4.0f);
        if (pulsing || storyBreeze) {
            float tx = hud->wp_x, ty = hud->wp_y, tz = hud->wp_z;
            if (hud->wp_dist <= 0.1f && tx == 0.0f && tz == 0.0f) {
                tx = VFX_ORRERY_CX; ty = VFX_ORRERY_CY; tz = VFX_ORRERY_CZ;
            }
            WbWindGuideParams wp = {
                .origin_x = fr->player_x, .origin_y = fr->player_y + 1.4f, .origin_z = fr->player_z,
                .intensity = pulsing ? 1.0f : 0.28f,
                .target_x = tx, .target_y = ty, .target_z = tz,
                .age = pulsing ? _windPulseAge : fr->time,
                .duration = 2.6f, .speed = 22.0f,
                .ribbon_segs = 24u,
                .flags_seed = (pulsing ? 0u : WB_WIND_FLAG_CONTINUOUS) | ((_windPulseSeed & 0xFFFFFFu) << 8u),
            };
            [enc setRenderPipelineState:_pWindGuide];
            [enc setVertexBytes:&wp length:sizeof(wp) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:50 instanceCount:(pulsing ? 12u : 3u)];
        }
    }

    /* 3. Allied Dawn-army golden arcing arrow volleys. */
    uint32_t allyAlive = MAX(hud->ally_count, _slotAudioFrame[slot].ally_alive);
    uint32_t hordeAlive = MAX(fr->horde_alive, _slotAudioFrame[slot].horde_alive);
    if (_pAllyVolley && allyAlive > 20u && hordeAlive > 0u) {
        float sy = bow_terrain_height(0.0f, 16.0f) + 1.8f;
        float dy = bow_terrain_height(0.0f, -24.0f) + 1.0f;
        WbVolleyParams vp = {
            .src_x = 0.0f, .src_y = sy, .src_z = 16.0f, .src_half_w = 24.0f,
            .dst_x = 0.0f, .dst_y = dy, .dst_z = -24.0f, .dst_half_w = 28.0f,
            .src_depth = 8.0f, .dst_depth = 16.0f, .apex_min = 14.0f, .apex_max = 22.0f,
            .salvo_period = 3.2f, .flight_s = 1.65f, .intensity = 1.15f, .tail_len = 3.6f,
            .salvo_count = 3u, .arrows_per_salvo = 128u, .seed = _cfg.seed ^ 0xDA07u,
            .flags = WB_VOLLEY_FLAG_CENTER_OUT,
        };
        [enc setRenderPipelineState:_pAllyVolley];
        [enc setVertexBytes:&vp length:sizeof(vp) atIndex:2];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:12 instanceCount:BOW_ALLY_VOLLEY_COUNT];
    }

    /* 4. 16k mood-driven atmospheric weather motes. */
    if (_pWeatherMote) {
        WbWeatherParams mp = { .intensity = 1.0f, .mote_scale = 1.0f, .box_scale = 1.0f, .flags = 0u };
        [enc setRenderPipelineState:_pWeatherMote];
        [enc setVertexBytes:&mp length:sizeof(mp) atIndex:2];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:BOW_WEATHER_MOTE_COUNT];
    }

    /* 5. Spirit Orbs (healing vitality / focus aether / dual prism). */
    if (_pOrb && _slotOrbCount[slot] > 0u) {
        [enc setRenderPipelineState:_pOrb];
        [enc setVertexBuffer:_orbRing offset:slot * BOW_ORB_STRIDE atIndex:2];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:BOW_MAX_ORBS];
    }

    /* 6. Finale Phase-2 Boss Seal Nodes (I Keep, II Name, III Stay). */
    if (_pSealNode && (boss->phase == BOSS_PHASE_P2_SEALS || _cfg.demo_finale == 2u)) {
        WbSealNode seals[3];
        memset(seals, 0, sizeof(seals));
        for (uint32_t i = 0u; i < 3u; i++) {
            BOOL dead = (boss->shield_mask != 0u) && ((boss->shield_mask & (1u << i)) == 0u);
            seals[i].radius = 0.0f; /* auto-derive gimbal orbit from BowBossState */
            seals[i].hp_frac = dead ? 0.0f : 1.0f;
            seals[i].flags = (dead ? WB_SEAL_FLAG_DEAD : 0u) |
                             ((_cfg.demo_finale == 2u) ? WB_SEAL_FLAG_FORCE_VISIBLE : 0u);
        }
        [enc setRenderPipelineState:_pSealNode];
        [enc setVertexBytes:boss length:sizeof(BowBossState) atIndex:2];
        [enc setVertexBytes:seals length:sizeof(seals) atIndex:3];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:3];
    }
}

- (void)encodeOffscreen:(id<MTLCommandBuffer>)cb slot:(NSUInteger)slot {
    const uint32_t s32 = (uint32_t)slot;
    const NSUInteger foff = slot * BOW_FRAME_STRIDE;
    const NSUInteger aoff = slot * BOW_ARROW_STRIDE;
    const NSUInteger boff = slot * BOW_BURST_STRIDE;
    const uint32_t ac = _slotArrowCount[slot];
    const BOOL vfxOn = _slotVfxOn[slot];
    const BOOL hordeOn = _slotHordeOn[slot];
    const BOOL hordeRunSim = _slotHordeRunSim[slot];
    const HordeFrameGpu *hf = &_slotHordeFrame[slot];
    const VfxFrameGpu *vf = &_slotVfxFrame[slot];

    // P0a / P0b: Pre-scene GPU compute (horde sim -> vfx pre, fenced).
    id<MTLFence> preFence = nil;
    if (hordeRunSim && vfxOn) {
        horde_encode_sim(_horde, cb, s32, hf, nil, _fHorde);
        vfx_encode_pre(_vfx, cb, s32, vf, _fHorde, _fPre);
        preFence = _fPre;
    } else if (hordeRunSim) {
        horde_encode_sim(_horde, cb, s32, hf, nil, _fPre);
        preFence = _fPre;
    } else if (vfxOn) {
        vfx_encode_pre(_vfx, cb, s32, vf, nil, _fPre);
        preFence = _fPre;
    }

    VfxOutputs vfxOut;
    memset(&vfxOut, 0, sizeof(vfxOut));
    if (vfxOn) vfxOut = vfx_get_outputs(_vfx, s32);

    HordeOutputs hordeOut = {0};
    if (_horde) {
        horde_get_outputs(_horde, s32, &hordeOut);
        if (vfxOn && vfxOut.lightBuf && vfxOut.lightCount > 0u) {
            horde_set_light_source(_horde, vfxOut.clusterBuf, vfxOut.lightBuf, vfxOut.lightOffset, vfxOut.lightCount);
        } else {
            horde_set_light_source(_horde, nil, nil, 0, 0u);
        }
    }

    id<MTLBuffer> lightBuf = (vfxOn && vfxOut.lightBuf) ? vfxOut.lightBuf : _dummyZeroBuf;
    NSUInteger lightOff = (vfxOn && vfxOut.lightBuf) ? (NSUInteger)vfxOut.lightOffset : 0u;
    id<MTLBuffer> clusterBuf = (vfxOn && vfxOut.clusterBuf) ? vfxOut.clusterBuf : _dummyClusterBuf;
    id<MTLTexture> aoTex = (hordeOn && hordeOut.contactAoTex) ? hordeOut.contactAoTex : _dummyAoTex;
    id<MTLTexture> rippleTex = (vfxOn && vfxOut.rippleTex) ? vfxOut.rippleTex : _dummyRippleTex;
    VfxOrreryState orrery = vfxOut.orreryState;
    BowV3ShadeParams shade = {
        .light_count = vfxOn ? vfxOut.lightCount : 0u,
        .vfx_on      = vfxOn ? 1u : 0u,
        .horde_on    = hordeOn ? 1u : 0u,
        .has_distort = (vfxOn && vfxOut.hasDistort && vfxOut.distortTex != nil) ? 1u : 0u,
    };
    _slotShade[slot] = shade;
    _slotDistortTex[slot] = (vfxOn && vfxOut.distortTex) ? vfxOut.distortTex : _dummyDistortTex;

    // P1: 2048x2048 Depth16Unorm Directional Shadow Map
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.depthAttachment.texture = _shadowTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"bow.P1.shadow";
        if (preFence) [enc waitForFence:preFence beforeStages:MTLRenderStageVertex];
        [enc setViewport:(MTLViewport){0, 0, BOW_SHADOW_RES, BOW_SHADOW_RES, 0.0, 1.0}];
        [enc setFrontFacingWinding:MTLWindingCounterClockwise];
        [enc setCullMode:MTLCullModeBack];
        [enc setDepthStencilState:_dsWrite];
        [enc setDepthBias:0.0012f slopeScale:2.2f clamp:0.01f];
        [enc setVertexBuffer:_frameRing offset:foff atIndex:0];

        if (!_slotEdStudio[slot]) {
            [enc setRenderPipelineState:_pTerrShadow];
            [enc setVertexBuffer:_terrVB offset:0 atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_terrIdxCount indexType:MTLIndexTypeUInt32 indexBuffer:_terrIB indexBufferOffset:0];

            if (_platMesh.indexCount > 0u) {
                [enc setRenderPipelineState:_pPlatShadow];
                [enc setVertexBuffer:_platMesh.vb offset:0 atIndex:1];
                [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_platMesh.indexCount indexType:MTLIndexTypeUInt32 indexBuffer:_platMesh.ib indexBufferOffset:0];
            }

            // Opaque v5 props (backface-culled, depth-only).
            [enc setRenderPipelineState:_pPropShadow];
            [enc setVertexBuffer:_worldMesh.vb offset:0 atIndex:1];
            for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
                draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.opaque[kd], _propInst[kd], _propInstCount[kd]);
                if (_edScatterPropCount[kd] > 0u) {
                    draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.opaque[kd], _edScatterPropBuf[kd], _edScatterPropCount[kd]);
                }
            }

            // Alpha-cutout v5 foliage card shadows (double-sided).
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:_pFolShadow];
            [enc setFragmentTexture:_pbr.folAlbedoA atIndex:8];
            [enc setFragmentSamplerState:_pbr.anisoSampler atIndex:2];
            [enc setFragmentSamplerState:_pbr.clampSampler atIndex:3];
            for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
                draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.foliage[kd], _propInst[kd], _propInstCount[kd]);
                if (_edScatterPropCount[kd] > 0u) {
                    draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.foliage[kd], _edScatterPropBuf[kd], _edScatterPropCount[kd]);
                }
            }
            [self encodeHeroProps:enc slot:slot shadow:YES];
            [enc setVertexBuffer:_frameRing offset:foff atIndex:0];
            if (vfxOn) {
                vfx_encode_shadow(_vfx, enc, s32);
            }
        }
        if (ac > 0u) {
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:_pArrowShadow];
            [enc setVertexBuffer:_arrowVB offset:0 atIndex:1];
            [enc setVertexBuffer:_arrowRing offset:aoff atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_arrowVertCount instanceCount:ac];
        }
        if (hordeOn && (!_slotEdStudio[slot] || ed_core_get_workspace() == ED_WS_PLAYGROUND)) {
            [enc setDepthClipMode:MTLDepthClipModeClamp];
            horde_encode_shadow(_horde, enc, s32, hf);
        }
        [enc endEncoding];
    }

    // P2: Main 3D HDR Scene (4x MSAA memoryless TBDR -> resolve _hdrTex & Min-resolve _depthTex)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = _msaaColor;
        rp.colorAttachments[0].resolveTexture = _hdrTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.12, 0.2, 0.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        rp.depthAttachment.texture = _msaaDepth;
        rp.depthAttachment.resolveTexture = _depthTex;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1.0;
        rp.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
        rp.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterMin;

        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"bow.P2.main_msaa";
        if (preFence) {
            [enc waitForFence:preFence beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
        }
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
        [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                  clusterBuf:clusterBuf orrery:&orrery mood:&_slotMood[slot] contactAoTex:aoTex rippleTex:rippleTex];

        if (_slotEdStudio[slot]) {
            /* v7 128 m lit AA-grid studio stage (Playground & Animate workspaces). */
            [enc setFrontFacingWinding:MTLWindingCounterClockwise];
            [enc setCullMode:MTLCullModeNone];
            [enc setDepthStencilState:_dsWrite];
            [enc setRenderPipelineState:_pLabDisc];
            [enc setVertexBytes:&_edLabStage length:sizeof(_edLabStage) atIndex:0];
            [enc setFragmentBytes:hf length:sizeof(*hf) atIndex:0];
            [enc setFragmentBytes:&_edLabStage length:sizeof(_edLabStage) atIndex:1];
            [enc setFragmentBytes:&_edLabEnv length:sizeof(_edLabEnv) atIndex:2];
            [enc setFragmentTexture:_shadowTex atIndex:0];
            [enc setFragmentTexture:aoTex atIndex:1];
            [enc setFragmentSamplerState:_sampShadow atIndex:0];
            [enc setFragmentSamplerState:_sampLinear atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:288];

            if (_pLabSkirt) {
                [enc setRenderPipelineState:_pLabSkirt];
                [enc setVertexBytes:&_edLabStage length:sizeof(_edLabStage) atIndex:0];
                [enc setFragmentBytes:&_edLabStage length:sizeof(_edLabStage) atIndex:0];
                [enc setFragmentBytes:&_edLabEnv length:sizeof(_edLabEnv) atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:576];
            }
            if (_pLabLure && (_edLabStage.flags & (1u << 2)) != 0u && _edLabStage.lure_pos_r[3] > 0.0f) {
                [enc setRenderPipelineState:_pLabLure];
                [enc setVertexBytes:hf length:sizeof(*hf) atIndex:0];
                [enc setVertexBytes:&_edLabStage length:sizeof(_edLabStage) atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:24];
            }
            if (hordeOn && ed_core_get_workspace() == ED_WS_PLAYGROUND) {
                horde_encode_opaque(_horde, enc, s32, hf, _shadowTex);
                [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
            }
            [enc setCullMode:MTLCullModeNone];
            [enc setDepthStencilState:_dsSky];
            [enc setRenderPipelineState:_pLabSky];
            [enc setFragmentBytes:hf length:sizeof(*hf) atIndex:0];
            [enc setFragmentBytes:&_edLabStage length:sizeof(_edLabStage) atIndex:1];
            [enc setFragmentBytes:&_edLabEnv length:sizeof(_edLabEnv) atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

            if (!_slotHideBow[slot]) {
                [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                          clusterBuf:clusterBuf orrery:&orrery mood:&_slotMood[slot] contactAoTex:aoTex rippleTex:rippleTex];
                [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.0, 0.04}];
                [enc setDepthStencilState:_dsWrite];
                [enc setCullMode:MTLCullModeNone];
                [enc setRenderPipelineState:_pVm];
                [enc setVertexBuffer:_vmVB offset:0 atIndex:1];
                [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_vmVertCount];
            }
        } else {
        // Terrain
        [enc setCullMode:MTLCullModeBack];
        [enc setDepthStencilState:_dsWrite];
        [enc setRenderPipelineState:_pTerrain];
        [enc setVertexBuffer:_terrVB offset:0 atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_terrIdxCount indexType:MTLIndexTypeUInt32 indexBuffer:_terrIB indexBufferOffset:0];

        // Elevated archer platforms (v4, static CCW world-space VB/IB)
        if (_platMesh.indexCount > 0u) {
            [enc setRenderPipelineState:_pPlat];
            [enc setVertexBuffer:_platMesh.vb offset:0 atIndex:1];
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_platMesh.indexCount indexType:MTLIndexTypeUInt32 indexBuffer:_platMesh.ib indexBufferOffset:0];
        }

        // Instanced opaque v5 props (MTLCullModeBack, zero discard for full TBDR HSR).
        [enc setRenderPipelineState:_pProp];
        [enc setVertexBuffer:_worldMesh.vb offset:0 atIndex:1];
        for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
            draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.opaque[kd], _propInst[kd], _propInstCount[kd]);
            if (_edScatterPropCount[kd] > 0u) {
                draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.opaque[kd], _edScatterPropBuf[kd], _edScatterPropCount[kd]);
            }
        }

        // v6 sculpted hero props (shrines, monoliths, pylons) & environmental ruins.
        [self encodeHeroProps:enc slot:slot shadow:NO];
        [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                  clusterBuf:clusterBuf orrery:&orrery mood:&_slotMood[slot] contactAoTex:aoTex rippleTex:rippleTex];

        // Instanced 3D world arrows (double-sided for fletching vanes)
        [enc setCullMode:MTLCullModeNone];
        if (ac > 0u) {
            [enc setRenderPipelineState:_pArrow];
            [enc setVertexBuffer:_arrowVB offset:0 atIndex:1];
            [enc setVertexBuffer:_arrowRing offset:aoff atIndex:2];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_arrowVertCount instanceCount:ac];
        }

        // Instanced wind-swaying grass (double-sided)
        [enc setRenderPipelineState:_pGrass];
        [enc setVertexBuffer:_grassBuf offset:0 atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:5 instanceCount:_grassCount];

        // VFX opaque (Orrery L1 + A4) & Horde opaque (LOD0..3 + dying dissolve)
        if (vfxOn) {
            vfx_encode_inpass_opaque(_vfx, enc, s32, _shadowTex);
        }
        if (hordeOn) {
            horde_encode_opaque(_horde, enc, s32, hf, _shadowTex);
        }
        if (vfxOn || hordeOn) {
            [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
            [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                      clusterBuf:clusterBuf orrery:&orrery mood:&_slotMood[slot] contactAoTex:aoTex rippleTex:rippleTex];
        }

        // Alpha-cutout v5 foliage cards + wildflower/reed scatter (after all opaques for TBDR HSR, _hdrTex.a = 0).
        [enc setCullMode:MTLCullModeNone];
        [enc setDepthStencilState:_dsWrite];
        [enc setRenderPipelineState:_pFol];
        [enc setVertexBuffer:_worldMesh.vb offset:0 atIndex:1];
        for (uint32_t kd = 0; kd < PROP_KIND_COUNT; kd++) {
            draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.foliage[kd], _propInst[kd], _propInstCount[kd]);
            if (_edScatterPropCount[kd] > 0u) {
                draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.foliage[kd], _edScatterPropBuf[kd], _edScatterPropCount[kd]);
            }
        }
        draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.wildflower,
                       _scatterInst[WV5_SCATTER_WILDFLOWER], _scatterCount[WV5_SCATTER_WILDFLOWER]);
        if (_edScatterWfCount > 0u) {
            draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.wildflower, _edScatterWfBuf, _edScatterWfCount);
        }
        draw_wv5_slice(enc, _worldMesh.ib, _worldMesh.reed,
                       _scatterInst[WV5_SCATTER_REED], _scatterCount[WV5_SCATTER_REED]);

        // Sky dome at z = 1.0 (after opaques & foliage for early-Z savings)
        [enc setCullMode:MTLCullModeNone];
        [enc setDepthStencilState:_dsSky];
        [enc setRenderPipelineState:_pSky];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

        // Dynamic first-person bow & arrow viewmodel ([0, 0.04] depth slice, BEFORE transparents!)
        if (!_slotHideBow[slot]) {
            [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.0, 0.04}];
            [enc setDepthStencilState:_dsWrite];
            [enc setCullMode:MTLCullModeNone];
            [enc setRenderPipelineState:_pVm];
            [enc setVertexBuffer:_vmVB offset:0 atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:_vmVertCount];
        }

        // Restore world depth slice [0.04, 1.0] for in-pass transparents (RGB-only write mask).
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
        [enc setCullMode:MTLCullModeBack];
        [enc setDepthStencilState:_dsReadOnly];
        [enc setRenderPipelineState:_pWater];
        [enc setVertexBuffer:_waterVB offset:0 atIndex:1];
        [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:_waterIdxCount indexType:MTLIndexTypeUInt32 indexBuffer:_waterIB indexBufferOffset:0];

        if (vfxOn) {
            vfx_encode_inpass_trans(_vfx, enc, s32);
            [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.04, 1.0}];
            [self bindSceneSlots:enc frameOffset:foff shade:&shade lightBuf:lightBuf lightOffset:lightOff
                      clusterBuf:clusterBuf orrery:&orrery mood:&_slotMood[slot] contactAoTex:aoTex rippleTex:rippleTex];
        } else {
            // Legacy ambient pollen & analytic impact bursts only when VFX is OFF.
            [enc setCullMode:MTLCullModeNone];
            [enc setDepthStencilState:_dsReadOnly];
            [enc setRenderPipelineState:_pPollen];
            [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:BOW_POLLEN_COUNT];

            [enc setRenderPipelineState:_pBurst];
            [enc setVertexBuffer:_burstRing offset:boff atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:BOW_MAX_BURSTS * BOW_BURST_PARTS];
        }

        // Subtle sunlit wind trails behind flying arrows (additive ribbons, RGB-only)
        if (ac > 0u) {
            [enc setCullMode:MTLCullModeNone];
            [enc setDepthStencilState:_dsReadOnly];
            [enc setRenderPipelineState:_pTrail];
            [enc setVertexBuffer:_arrowRing offset:aoff atIndex:1];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:32 instanceCount:ac];
        }

        // v6 P2 transparents: shrine beams/tethers, guiding wind, allied volleys, 16k motes, orbs, boss seals.
        [self encodeWeatherAndBeams:enc slot:slot];
        }

        [enc updateFence:_fScene afterStages:MTLRenderStageFragment];
        [enc endEncoding];
    }

    // P2b: Half-res GTAO + quarter-res volumetric sun shafts (post_gtao_vol.metal).
    const BOOL gtaoOn = (_cfg.no_gtao == 0u) && (!_hasLiveSet || _liveSet.gtao) &&
                        _pGtaoMain && _pGtaoBlur && _gtaoA && _gtaoB;
    const BOOL volOn  = (_cfg.no_vol  == 0u) && (!_hasLiveSet || _liveSet.volumetric_sun) &&
                        !_slotEdStudio[slot] && _pVolSun && _pVolBlur && _volA && _volB;
    _slotGtaoOn[slot] = gtaoOn;
    _slotVolOn[slot]  = volOn;
    if (gtaoOn || volOn) {
        const BowFrame *fr = (const BowFrame *)((const uint8_t *)_frameRing.contents + foff);
        float invP0 = fabsf(fr->proj_mat[0]) > 1e-6f
            ? (1.0f / fr->proj_mat[0])
            : (tanf(fr->fov_rad * 0.5f) * fr->aspect);
        float invP5 = fabsf(fr->proj_mat[5]) > 1e-6f
            ? (1.0f / fr->proj_mat[5])
            : tanf(fr->fov_rad * 0.5f);
        const BowMood *md = &_slotMood[slot];
        BOOL hasMood = (md->sun_col_eclipse[0] + md->sun_col_eclipse[1] + md->sun_col_eclipse[2]) > 0.01f;
        float scR = hasMood ? md->sun_col_eclipse[0] : 3.25f;
        float scG = hasMood ? md->sun_col_eclipse[1] : 1.98f;
        float scB = hasMood ? md->sun_col_eclipse[2] : 0.92f;
        /* bow.metal composite already multiplies by 0.55 * mood.vol_params[3]; keep base 0.55 here. */
        float volI = 0.55f;
        float volD = (hasMood && md->vol_params[0] > 0.0f) ? md->vol_params[0] : 0.0045f;
        float volF = (hasMood && md->vol_params[1] > 0.0f) ? md->vol_params[1] : 0.065f;
        float volG = (hasMood && md->vol_params[2] > 0.0f) ? md->vol_params[2] : 0.72f;
        float gtaoS = (hasMood && md->amb_sky_gtao[3] > 0.0f) ? md->amb_sky_gtao[3] : 1.0f;
        PostAoVolUniforms u = {
            .cam_pos_time        = { fr->cam_x, fr->cam_y, fr->cam_z, fr->time },
            .sun_dir_water_y     = { fr->sun_x, fr->sun_y, fr->sun_z, fr->water_y },
            .sun_color_intensity = { scR, scG, scB, volOn ? volI : 0.0f },
            .proj_params         = { invP0, invP5, VFX_NEAR_Z, VFX_FAR_Z },
            .gtao_params         = { 1.6f, 1.65f, gtaoOn ? gtaoS : 0.0f, 1.0f },
            .gtao_fade           = { 70.0f, 150.0f, 0.615f, 80.0f },
            .vol_params          = { volD, volF, volG, 160.0f },
            .frame_flags         = { fr->tick, 0u, 0u, 0u },
        };
        memcpy(u.inv_view_proj, fr->inv_view_proj, sizeof(u.inv_view_proj));
        memcpy(u.light_view_proj, fr->light_view_proj, sizeof(u.light_view_proj));

        id<MTLComputeCommandEncoder> cenc = [cb computeCommandEncoder];
        cenc.label = @"bow.P2b.gtao_vol";
        [cenc waitForFence:_fScene];
        const MTLSize tg = MTLSizeMake(16u, 16u, 1u);
        const int32_t dirH[2] = { 1, 0 };
        const int32_t dirV[2] = { 0, 1 };

        if (gtaoOn) {
            const MTLSize grid = MTLSizeMake((_gtaoA.width + 15u) / 16u, (_gtaoA.height + 15u) / 16u, 1u);
            [cenc setComputePipelineState:_pGtaoMain];
            [cenc setBytes:&u length:sizeof(u) atIndex:0];
            [cenc setTexture:_depthTex atIndex:0];
            [cenc setTexture:_gtaoA atIndex:1];
            [cenc dispatchThreadgroups:grid threadsPerThreadgroup:tg];

            [cenc setComputePipelineState:_pGtaoBlur];
            [cenc setBytes:&u length:sizeof(u) atIndex:0];
            [cenc setBytes:dirH length:sizeof(dirH) atIndex:1];
            [cenc setTexture:_gtaoA atIndex:0];
            [cenc setTexture:_gtaoB atIndex:1];
            [cenc dispatchThreadgroups:grid threadsPerThreadgroup:tg];

            [cenc setBytes:dirV length:sizeof(dirV) atIndex:1];
            [cenc setTexture:_gtaoB atIndex:0];
            [cenc setTexture:_gtaoA atIndex:1];
            [cenc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        }

        if (volOn) {
            const MTLSize grid = MTLSizeMake((_volA.width + 15u) / 16u, (_volA.height + 15u) / 16u, 1u);
            [cenc setComputePipelineState:_pVolSun];
            [cenc setBytes:&u length:sizeof(u) atIndex:0];
            [cenc setTexture:_depthTex atIndex:0];
            [cenc setTexture:_shadowTex atIndex:1];
            [cenc setTexture:_volA atIndex:2];
            [cenc setSamplerState:_sampShadow atIndex:0];
            [cenc dispatchThreadgroups:grid threadsPerThreadgroup:tg];

            [cenc setComputePipelineState:_pVolBlur];
            [cenc setBytes:&u length:sizeof(u) atIndex:0];
            [cenc setBytes:dirH length:sizeof(dirH) atIndex:1];
            [cenc setTexture:_volA atIndex:0];
            [cenc setTexture:_depthTex atIndex:1];
            [cenc setTexture:_volB atIndex:2];
            [cenc dispatchThreadgroups:grid threadsPerThreadgroup:tg];

            [cenc setBytes:dirV length:sizeof(dirV) atIndex:1];
            [cenc setTexture:_volB atIndex:0];
            [cenc setTexture:_depthTex atIndex:1];
            [cenc setTexture:_volA atIndex:2];
            [cenc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
        }

        [cenc updateFence:_fAoVol];
        [cenc endEncoding];
    }

    // P3-P7: Horde LOD4 1x splat resolve + VFX post (or legacy 3-mip bloom when VFX is OFF).
    id<MTLFence> sceneFence = _fScene;
    if (hordeOn && (hf->flags & HORDE_FRAME_ENABLE_LOD4) != 0u) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = _hdrTex;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        enc.label = @"bow.P3.horde_lod4";
        [enc waitForFence:sceneFence beforeStages:MTLRenderStageFragment];
        [enc setViewport:(MTLViewport){0, 0, (double)_renderW, (double)_renderH, 0.0, 1.0}];
        horde_encode_lod4_post(_horde, enc, s32, hf, _depthTex);
        [enc updateFence:_fLod4 afterStages:MTLRenderStageFragment];
        [enc endEncoding];
        sceneFence = _fLod4;
    }

    if (vfxOn) {
        vfx_encode_post(_vfx, cb, s32, _hdrTex, _depthTex, _shadowTex, sceneFence, _fVfx);
        _slotBloomTex[slot] = vfxOut.bloomTex ? vfxOut.bloomTex : _bloom[0];
    } else {
        // Legacy 3-mip Karis-weighted downsample + 3x3 tent upsample bloom.
        id<MTLTexture> src = _hdrTex;
        for (int i = 0; i < 3; i++) {
            id<MTLTexture> dst = _bloom[i];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            if (i == 0) [enc waitForFence:sceneFence beforeStages:MTLRenderStageFragment];
            [enc setRenderPipelineState:_pBloomDown];
            [enc setDepthStencilState:_dsNone];
            [enc setFragmentTexture:src atIndex:0];
            [enc setFragmentSamplerState:_sampLinear atIndex:0];
            BloomParams bp = { 1.0f / (float)src.width, 1.0f / (float)src.height, 1.0f, i == 0 ? 1u : 0u };
            [enc setFragmentBytes:&bp length:sizeof(bp) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            src = dst;
        }
        for (int i = 2; i >= 1; i--) {
            id<MTLTexture> s = _bloom[i], d = _bloom[i - 1];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = d;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:_pBloomUp];
            [enc setDepthStencilState:_dsNone];
            [enc setFragmentTexture:s atIndex:0];
            [enc setFragmentSamplerState:_sampLinear atIndex:0];
            BloomParams bp = { 1.0f / (float)s.width, 1.0f / (float)s.height, 0.72f, 0u };
            [enc setFragmentBytes:&bp length:sizeof(bp) atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            if (i == 1) [enc updateFence:_fVfx afterStages:MTLRenderStageFragment];
            [enc endEncoding];
        }
        _slotBloomTex[slot] = _bloom[0];
    }
}

- (void)encodeComposite:(id<MTLCommandBuffer>)cb slot:(NSUInteger)slot target:(id<MTLTexture>)target {
    if (_edReady && _edMetalReady) {
        EdMetalCtx mctx = [self makeEdMetalCtx];
        (void)ed_core_encode_previews(&mctx, cb, &_pbr);
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = target;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    enc.label = @"bow.P8.composite";
    [enc waitForFence:_fVfx beforeStages:MTLRenderStageFragment];
    if (_slotGtaoOn[slot] || _slotVolOn[slot]) {
        [enc waitForFence:_fAoVol beforeStages:MTLRenderStageFragment];
    }
    [enc setViewport:(MTLViewport){0, 0, (double)target.width, (double)target.height, 0.0, 1.0}];
    [enc setRenderPipelineState:_pComp];
    [enc setDepthStencilState:_dsNone];
    [enc setFragmentBuffer:_frameRing offset:slot * BOW_FRAME_STRIDE atIndex:0];
    [enc setFragmentBytes:&_slotShade[slot] length:sizeof(BowV3ShadeParams) atIndex:8];
    [enc setFragmentBytes:&_slotMood[slot] length:sizeof(BowMood) atIndex:12];
    [enc setFragmentTexture:_hdrTex atIndex:0];
    [enc setFragmentTexture:(_slotBloomTex[slot] ? _slotBloomTex[slot] : _bloom[0]) atIndex:1];
    [enc setFragmentTexture:(_slotDistortTex[slot] ? _slotDistortTex[slot] : _dummyDistortTex) atIndex:2];
    [enc setFragmentTexture:(_depthTex ? _depthTex : _dummyDepthTex) atIndex:3];
    [enc setFragmentTexture:(_slotGtaoOn[slot] ? _gtaoA : _dummyGtaoTex) atIndex:6];
    [enc setFragmentTexture:(_slotVolOn[slot]  ? _volA  : _dummyVolTex)  atIndex:7];
    [enc setFragmentSamplerState:_sampLinear atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

    if (_hudReady && !_slotHideHud[slot]) {
        const BowFrame *fr = (const BowFrame *)((const uint8_t *)_frameRing.contents + slot * BOW_FRAME_STRIDE);
        float bscale = (_window && _window.backingScaleFactor > 0.0) ? (float)_window.backingScaleFactor : 1.0f;
        BowHudFrameInput hi = {
            .hud           = &_slotHud[slot],
            .lore          = &_lore,
            .shrines       = _slotShrines[slot],
            .shrine_count  = _slotShrineCount[slot],
            .relics        = _slotRelics[slot],
            .relic_count   = _slotRelicCount[slot],
            .boss          = &_slotBoss[slot],
            .popups        = _slotPopups[slot],
            .popup_count   = _slotPopupCount[slot],
            .view_proj     = fr->view_proj,
            .cam_x         = fr->cam_x,
            .cam_y         = fr->cam_y,
            .cam_z         = fr->cam_z,
            .cam_yaw       = fr->yaw,
            .yaw_cw        = true,
            .draw_w        = (float)target.width,
            .draw_h        = (float)target.height,
            .backing_scale = bscale,
            .safe_top_pt   = 0.0f,
            .dt_real       = _slotDt[slot],
            .draw_reticle  = (!_slotHideBow[slot] && !is_menu_mode(_slotHud[slot].mode)),
            .bow_draw      = fr->draw,
            .perfect_draw  = fr->perfect_draw,
            .hit_timer     = fr->hit_timer,
            .hit_kind      = fr->hit_kind,
            .muted         = (_muted ? true : false),
            .map_label     = kTitleMaps[_activeMapIdx % kTitleMapCount].label,
        };
        if (bow_hud_build(&_hud, &hi, (uint32_t)slot) > 0u) {
            bow_hud_encode(&_hud, enc, (uint32_t)slot);
        }
    }
    [enc endEncoding];

    /* v7 P8b: full-native-Retina editor pass (terrain brush, anim overlay, gizmos, ed_ui, console). */
    if (_edReady && _edMetalReady && !_suppressEdP8) {
        BOOL needEdP8 = (ed_core_get_mode() != ED_MODE_PLAY) ||
                        ed_console_is_visible(ed_core_console()) ||
                        (ed_core_photo()->active) ||
                        ed_core_is_tactical_map_open() ||
                        ed_core_is_settings_open() ||
                        ed_core_is_codex_open() ||
                        ed_core_is_feats_open() ||
                        ed_core_get_capture().want_mouse ||
                        ed_pie_is_active() ||
                        (ed_core_get_audit().prim_count > 0u) ||
                        (_editorShotTarget != nil);
        if (needEdP8) {
            uint32_t tw = (uint32_t)target.width, th = (uint32_t)target.height;
            if (!_edScratchDepthTex || _edScratchDepthTex.width != tw || _edScratchDepthTex.height != th) {
                MTLTextureDescriptor *ed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:tw height:th mipmapped:NO];
                ed.storageMode = MTLStorageModeMemoryless;
                ed.usage = MTLTextureUsageRenderTarget;
                _edScratchDepthTex = [_dev newTextureWithDescriptor:ed];
            }
            if (_edScratchDepthTex) {
                MTLRenderPassDescriptor *erp = [MTLRenderPassDescriptor renderPassDescriptor];
                erp.colorAttachments[0].texture = target;
                erp.colorAttachments[0].loadAction = MTLLoadActionLoad;
                erp.colorAttachments[0].storeAction = MTLStoreActionStore;
                erp.depthAttachment.texture = _edScratchDepthTex;
                erp.depthAttachment.loadAction = MTLLoadActionClear;
                erp.depthAttachment.clearDepth = 1.0;
                erp.depthAttachment.storeAction = MTLStoreActionDontCare;
                id<MTLRenderCommandEncoder> eenc = [cb renderCommandEncoderWithDescriptor:erp];
                eenc.label = @"bow.P8.editor";
                [eenc setViewport:(MTLViewport){0, 0, (double)tw, (double)th, 0.0, 1.0}];
                if (_edBrushReady && ed_core_get_mode() != ED_MODE_PLAY && ed_core_get_workspace() == ED_WS_WORLD) {
                    EdTerrainBrushGpu bg;
                    memset(&bg, 0, sizeof(bg));
                    ed_ws_world_get_brush_gpu(&bg);
                    if ((bg.flags & ED_TERR_BF_VISIBLE) != 0u) {
                        const BowFrame *fr = (const BowFrame *)((const uint8_t *)_frameRing.contents + slot * BOW_FRAME_STRIDE);
                        float dpr = _edLastDpr > 0.0f ? _edLastDpr : 1.0f;
                        float cp = cosf(fr->pitch);
                        float cpos[4] = { fr->cam_x, fr->cam_y, fr->cam_z, 1.0f };
                        float cfwd[4] = { sinf(fr->yaw) * cp, sinf(fr->pitch), -cosf(fr->yaw) * cp, 0.0f };
                        EdGizmoFrame gf = ed_gizmo_frame_make(fr->view_proj, fr->inv_view_proj, cpos, cfwd,
                                                              (float)tw / dpr, (float)th / dpr, dpr, 0.0f,
                                                              tw, th, _renderW, _renderH);
                        ed_terrain_brush_encode(eenc, &gf, &bg, _depthTex ? _depthTex : _dummyDepthTex);
                    }
                }
                EdMetalCtx mctx = [self makeEdMetalCtx];
                ed_core_encode_p8(eenc, &mctx, (uint32_t)slot, tw, th);
                [eenc endEncoding];
            }
        }
    }
}

- (void)renderFrame:(float)dt {
    if (_quit) return;
    const double cpuT0 = CACurrentMediaTime();
    CGFloat scale = _window.backingScaleFactor > 0.0 ? _window.backingScaleFactor : 1.0;
    float uiScale = _hasLiveSet ? clampf_bow(_liveSet.ui_scale, 0.85f, 1.25f) : 1.0f;
    float dpr = (float)scale * uiScale;
    float wPt = (float)MAX(1.0, _view.bounds.size.width) / uiScale;
    float hPt = (float)MAX(1.0, _view.bounds.size.height) / uiScale;
    uint32_t dw = (uint32_t)MAX(1.0, round(_view.bounds.size.width * scale));
    uint32_t dh = (uint32_t)MAX(1.0, round(_view.bounds.size.height * scale));
    BOOL dprChanged = fabsf(dpr - _edLastDpr) > 0.01f;
    BOOL resChanged = NO;
    if (_pendingResResize) {
        uint32_t wantRW = _renderW, wantRH = _renderH;
        [self computeRenderSizeForDrawW:dw h:dh outW:&wantRW outH:&wantRH];
        resChanged = (wantRW != _renderW || wantRH != _renderH);
        _pendingResResize = NO;
    }
    if (dw != _drawW || dh != _drawH || dprChanged || resChanged) {
        // Drain in-flight work before resizing shared VFX/horde targets or rebuilding SDF atlas.
        for (int i = 0; i < 3; i++) dispatch_semaphore_wait(_sem, DISPATCH_TIME_FOREVER);
        for (int i = 0; i < 3; i++) dispatch_semaphore_signal(_sem);
        _layer.contentsScale = scale;
        _layer.drawableSize = CGSizeMake(dw, dh);
        if (![self makeTargetsForDrawW:dw height:dh]) return;
        if (dprChanged && _edReady && _edMetalReady) {
            ed_core_rebuild_atlas(dpr);
        }
        _edLastDpr = dpr;
    }

    if (dispatch_semaphore_wait(_sem, DISPATCH_TIME_NOW) != 0) {
        _lastStats.dropped_frames++;
        return;
    }
    if (_sp && _cfg.no_hot_reload == 0u) {
        uint32_t gen = sp_poll_reload(_sp, CACurrentMediaTime());
        SpStats st = sp_get_stats(_sp);
        if (gen != _spReloadGen) {
            _spReloadGen = gen;
            [self refreshActivePSOs];
            fprintf(stderr, "bow: [ShaderForge] hot-reloaded shaders (gen=%u, reloads=%u, %.1f ms)\n",
                    gen, st.reload_count, st.last_compile_ms);
        }
        if (st.reload_errors != _spReloadErrors) {
            _spReloadErrors = st.reload_errors;
            const char *e = sp_last_error(_sp);
            fprintf(stderr, "bow: [ShaderForge] reload error #%u: %s\n",
                    st.reload_errors, (e && e[0]) ? e : "(unknown)");
        }
    }
    /* v7 Editor per-frame tick & 4-tier input firewall. */
    EdInputCapture edCap = {0};
    BOOL edActive = NO;
    if (_edReady) {
        EdInput edIn;
        [_view consumeEdInput:&edIn];
        if (uiScale != 1.0f) {
            float invS = 1.0f / uiScale;
            edIn.mx *= invS; edIn.my *= invS;
            edIn.dx *= invS; edIn.dy *= invS;
        }
        _edBridge.world_handle = _world;
        _edBridge.frame_idx = _edFrameCounter++;
        _edBridge.frame = &_edLastFrame;
        _edBridge.stats = &_lastStats;
        _edBridge.profiler = &_edProfSnap;
        [self syncEdBridgeSnapshot];
        ed_core_tick(&_edBridge, &edIn, wPt, hPt, dpr, _drawW, _drawH, _renderW, _renderH, dt, cpuT0);
        if (_edBridge.world_handle != 0u) _world = _edBridge.world_handle;
        [self syncEditorTerrainIfDirty];

        EdMode curEdMode = ed_core_get_mode();
        BOOL conOpen = !ed_core_should_lock_cursor();
        BOOL jumpIn = (curEdMode != ED_MODE_PLAY && ed_core_get_workspace() == ED_WS_PLAYGROUND && ed_ws_lab_is_jump_in());
        edActive = (curEdMode != ED_MODE_PLAY && !jumpIn);
        edCap = ed_core_get_capture();
        [_view setEditorCapture:edCap active:edActive];

        if ((curEdMode != ED_MODE_PLAY && _edPrevMode == ED_MODE_PLAY) || (conOpen && !_edPrevConOpen)) {
            if (curEdMode != ED_MODE_PLAY && _curMode == BOW_MODE_TITLE) {
                (void)bow_v6_set_mode(_world, BOW_MODE_SANDBOX);
                (void)bow_v6_unlock_all(_world);
                _curMode = BOW_MODE_SANDBOX;
                [_view setMenuMode:NO];
            } else if (curEdMode != ED_MODE_PLAY && _curMode == BOW_MODE_PAUSED) {
                uint32_t lastSlot = (_frameIdx > 0u) ? ((_frameIdx - 1u) % 3u) : 0u;
                uint32_t pm = _slotHud[lastSlot].prev_mode;
                if (pm != BOW_MODE_STORY && pm != BOW_MODE_SANDBOX) pm = BOW_MODE_SANDBOX;
                (void)bow_v6_set_mode(_world, pm);
                _curMode = pm;
                [_view setMenuMode:NO];
            }
            [_view cancelBowDraw];
            _edPendingCancelDraw = YES;
            [_view setCursorLocked:NO];
        } else if ((curEdMode == ED_MODE_PLAY && _edPrevMode != ED_MODE_PLAY) || (!conOpen && _edPrevConOpen)) {
            if (curEdMode == ED_MODE_PLAY && !conOpen && !is_menu_mode(_curMode) && ed_core_should_lock_cursor()) {
                [_view setCursorLocked:YES];
            }
        }
        _edPrevMode = curEdMode;
        _edPrevConOpen = conOpen;
        if (_quit) {
            dispatch_semaphore_signal(_sem);
            return;
        }
    }

    if ([_view consumeDebugViewCycle]) {
        uint32_t nextDv = (_debugView + 1u) % BOW_DBG_CYCLE_COUNT;
        if ([self ensureDebugViewPSOs:nextDv]) {
            _debugView = nextDv;
            [self refreshActivePSOs];
            fprintf(stderr, "bow: debug view -> %u (%s)\n", _debugView, debug_view_label(_debugView));
        }
    }

    if ([_view consumeToggleMute]) {
        _muted = !_muted;
        if (_audio) audio_mac_set_muted(_audio, _muted ? true : false);
        if (_edReady) {
            EdSettingsState *sst = ed_core_settings();
            if (sst) { sst->cur.audio_muted = (_muted ? true : false); _liveSet.audio_muted = sst->cur.audio_muted; }
        }
    }
    if ([_view consumeWindPulse]) {
        _windPulseAge = 0.0f;
        _windPulseSeed++;
    }

    /* Menu hover/click, keyboard nav, and Esc pause/resume. */
    {
        int navDelta = 0, navHoriz = 0;
        BOOL navConfirm = NO, escPressed = NO;
        uint32_t quickKey = 0u;
        [_view consumeMenuNavDelta:&navDelta horiz:&navHoriz confirm:&navConfirm esc:&escPressed quickKey:&quickKey];
        if (edActive || edCap.want_kbd || edCap.want_text) {
            navDelta = 0; navHoriz = 0; navConfirm = NO; escPressed = NO; quickKey = 0u;
        }
        if (escPressed) {
            if (_curMode == BOW_MODE_STORY || _curMode == BOW_MODE_SANDBOX) {
                (void)bow_v6_set_mode(_world, BOW_MODE_PAUSED);
                _curMode = BOW_MODE_PAUSED;
                [_view setMenuMode:YES];
                [self queueSfx:SFX_UI_CLICK gain:0.65f bus:AUDIO_BUS_FEEDBACK prio:AUDIO_PRIO_HIGH flags:BOW_AE_FLAG_DRY];
            } else if (_curMode == BOW_MODE_PAUSED) {
                [self handleHudAction:HUD_ACT_RESUME];
            }
        }
        if (is_menu_mode(_curMode) && !edActive) {
            [_view setMenuMode:YES];
            float mx = 0.0f, my = 0.0f;
            BOOL mclick = NO;
            if ([_view consumeMenuMouseX:&mx y:&my clicked:&mclick] && _hudReady && !edCap.want_mouse) {
                int32_t prevHov = _hud.st.hovered_idx;
                BowHudAction act = bow_hud_handle_mouse(&_hud, mx, my, mclick ? true : false);
                if (_hud.st.hovered_idx >= 0 && _hud.st.hovered_idx != prevHov) {
                    [self queueSfx:SFX_UI_HOVER gain:0.45f bus:AUDIO_BUS_FEEDBACK prio:AUDIO_PRIO_NORMAL flags:BOW_AE_FLAG_DRY];
                }
                if (act != HUD_ACT_NONE) [self handleHudAction:act];
            }
            if (_curMode == BOW_MODE_TITLE && quickKey == 1u) {
                [self handleHudAction:HUD_ACT_PLAY_STORY];
            } else if (_curMode == BOW_MODE_TITLE && quickKey == 2u) {
                [self handleHudAction:HUD_ACT_PLAY_SANDBOX];
            } else if (_curMode == BOW_MODE_TITLE && navHoriz != 0) {
                [self queueSfx:SFX_UI_CLICK gain:0.75f bus:AUDIO_BUS_FEEDBACK prio:AUDIO_PRIO_HIGH flags:BOW_AE_FLAG_DRY];
                [self cycleTitleMap:(navHoriz > 0 ? 1 : -1)];
            } else if ((navDelta != 0 || navConfirm) && _hudReady) {
                BowHudAction act = bow_hud_handle_nav(&_hud, navDelta, navConfirm ? true : false, false);
                if (act == HUD_ACT_NONE && navConfirm && _curMode == BOW_MODE_TITLE) {
                    act = HUD_ACT_PLAY_STORY;
                }
                if (act != HUD_ACT_NONE) [self handleHudAction:act];
            }
            if (_quit) {
                dispatch_semaphore_signal(_sem);
                return;
            }
        }
    }

    uint32_t slot = _frameIdx % 3u;
    _frameIdx++;

    BowInput in;
    [_view fillInput:&in width:_renderW height:_renderH dt:dt];
    if (_edReady) {
        uint32_t keepQuit = in.buttons & BTN_QUIT;
        ed_core_filter_game_input(&in);
        in.buttons |= keepQuit;
        if (edCap.want_mouse || edActive) {
            in.look_dx = 0.0f; in.look_dy = 0.0f; in.reserved0 = 0.0f;
            in.buttons &= ~(BTN_DRAW | BTN_CANCEL);
        }
        if (edCap.want_kbd || edCap.want_text || edActive) {
            in.buttons &= BTN_QUIT;
        }
    }
    if (_hasLiveSet) {
        in.look_dx *= _liveSet.mouse_sens;
        in.look_dy *= _liveSet.mouse_sens * (_liveSet.invert_y ? -1.0f : 1.0f);
    }
    if (is_menu_mode(_curMode)) {
        in.look_dx = 0.0f; in.look_dy = 0.0f; in.reserved0 = 0.0f;
        in.buttons &= BTN_QUIT;
    }
    BowFrame *frame = [self stepWorldForSlot:slot input:&in];
    [_view setMenuMode:(is_menu_mode(_curMode) && !edActive)];
    if (frame->flags & FLAG_QUIT) {
        dispatch_semaphore_signal(_sem);
        [self saveProgress];
        [self stopLoop];
        return;
    }

    if (_edReady) ed_profiler_frame_begin(ed_core_profiler());
    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    [self encodeOffscreen:cb slot:slot];

    // Optional 1-shot Photo Mode / console `shot` / CamSeq MP4 capture (drawable is framebufferOnly).
    EdPhotoState *photoCap = _edReady ? ed_core_photo() : NULL;
    const BOOL wantPhotoCap = (photoCap && photoCap->active && photoCap->capture_pending) ? YES : NO;
    NSString *conShotPath = _pendingConShotPath;
    _pendingConShotPath = nil;
    const BOOL wantConShot = (conShotPath.length > 0) ? YES : NO;
    const BOOL wantRec = (_edReady && ed_camseq_is_recording()) ? YES : NO;
    if (wantRec && !_recWasActive) {
        _recFrameIdx = 0u;
        bow_drain_rec_pcm(false);
        atomic_store_explicit(&g_rec_pcm_active, true, memory_order_release);
    } else if (!wantRec && _recWasActive) {
        atomic_store_explicit(&g_rec_pcm_active, false, memory_order_release);
        bow_drain_rec_pcm(false);
    }
    _recWasActive = wantRec;

    id<MTLTexture> photoCapTex = nil;
    if (wantPhotoCap || wantConShot || wantRec) {
        uint32_t cw = MAX(_drawW, 1u), ch = MAX(_drawH, 1u);
        if (wantRec && _recCapTex && _recCapTex.width == cw && _recCapTex.height == ch) {
            photoCapTex = _recCapTex;
        } else {
            MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm_sRGB
                                                                                          width:cw
                                                                                         height:ch
                                                                                      mipmapped:NO];
            cd.storageMode = MTLStorageModeShared;
            cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            photoCapTex = [_dev newTextureWithDescriptor:cd];
            if (wantRec) _recCapTex = photoCapTex;
        }
        if (photoCapTex) {
            _suppressEdP8 = YES;
            [self encodeComposite:cb slot:slot target:photoCapTex];
            _suppressEdP8 = NO;
        } else if (wantPhotoCap) {
            photoCap->capture_pending = false;
        }
    }

    // P8: Acquire drawable LAST to minimize presentation latency at 120 Hz.
    id<CAMetalDrawable> drawable = [_layer nextDrawable];
    if (drawable) {
        [self encodeComposite:cb slot:slot target:drawable.texture];
        [cb presentDrawable:drawable];
    } else {
        _lastStats.dropped_frames++;
    }

    _slotSubmitted[slot] = YES;
    __block dispatch_semaphore_t sem = _sem;
    __weak BowRunner *weakSelf = self;
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        double ms = (done.GPUEndTime - done.GPUStartTime) * 1000.0;
        BowRunner *s = weakSelf;
        if (s && ms > 0.0 && ms < 1000.0) {
            atomic_store_explicit(&s->_atomicGpuMs, (float)ms, memory_order_relaxed);
            atomic_fetch_add_explicit(&s->_atomicGpuSeq, 1u, memory_order_release);
        }
        dispatch_semaphore_signal(sem);
    }];
    [cb commit];
    if (photoCapTex) {
        [cb waitUntilCompleted];
        if (wantPhotoCap && photoCap) {
            char savedPath[ED_PHOTO_PATH_CAP] = {0};
            bool bakeLb = photoCap->letterbox && photoCap->bake_letterbox_png;
            (void)ed_photo_capture_texture(photoCap, photoCapTex, _queue, bakeLb, NULL,
                                           savedPath, sizeof(savedPath));
        }
        if (wantConShot || wantRec) {
            uint32_t cw = (uint32_t)photoCapTex.width, ch = (uint32_t)photoCapTex.height;
            NSUInteger bpr = (((NSUInteger)cw * 4u) + 255u) & ~(NSUInteger)255u;
            size_t need = (size_t)bpr * (size_t)ch;
            if (need > _recReadCap) {
                uint8_t *nb = (uint8_t *)realloc(_recReadBuf, need);
                if (nb) { _recReadBuf = nb; _recReadCap = need; }
            }
            if (_recReadBuf && _recReadCap >= need) {
                [photoCapTex getBytes:_recReadBuf bytesPerRow:bpr
                           fromRegion:MTLRegionMake2D(0, 0, cw, ch) mipmapLevel:0];
                if (wantConShot) {
                    BOOL ok = write_bgra_png(conShotPath, _recReadBuf, cw, ch, bpr);
                    if (_edReady) {
                        ed_core_log(ok ? ED_CON_LVL_INFO : ED_CON_LVL_ERR, ED_CON_CAT_GEN,
                                    ok ? "shot saved: %s" : "shot failed: %s", conShotPath.UTF8String);
                    }
                }
                if (wantRec) {
                    (void)ed_camseq_record_frame_bgra(_recReadBuf, (size_t)bpr, _recFrameIdx++);
                    bow_drain_rec_pcm(true);
                }
            }
        }
    }
    if (_edReady) ed_profiler_frame_end(ed_core_profiler());

    double now = CACurrentMediaTime();
    [self pushEditorProfilerWithCpuMs:(float)((now - cpuT0) * 1000.0)];
    _fpsAccum += dt; _fpsFrames++;
    if (now - _lastTitleTime >= 0.25) {
        if (_fpsAccum > 0.0) _fps = (float)((double)_fpsFrames / _fpsAccum);
        _fpsAccum = 0.0; _fpsFrames = 0; _lastTitleTime = now;
        _lastStats.fps = _fps;
        uint32_t combo = frame->combo > 0u ? frame->combo : 1u;
        const char *godTag = (frame->flags & FLAG_GOD_MODE) ? "[GOD] " : "";
        char dbgTag[32] = "";
        if (_debugView != 0u) snprintf(dbgTag, sizeof(dbgTag), "[DBG:%s] ", debug_view_label(_debugView));
        const char *muteTag = _muted ? "[MUTE] " : "";
        _window.title = [NSString stringWithFormat:
            @"SUNSTRING %s%s%s— %.1f fps | GPU %.1f ms | rift %u | dawn %u | freed %u (x%u) | %s | score %u",
            godTag, dbgTag, muteTag, _fps, _lastStats.gpu_ms,
            frame->horde_alive, _slotHud[slot].ally_count, frame->kills, combo,
            arrow_kind_label(frame->arrow_kind), frame->score];
    }
}

- (void)startDisplayLink {
    if (@available(macOS 14.0, *)) {
        CADisplayLink *link = [_view displayLinkWithTarget:self selector:@selector(tick:)];
        NSInteger hz = _window.screen.maximumFramesPerSecond;
        float maxHz = hz > 0 ? (float)hz : 60.0f;
        float minHz = maxHz >= 120.0f ? 80.0f : MIN(60.0f, maxHz);
        link.preferredFrameRateRange = CAFrameRateRangeMake(minHz, maxHz, maxHz);
        [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        _link = link; _screenHz = (uint32_t)hz;
    } else {
        _timer = [NSTimer timerWithTimeInterval:1.0 / 60.0 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }
}

- (void)tick:(id)sender {
    double tTarget = CACurrentMediaTime() + 1.0 / 120.0;
    if (@available(macOS 14.0, *)) {
        if ([sender isKindOfClass:[CADisplayLink class]]) {
            CADisplayLink *dl = (CADisplayLink *)sender;
            tTarget = dl.targetTimestamp;
            NSInteger hz = _window.screen.maximumFramesPerSecond;
            if ((uint32_t)hz != _screenHz) {
                _screenHz = (uint32_t)hz;
                float maxHz = hz > 0 ? (float)hz : 60.0f;
                float minHz = maxHz >= 120.0f ? 80.0f : MIN(60.0f, maxHz);
                dl.preferredFrameRateRange = CAFrameRateRangeMake(minHz, maxHz, maxHz);
            }
        }
    }
    double dt = tTarget - _lastTarget;
    if (_lastTarget <= 0.0 || dt <= 0.0 || dt > 0.1) dt = 1.0 / 120.0;
    _lastTarget = tTarget;
    @autoreleasepool { [self renderFrame:(float)dt]; }
}

- (void)stopLoop {
    _quit = YES;
    [_view setCursorLocked:NO];
    if (_timer) { [_timer invalidate]; _timer = nil; }
    if (@available(macOS 14.0, *)) { if (_link) [(CADisplayLink *)_link invalidate]; }
    _link = nil;
    [NSApp stop:nil];
    NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0];
    [NSApp postEvent:ev atStart:YES];
}

- (void)windowDidBecomeKey:(NSNotification *)n {
    (void)n;
    if (!_didInitialLock) {
        _didInitialLock = YES;
        BOOL edHold = _edReady && (ed_core_get_mode() != ED_MODE_PLAY || !ed_core_should_lock_cursor());
        if (edHold) [_view setCursorLocked:NO];
        else if (is_menu_mode(_curMode)) [_view setMenuMode:YES];
        else [_view setCursorLocked:YES];
    }
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    [_view setCursorLocked:NO];
    [_view clearHeld];
}
- (void)windowWillClose:(NSNotification *)n { (void)n; [self stopLoop]; }

- (void)openSettingsMenu:(id)sender {
    (void)sender;
    if (_edReady) ed_core_toggle_settings();
}
- (void)installMainMenu:(NSApplication *)app {
    NSMenu *menubar = [[NSMenu alloc] init];

    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [menubar addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Sunstring"];
    [appMenu addItemWithTitle:@"About Sunstring" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *setItem = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(openSettingsMenu:) keyEquivalent:@","];
    setItem.target = self;
    [appMenu addItem:setItem];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide Sunstring" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [[NSMenuItem alloc] initWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagCommand;
    [appMenu addItem:hideOthers];
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit Sunstring" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    NSMenuItem *winItem = [[NSMenuItem alloc] init];
    [menubar addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    [winMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *fsItem = [[NSMenuItem alloc] initWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
    fsItem.keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
    [winMenu addItem:fsItem];
    winItem.submenu = winMenu;

    app.mainMenu = menubar;
    app.windowsMenu = winMenu;
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    if (!_didShutdown) {
        [self stopLoop];
        return NSTerminateCancel;
    }
    return NSTerminateNow;
}
- (void)applicationWillTerminate:(NSNotification *)n {
    (void)n;
    [self shutdown];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (void)shutdown {
    if (_didShutdown) return;
    _didShutdown = YES;
    [_view setCursorLocked:NO];
    if (_sem) {
        for (int i = 0; i < 3; i++) dispatch_semaphore_wait(_sem, DISPATCH_TIME_FOREVER);
        for (int i = 0; i < 3; i++) dispatch_semaphore_signal(_sem);
    }
    if (_edCliRecordActive && _recordKeysPath) {
        ed_replay_record_end(&_edCliReplay, _world ? bow_v3_digest(_world) : 0u);
        char err[128] = {0};
        if (!ed_replay_save(&_edCliReplay, _recordKeysPath.UTF8String, err, sizeof(err))) {
            fprintf(stderr, "bow: --record-keys save failed (%s): %s\n", _recordKeysPath.UTF8String, err);
        }
        _edCliRecordActive = NO;
    }
    if (_replayPath || _recordKeysPath) {
        ed_replay_shutdown(&_edCliReplay);
    }
    atomic_store_explicit(&g_rec_pcm_active, false, memory_order_release);
    audio_mac_set_pcm_tap(NULL, NULL);
    if (_edReady && ed_camseq_is_recording()) {
        bow_drain_rec_pcm(true);
        (void)ed_camseq_record_end();
    }
    _recCapTex = nil;
    if (_recReadBuf) { free(_recReadBuf); _recReadBuf = NULL; _recReadCap = 0u; }
    if (_audio) { audio_mac_destroy(_audio); _audio = NULL; }
    if (_edBrushReady) { ed_terrain_brush_shutdown_metal(); _edBrushReady = NO; }
    if (_edReady) {
        ed_core_shutdown();
        if (_edBridge.world_handle != 0u) _world = _edBridge.world_handle;
        _edReady = NO;
        _edMetalReady = NO;
    }
    ed_retire_flush_all(&_edRetire);
    _edCreaturePack.vb = nil; _edCreaturePack.ib = nil;
    _edCreaturePack.batBuf = nil; _edCreaturePack.archMetaBuf = nil;
    _edHasCreaturePack = NO;
    _splatOv0Tex = nil; _splatOv1Tex = nil; _dummySplatTex = nil;
    _dummyMatOvBuf = nil; _edScratchDepthTex = nil;
    [self saveProgress];
    for (int i = 0; i < 3; i++) { _slotBloomTex[i] = nil; _slotDistortTex[i] = nil; }
    if (_hudReady) { bow_hud_release(&_hud); _hudReady = NO; }
    hero_props_release(&_heroProps);
    _heroWbVB = nil; _ruinVB = nil; _ruinIB = nil;
    for (uint32_t k = 0u; k < BOW_RUIN_KIND_COUNT; k++) _ruinInstBuf[k] = nil;
    for (uint32_t kd = 0u; kd < PROP_KIND_COUNT; kd++) { _edScatterPropBuf[kd] = nil; _edScatterPropCount[kd] = 0u; }
    _edScatterWfBuf = nil; _edScatterWfCount = 0u;
    _edScatterLanternBuf = nil; _edScatterLanternCount = 0u;
    platform_mesh_release(&_platMesh);
    world_meshes_v5_release(&_worldMesh);
    pbr_textures_release(&_pbr);
    if (_sp) { sp_flush_archives(_sp, true); sp_destroy(_sp); _sp = NULL; }
    if (_vfx) { vfx_destroy(_vfx); _vfx = NULL; }
    if (_horde) { horde_destroy(_horde); _horde = NULL; }
    if (_world) { bow_v3_destroy(_world); _world = 0u; }
    if (_flowBuf) { free(_flowBuf); _flowBuf = NULL; }
}
- (void)dealloc {
    [self shutdown];
}

- (int32_t)runWindowed {
    NSApplication *app = [NSApplication sharedApplication];
    (void)[app setActivationPolicy:NSApplicationActivationPolicyRegular];
    app.delegate = self;
    [self installMainMenu:app];
    NSRect rect = NSMakeRect(0, 0, _drawW, _drawH);
    _view = [[BowView alloc] initWithFrame:rect device:_dev];
    NSWindow *win = [[NSWindow alloc] initWithContentRect:rect
        styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
        backing:NSBackingStoreBuffered defer:NO];
    win.title = @"SUNSTRING"; win.delegate = self; win.releasedWhenClosed = NO;
    [_view setMenuMode:is_menu_mode(_curMode)];
    [win setContentMinSize:NSMakeSize(640, 360)];
    [win setAcceptsMouseMovedEvents:YES];
    [win setContentView:_view];
    (void)[win makeFirstResponder:_view];
    [win center];
    [win makeKeyAndOrderFront:nil];
    if (@available(macOS 14.0, *)) [app activate];
    _window = win;
    _layer = (CAMetalLayer *)_view.layer;
    _layer.device = _dev;
    CGFloat scale = win.backingScaleFactor > 0.0 ? win.backingScaleFactor : 1.0;
    _layer.contentsScale = scale;
    CGSize ds = CGSizeMake(MAX(1.0, round(_view.bounds.size.width * scale)), MAX(1.0, round(_view.bounds.size.height * scale)));
    _layer.drawableSize = ds;
    if (![self makeTargetsForDrawW:(uint32_t)ds.width height:(uint32_t)ds.height]) { [self shutdown]; return 2; }
    if (_edReady && _edMetalReady && fabsf((float)scale - _edLastDpr) > 0.01f) {
        ed_core_rebuild_atlas((float)scale);
        _edLastDpr = (float)scale;
    }
    [self startDisplayLink];
    [app run];
    [self shutdown];
    return 0;
}

- (void)aimAtTarget0FromX:(float)px z:(float)pz yawOffset:(float)yawOff withDrop:(BOOL)withDrop {
    BowProp props[BOW_MAX_PROPS];
    uint32_t n = bow_v3_fill_props(_world, props, BOW_MAX_PROPS);
    for (uint32_t i = 0; i < n; i++) {
        if (props[i].kind != PROP_TARGET) continue;
        BowProp p = props[i];
        const float tilt = -0.16f, ct = cosf(tilt), st = sinf(tilt);
        float lfy = (1.42f - 0.10f * st) * p.scale;
        float lfz = (0.08f + 0.10f * ct) * p.scale;
        float tx = p.x + lfz * sinf(p.yaw);
        float ty = p.y + lfy;
        float tz = p.z + lfz * cosf(p.yaw);
        float ey = bow_terrain_height(px, pz) + 1.72f;
        float dx = tx - px, dz = tz - pz;
        float horiz = sqrtf(dx * dx + dz * dz);
        float drop = 0.0f;
        if (withDrop) {
            float tof = horiz / 64.0f;
            drop = 0.5f * 14.5f * tof * tof;
        }
        float yaw = atan2f(dx, -dz) + yawOff;
        float pitch = atan2f((ty + drop) - ey, horiz);
        (void)bow_v3_set_pose(_world, px, pz, yaw, pitch);
        return;
    }
}

- (BowFrame *)stepSimOnly:(uint32_t)buttons slot:(uint32_t)slot {
    BowInput in = { 1.0f / 120.0f, 0.0f, 0.0f, 0.0f, buttons, _renderW, _renderH, 0u };
    return [self stepWorldForSlot:slot input:&in];
}

- (float)renderHeadlessSlot:(uint32_t)slot {
    id<MTLCommandBuffer> cb = [_queue commandBuffer];
    [self encodeOffscreen:cb slot:slot];
    [self encodeComposite:cb slot:slot target:_offTex];
    [cb commit];
    [cb waitUntilCompleted];
    _slotSubmitted[slot] = YES;
    _lastDoneSlot = slot;
    float ms = (float)((cb.GPUEndTime - cb.GPUStartTime) * 1000.0);
    [self feedGpuMs:ms];
    return ms;
}

- (float)stepAndRenderHeadless:(uint32_t)i buttons:(uint32_t)buttons lookDx:(float)lookDx outFrame:(BowFrame **)outFrame {
    BowInput in = { 1.0f / 120.0f, lookDx, 0.0f, 0.0f, buttons, _renderW, _renderH, 0u };
    uint32_t slot = i % 3u;
    BowFrame *fr = [self stepWorldForSlot:slot input:&in];
    float ms = [self renderHeadlessSlot:slot];
    if (outFrame) *outFrame = fr;
    return ms;
}

- (float)stepHeadless:(uint32_t)i walk:(BOOL)walk {
    uint32_t btns = 0u;
    float ldx = 0.0f;
    if (walk) {
        btns = (i % 90u < 60u) ? BTN_FWD : BTN_RIGHT;
        ldx = sinf((float)i * 0.04f) * 1.2f;
    }
    return [self stepAndRenderHeadless:i buttons:btns lookDx:ldx outFrame:NULL];
}

- (int32_t)writeShot {
    NSUInteger bpr = (((NSUInteger)_drawW * 4u) + 255u) & ~(NSUInteger)255u;
    uint8_t *px = malloc(bpr * (NSUInteger)_drawH);
    if (!px) return 3;
    [_offTex getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, _drawW, _drawH) mipmapLevel:0];
    uint64_t sR = 0, sG = 0, sB = 0, dark = 0, clip = 0, tot = (uint64_t)_drawW * _drawH;
    uint32_t mnR = 255, mnG = 255, mnB = 255, mxR = 0, mxG = 0, mxB = 0;
    for (uint32_t y = 0; y < _drawH; y++) {
        const uint8_t *s = px + (NSUInteger)y * bpr;
        for (uint32_t x = 0; x < _drawW; x++) {
            uint32_t r = s[x * 4u + 2u], g = s[x * 4u + 1u], b = s[x * 4u];
            sR += r; sG += g; sB += b;
            if (r < mnR) mnR = r; if (g < mnG) mnG = g; if (b < mnB) mnB = b;
            if (r > mxR) mxR = r; if (g > mxG) mxG = g; if (b > mxB) mxB = b;
            uint32_t mx = MAX(r, MAX(g, b));
            if (mx < 10u) dark++;
            if (mx > 245u) clip++;
        }
    }
    printf("shot %s %ux%u min=%u/%u/%u max=%u/%u/%u mean=%.1f/%.1f/%.1f dark_lt10=%.2f%% clip_gt245=%.2f%% props=%u grass=%u vfx=%u horde=%u\n",
           _shotPath.UTF8String, _drawW, _drawH, mnR, mnG, mnB, mxR, mxG, mxB,
           (double)sR / (double)tot, (double)sG / (double)tot, (double)sB / (double)tot,
           100.0 * (double)dark / (double)tot, 100.0 * (double)clip / (double)tot,
           _totalProps, _grassCount, _vfx ? 1u : 0u, _horde ? 1u : 0u);
    fflush(stdout);
    FILE *fp = fopen(_shotPath.UTF8String, "wb");
    int32_t rc = 0;
    if (!fp) { fprintf(stderr, "bow: cannot open %s\n", _shotPath.UTF8String); rc = 4; }
    else {
        fprintf(fp, "P6\n%u %u\n255\n", _drawW, _drawH);
        uint8_t *row = malloc((size_t)_drawW * 3u);
        if (!row) rc = 5;
        else {
            for (uint32_t y = 0; y < _drawH; y++) {
                const uint8_t *s = px + (NSUInteger)y * bpr;
                for (uint32_t x = 0; x < _drawW; x++) {
                    row[x * 3u + 0u] = s[x * 4u + 2u];
                    row[x * 3u + 1u] = s[x * 4u + 1u];
                    row[x * 3u + 2u] = s[x * 4u + 0u];
                }
                (void)fwrite(row, 1, (size_t)_drawW * 3u, fp);
            }
            free(row);
        }
        fclose(fp);
    }
    free(px);
    return rc;
}

- (int32_t)runBenchHorde {
    const char *csv = _benchHordeCsv.UTF8String;
    uint32_t tiers[64];
    uint32_t nTiers = 0u;
    const char *p = csv;
    while (*p && nTiers < 64u) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        uint32_t val = 0u;
        if (!parse_horde_token(p, len, &val)) {
            fprintf(stderr, "bow: invalid --bench-horde token '%.*s'\n", (int)len, p);
            return 2;
        }
        tiers[nTiers++] = MIN(val, HORDE_MAX_CAP);
        if (!comma) break;
        p = comma + 1;
    }
    if (nTiers == 0u) { fprintf(stderr, "bow: empty --bench-horde list\n"); return 2; }

    const uint32_t warmup = 15u;
    const uint32_t measure = _cfg.frames ? _cfg.frames : 60u;
    float *samples = malloc(sizeof(float) * (size_t)measure);
    if (!samples) return 3;

    uint32_t vfxFlag = _vfx ? 1u : 0u;
    for (uint32_t t = 0u; t < nTiers; t++) {
        uint32_t target = _horde ? tiers[t] : 0u;
        if (_world) { bow_v3_destroy(_world); _world = 0u; }
        _world = bow_v3_create(_cfg.seed, target, vfxFlag);
        _edBridge.world_handle = _world;
        if (_world == 0u) { free(samples); fprintf(stderr, "bow: bow_v3_create failed in bench-horde\n"); return 3; }
        [self applyInitialWorldConfig];
        (void)bow_v3_set_horde_target(_world, target);
        _hasPrevCam = NO;
        _forceVfxReset = YES;
        _forceHordeClear = YES;
        _lastDoneSlot = UINT32_MAX;
        _slotSubmitted[0] = _slotSubmitted[1] = _slotSubmitted[2] = NO;
        _vfxBudgetQ = 1.0f;
        _hordeLodBias = 1.0f;

        uint32_t ns = 0u, slowFirst5 = 0u, alive = 0u;
        BOOL aborted = NO;
        float lastMs = 0.0f;
        for (uint32_t i = 0u; i < warmup + measure; i++) {
            BowFrame *fr = NULL;
            @autoreleasepool {
                lastMs = [self stepAndRenderHeadless:i buttons:0u lookDx:0.0f outFrame:&fr];
                if (fr) alive = fr->horde_alive;
            }
            if (i < 5u && lastMs > 45.0f) slowFirst5++;
            if (i == 4u && slowFirst5 == 5u) { aborted = YES; break; }
            if (i >= warmup) samples[ns++] = lastMs;
        }
        double vramMb = (double)_dev.currentAllocatedSize / (1024.0 * 1024.0);
        unsigned long long dig = (unsigned long long)bow_v3_digest(_world);
        if (aborted) {
            printf("horde=%u alive=%u vfx=%u ABORTED first5_gt_45ms last_ms=%.3f q=%.3f lod_bias=%.3f vram_mb=%.1f digest=%016llx\n",
                   tiers[t], alive, vfxFlag, lastMs, _vfxBudgetQ, _hordeLodBias, vramMb, dig);
        } else {
            qsort(samples, ns, sizeof(float), cmp_float);
            float p50 = ns ? samples[(ns * 50u) / 100u] : 0.0f;
            float p95 = ns ? samples[MIN((ns * 95u) / 100u, ns - 1u)] : 0.0f;
            float p99 = ns ? samples[MIN((ns * 99u) / 100u, ns - 1u)] : 0.0f;
            float fps = p50 > 0.0f ? 1000.0f / p50 : 0.0f;
            printf("horde=%u alive=%u vfx=%u p50=%.3f p95=%.3f p99=%.3f fps=%.1f q=%.3f lod_bias=%.3f vram_mb=%.1f digest=%016llx\n",
                   tiers[t], alive, vfxFlag, p50, p95, p99, fps, _vfxBudgetQ, _hordeLodBias, vramMb, dig);
        }
        fflush(stdout);
    }
    free(samples);
    return 0;
}

- (int32_t)runRecord {
    const uint32_t fps = (_cfg.record_fps == 30u) ? 30u : 60u;
    const float dt = 1.0f / (float)fps;
    const uint32_t samplesPerFrame = BOW_AUDIO_SAMPLE_RATE / fps; /* 800 @ 60, 1600 @ 30 */
    uint32_t totalFrames = _cfg.frames;
    if (totalFrames == 0u) {
        if (_scriptActive && _scriptCount > 0u) {
            double dur = _scriptKeys[_scriptCount - 1u].t;
            totalFrames = (uint32_t)MAX(1.0, ceil(dur * (double)fps)) + 1u;
        } else {
            totalFrames = fps * 10u;
        }
    }

    pid_t pid = getpid();
    NSString *tmpV = [NSString stringWithFormat:@"%@.tmp_v.%d.mp4", _recordPath, (int)pid];
    NSString *tmpA = [NSString stringWithFormat:@"%@.tmp_a.%d.wav", _recordPath, (int)pid];
    NSString *encCmd = [NSString stringWithFormat:
        @"PATH=\"/opt/homebrew/bin:/usr/local/bin:$PATH\" ffmpeg -y -loglevel error "
        @"-f rawvideo -pixel_format bgra -video_size %ux%u -framerate %u -i - "
        @"-c:v libx264 -preset fast -crf 18 -pix_fmt yuv420p -movflags +faststart %@",
        _drawW, _drawH, fps, shell_quote_path(tmpV)];

    FILE *ff = popen(encCmd.UTF8String, "w");
    if (!ff) {
        fprintf(stderr, "bow: --record failed to spawn ffmpeg\n");
        return 4;
    }
    BowAudioWavWriter *wav = audio_wav_open(tmpA.UTF8String);
    BowAudioDsp *dsp = _audio ? audio_mac_dsp(_audio) : NULL;
    BOOL ownDsp = NO;
    if (!dsp) { dsp = audio_dsp_create(_cfg.seed); ownDsp = YES; }
    else { audio_dsp_reset(dsp, _cfg.seed); }

    const NSUInteger tightBpr = (NSUInteger)_drawW * 4u;
    const NSUInteger bpr = (tightBpr + 255u) & ~(NSUInteger)255u;
    uint8_t *px = malloc(bpr * (NSUInteger)_drawH);
    float *pcm = malloc(sizeof(float) * (size_t)samplesPerFrame * 2u);
    if (!wav || !dsp || !px || !pcm) {
        if (wav) (void)audio_wav_close(wav);
        if (ownDsp && dsp) audio_dsp_destroy(dsp);
        free(px); free(pcm);
        (void)pclose(ff);
        unlink(tmpV.UTF8String);
        unlink(tmpA.UTF8String);
        return 3;
    }

    _recording = YES;
    BOOL ioOk = YES;
    for (uint32_t i = 0u; i < totalFrames && ioOk; i++) {
        @autoreleasepool {
            double t = (double)i / (double)fps;
            uint32_t btns = _scriptActive ? [self applyScriptAtTime:t dt:dt] : 0u;
            uint32_t slot = i % 3u;
            BowInput in = { dt, 0.0f, 0.0f, 0.0f, btns, _renderW, _renderH, 0u };
            (void)[self stepWorldForSlot:slot input:&in];
            (void)[self renderHeadlessSlot:slot];

            [_offTex getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, _drawW, _drawH) mipmapLevel:0];
            if (bpr == tightBpr) {
                if (fwrite(px, 1, tightBpr * (size_t)_drawH, ff) != tightBpr * (size_t)_drawH) ioOk = NO;
            } else {
                for (uint32_t y = 0u; y < _drawH; y++) {
                    if (fwrite(px + (size_t)y * bpr, 1, tightBpr, ff) != tightBpr) { ioOk = NO; break; }
                }
            }
            audio_offline_step(dsp, &_slotAudioFrame[slot], _slotAudioEvts[slot],
                               _slotAudioEvtCount[slot], pcm, samplesPerFrame);
            if (!audio_wav_write_f32(wav, pcm, samplesPerFrame)) ioOk = NO;
        }
    }
    _recording = NO;

    free(px);
    free(pcm);
    bool wavOk = audio_wav_close(wav);
    if (ownDsp) audio_dsp_destroy(dsp);
    int ffRc = pclose(ff);
    if (!ioOk || !wavOk || ffRc != 0) {
        fprintf(stderr, "bow: --record encode failed (io=%d wav=%d ffmpeg=%d)\n", (int)ioOk, (int)wavOk, ffRc);
        unlink(tmpV.UTF8String);
        unlink(tmpA.UTF8String);
        return 5;
    }

    NSString *muxCmd = [NSString stringWithFormat:
        @"PATH=\"/opt/homebrew/bin:/usr/local/bin:$PATH\" ffmpeg -y -loglevel error "
        @"-i %@ -i %@ -c:v copy -c:a aac -b:a 256k -shortest -movflags +faststart %@",
        shell_quote_path(tmpV), shell_quote_path(tmpA), shell_quote_path(_recordPath)];
    int muxRc = system(muxCmd.UTF8String);
    unlink(tmpV.UTF8String);
    unlink(tmpA.UTF8String);
    if (muxRc != 0) {
        fprintf(stderr, "bow: --record mux failed (rc=%d)\n", muxRc);
        return 6;
    }
    printf("record %s %ux%u fps=%u frames=%u\n", _recordPath.UTF8String, _drawW, _drawH, fps, totalFrames);
    fflush(stdout);
    return _shotPath ? [self writeShot] : 0;
}

- (int32_t)runEditorShot {
    if (!_edReady || !_edMetalReady || !_offTex) {
        fprintf(stderr, "bow: --editor-shot requires initialized editor & editor.metallib\n");
        return 2;
    }
    const char *tname = _editorShotTarget.UTF8String;
    EdShotTarget tgt = ed_core_parse_shot_target(tname);
    BOOL isConsole = (strcmp(tname, "console") == 0);
    BOOL isMaterials = (strcmp(tname, "materials") == 0);
    BOOL isQuestGraph = (strcmp(tname, "quest_graph") == 0);
    if (tgt == ED_SHOT_NONE && !isConsole && !isMaterials && !isQuestGraph) {
        fprintf(stderr, "bow: unknown --editor-shot target '%s'\n", tname);
        return 2;
    }

    const float dpr = _shotDpr > 0.0f ? _shotDpr : 1.0f;
    const float wPt = _shotWPt > 0u ? (float)_shotWPt : ((float)_drawW / dpr);
    const float hPt = _shotHPt > 0u ? (float)_shotHPt : ((float)_drawH / dpr);
    if (fabsf(dpr - _edLastDpr) > 0.01f) {
        ed_core_rebuild_atlas(dpr);
        _edLastDpr = dpr;
    }

    /* Seed _edLastFrame once so ed_core camera & world state are populated cleanly. */
    {
        BowInput seedIn = { 1.0f / 60.0f, 0.0f, 0.0f, 0.0f, 0u, _renderW, _renderH, 0u };
        (void)[self stepWorldForSlot:0u input:&seedIn];
    }

    if (isConsole) {
        ed_core_apply_shot_target(ED_SHOT_WORLD);
        EdConsole *con = ed_core_console();
        ed_console_set_open(con, true);
        if (con) {
            con->open_t = 1.0f;
        }
    } else if (isMaterials) {
        ed_core_apply_shot_target(ED_SHOT_VFX);
        ed_ws_vfx_open_materials();
    } else if (isQuestGraph) {
        ed_core_apply_shot_target(ED_SHOT_STORY);
        ed_ws_story_open_graph();
    } else {
        ed_core_apply_shot_target(tgt);
    }

    /* 4 warmup frames + 1 final capture frame into BGRA8Unorm_sRGB _offTex. */
    const float dt = 1.0f / 60.0f;
    const uint32_t totalFrames = 5u;
    for (uint32_t i = 0u; i < totalFrames; i++) {
        @autoreleasepool {
            double t0 = CACurrentMediaTime();
            EdInput edIn;
            memset(&edIn, 0, sizeof(edIn));
            if (tgt == ED_SHOT_WORLD_BRUSH) {
                edIn.mx = wPt * 0.50f;
                edIn.my = hPt * 0.56f;
            }
            _edBridge.world_handle = _world;
            _edBridge.frame_idx = _edFrameCounter++;
            _edBridge.frame = &_edLastFrame;
            _edBridge.stats = &_lastStats;
            _edBridge.profiler = &_edProfSnap;
            [self syncEdBridgeSnapshot];
            ed_core_tick(&_edBridge, &edIn, wPt, hPt, dpr, _drawW, _drawH, _renderW, _renderH, dt, (double)i * (double)dt);
            if (isConsole) {
                EdConsole *con = ed_core_console();
                if (con) {
                    con->open = true;
                    con->open_t = 1.0f;
                    if (i == 3u) (void)ed_console_exec(con, "stats");
                }
            }
            [self syncEditorTerrainIfDirty];
            uint32_t slot = i % 3u;
            BowInput in = { dt, 0.0f, 0.0f, 0.0f, 0u, _renderW, _renderH, 0u };
            ed_core_filter_game_input(&in);
            (void)[self stepWorldForSlot:slot input:&in];
            (void)[self renderHeadlessSlot:slot];
            [self pushEditorProfilerWithCpuMs:(float)((CACurrentMediaTime() - t0) * 1000.0)];
        }
    }

    NSString *outPath = nil;
    if (_shotOutPath.length) {
        if ([_shotOutPath.lowercaseString hasSuffix:@".png"]) {
            outPath = _shotOutPath;
        } else {
            outPath = [_shotOutPath stringByAppendingPathComponent:[NSString stringWithFormat:@"%s.png", tname]];
        }
    } else if (_shotPath.length && [_shotPath.lowercaseString hasSuffix:@".png"]) {
        outPath = _shotPath;
    } else {
        outPath = [NSString stringWithFormat:@"build/editor_shots/%s.png", tname];
    }

    NSUInteger bpr = (((NSUInteger)_drawW * 4u) + 255u) & ~(NSUInteger)255u;
    uint8_t *px = (uint8_t *)malloc(bpr * (NSUInteger)_drawH);
    if (!px) return 3;
    [_offTex getBytes:px bytesPerRow:bpr fromRegion:MTLRegionMake2D(0, 0, _drawW, _drawH) mipmapLevel:0];
    if (!write_bgra_png(outPath, px, _drawW, _drawH, bpr)) {
        fprintf(stderr, "bow: failed writing editor shot PNG %s\n", outPath.UTF8String);
        free(px);
        return 4;
    }
    float meanLuma = 0.0f, darkLt10 = 0.0f;
    compute_bgra_luma_stats(px, _drawW, _drawH, bpr, &meanLuma, &darkLt10);
    free(px);

    EdAudit audit = ed_core_get_audit();
    char line[256];
    ed_core_format_audit_line(&audit, tname, meanLuma, darkLt10, line, sizeof(line));
    printf("%s\n", line);
    fflush(stdout);
    return 0;
}

- (int32_t)runHeadlessInner {
    if (_dumpPbrPath && !_shotPath && !_recordPath && !_cfg.bench && !_benchHordeCsv &&
        !_cfg.demo_orrery && !_cfg.demo_blast && !_cfg.demo_shoot && !_cfg.has_draw && _cfg.frames == 0u) {
        return 0;
    }
    if (![self makeTargetsForDrawW:_drawW height:_drawH]) return 2;
    if (_editorShotTarget) {
        return [self runEditorShot];
    }
    if (_recordPath) {
        return [self runRecord];
    }
    if (_benchHordeCsv) {
        return [self runBenchHorde];
    }
    if (_cfg.bench) {
        uint32_t frames = _cfg.frames ? _cfg.frames : 120u;
        uint32_t warmup = frames > 30u ? 15u : frames / 4u;
        float *samples = malloc(sizeof(float) * (size_t)frames);
        if (!samples) return 3;
        uint32_t ns = 0;
        for (uint32_t i = 0; i < frames; i++) {
            float ms = 0.0f;
            @autoreleasepool { ms = [self stepHeadless:i walk:YES]; }
            if (i >= warmup) samples[ns++] = ms;
        }
        qsort(samples, ns, sizeof(float), cmp_float);
        float p50 = ns ? samples[(ns * 50u) / 100u] : 0.0f;
        float p95 = ns ? samples[MIN((ns * 95u) / 100u, ns - 1u)] : 0.0f;
        float p99 = ns ? samples[MIN((ns * 99u) / 100u, ns - 1u)] : 0.0f;
        float fps = p50 > 0.0f ? 1000.0f / p50 : 0.0f;
        printf("bench res=%ux%u frames=%u warmup=%u gpu_ms p50=%.3f p95=%.3f p99=%.3f fps=%.1f props=%u (pine=%u autumn=%u boulder=%u arch=%u stone=%u target=%u) grass=%u vfx=%u q=%.3f lod_bias=%.3f digest=%016llx\n",
               _drawW, _drawH, frames, warmup, p50, p95, p99, fps,
               _totalProps, _propInstCount[0], _propInstCount[1], _propInstCount[2],
               _propInstCount[3], _propInstCount[4], _propInstCount[5],
               _grassCount, _vfx ? 1u : 0u, _vfxBudgetQ, _hordeLodBias,
               (unsigned long long)bow_v3_digest(_world));
        fflush(stdout);
        free(samples);
        return 0;
    }
    if (_cfg.demo_orrery) {
        if (!_cfg.has_cam && !_cfg.has_cam3) {
            const float px = 0.0f, pz = 12.0f;
            float ey = bow_terrain_height(px, pz) + 1.72f;
            float dx = VFX_ORRERY_CX - px, dz = VFX_ORRERY_CZ - pz;
            float horiz = sqrtf(dx * dx + dz * dz);
            float yaw = atan2f(dx, -dz);
            float pitch = atan2f(VFX_ORRERY_CY - ey, horiz);
            (void)bow_v3_set_pose(_world, px, pz, yaw, pitch);
        }
        uint32_t fi = 0u;
        BowFrame *fr = NULL;
        for (uint32_t i = 0; i < 40u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        (void)bow_v3_trigger_orrery_hit(_world, 1u);
        for (uint32_t i = 0; i < 24u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        if (fr) {
            printf("demo_orrery tier=%u shock_r=%.2f shock_str=%.2f alive=%u kills=%u score=%u\n",
                   fr->orrery_tier, fr->shock_r, fr->shock_str, fr->horde_alive, fr->kills, fr->score);
            fflush(stdout);
        }
        return _shotPath ? [self writeShot] : 0;
    }
    if (_cfg.demo_blast) {
        if (!_cfg.has_cam && !_cfg.has_cam3) {
            const float px = 0.0f, pz = 26.0f;
            const float tx = 0.0f, tz = -10.0f;
            float ey = bow_terrain_height(px, pz) + 1.72f;
            float ty = bow_terrain_height(tx, tz) + 0.8f;
            float dx = tx - px, dz = tz - pz;
            float horiz = sqrtf(dx * dx + dz * dz);
            float tof = horiz / 64.0f;
            float drop = 0.5f * 14.5f * tof * tof;
            float yaw = atan2f(dx, -dz);
            float pitch = atan2f((ty + drop) - ey, horiz);
            (void)bow_v3_set_pose(_world, px, pz, yaw, pitch);
        }
        uint32_t fi = 0u;
        BowFrame *fr = NULL;
        for (uint32_t i = 0; i < 45u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        (void)bow_v3_set_arrow_kind(_world, 1u); // Solar arrow (2)
        for (uint32_t i = 0; i < 80u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:BTN_DRAW lookDx:0.0f outFrame:&fr]; }
        }
        uint32_t prevKills = fr ? fr->kills : 0u;
        @autoreleasepool { (void)[self stepAndRenderHeadless:fi++ buttons:0u lookDx:0.0f outFrame:&fr]; }
        for (uint32_t i = 0; i < 90u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
            if (fr && (fr->event_count > 0u || fr->kills > prevKills || fr->hit_timer > 0.01f)) { fi++; break; }
        }
        for (uint32_t i = 0; i < 15u; i++, fi++) {
            @autoreleasepool { (void)[self stepAndRenderHeadless:fi buttons:0u lookDx:0.0f outFrame:&fr]; }
        }
        if (fr) {
            printf("demo_blast arrow=%u alive=%u kills=%u combo=%u score=%u hit_kind=%u\n",
                   fr->arrow_kind, fr->horde_alive, fr->kills, fr->combo, fr->score, fr->hit_kind);
            fflush(stdout);
        }
        return _shotPath ? [self writeShot] : 0;
    }
    if (_cfg.demo_shoot) {
        float px = _cfg.has_cam ? _cfg.cam_x : 6.4f;
        float pz = _cfg.has_cam ? _cfg.cam_z : 18.2f;
        // Shot 1: fired from slightly left into the crimson ring so its shaft reads in 3/4 profile.
        [self aimAtTarget0FromX:px - 2.6f z:pz - 1.0f yawOffset:-0.042f withDrop:YES];
        for (uint32_t i = 0; i < 78u; i++) (void)[self stepSimOnly:BTN_DRAW slot:0u];
        for (uint32_t i = 0; i < 48u; i++) (void)[self stepSimOnly:0u slot:0u];
        // Shot 2: dead-center bullseye, capture ~0.11 s after impact (burst + hitmarker + nocked bow).
        [self aimAtTarget0FromX:px z:pz yawOffset:0.0f withDrop:YES];
        for (uint32_t i = 0; i < 82u; i++) (void)[self stepSimOnly:BTN_DRAW slot:0u];
        BowFrame *fr = [self stepSimOnly:0u slot:0u];
        for (uint32_t i = 0; i < 60u; i++) {
            fr = [self stepSimOnly:0u slot:0u];
            if (fr->event_count > 0u) break;
        }
        for (uint32_t i = 0; i < 14u; i++) fr = [self stepSimOnly:0u slot:0u];
        printf("demo_shoot score=%u last_hit=%u arrows=%u hit_timer=%.3f hit_kind=%u reload=%.2f\n",
               fr->score, fr->last_hit, fr->arrow_count, fr->hit_timer, fr->hit_kind, fr->reload);
        fflush(stdout);
        (void)[self renderHeadlessSlot:0u];
        return _shotPath ? [self writeShot] : 0;
    }
    if (_cfg.has_draw) {
        if (!_cfg.has_cam && !_cfg.has_cam3) [self aimAtTarget0FromX:5.8f z:19.2f yawOffset:0.0f withDrop:YES];
        BowFrame *fr = [self stepSimOnly:0u slot:0u];
        uint32_t extra = (_cfg.draw_hold >= 0.99f) ? 24u : 0u;
        for (uint32_t i = 0; i < 120u; i++) {
            if (fr->draw >= _cfg.draw_hold - 0.001f) {
                if (extra == 0u) break;
                extra--;
            }
            fr = [self stepSimOnly:BTN_DRAW slot:0u];
        }
        printf("draw_shot draw=%.3f aim=%.3f fov_deg=%.2f\n",
               fr->draw, fr->aim_blend, fr->fov_rad * (180.0f / BOW_PI));
        fflush(stdout);
        (void)[self renderHeadlessSlot:0u];
        return _shotPath ? [self writeShot] : 0;
    }
    uint32_t frames = _cfg.frames ? _cfg.frames : 8u;
    if (_scriptActive) {
        const float dt = 1.0f / 60.0f;
        for (uint32_t i = 0; i < frames; i++) {
            @autoreleasepool {
                uint32_t btns = [self applyScriptAtTime:(double)i * (double)dt dt:dt];
                uint32_t slot = i % 3u;
                BowInput in = { dt, 0.0f, 0.0f, 0.0f, btns, _renderW, _renderH, 0u };
                (void)[self stepWorldForSlot:slot input:&in];
                (void)[self renderHeadlessSlot:slot];
            }
        }
    } else {
        for (uint32_t i = 0; i < frames; i++) {
            @autoreleasepool { (void)[self stepHeadless:i walk:NO]; }
        }
    }
    return _shotPath ? [self writeShot] : 0;
}

- (int32_t)runHeadless {
    int32_t rc = [self runHeadlessInner];
    [self shutdown];
    return rc;
}
@end

int32_t bow_mac_run(const BowConfig *cfg) {
    if (!cfg) return 1;
    @autoreleasepool {
        if (cfg->dump_wav_path && cfg->dump_wav_path[0]) {
            BowAudioMix mix = audio_mix_default();
            bool ok = audio_render_offline_wav(cfg->dump_wav_path, &mix, 60u, 60u * 20u,
                                               cfg->seed, dump_wav_step_cb, NULL);
            if (!ok) {
                fprintf(stderr, "bow: --dump-wav failed writing %s\n", cfg->dump_wav_path);
                return 1;
            }
            printf("dump_wav %s 48000Hz stereo 20.0s\n", cfg->dump_wav_path);
            fflush(stdout);
            BOOL onlyWav = !cfg->bench && !cfg->demo_orrery && !cfg->demo_blast &&
                           !(cfg->shot_path && cfg->shot_path[0]) &&
                           !(cfg->record_path && cfg->record_path[0]) &&
                           !(cfg->bench_horde_csv && cfg->bench_horde_csv[0]) &&
                           !(cfg->dump_pbr_path && cfg->dump_pbr_path[0]);
            if (onlyWav) return 0;
        }
        {
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:@"build/shaders.manifest.json"]) {
                NSString *resDir = [[NSBundle mainBundle] resourcePath];
                if (resDir.length && [fm fileExistsAtPath:[resDir stringByAppendingPathComponent:@"build/shaders.manifest.json"]]) {
                    (void)chdir(resDir.fileSystemRepresentation);
                }
            }
        }
        BowRunner *r = [[BowRunner alloc] initWithConfig:cfg];
        if (![r setup]) { fprintf(stderr, "bow: setup failed\n"); return 1; }
        BOOL headless = (cfg->headless || cfg->bench || cfg->demo_orrery || cfg->demo_blast ||
                         (cfg->bench_horde_csv && cfg->bench_horde_csv[0]) ||
                         (cfg->dump_pbr_path && cfg->dump_pbr_path[0]) ||
                         (cfg->dump_wav_path && cfg->dump_wav_path[0]) ||
                         (cfg->record_path && cfg->record_path[0]) ||
                         (cfg->editor_shot && cfg->editor_shot[0])) ? YES : NO;
        return headless ? [r runHeadless] : [r runWindowed];
    }
}
