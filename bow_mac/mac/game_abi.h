#ifndef BOW_GAME_ABI_H
#define BOW_GAME_ABI_H

/*
 * SUNSTRING (bow v6 / Wave 7) — Frozen Full-Game, 2-Faction Army & HUD ABI
 * Dual-compilable: C23 (and C11/ObjC/C++) + MSL 3.2.
 *
 * Contract rules (NON-NEGOTIABLE):
 *   1. Compiles cleanly with zero warnings under BOTH:
 *        clang -std=c23 -Wall -Wextra -Werror -fsyntax-only
 *        xcrun metal -std=metal3.2 -Wall -Wextra -Werror -x metal -fsyntax-only
 *   2. ZERO 3-lane vectors (no float3/uint3/packed_*3, no [3] arrays).
 *      All 3-element tuples are flattened to _0, _1, _2.
 *   3. Only 32-bit scalars (float, uint32_t) and 4/6-element scalar arrays:
 *      every struct has alignof == 4, sizeof % 16 == 0, zero padding holes,
 *      matching Blood 0.0.21 `@repr(C, nopad) @derive(Copy)` in hud_abi.blood.
 *   4. Existing BowFrame (528 B) and BowInput (32 B) in host_mac.h stay frozen.
 *   5. Art direction note (BowMood / Eclipse): NO pastel or sci-fi blue crystals!
 *      Mood 3 (Blood/Astral Eclipse) is dark velvet obsidian-crimson-violet with
 *      a blazing blood-gold corona.
 */

#ifdef __METAL_VERSION__
#include <metal_stdlib>
typedef uint32_t game_u32;
typedef int32_t  game_i32;
#define GAME_INLINE         inline
#define GAME_SA(cond, msg)  static_assert((cond), msg)
#define GAME_ALIGNOF(T)     alignof(T)
#define GAME_OFFSETOF(T, m) __builtin_offsetof(T, m)
#else
#include <stddef.h>
#include <stdint.h>
typedef uint32_t game_u32;
typedef int32_t  game_i32;
#if defined(__clang__) || defined(__GNUC__)
#define GAME_INLINE         static inline __attribute__((unused))
#else
#define GAME_INLINE         static inline
#endif
#if defined(__cplusplus) || (defined(__STDC_VERSION__) && __STDC_VERSION__ >= 202311L)
#define GAME_SA(cond, msg)  static_assert((cond), msg)
#define GAME_ALIGNOF(T)     alignof(T)
#else
#define GAME_SA(cond, msg)  _Static_assert((cond), msg)
#define GAME_ALIGNOF(T)     _Alignof(T)
#endif
#define GAME_OFFSETOF(T, m) offsetof(T, m)
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

/* ============================================================================
 * 1. Version & Capacity Constants
 * ============================================================================ */

#define BOW_GAME_ABI_VERSION     6u
#define BOW_SAVE_MAGIC           0x424F5753u /* 'BOWS' */
#define BOW_SAVE_VERSION         1u
#define BOW_INDEX_NONE           0xFFFFFFFFu

#define BOW_MAX_SHRINES          4u
#define BOW_MAX_SHRINE_NODES     16u         /* 4 shootable nodes per shrine */
#define BOW_MAX_RELICS           10u
#define BOW_MAX_ORBS             256u
#define BOW_MAX_POPUPS           32u
#define BOW_MAX_HUD_QUADS        1024u

/* ============================================================================
 * 2. BowGameMode (u32 wire tag)
 * ============================================================================ */

typedef game_u32 BowGameMode;

#define BOW_MODE_TITLE           0u
#define BOW_MODE_STORY           1u
#define BOW_MODE_SANDBOX         2u
#define BOW_MODE_PAUSED          3u
#define BOW_MODE_VICTORY         4u
#define BOW_MODE_DEFEAT          5u
#define BOW_MODE_COUNT           6u

/* ============================================================================
 * 3. Extended BowInput.buttons Bits (bits 23..31; 0..22 live in host_mac.h)
 * ============================================================================ */

