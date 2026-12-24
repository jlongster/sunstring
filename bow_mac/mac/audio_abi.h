#ifndef BOW_AUDIO_ABI_H
#define BOW_AUDIO_ABI_H

/*
 * SUNSTRING (bow v6 / Wave 7) — Frozen Procedural Audio Shared ABI
 * Dual-compilable: C23 (and C11/ObjC/C++) + MSL 3.2.
 *
 * Contract rules (NON-NEGOTIABLE):
 *   1. Compiles cleanly with zero warnings under BOTH:
 *        clang -std=c23 -Wall -Wextra -Werror -fsyntax-only
 *        xcrun metal -std=metal3.2 -Wall -Wextra -Werror -x metal -fsyntax-only
 *   2. ZERO 3-lane vectors (no float3/uint3/packed_*3, no [3] arrays).
 *   3. Only 32-bit scalars (float, uint32_t): every struct has alignof == 4,
 *      sizeof % 16 == 0, zero padding holes, matching Blood 0.0.21
 *      `@repr(C, nopad) @derive(Copy)` in bow_core/src/hud_abi.blood.
 *   4. Real-time safe transport: 120 Hz sim -> 48 kHz pure-C23 audio_dsp.c
 *      (zero ObjC/ARC/malloc/locks/syscalls on the render thread).
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef uint32_t aud_u32;
typedef int32_t  aud_i32;
#define AUDIO_INLINE         inline
#define AUDIO_SA(cond, msg)  static_assert((cond), msg)
#define AUDIO_ALIGNOF(T)     alignof(T)
#define AUDIO_OFFSETOF(T, m) __builtin_offsetof(T, m)
#else
#include <stddef.h>
#include <stdint.h>
typedef uint32_t aud_u32;
typedef int32_t  aud_i32;
#if defined(__clang__) || defined(__GNUC__)
#define AUDIO_INLINE         static inline __attribute__((unused))
#else
#define AUDIO_INLINE         static inline
#endif
#if defined(__cplusplus) || (defined(__STDC_VERSION__) && __STDC_VERSION__ >= 202311L)
#define AUDIO_SA(cond, msg)  static_assert((cond), msg)
#define AUDIO_ALIGNOF(T)     alignof(T)
#else
#define AUDIO_SA(cond, msg)  _Static_assert((cond), msg)
#define AUDIO_ALIGNOF(T)     _Alignof(T)
#endif
#define AUDIO_OFFSETOF(T, m) offsetof(T, m)
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

/* ============================================================================
 * 1. Version & Transport Capacities
 * ============================================================================ */

#define BOW_AUDIO_ABI_VERSION    1u
#define BOW_AUDIO_SAMPLE_RATE    48000u
#define BOW_AUDIO_MAX_VOICES     64u
#define BOW_MAX_AUDIO_EVENTS     64u    /* per-frame sim queue */
#define BOW_AUDIO_HERO_BASE      48u    /* [48..64) reserved for HERO cues */
#define BOW_AUDIO_RING_CAP       1024u  /* lock-free SPSC ring (1024 x 32 B) */

/* ============================================================================
 * 2. SFX Cue IDs (0..47, dense, D tonal center; matches SYNTHESIS.md §8)
 * ============================================================================ */

#define SFX_NONE                 0u

/* 1..9: Bow & Movement Foley */
#define SFX_BOW_LOOSE            1u
#define SFX_PERFECT_GLINT        2u
#define SFX_BOW_CANCEL           3u
#define SFX_ARROW_SWAP           4u
#define SFX_DASH                 5u
#define SFX_BLINK                6u
#define SFX_JUMP_PAD             7u
#define SFX_MANTLE               8u
#define SFX_FOOTSTEP             9u  /* param = AUDIO_SURF_* (0..4) */

/* 10..19: Six Arrow Affinities & Elemental Combos */
#define SFX_ARROW_STARLIGHT      10u
#define SFX_ARROW_SOLAR          11u
#define SFX_ARROW_VORTEX         12u
#define SFX_ARROW_GALE           13u
#define SFX_ARROW_STORM          14u
#define SFX_ARROW_RIME           15u
#define SFX_SUPERNOVA            16u
#define SFX_SOLAR_COLLAPSE       17u
#define SFX_COMBO_GEN            18u
#define SFX_WATER_SHOCK          19u

