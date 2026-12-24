#ifndef BOW_PROP_LOADER_H
#define BOW_PROP_LOADER_H

/*
 * SUNSTRING (bow v6) — Sculpted `.pjson` Hero Prop Loader & Glow Remapper
 *
 * Loads the 3 sculpted hero props from `assets/props/`:
 *   - HERO_PROP_LEYLINE_SHRINE  : leyline_shrine.pjson
 *   - HERO_PROP_LORE_MONOLITH   : lore_monolith.pjson
 *   - HERO_PROP_RESONANCE_PYLON : resonance_pylon.pjson
 *
 * into a shared `WorldVertV5` (48 B, align 4) Metal VB and `uint32_t` IB
 * (slice-local indices; always pass `baseVertex:slice.baseVertex` and
 * `indexBufferOffset:slice.indexOffset * sizeof(uint32_t)`).
 *
 * If any `.pjson` is absent or malformed, a clean sculpted-silhouette
 * procedural fallback mesh is generated automatically (`fromFile[k] == false`).
 *
 * MANDATORY ART DIRECTION (ZERO BLUE/CYAN CRYSTALS):
 *   Every `.pjson` `mat_id == 3` glow/crystal vertex has its source RGB
 *   discarded (only its scalar luminance & emissive weight are kept in
 *   `uv_scale`) and is cleanly remapped:
 *     - Corrupted (purify_t = 0): smoldering blood-crimson / molten magma-ember
 *     - Purified  (purify_t = 1): radiant warm sunlight-gold
 *     - Transition (0..1)       : blazing molten amber-gold (never cool/cyan!)
 *   Both pre-baked `corrupted[k]` / `purified[k]` slices (for direct use with
 *   existing `bow.metal` `prop_vs`/`prop_fs`), live `hero_prop_remap_glow()`
 *   on `slices[k]`, AND per-instance `HeroPropGlow` / `HeroPropInstance`
 *   uniforms (for shader-side render-time remapping) are provided.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "world_meshes_v5.h"

#ifdef __OBJC__
#import <Metal/Metal.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef WorldVertV5 HeroPropVert; /* 48 B, align 4 — exact WorldVertV5 match */

enum {
    HERO_PROP_LEYLINE_SHRINE  = 0u,
    HERO_PROP_LORE_MONOLITH   = 1u,
    HERO_PROP_RESONANCE_PYLON = 2u,
    HERO_PROP_COUNT           = 3u,
};

/* Extra bits in WorldVertV5.meta flags byte (bits 24..31); bits 0..3 are WV5_FLAG_*. */
enum {
    HERO_PROP_FLAG_GLOW  = 1u << 4, /* original .pjson mat_id == 3 (crystal/rune) */
    HERO_PROP_PART_SHIFT = 5u,      /* 2-bit part_id (0=base, 1=ring, 2=core) */
    HERO_PROP_PART_MASK  = 0x3u,
};

/* 32 B, align 4, zero 3-lane vectors — render-time glow uniform for mat_id == 3. */
typedef struct HeroPropGlow {
    float albedo_srgb[4];   /* rgb = remapped sRGB tint, a = purify_t [0..1] */
    float emissive_hdr[4];  /* rgb = linear HDR emissive, a = pulse multiplier */
} HeroPropGlow;

/* 64 B, align 4, zero 3-lane vectors — per-instance draw record for v6 shaders. */
typedef struct HeroPropInstance {
    float        px, py, pz, scale;     /*  0..15 */
    float        yaw, purify_t, spin, bob; /* 16..31 */
    HeroPropGlow glow;                  /* 32..63 */
} HeroPropInstance;

#if defined(__cplusplus) || (defined(__STDC_VERSION__) && __STDC_VERSION__ >= 202311L)
static_assert(sizeof(HeroPropVert) == 48 && alignof(HeroPropVert) == 4, "HeroPropVert 48B");
static_assert(sizeof(HeroPropGlow) == 32 && alignof(HeroPropGlow) == 4, "HeroPropGlow 32B");
static_assert(sizeof(HeroPropInstance) == 64 && alignof(HeroPropInstance) == 4, "HeroPropInstance 64B");
#else
_Static_assert(sizeof(HeroPropVert) == 48 && _Alignof(HeroPropVert) == 4, "HeroPropVert 48B");
_Static_assert(sizeof(HeroPropGlow) == 32 && _Alignof(HeroPropGlow) == 4, "HeroPropGlow 32B");
_Static_assert(sizeof(HeroPropInstance) == 64 && _Alignof(HeroPropInstance) == 4, "HeroPropInstance 64B");
#endif