#define BTN_ARROW5               (1u << 23u) /* key 5: Storm Arc */
#define BTN_ARROW6               (1u << 24u) /* key 6: Astral-Rime */
#define BTN_WIND                 (1u << 25u) /* key Q / Z: Guiding Wind */
#define BTN_PAUSE                (1u << 26u) /* key Esc: Pause toggle */
#define BTN_DASH                 (1u << 27u) /* Shift tap / Mouse4: Gale-Dash */
#define BTN_FOCUS                (1u << 28u) /* RMB: Cancel draw / Deep-Zoom */
#define BTN_BLINK                (1u << 29u) /* key E (play mode): Starstep Blink */
#define BTN_INTERACT             (1u << 30u) /* reserved confirm / interact */
#define BTN_DRAWER               (1u << 31u) /* Tab: Editor / Sandbox drawer */

/* ============================================================================
 * 4. Six Arrow Affinities & Elemental Statuses
 * ============================================================================ */

/* Collision-free 6-affinity constants (safe in any include order with horde_abi.h).
 * Note: horde_abi.h defines ARROW_KIND_PIERCE=0, ARROW_KIND_SOLAR=1,
 * ARROW_KIND_VORTEX=2, ARROW_KIND_VOLLEY=3 in an anonymous enum; we do not
 * redefine ARROW_KIND_SOLAR/ARROW_KIND_VORTEX here so both headers compose cleanly. */
#define ARROW_STARLIGHT          0u
#define ARROW_SOLAR              1u
#define ARROW_VORTEX             2u
#define ARROW_GALE               3u
#define ARROW_STORM              4u
#define ARROW_RIME               5u

#define ARROW_KIND_STARLIGHT     0u /* == ARROW_KIND_PIERCE in horde_abi.h */
#define ARROW_KIND_GALE          3u /* == ARROW_KIND_VOLLEY in horde_abi.h */
#define ARROW_KIND_STORM         4u
#define ARROW_KIND_RIME          5u
#define ARROW_KIND_COUNT_V6      6u

#define BOW_ARROW_MASK_ALL       0x3Fu

/* Packed into EnemyVis16.anim_state.rsv:7 (status_kind:3 | status_ttl:4). */
#define BOW_STATUS_NONE          0u
#define BOW_STATUS_BURN          1u
#define BOW_STATUS_SHOCK         2u
#define BOW_STATUS_RIME          3u
#define BOW_STATUS_FROZEN        4u
#define BOW_STATUS_GALE          5u
#define BOW_STATUS_COUNT         6u

/* ============================================================================
 * 5. Two-Faction Army & v6 Archetype Constants (0..4 live in horde_abi.h)
 * ============================================================================ */

#define FACTION_RIFT             0u /* corrupted Unspent */
#define FACTION_DAWN             1u /* awakened allied Dawn Sentinels & Dawn Stags */
#define FACTION_COUNT            2u

#define ARCH_DAWN_SENTINEL       5u /* FACTION_DAWN melee/shield guardian */
#define ARCH_DAWN_STAG           6u /* FACTION_DAWN swift radiant charger */
#define ARCH_RIFT_ARCHON         7u /* FACTION_RIFT elite commander */
#define HORDE_ARCH_COUNT_V6      8u
#define HORDE_TOTAL_PIVOTS_V6    64u /* HORDE_ARCH_COUNT_V6 * 8 parts */

/* ============================================================================
 * 6. Five-State Dynamic Atmosphere (BowMood) IDs
 * ============================================================================ */

#define BOW_MOOD_GOLDEN_HOUR     0u
#define BOW_MOOD_AMBER_DUSK      1u
#define BOW_MOOD_STORM_TWILIGHT  2u
/* Dark velvet obsidian-crimson-violet + blazing blood-gold corona (NO pastel/blue!). */
#define BOW_MOOD_BLOOD_ECLIPSE   3u
#define BOW_MOOD_ASTRAL_ECLIPSE  3u
#define BOW_MOOD_RADIANT_DAWN    4u
#define BOW_MOOD_COUNT           5u

/* ============================================================================
 * 7. Shrine, Node, Relic, Orb, Boss, Popup, HUD & Save Enums / Bitfields
 * ============================================================================ */

/* BowShrine.phase */
#define SHRINE_PHASE_DORMANT     0u
#define SHRINE_PHASE_DISCOVERED  1u
#define SHRINE_PHASE_PUZZLE      2u
#define SHRINE_PHASE_RITUAL      3u
#define SHRINE_PHASE_PURIFYING   4u
#define SHRINE_PHASE_LIT         5u

/* BowShrine.flags: b0=PUZ_DONE, b1=CHECKPOINT, b8..15=fail_count */
#define SHRINE_FLAG_PUZ_DONE     (1u << 0u)
#define SHRINE_FLAG_CHECKPOINT   (1u << 1u)
#define SHRINE_FAILS_SHIFT       8u
#define SHRINE_FAILS_MASK        0xFFu