/* 20..29: Impacts & Combat Feedback */
#define SFX_HIT_WOOD             20u
#define SFX_HIT_STONE            21u
#define SFX_HIT_DIRT             22u
#define SFX_HIT_WATER            23u
#define SFX_KILL_CHIME           24u
#define SFX_CRIT_PING            25u
#define SFX_HORDE_SHATTER        26u /* param = coalesced kill count N */
#define SFX_ORB_PICKUP           27u
#define SFX_PLAYER_HIT           28u
#define SFX_IMMUNE               29u

/* 30..37: Creatures & 2-Faction Army */
#define SFX_WOLF                 30u
#define SFX_WENDIGO              31u
#define SFX_WYVERN               32u
#define SFX_BEETLE_POP           33u
#define SFX_BEHEMOTH_ROAR        34u
#define SFX_BEHEMOTH_STEP        35u
#define SFX_TELEGRAPH            36u
#define SFX_DAWN_HORN            37u /* allied Dawn Sentinel / Stag rally */

/* 38..39: UI */
#define SFX_UI_HOVER             38u
#define SFX_UI_CLICK             39u

/* 40..47: World, Shrines & Finale */
#define SFX_LANTERN              40u
#define SFX_SHRINE_NODE          41u
#define SFX_SHRINE_PURIFY        42u
#define SFX_RELIC                43u
#define SFX_ORRERY_HIT           44u
#define SFX_SUNSTRING_SNAP       45u
#define SFX_WIND_CALL            46u
#define SFX_BOSS_PHASE           47u

#define SFX_COUNT                48u

/* ============================================================================
 * 3. Buses, Priorities, Surfaces & Bitfield Layouts
 * ============================================================================ */

#define AUDIO_BUS_FOLEY          0u
#define AUDIO_BUS_SFX            1u
#define AUDIO_BUS_FEEDBACK       2u
#define AUDIO_BUS_CREATURES      3u
#define AUDIO_BUS_AMBIENCE       4u
#define AUDIO_BUS_MUSIC          5u
#define AUDIO_BUS_COUNT          6u

#define AUDIO_PRIO_LOW           0u
#define AUDIO_PRIO_NORMAL        1u
#define AUDIO_PRIO_HIGH          2u
#define AUDIO_PRIO_HERO          3u

/* SFX_FOOTSTEP surface tag (passed in BowAudioEvent.param) */
#define AUDIO_SURF_WATER         0u
#define AUDIO_SURF_STONE         1u
#define AUDIO_SURF_TIMBER        2u
#define AUDIO_SURF_DIRT          3u
#define AUDIO_SURF_GRASS         4u
#define AUDIO_SURF_COUNT         5u

/* BowAudioEvent.meta: bus:4 | prio:4 | flags:8 | voice_key:16 */
#define BOW_AE_BUS_SHIFT         0u
#define BOW_AE_BUS_MASK          0xFu
#define BOW_AE_PRIO_SHIFT        4u
#define BOW_AE_PRIO_MASK         0xFu
#define BOW_AE_FLAGS_SHIFT       8u
#define BOW_AE_FLAGS_MASK        0xFFu
#define BOW_AE_KEY_SHIFT         16u
#define BOW_AE_KEY_MASK          0xFFFFu

#define BOW_AE_FLAG_2D           (1u << 0u) /* bypass 3D attenuation/pan */
#define BOW_AE_FLAG_DRY          (1u << 1u) /* bypass FDN canyon reverb */
#define BOW_AE_FLAG_BYPASS_FOCUS (1u << 2u) /* stay dry during Focus-Time LPF */
#define BOW_AE_FLAG_VACUUM_DIP   (1u << 3u) /* trigger 42-55 ms -18 dB bed dip */

/* BowAudioFrame.state_bits:
 *   bits  0..3 : mood_idx    (0..4, BOW_MOOD_*)
 *   bits  4..7 : orrery_tier (0..3)
 *   bits  8..11: shrines_lit (0..4 count)
 *   bit  12    : in_water    (0 or 1)
 *   bits 13..15: arrow_kind  (0..5)
 *   bits 16..19: mode        (0..5, BowGameMode)
 *   bits 20..23: boss_phase  (0..7, BOSS_PHASE_*)
 *   bits 24..31: flags       (BOW_AF_FLAG_*) */