/*
 * Evaluates the art-directed mat_id == 3 glow color for `purify_t` in [0, 1]
 * and `pulse_phase` (radians). Strictly enforces R >= G > B (zero blue/cyan).
 */
void hero_prop_eval_glow(float purify_t, float pulse_phase, HeroPropGlow *out);

/* Packs a remapped sRGB RGBA8 vertex tint for a mat_id == 3 vertex (weight in [0,1]). */
uint32_t hero_prop_glow_rgba8(float purify_t, float weight, float ao);

/* Builds a HeroPropInstance with its render-time HeroPropGlow populated. */
HeroPropInstance hero_prop_make_instance(float x, float y, float z,
                                         float scale, float yaw,
                                         float purify_t, float time_s);

#ifdef __OBJC__

/* Owns vb and ib under ARC (__strong). Zero-initialize before hero_props_load(). */
typedef struct HeroPropBank {
    __strong id<MTLBuffer> vb; /* WorldVertV5[totalVertices], Shared */
    __strong id<MTLBuffer> ib; /* uint32_t[totalIndices], MTLIndexTypeUInt32 */
    WorldMeshSliceV5       slices[HERO_PROP_COUNT];    /* mutable-glow primary slice (starts corrupted) */
    WorldMeshSliceV5       corrupted[HERO_PROP_COUNT]; /* pre-baked blood-crimson/ember glow */
    WorldMeshSliceV5       purified[HERO_PROP_COUNT];  /* pre-baked radiant sunlight-gold glow */
    float                  boundsMin[HERO_PROP_COUNT][4]; /* xyz + 0 */
    float                  boundsMax[HERO_PROP_COUNT][4]; /* xyz + 0 */
    uint32_t               glowVertCount[HERO_PROP_COUNT];
    bool                   fromFile[HERO_PROP_COUNT];
    uint32_t               totalVertices;
    uint32_t               totalIndices;
    uint32_t               totalBytes;
} HeroPropBank;

/*
 * Loads all 3 hero props from `props_dir_or_null` (or standard search paths:
 * assets/props, bow/assets/props, executable-relative), falling back to
 * procedural meshes for any missing/invalid `.pjson`. Returns false only if
 * `dev == nil`, `out == NULL`, or Metal buffer allocation fails.
 */
bool hero_props_load(id<MTLDevice> dev, const char *props_dir_or_null, HeroPropBank *out);

/*
 * Remaps all `mat_id == 3` (`HERO_PROP_FLAG_GLOW`) vertices in `bank->slices[kind]`
 * in place at render time for `purify_t` in [0, 1] and `intensity` (default 1.0).
 * (For multiple instances with different `purify_t` in the same frame, prefer
 * `corrupted[kind]` / `purified[kind]` or `HeroPropInstance.glow` in the shader.)
 */
void hero_prop_remap_glow(HeroPropBank *bank, uint32_t kind, float purify_t, float intensity);

/* Returns `purified[kind]` when `purify_t >= 0.5f`, else `corrupted[kind]`. */
WorldMeshSliceV5 hero_prop_slice_for_purity(const HeroPropBank *bank, uint32_t kind, float purify_t);

/* Encodes an indexed instanced draw for a slice using its slice-local baseVertex. */
void hero_props_encode_slice(id<MTLRenderCommandEncoder> enc,
                             const HeroPropBank *bank,
                             WorldMeshSliceV5 slice,
                             uint32_t vbIndex,
                             uint32_t instanceCount,
                             uint32_t baseInstance);

/* Releases vb/ib and zeroes metadata. Safe on NULL or empty bank. */
void hero_props_release(HeroPropBank *bank);

#endif /* __OBJC__ */

#ifdef __cplusplus
} /* extern "C" */
#endif

#endif /* BOW_PROP_LOADER_H */