/* BowShrineNode.meta: shrine_id:4 | kind:4 | state:4 | order:4 | flags:16 */
#define SNODE_KIND_MIRROR        0u
#define SNODE_KIND_CHIME         1u
#define SNODE_KIND_PYLON         2u
#define SNODE_KIND_BRAZIER       3u
#define SNODE_KIND_NAIL          4u
#define SNODE_KIND_LANTERN       5u

#define SNODE_STATE_IDLE         0u
#define SNODE_STATE_CHARGED      1u
#define SNODE_STATE_LIT          2u
#define SNODE_STATE_BROKEN       3u

#define SNODE_SHRINE_SHIFT       0u
#define SNODE_SHRINE_MASK        0xFu
#define SNODE_KIND_SHIFT         4u
#define SNODE_KIND_MASK          0xFu
#define SNODE_STATE_SHIFT        8u
#define SNODE_STATE_MASK         0xFu
#define SNODE_ORDER_SHIFT        12u
#define SNODE_ORDER_MASK         0xFu
#define SNODE_FLAGS_SHIFT        16u
#define SNODE_FLAGS_MASK         0xFFFFu

/* BowRelic.flags */
#define RELIC_FLAG_COLLECTED     (1u << 0u)
#define RELIC_FLAG_DISCOVERED    (1u << 1u)
#define RELIC_FLAG_STELE_ONLY    (1u << 2u)

/* BowOrb.meta: kind:4 | val:12 | wt:8 | ttl_q8:8 */
#define ORB_KIND_FREE            0u
#define ORB_KIND_VITALITY        1u /* healing spirit orb */
#define ORB_KIND_AETHER          2u /* focus spirit orb */
#define ORB_KIND_PRISM           3u /* dual heal + focus + score */

#define ORB_KIND_SHIFT           0u
#define ORB_KIND_MASK            0xFu
#define ORB_VAL_SHIFT            4u
#define ORB_VAL_MASK             0xFFFu
#define ORB_WT_SHIFT             16u
#define ORB_WT_MASK              0xFFu
#define ORB_TTL_SHIFT            24u
#define ORB_TTL_MASK             0xFFu

/* BowBossState.phase */
#define BOSS_PHASE_IDLE          0u
#define BOSS_PHASE_ECLIPSE       1u
#define BOSS_PHASE_P1_VAEL       2u /* Vael, First Tether-Warden */
#define BOSS_PHASE_P2_SEALS      3u /* Three Seals */
#define BOSS_PHASE_P3_HEART      4u /* Heart of the Orrery */
#define BOSS_PHASE_FINAL_SHOT    5u /* Sunstring Final Shot */
#define BOSS_PHASE_DAWN          6u /* Expanding dawn_wave_r purification */
#define BOSS_PHASE_PEACE         7u

/* BowPopup.kind & meta (affinity:4 | flags:4 | count:16 | scale_q8:8) */
#define POPUP_KIND_NONE          0u
#define POPUP_KIND_DAMAGE        1u
#define POPUP_KIND_CRIT          2u
#define POPUP_KIND_FREED         3u
#define POPUP_KIND_COMBO         4u
#define POPUP_KIND_HEAL          5u
#define POPUP_KIND_IMMUNE        6u

#define POPUP_AFFINITY_SHIFT     0u
#define POPUP_AFFINITY_MASK      0xFu
#define POPUP_FLAGS_SHIFT        4u
#define POPUP_FLAGS_MASK         0xFu
#define POPUP_COUNT_SHIFT        8u
#define POPUP_COUNT_MASK         0xFFFFu
#define POPUP_SCALE_SHIFT        24u
#define POPUP_SCALE_MASK         0xFFu

/* BowHudState.arrow_meta[i]: chg:8 | max_chg:8 | cd_q8:8 | flags:8 */
#define AMETA_CHG_SHIFT          0u
#define AMETA_MAX_CHG_SHIFT      8u
#define AMETA_CD_Q8_SHIFT        16u
#define AMETA_FLAGS_SHIFT        24u
#define AMETA_FLAG_UNLOCKED      (1u << 0u)
#define AMETA_FLAG_LOW_FOCUS     (1u << 1u)
#define AMETA_FLAG_READY_FLASH   (1u << 2u)