#define BOW_AF_MOOD_SHIFT        0u
#define BOW_AF_MOOD_MASK         0xFu
#define BOW_AF_ORRERY_SHIFT      4u
#define BOW_AF_ORRERY_MASK       0xFu
#define BOW_AF_SHRINES_SHIFT     8u
#define BOW_AF_SHRINES_MASK      0xFu
#define BOW_AF_IN_WATER_SHIFT    12u
#define BOW_AF_IN_WATER_MASK     0x1u
#define BOW_AF_IN_WATER_BIT      (1u << 12u)
#define BOW_AF_ARROW_SHIFT       13u
#define BOW_AF_ARROW_MASK        0x7u
#define BOW_AF_MODE_SHIFT        16u
#define BOW_AF_MODE_MASK         0xFu
#define BOW_AF_BOSS_SHIFT        20u
#define BOW_AF_BOSS_MASK         0xFu

#define BOW_AF_FLAG_GOD          (1u << 24u)
#define BOW_AF_FLAG_PERFECT_DRAW (1u << 25u)
#define BOW_AF_FLAG_ON_PLATFORM  (1u << 26u)
#define BOW_AF_FLAG_MUTE         (1u << 27u)

/* ============================================================================
 * 4. ABI Structs (alignof == 4, sizeof % 16 == 0, zero 3-lane vectors)
 * ============================================================================ */

/* 32 B (8 x 4 B), BOW_MAX_AUDIO_EVENTS = 64 */
typedef struct BowAudioEvent {
    float   px, py, pz, gain;    /*  0..15: world pos (ignored if 2D), linear gain */
    float   pitch, param;        /* 16..23: pitch ratio (1.0=unity), cue-specific param */
    aud_u32 cue_id, meta;        /* 24..31: SFX_* (0..47), bus:4|prio:4|flags:8|voice_key:16 */
} BowAudioEvent;

/* 64 B (16 x 4 B): triple-buffered continuous audio parameters (120 Hz -> 48 kHz).
 * Compact integer states (mood_idx, orrery_tier, shrines_lit, in_water, arrow_kind,
 * mode, boss_phase, flags) are packed into state_bits so all 13 continuous floats
 * and both full 32-bit faction counts fit in exactly 64 B (1 cache line). */
typedef struct BowAudioFrame {
    float   listener_x, listener_y, listener_z, listener_yaw; /*  0..15 */
    float   draw, speed, altitude, combat_intensity;          /* 16..31 */
    float   mood_blend, orrery_dist, focus_time, wind_gust;   /* 32..47 */
    float   trailer_intensity;                                /* 48..51 */
    aud_u32 horde_alive;                                      /* 52..55 */
    aud_u32 ally_alive;                                       /* 56..59 */
    aud_u32 state_bits;                                       /* 60..63 */
} BowAudioFrame;

/* ============================================================================
 * 5. Inline Pack / Unpack Helpers
 * ============================================================================ */

AUDIO_INLINE aud_u32 bow_audio_pack_event_meta(aud_u32 bus, aud_u32 prio,
                                               aud_u32 flags, aud_u32 voice_key) {
    return ((bus       & BOW_AE_BUS_MASK)   << BOW_AE_BUS_SHIFT)
         | ((prio      & BOW_AE_PRIO_MASK)  << BOW_AE_PRIO_SHIFT)
         | ((flags     & BOW_AE_FLAGS_MASK) << BOW_AE_FLAGS_SHIFT)
         | ((voice_key & BOW_AE_KEY_MASK)   << BOW_AE_KEY_SHIFT);
}

AUDIO_INLINE aud_u32 bow_audio_pack_state(aud_u32 mood_idx, aud_u32 orrery_tier,
                                          aud_u32 shrines_lit, aud_u32 in_water,
                                          aud_u32 arrow_kind, aud_u32 mode,
                                          aud_u32 boss_phase, aud_u32 flags_hi) {
    return ((mood_idx    & BOW_AF_MOOD_MASK)     << BOW_AF_MOOD_SHIFT)
         | ((orrery_tier & BOW_AF_ORRERY_MASK)   << BOW_AF_ORRERY_SHIFT)
         | ((shrines_lit & BOW_AF_SHRINES_MASK)  << BOW_AF_SHRINES_SHIFT)
         | ((in_water    & BOW_AF_IN_WATER_MASK) << BOW_AF_IN_WATER_SHIFT)
         | ((arrow_kind  & BOW_AF_ARROW_MASK)    << BOW_AF_ARROW_SHIFT)
         | ((mode        & BOW_AF_MODE_MASK)     << BOW_AF_MODE_SHIFT)
         | ((boss_phase  & BOW_AF_BOSS_MASK)     << BOW_AF_BOSS_SHIFT)
         | (flags_hi & 0xFF000000u);
}