/* BowHudState.hud_flags */
#define HUD_FLAG_GOD_MODE        (1u << 0u)
#define HUD_FLAG_PERFECT_DRAW    (1u << 1u)
#define HUD_FLAG_VORTEX_LOCK     (1u << 2u)
#define HUD_FLAG_IN_COMBAT       (1u << 3u)
#define HUD_FLAG_WIND_ACTIVE     (1u << 4u)
#define HUD_FLAG_CINEMA          (1u << 5u)
#define HUD_FLAG_ALWAYS_ON       (1u << 6u)
#define HUD_FLAG_MUTED           (1u << 7u)
#define HUD_FLAG_LOW_HP          (1u << 8u)
#define HUD_FLAG_DRAWER_OPEN     (1u << 9u)

/* BowHudState.run_flags */
#define RUN_FLAG_SANDBOX         (1u << 0u) /* quarantines Story PBs */
#define RUN_FLAG_ATTUNED         (1u << 1u) /* NG+ / repeat-run bracket */
#define RUN_FLAG_NO_DEATH        (1u << 2u)
#define RUN_FLAG_SAVE_DIRTY      (1u << 3u)

/* BowHudState.grade (S/A/B/C rubric) */
#define BOW_GRADE_NONE           0u
#define BOW_GRADE_C              1u
#define BOW_GRADE_B              2u
#define BOW_GRADE_A              3u
#define BOW_GRADE_S              4u

/* BowSaveState.settings_bits */
#define SAVE_SET_MUTE            (1u << 0u)
#define SAVE_SET_MAGNET          (1u << 1u)
#define SAVE_SET_HUD_SHIFT       2u   /* 2 bits: 0=Dynamic, 1=Always, 2=Cinema */
#define SAVE_SET_HUD_MASK        0x3u
#define SAVE_SET_POPUP_SHIFT     4u   /* 2 bits: 0=Crits, 1=All, 2=Off */
#define SAVE_SET_POPUP_MASK      0x3u
#define SAVE_SET_QUALITY_SHIFT   6u   /* 2 bits: 0=Perf, 1=Balanced, 2=High */
#define SAVE_SET_QUALITY_MASK    0x3u

/* ============================================================================
 * 8. ABI Structs (all alignof == 4, sizeof % 16 == 0, zero 3-lane vectors)
 * ============================================================================ */

/* 384 B (96 x 4 B = 24 x float[4]; uploaded via setBytes, exact §6/§9 layout).
 * Stored as float[4] (not float4) so alignof == 4 in both C23 and MSL 3.2. */
typedef struct BowMood {
    float sun_dir_disc[4];       /*   0: xyz=unit sun_dir, w=disc_radius */
    float sun_col_eclipse[4];    /*  16: rgb=linear HDR sun_col, w=eclipse [0..1] */
    float corona_col_gain[4];    /*  32: rgb=corona (blood-gold in Eclipse), w=gain */
    float sky_zenith_star[4];    /*  48: rgb=zenith, w=star_intensity */
    float sky_mid_cool_aur[4];   /*  64: rgb=mid_cool, w=aurora_weight */
    float sky_mid_warm_miew[4];  /*  80: rgb=mid_warm, w=mie_weight */
    float sky_hor_cool_miet[4];  /*  96: rgb=hor_cool, w=mie_tightness */
    float sky_hor_warm_oz[4];    /* 112: rgb=hor_warm, w=ozone */
    float amb_sky_gtao[4];       /* 128: rgb=hemi_sky, w=gtao_strength */
    float amb_gnd_ibl[4];        /* 144: rgb=hemi_gnd, w=ibl_strength */
    float rim_col_str[4];        /* 160: rgb=rim_col, w=rim_strength */
    float cloud_dark_lo[4];      /* 176: rgb=cloud_dark, w=cov_lo */
    float cloud_lit_hi[4];       /* 192: rgb=cloud_lit, w=cov_hi */
    float cloud_rim_spd[4];      /* 208: rgb=cloud_rim, w=cloud_speed */
    float fog_params[4];         /* 224: density, height_d, height_w, cap */
    float fog_tint_start[4];     /* 240: rgb=fog_tint, w=fog_start */
    float vol_params[4];         /* 256: density, falloff, anisotropy_g, intensity */
    float post_params[4];        /* 272: exposure, bloom_thr, bloom_wt, bloom_knee */
    float grade_params[4];       /* 288: vignette, saturation, contrast, vfx_gain */
    float wind_params[4];        /* 304: wx, wz, speed, gust */
    float world_fx[4];           /* 320: water_chop, clarity, wetness, brazier_gain */
    float ambient_motes[4];      /* 336: firefly, leaf, ember, petal */
    float weather_fx[4];         /* 352: rain, lightning_flash, beam, umbra */
    float foliage_tint_swirl[4]; /* 368: rgb=foliage_tint, w=wind_swirl */
} BowMood;

/* 64 B (16 x 4 B), BOW_MAX_SHRINES = 4 */
typedef struct BowShrine {
    float    px, py, pz, radius;                    /*  0..15 */
    float    yaw, progress, purity, beam_t;         /* 16..31 */
    float    timer, overdrive_s;                    /* 32..39 */
    game_u32 id, phase;                             /* 40..47 */
    game_u32 node_mask, unlock_arrow, lore_id, flags; /* 48..63 */
} BowShrine;

/* 32 B (8 x 4 B), BOW_MAX_SHRINE_NODES = 16 (pylons / braziers / chimes) */
typedef struct BowShrineNode {
    float    px, py, pz, r_hit;                     /*  0..15 */
    float    yaw, charge_s, hp;                     /* 16..27 */
    game_u32 meta;                                  /* 28..31: shrine_id:4|kind:4|state:4|order:4|flags:16 */
} BowShrineNode;

/* 48 B (12 x 4 B), BOW_MAX_RELICS = 10 */
typedef struct BowRelic {
    float    px, py, pz, pickup_r;                  /*  0..15 */
    float    yaw, bob_phase, glow, hit_r;           /* 16..31 */
    game_u32 id, kind, lore_id, flags;              /* 32..47 */
} BowRelic;

/* 32 B (8 x 4 B), BOW_MAX_ORBS = 256 (healing / focus spirit orbs) */
typedef struct BowOrb {
    float    px, py, pz, age;                       /*  0..15 */
    float    vx, vy, vz;                            /* 16..27 */
    game_u32 meta;                                  /* 28..31: kind:4|val:12|wt:8|ttl_q8:8 */
} BowOrb;

/* 64 B (16 x 4 B): Vael P1, Three Seals P2, Heart P3, Final Shot, dawn_wave_r */
typedef struct BowBossState {
    float    px, py, pz, yaw;                       /*  0..15 */
    float    hp, hp_max, stagger, tele_t;           /* 16..31 */
    float    tele_r, dawn_wave_r, orr_cy, beam_yaw; /* 32..47 */
    game_u32 phase, atk_kind, shield_mask, petal_mask; /* 48..63 */
} BowBossState;

/* 256 B (64 x 4 B): complete per-frame HUD & UI snapshot */
typedef struct BowHudState {
    game_u32 mode, prev_mode, chapter, hud_flags;            /*   0..15  */
    float    hp, max_hp, hp_trail, stamina;                  /*  16..31  */
    float    focus, max_focus, focus_time_blend, dash_cd;    /*  32..47  */
    float    blink_cd, cam_roll;                             /*  48..55  */
    game_u32 dash_charges, arrow_kind;                       /*  56..63  */
    float    arrow_cd_s[6];                                  /*  64..87  */
    game_u32 arrow_meta[6];                                  /*  88..111: chg:8|max_chg:8|cd_q8:8|flags:8 */
    game_u32 unlocked_mask, shrines_lit_mask, relics_mask, active_shrine_idx; /* 112..127 */
    game_u32 run_flags, ally_count, freed_count, score;      /* 128..143 */
    float    wp_x, wp_y, wp_z, wp_dist;                      /* 144..159 */
    game_u32 toast_id;                                       /* 160..163 */
    float    toast_timer;                                    /* 164..167 */
    game_u32 lore_id;                                        /* 168..171 */
    float    lore_timer;                                     /* 172..175 */
    game_u32 prompt_id;                                      /* 176..179 */
    float    prompt_timer, chapter_timer, title_swoop;       /* 180..191 */
    float    dmg_dir[4];                                     /* 192..207: 4-slot hit angle (rad) */
    float    dmg_alpha[4];                                   /* 208..223: 4-slot hit alpha [0..1] */
    game_u32 boss_active, boss_phase;                        /* 224..231 */
    float    boss_hp_frac, trauma;                           /* 232..239 */
    game_u32 combo;                                          /* 240..243 */
    float    combo_timer;                                    /* 244..247 */
    game_u32 grade;                                          /* 248..251 */
    float    elapsed_s;                                      /* 252..255 */
} BowHudState;