AUDIO_INLINE aud_u32 bow_audio_mood_idx(aud_u32 s)    { return (s >> BOW_AF_MOOD_SHIFT)     & BOW_AF_MOOD_MASK; }
AUDIO_INLINE aud_u32 bow_audio_orrery_tier(aud_u32 s) { return (s >> BOW_AF_ORRERY_SHIFT)   & BOW_AF_ORRERY_MASK; }
AUDIO_INLINE aud_u32 bow_audio_shrines_lit(aud_u32 s) { return (s >> BOW_AF_SHRINES_SHIFT)  & BOW_AF_SHRINES_MASK; }
AUDIO_INLINE aud_u32 bow_audio_in_water(aud_u32 s)    { return (s >> BOW_AF_IN_WATER_SHIFT) & BOW_AF_IN_WATER_MASK; }
AUDIO_INLINE aud_u32 bow_audio_arrow_kind(aud_u32 s)  { return (s >> BOW_AF_ARROW_SHIFT)    & BOW_AF_ARROW_MASK; }
AUDIO_INLINE aud_u32 bow_audio_mode(aud_u32 s)        { return (s >> BOW_AF_MODE_SHIFT)     & BOW_AF_MODE_MASK; }
AUDIO_INLINE aud_u32 bow_audio_boss_phase(aud_u32 s)  { return (s >> BOW_AF_BOSS_SHIFT)     & BOW_AF_BOSS_MASK; }

/* ============================================================================
 * 6. Compile-Time Layout Assertions (sizeof, alignof == 4, % 16, offsetof)
 * ============================================================================ */

AUDIO_SA(SFX_NONE == 0u && SFX_BOSS_PHASE == 47u && SFX_COUNT == 48u, "SFX ID range 0..47");

AUDIO_SA(sizeof(BowAudioEvent) == 32 && (sizeof(BowAudioEvent) % 16) == 0 &&
         AUDIO_ALIGNOF(BowAudioEvent) == 4, "BowAudioEvent size/align");
AUDIO_SA(sizeof(BowAudioFrame) == 64 && (sizeof(BowAudioFrame) % 16) == 0 &&
         AUDIO_ALIGNOF(BowAudioFrame) == 4, "BowAudioFrame size/align");

AUDIO_SA(AUDIO_OFFSETOF(BowAudioEvent, gain) == 12 &&
         AUDIO_OFFSETOF(BowAudioEvent, pitch) == 16 &&
         AUDIO_OFFSETOF(BowAudioEvent, param) == 20 &&
         AUDIO_OFFSETOF(BowAudioEvent, cue_id) == 24 &&
         AUDIO_OFFSETOF(BowAudioEvent, meta) == 28, "BowAudioEvent offsets");

AUDIO_SA(AUDIO_OFFSETOF(BowAudioFrame, listener_yaw) == 12 &&
         AUDIO_OFFSETOF(BowAudioFrame, draw) == 16 &&
         AUDIO_OFFSETOF(BowAudioFrame, combat_intensity) == 28 &&
         AUDIO_OFFSETOF(BowAudioFrame, mood_blend) == 32 &&
         AUDIO_OFFSETOF(BowAudioFrame, orrery_dist) == 36 &&
         AUDIO_OFFSETOF(BowAudioFrame, focus_time) == 40 &&
         AUDIO_OFFSETOF(BowAudioFrame, wind_gust) == 44 &&
         AUDIO_OFFSETOF(BowAudioFrame, trailer_intensity) == 48 &&
         AUDIO_OFFSETOF(BowAudioFrame, horde_alive) == 52 &&
         AUDIO_OFFSETOF(BowAudioFrame, ally_alive) == 56 &&
         AUDIO_OFFSETOF(BowAudioFrame, state_bits) == 60, "BowAudioFrame offsets");

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
} /* extern "C" */
#endif

#undef AUDIO_INLINE
#undef AUDIO_SA
#undef AUDIO_ALIGNOF
#undef AUDIO_OFFSETOF

#endif /* BOW_AUDIO_ABI_H */