/* 64 B (16 x 4 B), BOW_MAX_HUD_QUADS = 1024 (instanced P8 SDF draw) */
typedef struct BowHudQuad {
    float    rect[4];                               /*  0..15 */
    float    uv[4];                                 /* 16..31 */
    float    params[4];                             /* 32..47 */
    game_u32 color_rgba8, halo_rgba8, kind_flags;   /* 48..59: kind:16 | flags:16 */
    float    rot;                                   /* 60..63 */
} BowHudQuad;

/* 32 B (8 x 4 B), BOW_MAX_POPUPS = 32 (floating 3D damage/crit/freed numbers) */
typedef struct BowPopup {
    float    px, py, pz, age;                       /*  0..15 */
    float    ttl;                                   /* 16..19 */
    game_u32 value, kind, meta;                     /* 20..31: affinity:4|flags:4|count:16|scale_q8:8 */
} BowPopup;

/* 128 B (32 x 4 B): persistent save record with CRC32 (0..123 covered by crc32).
 * best_score / best_time_ms flattened to _0, _1, _2 (Fresh / Attuned / Sandbox). */
typedef struct BowSaveState {
    game_u32 magic, version, seed, mode;                                 /*   0..15  */
    game_u32 shrines_lit, shrines_puz, arrow_mask, relics_mask;          /*  16..31  */
    game_u32 secrets_mask, codex_mask, ever_relics, onboarding_done;     /*  32..47  */
    float    cp_x, cp_y, cp_z, cp_yaw;                                   /*  48..63  */
    float    hp, run_time_s;                                             /*  64..71  */
    game_u32 score, freed;                                               /*  72..79  */
    game_u32 best_score_0, best_score_1, best_score_2, best_grade_medals;/*  80..95  */
    game_u32 best_time_ms_0, best_time_ms_1, best_time_ms_2, settings_bits; /* 96..111 */
    float    master_vol, music_vol, mouse_sens;                          /* 112..123 */
    game_u32 crc32;                                                      /* 124..127 */
} BowSaveState;

/* ============================================================================
 * 9. Inline Bitfield Pack / Unpack Helpers
 * ============================================================================ */

GAME_INLINE game_u32 bow_snode_pack_meta(game_u32 shrine_id, game_u32 kind,
                                         game_u32 state, game_u32 order,
                                         game_u32 flags) {
    return ((shrine_id & SNODE_SHRINE_MASK) << SNODE_SHRINE_SHIFT)
         | ((kind      & SNODE_KIND_MASK)   << SNODE_KIND_SHIFT)
         | ((state     & SNODE_STATE_MASK)  << SNODE_STATE_SHIFT)
         | ((order     & SNODE_ORDER_MASK)  << SNODE_ORDER_SHIFT)
         | ((flags     & SNODE_FLAGS_MASK)  << SNODE_FLAGS_SHIFT);
}

GAME_INLINE game_u32 bow_orb_pack_meta(game_u32 kind, game_u32 val,
                                       game_u32 wt, game_u32 ttl_q8) {
    return ((kind   & ORB_KIND_MASK) << ORB_KIND_SHIFT)
         | ((val    & ORB_VAL_MASK)  << ORB_VAL_SHIFT)
         | ((wt     & ORB_WT_MASK)   << ORB_WT_SHIFT)
         | ((ttl_q8 & ORB_TTL_MASK)  << ORB_TTL_SHIFT);
}

GAME_INLINE game_u32 bow_arrow_pack_meta(game_u32 chg, game_u32 max_chg,
                                         game_u32 cd_q8, game_u32 flags) {
    return ((chg     & 0xFFu) << AMETA_CHG_SHIFT)
         | ((max_chg & 0xFFu) << AMETA_MAX_CHG_SHIFT)
         | ((cd_q8   & 0xFFu) << AMETA_CD_Q8_SHIFT)
         | ((flags   & 0xFFu) << AMETA_FLAGS_SHIFT);
}

GAME_INLINE game_u32 bow_popup_pack_meta(game_u32 affinity, game_u32 flags,
                                         game_u32 count, game_u32 scale_q8) {
    return ((affinity & POPUP_AFFINITY_MASK) << POPUP_AFFINITY_SHIFT)
         | ((flags    & POPUP_FLAGS_MASK)    << POPUP_FLAGS_SHIFT)
         | ((count    & POPUP_COUNT_MASK)    << POPUP_COUNT_SHIFT)
         | ((scale_q8 & POPUP_SCALE_MASK)    << POPUP_SCALE_SHIFT);
}

/* ============================================================================
 * 10. Compile-Time Layout Assertions (sizeof, alignof == 4, % 16, offsetof)
 * ============================================================================ */

GAME_SA(sizeof(BowGameMode) == 4 && GAME_ALIGNOF(BowGameMode) == 4, "BowGameMode size/align");

GAME_SA(sizeof(BowMood) == 384 && (sizeof(BowMood) % 16) == 0 && GAME_ALIGNOF(BowMood) == 4, "BowMood size/align");
GAME_SA(sizeof(BowShrine) == 64 && (sizeof(BowShrine) % 16) == 0 && GAME_ALIGNOF(BowShrine) == 4, "BowShrine size/align");
GAME_SA(sizeof(BowShrineNode) == 32 && (sizeof(BowShrineNode) % 16) == 0 && GAME_ALIGNOF(BowShrineNode) == 4, "BowShrineNode size/align");
GAME_SA(sizeof(BowRelic) == 48 && (sizeof(BowRelic) % 16) == 0 && GAME_ALIGNOF(BowRelic) == 4, "BowRelic size/align");
GAME_SA(sizeof(BowOrb) == 32 && (sizeof(BowOrb) % 16) == 0 && GAME_ALIGNOF(BowOrb) == 4, "BowOrb size/align");
GAME_SA(sizeof(BowBossState) == 64 && (sizeof(BowBossState) % 16) == 0 && GAME_ALIGNOF(BowBossState) == 4, "BowBossState size/align");
GAME_SA(sizeof(BowHudState) == 256 && (sizeof(BowHudState) % 16) == 0 && GAME_ALIGNOF(BowHudState) == 4, "BowHudState size/align");
GAME_SA(sizeof(BowHudQuad) == 64 && (sizeof(BowHudQuad) % 16) == 0 && GAME_ALIGNOF(BowHudQuad) == 4, "BowHudQuad size/align");
GAME_SA(sizeof(BowPopup) == 32 && (sizeof(BowPopup) % 16) == 0 && GAME_ALIGNOF(BowPopup) == 4, "BowPopup size/align");
GAME_SA(sizeof(BowSaveState) == 128 && (sizeof(BowSaveState) % 16) == 0 && GAME_ALIGNOF(BowSaveState) == 4, "BowSaveState size/align");

GAME_SA(GAME_OFFSETOF(BowMood, sun_col_eclipse) == 16 &&
        GAME_OFFSETOF(BowMood, corona_col_gain) == 32 &&
        GAME_OFFSETOF(BowMood, sky_mid_cool_aur) == 64 &&
        GAME_OFFSETOF(BowMood, amb_sky_gtao) == 128 &&
        GAME_OFFSETOF(BowMood, cloud_lit_hi) == 192 &&
        GAME_OFFSETOF(BowMood, fog_params) == 224 &&
        GAME_OFFSETOF(BowMood, vol_params) == 256 &&
        GAME_OFFSETOF(BowMood, grade_params) == 288 &&
        GAME_OFFSETOF(BowMood, world_fx) == 320 &&
        GAME_OFFSETOF(BowMood, weather_fx) == 352 &&
        GAME_OFFSETOF(BowMood, foliage_tint_swirl) == 368, "BowMood offsets");

GAME_SA(GAME_OFFSETOF(BowShrine, yaw) == 16 &&
        GAME_OFFSETOF(BowShrine, timer) == 32 &&
        GAME_OFFSETOF(BowShrine, id) == 40 &&
        GAME_OFFSETOF(BowShrine, node_mask) == 48 &&
        GAME_OFFSETOF(BowShrine, flags) == 60, "BowShrine offsets");

GAME_SA(GAME_OFFSETOF(BowShrineNode, r_hit) == 12 &&
        GAME_OFFSETOF(BowShrineNode, yaw) == 16 &&
        GAME_OFFSETOF(BowShrineNode, hp) == 24 &&
        GAME_OFFSETOF(BowShrineNode, meta) == 28, "BowShrineNode offsets");

GAME_SA(GAME_OFFSETOF(BowRelic, yaw) == 16 &&
        GAME_OFFSETOF(BowRelic, id) == 32 &&
        GAME_OFFSETOF(BowRelic, flags) == 44, "BowRelic offsets");

GAME_SA(GAME_OFFSETOF(BowOrb, age) == 12 &&
        GAME_OFFSETOF(BowOrb, vx) == 16 &&
        GAME_OFFSETOF(BowOrb, meta) == 28, "BowOrb offsets");

GAME_SA(GAME_OFFSETOF(BowBossState, hp) == 16 &&
        GAME_OFFSETOF(BowBossState, tele_r) == 32 &&
        GAME_OFFSETOF(BowBossState, dawn_wave_r) == 36 &&
        GAME_OFFSETOF(BowBossState, phase) == 48 &&
        GAME_OFFSETOF(BowBossState, petal_mask) == 60, "BowBossState offsets");

GAME_SA(GAME_OFFSETOF(BowHudState, hp) == 16 &&
        GAME_OFFSETOF(BowHudState, focus) == 32 &&
        GAME_OFFSETOF(BowHudState, focus_time_blend) == 40 &&
        GAME_OFFSETOF(BowHudState, blink_cd) == 48 &&
        GAME_OFFSETOF(BowHudState, arrow_kind) == 60 &&
        GAME_OFFSETOF(BowHudState, arrow_cd_s) == 64 &&
        GAME_OFFSETOF(BowHudState, arrow_meta) == 88 &&
        GAME_OFFSETOF(BowHudState, unlocked_mask) == 112 &&
        GAME_OFFSETOF(BowHudState, active_shrine_idx) == 124 &&
        GAME_OFFSETOF(BowHudState, run_flags) == 128 &&
        GAME_OFFSETOF(BowHudState, ally_count) == 132 &&
        GAME_OFFSETOF(BowHudState, score) == 140 &&
        GAME_OFFSETOF(BowHudState, wp_x) == 144 &&
        GAME_OFFSETOF(BowHudState, toast_id) == 160 &&
        GAME_OFFSETOF(BowHudState, prompt_id) == 176 &&
        GAME_OFFSETOF(BowHudState, title_swoop) == 188 &&
        GAME_OFFSETOF(BowHudState, dmg_dir) == 192 &&
        GAME_OFFSETOF(BowHudState, dmg_alpha) == 208 &&
        GAME_OFFSETOF(BowHudState, boss_active) == 224 &&
        GAME_OFFSETOF(BowHudState, boss_hp_frac) == 232 &&
        GAME_OFFSETOF(BowHudState, combo) == 240 &&
        GAME_OFFSETOF(BowHudState, grade) == 248 &&
        GAME_OFFSETOF(BowHudState, elapsed_s) == 252, "BowHudState offsets");

GAME_SA(GAME_OFFSETOF(BowHudQuad, uv) == 16 &&
        GAME_OFFSETOF(BowHudQuad, params) == 32 &&
        GAME_OFFSETOF(BowHudQuad, color_rgba8) == 48 &&
        GAME_OFFSETOF(BowHudQuad, rot) == 60, "BowHudQuad offsets");

GAME_SA(GAME_OFFSETOF(BowPopup, age) == 12 &&
        GAME_OFFSETOF(BowPopup, ttl) == 16 &&
        GAME_OFFSETOF(BowPopup, value) == 20 &&
        GAME_OFFSETOF(BowPopup, meta) == 28, "BowPopup offsets");

GAME_SA(GAME_OFFSETOF(BowSaveState, shrines_lit) == 16 &&
        GAME_OFFSETOF(BowSaveState, secrets_mask) == 32 &&
        GAME_OFFSETOF(BowSaveState, cp_x) == 48 &&
        GAME_OFFSETOF(BowSaveState, hp) == 64 &&
        GAME_OFFSETOF(BowSaveState, best_score_0) == 80 &&
        GAME_OFFSETOF(BowSaveState, best_grade_medals) == 92 &&
        GAME_OFFSETOF(BowSaveState, best_time_ms_0) == 96 &&
        GAME_OFFSETOF(BowSaveState, settings_bits) == 108 &&
        GAME_OFFSETOF(BowSaveState, master_vol) == 112 &&
        GAME_OFFSETOF(BowSaveState, crc32) == 124, "BowSaveState offsets");

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
} /* extern "C" */
#endif

#undef GAME_INLINE
#undef GAME_SA
#undef GAME_ALIGNOF
#undef GAME_OFFSETOF

#endif /* BOW_GAME_ABI_H */
