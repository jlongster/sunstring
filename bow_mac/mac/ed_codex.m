/*
 * SUNSTRING — In-Game Lore Codex, Quiver/Combo Compendium & 8-Creature Bestiary
 *
 * Dark-obsidian & antique-gold modal journal (`J` key).
 * Compiles cleanly under:
 *   clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac -c
 */

#import <Foundation/Foundation.h>

#include "ed_codex.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

/* -------------------------------------------------------------------------- */
/* 1. Obsidian & Antique-Gold Palette (0xAARRGGBB)                            */
/* -------------------------------------------------------------------------- */

#define CX_COL_VOID          0xFF09070Bu /* deepest recessed well / bar track */
#define CX_COL_OBSIDIAN      0xFF0D0B10u /* modal folio backdrop */
#define CX_COL_PANEL         0xFF131017u /* primary card / reading pane */
#define CX_COL_CARD          0xFF18141Du /* nested card surface */
#define CX_COL_CARD_SEL      0xFF231C22u /* selected warm-obsidian card */
#define CX_COL_CARD_HOV      0xFF1F1924u /* hovered row/card */
#define CX_COL_HEADER_BG     0xFF110E14u /* folio banner & tab strip */

#define CX_COL_GOLD_BRIGHT   0xFFF5C96Bu /* radiant gold: unbound / titles */
#define CX_COL_GOLD          0xFFD4A24Cu /* antique gold: primary accent */
#define CX_COL_GOLD_DIM      0xFF8C6B32u /* muted brass */
#define CX_COL_GOLD_LINE     0x52D4A24Cu /* antique-gold hairline border */
#define CX_COL_GOLD_SUBTLE   0x28D4A24Cu /* faint filigree divider */
#define CX_COL_GOLD_BG       0x29D4A24Cu /* translucent gold badge fill */
#define CX_COL_BRONZE_LINE   0xFF4A3820u /* solid dark-bronze border */

#define CX_COL_IVORY         0xFFF4ECDEu /* warm parchment primary text */
#define CX_COL_STONE         0xFFB8AC9Bu /* secondary descriptive text */
#define CX_COL_ASH           0xFF756B61u /* muted captions / locked text */
#define CX_COL_ASH_DIM       0xFF4A433Du /* deeply muted ornament */

#define CX_COL_CRIMSON       0xFFC93B42u /* Rift / BOUND accent */
#define CX_COL_CRIMSON_HI    0xFFF0646Bu /* Rift / BOUND bright label */
#define CX_COL_CRIMSON_BG    0x30C93B42u /* Rift / BOUND badge fill */
#define CX_COL_CRIMSON_LINE  0x66C93B42u /* Rift / BOUND border */

#define CX_COL_DAWN          0xFFF7E7C4u /* Dawn ally ivory-gold */
#define CX_COL_DAWN_BG       0x2BF5C96Bu /* Dawn ally badge fill */
#define CX_COL_DAWN_LINE     0x70F5C96Bu /* Dawn ally border */

#define CX_COL_EMBER         0xFFE8742Cu /* Solar / molten magma weakpoint */
#define CX_COL_EMBER_BG      0x29E8742Cu
#define CX_COL_VORTEX        0xFFA56EE0u /* Eclipse violet */
#define CX_COL_GALE          0xFFE0CFA0u /* Sun-bleached wind ivory */
#define CX_COL_STORM         0xFFF2BC49u /* Amber-gold lightning */
#define CX_COL_RIME          0xFFDCE2E0u /* Pale silver-ivory frost */
#define CX_COL_STARLIGHT     0xFFF5EBD6u /* Pure starlight ivory */

/* -------------------------------------------------------------------------- */
/* 2. Static Compendium Data                                                  */
/* -------------------------------------------------------------------------- */

typedef struct CxShrineMeta {
    uint32_t    id;
    const char *code;
    const char *zone;
    const char *compass;
    float       x, y, z;
    uint32_t    unlock_arrow;
    const char *reward_name;
    const char *reward_key;
    const char *wave_label;
    const char *wave_rank;
    const char *trial;
    const char *myth;
    uint32_t    accent;
} CxShrineMeta;

static const CxShrineMeta k_shrine_meta[ED_CODEX_SHRINE_COUNT] = {
    {
        0u, "S1", "Amber Grove", "SE",
        38.0f, 3.57f, 14.0f,
        ARROW_SOLAR, "Solar", "2",
        "60 Dawn Allies", "1st Cleat",
        "Sun-Mirror Relay · Hearth Keeper",
        "Anchored among saffron birch and burnished bronze shafts, the first "
        "cleat pinned the outer ring of Helion so autumn could never cool.",
        CX_COL_EMBER
    },
    {
        1u, "S2", "Wind Ridge", "NE",
        42.0f, 5.34f, -24.0f,
        ARROW_GALE, "Gale Volley", "4",
        "180 Dawn Allies", "2nd Cleat",
        "Sky-Chime Trial · Wyvern Squall",
        "High on sun-bleached travertine, five hanging chimes hold the second "
        "chord taut against the updrafts. Ring them in flight to wake the gale.",
        CX_COL_GALE
    },
    {
        2u, "S3", "Mirror Tarn", "NNW",
        -11.0f, 0.21f, -20.0f,
        ARROW_STORM, "Storm Arc", "5",
        "500 Dawn Allies", "3rd Cleat",
        "Submerged Circuit · Wendigo Siphon",
        "Four drowned pylons hum beneath dark obsidian-slate water, drinking "
        "the valley's stillness to keep the third ring from turning toward dusk.",
        CX_COL_STORM
    },
    {
        3u, "S4", "Rift Sanctum", "NW",
        -42.0f, 5.50f, -34.0f,
        ARROW_VORTEX, "Vortex", "3",
        "2,500 Dawn Allies", "4th Cleat",
        "Tether Collapse · Vaelor",
        "Driven deep into charred obsidian and stained bone, the final cleat "
        "is guarded by Vaelor. Severing it summons the entire Dawn Legion.",
        CX_COL_VORTEX
    }
};

static const char *const k_dawn_wave_steps[ED_CODEX_SHRINE_COUNT] = {
    "60", "180", "500", "2,500"
};

typedef struct CxArrowMeta {
    uint32_t    kind;
    const char *key;
    const char *name;
    const char *role;
    const char *source;
    float       dmg;   /* 0..1 normalized bar */
    float       spd;   /* 0..1 normalized bar */
    float       aoe;   /* 0..1 normalized bar */
    const char *dmg_s;
    const char *spd_s;
    const char *aoe_s;
    const char *flavor;
    uint32_t    accent;
} CxArrowMeta;

static const CxArrowMeta k_arrow_meta[ED_CODEX_ARROW_COUNT] = {
    {
        ARROW_STARLIGHT, "1", "Starlight", "Precision Pierce", "Innate · Seventh Bow",
        0.72f, 0.96f, 0.14f, "100", "Fast", "Line",
        "A taut shaft of gathered noon that skewers aligned foes and never runs dry.",
        CX_COL_STARLIGHT
    },
    {
        ARROW_SOLAR, "2", "Solar", "Explosive Burn", "Hearth-Cleat (S1)",
        0.94f, 0.74f, 0.80f, "200", "Med", "Wide",
        "An ember-crowned bolt of held midday; bursts in molten gold and sears packs.",
        CX_COL_EMBER
    },
    {
        ARROW_VORTEX, "3", "Vortex", "Gravity Snare", "Spire-Cleat (S4)",
        0.44f, 0.68f, 0.98f, "Pull", "Med", "20 m",
        "Tears a brief eclipse well that drags the Unspent inward for a single answer.",
        CX_COL_VORTEX
    },
    {
        ARROW_GALE, "4", "Gale Volley", "Fan Spread", "Ridge-Cleat (S2)",
        0.78f, 0.86f, 0.68f, "Multi", "Swift", "Cone",
        "Splits on the draw into a singing fan of wind-feathered shafts for sweeping lanes.",
        CX_COL_GALE
    },
    {
        ARROW_STORM, "5", "Storm Arc", "Chain Lightning", "Tarn-Cleat (S3)",
        0.82f, 0.92f, 0.76f, "Arc", "Fast", "Chain",
        "Carries the Tarn's pent thunder, leaping in amber-gold forks from foe to foe.",
        CX_COL_STORM
    },
    {
        ARROW_RIME, "6", "Astral-Rime", "Frost & Freeze", "Fourth Ring · Tarn",
        0.66f, 0.82f, 0.72f, "Chill", "Swift", "Burst",
        "The first pale silver frost in four hundred autumns; stills and hushes the restless.",
        CX_COL_RIME
    }
};

typedef struct CxComboMeta {
    const char *lhs;
    const char *rhs;
    const char *result;
    const char *tag;
    const char *desc;
    uint32_t    lhs_col;
    uint32_t    rhs_col;
    uint32_t    res_col;
} CxComboMeta;

static const CxComboMeta k_combo_meta[ED_CODEX_COMBO_COUNT] = {
    {
        "Vortex", "Solar", "Solar Collapse", "CATACLYSM",
        "Plant a Vortex [3] to pack foes inside its 20 m well, then drive a Solar [2] "
        "shaft into the core for a superheated, solar-boosted implosion.",
        CX_COL_VORTEX, CX_COL_EMBER, CX_COL_GOLD_BRIGHT
    },
    {
        "Storm", "Rime", "Shatter-Arc", "CHAIN BURST",
        "Coat a cluster in Astral-Rime [6] to slow and freeze them, then strike with "
        "Storm Arc [5] to shatter brittle frost in leaping amber-gold arcs.",
        CX_COL_STORM, CX_COL_RIME, CX_COL_GOLD_BRIGHT
    },
    {
        "Gale", "Solar", "Sunfire Rain", "CROWD SWEEP",
        "Ignite the vanguard with Solar [2], then loose Gale Volley [4] across the "
        "burning line to fan searing embers over an entire meadow flank.",
        CX_COL_GALE, CX_COL_EMBER, CX_COL_EMBER
    },
    {
        "Perfect Release", NULL, "Overcharge", "TIMING",
        "Loose right on the bowstring's golden glint for faster flight, deeper "
        "pierce, heightened crit impact, and Twin-String relic synergy.",
        CX_COL_GOLD_BRIGHT, 0u, CX_COL_GOLD
    },
    {
        "Mid-Air LMB", NULL, "Focus-Time", "AERIAL",
        "Jump or vault from a ridge and hold LMB to slow time, line up clean "
        "weakpoint shots on Wyverns and Behemoths, and stay above ground swarms.",
        CX_COL_IVORY, 0u, CX_COL_GALE
    }
};

typedef struct CxCreatureMeta {
    uint32_t    arch_id;
    bool        is_ally;
    const char *name;
    const char *epithet;
    const char *tier;
    const char *weakpoint;
    const char *tactic;
    const char *lore;
} CxCreatureMeta;

/* Display order: 6 Rift foes, then 2 Dawn allies. */
static const CxCreatureMeta k_creature_meta[ED_CODEX_CREATURE_COUNT] = {
    {
        HORDE_ARCH_SKITTERER, false,
        "Ash Wolf", "Cinder-Pack Runner", "TIER I · SWARM",
        "Glowing skull & ember-brow (low, forward-slung).",
        "Fast in packs but fragile. Line them up for piercing Starlight shots or "
        "sweep with Gale Volley. Ground foes cannot climb watchtowers—claim high "
        "stone when surrounded.",
        "Once they were the valley's dusk-hounds, running ahead of the shepherds "
        "before the first frost. Four centuries of unspent noon parched their "
        "coats to charred obsidian and left only a shivering hunger for warmth."
    },
    {
        HORDE_ARCH_STALKER, false,
        "Wendigo", "Hollow Antler-Stalker", "TIER II · STALKER",
        "Antlered head & glowing throat-core (high silhouette).",
        "Tall enough to pick cleanly out of an Ash Wolf tide. A single overcharged "
        "headshot drops it before its lunge lands. Ground foes cannot climb "
        "watchtowers; use elevation to punish its stride.",
        "Lean silhouettes of stained bone and soot-dark bark, crowned with broken "
        "branches that never shed. They walk where the old western spans fell, "
        "listening for a bell that has not rung since the evening stopped."
    },
    {
        HORDE_ARCH_MANTA, false,
        "Wyvern", "Gale-Winged Reaver", "TIER III · AERIAL",
        "Luminous chest-core & brow beneath the sweeping wings.",
        "Soars above watchtowers and circles at high speed. Enter Mid-Air Focus-Time "
        "to lead its glide; slaying a Wyvern sends it plummeting in a fiery meteor "
        "crash that blasts foes on the turf below.",
        "From the overlook they look like drifting bronze lanterns caught in an "
        "updraft. Only when the shadow crosses the grass do you see the torn "
        "obsidian pinions—still beating toward a sunset that refuses to arrive."
    },
    {
        HORDE_ARCH_BEARER, false,
        "Blight Beetle", "Volatile Ember-Bearer", "TIER II · VOLATILE",
        "Swollen, glowing magma-back carapace (wide dorsal target).",
        "Shoot the glowing magma-back while it sits inside a crowd! Its death "
        "detonates a massive chain blast that cascades through nearby Unspent and "
        "other Beetles. Pull packs onto it with Vortex for huge clears.",
        "A beast that cannot rot grows heavy with unspent gold. These slow, "
        "hunched carriers haul blisters of trapped solar slag across the meadow, "
        "groaning softly like kilns waiting for a single spark to give them rest."
    },
    {
        HORDE_ARCH_COLOSSUS, false,
        "Behemoth", "Elder Basalt Titan", "TIER V · TITAN",
        "Glowing magma-back seam & crowned head weakpoint.",
        "Heavy basalt plates deflect 75% of body damage. Ignore the flank armor: "
        "vault into Focus-Time or perch on a watchtower (ground foes cannot climb "
        "them!) and shoot the glowing magma-back or head weakpoint for 4x crits.",
        "Part fallen bastion, part ancient hearth-warden fused to its own vow. "
        "Molten veins pulse beneath slabs of black basalt as it marches toward "
        "the Meridian Arch; when it finally kneels, the whole valley exhales."
    },
    {
        HORDE_ARCH_RIFT_ARCHON, false,
        "Rift Archon", "Eclipse-Crowned Sovereign", "TIER IV · ELITE",
        "Veiled halo-head suspended above the mantle.",
        "Hovers above the melee line and ignores ground chokepoints. Prioritize "
        "Archons with precision Starlight crits or freeze them with Astral-Rime "
        "and follow up with Storm Arc before they rally the Rift host.",
        "Woven from velvet eclipse-shadow, blood-crimson ash, and a splinter of "
        "forgotten oath. The Archons drift where the Helion chains sing loudest, "
        "shepherding the cold and weary back toward the held hour."
    },
    {
        HORDE_ARCH_DAWN_SENTINEL, true,
        "Dawn Sentinel", "Alabaster Oath-Guardian", "ALLY · VANGUARD",
        "Allied Watcher — immune to your arrows; holds the front line.",
        "Awakens in growing hosts as each Cleat-Shrine is unbound (60 -> 180 -> "
        "500 -> 2,500). Let Sentinels anchor Rift swarms on the open turf while "
        "you drop Solar Collapse combos and snipe Behemoths from above.",
        "Carved of pale alabaster ivory and burnished bronze, they slept beneath "
        "the meadow turf with shields locked. When a cleat snaps, old sunlight "
        "fills their seams and the first oath remembers how to stand beside you."
    },
    {
        HORDE_ARCH_DAWN_STAG, true,
        "Dawn Stag", "Radiant Antler-Charger", "ALLY · CHARGER",
        "Allied Watcher — swift flanker crowned in gathered sunlight.",
        "Outpaces Sentinels to smash into Rift flanks and break up Ash Wolf and "
        "Wendigo packs. Unbinding all four Cleats unleashes hundreds of Stags "
        "alongside the Dawn Legion for the march on Helion.",
        "Their antlers carry no iron—only braided morning light saved from the "
        "last true dawn. Wherever their hooves strike the scorched grass, the "
        "ash parts, sworn not in hatred, but to see the Unspent gently home."
    }
};

/* Exact fallback copy of enemy_default_arch_specs() so ed_codex.m links standalone. */
static const HordeArchSpec k_default_arch_specs[HORDE_ARCH_COUNT] = {
    [HORDE_ARCH_SKITTERER] = {
        0.35f, 0.55f, 0.32f, 0.18f, 7.5f,  9.5f,  30,  2.0f,
        1.00f, 0.0f,  0u, HGRID_TIER_L0,  10u,  0.0f,  1.00f, 1u
    },
    [HORDE_ARCH_STALKER] = {
        0.45f, 2.20f, 1.92f, 0.22f, 8.0f,  9.0f,  160, 3.0f,
        0.65f, 0.0f,  0u, HGRID_TIER_L0,  35u,  0.0f,  1.00f, 1u
    },
    [HORDE_ARCH_MANTA] = {
        1.20f, 0.45f, 0.10f, 0.42f, 13.0f, 18.0f, 80,  2.5f,
        0.80f, 5.0f,  1u, HGRID_TIER_AIR, 50u,  18.0f, 1.00f, 1u
    },
    [HORDE_ARCH_BEARER] = {
        0.75f, 2.60f, 1.45f, 0.55f, 4.4f,  5.2f,  60,  2.5f,
        0.50f, 12.0f, 0u, HGRID_TIER_L1,  60u,  1.2f,  1.00f, 1u
    },
    [HORDE_ARCH_COLOSSUS] = {
        2.10f, 6.50f, 3.80f, 0.60f, 2.8f,  3.5f,  900, 4.0f,
        0.08f, 22.0f, 0u, HGRID_TIER_L2,  250u, 0.0f,  0.25f, 1u
    },
    [HORDE_ARCH_DAWN_SENTINEL] = {
        0.50f, 2.25f, 1.92f, 0.24f, 7.5f,  9.5f,  220, 2.0f,
        0.55f, 0.0f,  0u, HGRID_TIER_L0,  0u,   0.0f,  1.00f, 1u
    },
    [HORDE_ARCH_DAWN_STAG] = {
        0.65f, 2.35f, 1.85f, 0.28f, 11.0f, 14.0f, 280, 2.0f,
        0.45f, 0.0f,  0u, HGRID_TIER_L1,  0u,   0.0f,  1.00f, 1u
    },
    [HORDE_ARCH_RIFT_ARCHON] = {
        0.70f, 3.20f, 2.65f, 0.34f, 8.0f,  11.0f, 260, 3.0f,
        0.45f, 0.0f,  1u, HGRID_TIER_AIR, 120u, 4.0f,  1.00f, 1u
    }
};

/* -------------------------------------------------------------------------- */
/* 3. Small Utilities & Resolved Per-Frame View                               */
/* -------------------------------------------------------------------------- */

static void cx_copy(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) { dst[0] = '\0'; return; }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    if (n > 0u) memcpy(dst, src, n);
    dst[n] = '\0';
}

static void cx_copy_ns(char *dst, size_t cap, id obj) {
    if (![obj isKindOfClass:[NSString class]]) return;
    const char *utf8 = [(NSString *)obj UTF8String];
    if (utf8 && utf8[0] != '\0') cx_copy(dst, cap, utf8);
}

static float cx_clampf(float v, float lo, float hi) {
    if (!isfinite(v)) return lo;
    return v < lo ? lo : (v > hi ? hi : v);
}

static uint32_t cx_popcount(uint32_t m) {
    uint32_t c = 0u;
    while (m != 0u) { m &= (m - 1u); ++c; }
    return c;
}

static uint32_t cx_alpha(uint32_t argb, float a01) {
    float a = (float)((argb >> 24u) & 0xFFu) * cx_clampf(a01, 0.0f, 1.0f);
    uint32_t ai = (uint32_t)(a + 0.5f);
    if (ai > 255u) ai = 255u;
    return (argb & 0x00FFFFFFu) | (ai << 24u);
}

static const char *cx_bearing_8(float dx, float dz) {
    /* World convention: -Z is North, +X is East. */
    float ang = atan2f(dx, -dz) * (180.0f / 3.14159265f);
    if (ang < 0.0f) ang += 360.0f;
    static const char *const k_dirs[8] = { "N", "NE", "E", "SE", "S", "SW", "W", "NW" };
    int idx = (int)floorf((ang + 22.5f) / 45.0f) & 7;
    return k_dirs[idx];
}

typedef struct CxView {
    uint32_t             chapter;        /* 1..5 */
    uint32_t             shrines_lit;    /* bits 0..3 */
    uint32_t             shrines_count;  /* 0..4 */
    uint32_t             shrine_phase[ED_CODEX_SHRINE_COUNT];
    float                shrine_x[ED_CODEX_SHRINE_COUNT];
    float                shrine_y[ED_CODEX_SHRINE_COUNT];
    float                shrine_z[ED_CODEX_SHRINE_COUNT];
    uint32_t             relics_mask;    /* bits 0..9 */
    uint32_t             relics_seen;    /* bits 0..9 (collected | discovered) */
    uint32_t             relics_count;   /* 0..10 */
    uint32_t             arrows_mask;    /* bits 0..5 */
    uint32_t             arrows_count;   /* 1..6 */
    uint32_t             active_arrow;   /* 0..5 or 0xFF */
    uint32_t             secrets_mask;
    uint32_t             horde_alive;
    uint32_t             ally_alive;
    uint32_t             freed_count;
    float                player_x;
    float                player_z;
    float                time_s;
    bool                 has_player;
    bool                 can_reveal;
    bool                 live_specs;
    const HordeArchSpec *specs;
    uint32_t             spec_count;
} CxView;

static void cx_resolve_view(const EdCodex *c, const EdCodexSnapshot *s, CxView *v) {
    memset(v, 0, sizeof(*v));
    v->active_arrow = 0xFFu;
    v->arrows_mask  = (1u << ARROW_STARLIGHT);

    for (uint32_t i = 0u; i < ED_CODEX_SHRINE_COUNT; ++i) {
        v->shrine_x[i] = k_shrine_meta[i].x;
        v->shrine_y[i] = k_shrine_meta[i].y;
        v->shrine_z[i] = k_shrine_meta[i].z;
        v->shrine_phase[i] = SHRINE_PHASE_DORMANT;
    }

    bool sandbox_or_ed = false;
    if (s) {
        v->shrines_lit  |= (s->shrines_lit_mask & 0xFu);
        v->relics_mask  |= (s->relics_mask & 0x3FFu);
        v->arrows_mask  |= (s->unlocked_arrows_mask & BOW_ARROW_MASK_ALL);
        v->secrets_mask |= s->secrets_mask;
        v->horde_alive   = s->horde_alive;
        v->ally_alive    = s->ally_alive;
        v->freed_count   = s->freed_count;
        v->player_x      = s->player_x;
        v->player_z      = s->player_z;
        v->has_player    = s->has_player;
        v->time_s        = isfinite(s->time_s) ? s->time_s : 0.0f;
        if (s->chapter >= 1u && s->chapter <= 5u) v->chapter = s->chapter;
        if (s->is_sandbox || s->is_editor) sandbox_or_ed = true;

        if (s->hud) {
            const BowHudState *h = s->hud;
            v->shrines_lit |= (h->shrines_lit_mask & 0xFu);
            v->relics_mask |= (h->relics_mask & 0x3FFu);
            v->arrows_mask |= (h->unlocked_mask & BOW_ARROW_MASK_ALL);
            for (uint32_t i = 0u; i < ED_CODEX_ARROW_COUNT; ++i) {
                uint32_t fl = (h->arrow_meta[i] >> AMETA_FLAGS_SHIFT) & 0xFFu;
                if ((fl & AMETA_FLAG_UNLOCKED) != 0u) v->arrows_mask |= (1u << i);
            }
            if (h->arrow_kind < ED_CODEX_ARROW_COUNT) v->active_arrow = h->arrow_kind;
            if (h->chapter >= 1u && h->chapter <= 5u && h->chapter > v->chapter) {
                v->chapter = h->chapter;
            }
            if (v->ally_alive == 0u)  v->ally_alive  = h->ally_count;
            if (v->freed_count == 0u) v->freed_count = h->freed_count;
            if (v->time_s == 0.0f && isfinite(h->elapsed_s)) v->time_s = h->elapsed_s;
            if (h->mode == BOW_MODE_SANDBOX ||
                (h->run_flags & RUN_FLAG_SANDBOX) != 0u ||
                (h->hud_flags & HUD_FLAG_DRAWER_OPEN) != 0u) {
                sandbox_or_ed = true;
            }
        }

        if (s->save) {
            v->shrines_lit  |= (s->save->shrines_lit & 0xFu);
            v->relics_mask  |= (s->save->relics_mask & 0x3FFu);
            v->relics_seen  |= (s->save->ever_relics & 0x3FFu);
            v->arrows_mask  |= (s->save->arrow_mask & BOW_ARROW_MASK_ALL);
            v->secrets_mask |= s->save->secrets_mask;
        }

        if (s->shrines && s->shrine_count > 0u) {
            uint32_t n = s->shrine_count > ED_CODEX_SHRINE_COUNT
                       ? ED_CODEX_SHRINE_COUNT : s->shrine_count;
            for (uint32_t i = 0u; i < n; ++i) {
                const BowShrine *sh = &s->shrines[i];
                uint32_t idx = (sh->id < ED_CODEX_SHRINE_COUNT) ? sh->id : i;
                if (isfinite(sh->px) && isfinite(sh->py) && isfinite(sh->pz) &&
                    (sh->px != 0.0f || sh->pz != 0.0f)) {
                    v->shrine_x[idx] = sh->px;
                    v->shrine_y[idx] = sh->py;
                    v->shrine_z[idx] = sh->pz;
                }
                v->shrine_phase[idx] = sh->phase;
                if (sh->phase == SHRINE_PHASE_LIT) {
                    v->shrines_lit |= (1u << idx);
                }
            }
        }

        if (s->relics && s->relic_count > 0u) {
            uint32_t n = s->relic_count > ED_CODEX_RELIC_COUNT
                       ? ED_CODEX_RELIC_COUNT : s->relic_count;
            for (uint32_t i = 0u; i < n; ++i) {
                const BowRelic *rl = &s->relics[i];
                uint32_t idx = (rl->id < ED_CODEX_RELIC_COUNT) ? rl->id : i;
                if ((rl->flags & RELIC_FLAG_COLLECTED) != 0u) {
                    v->relics_mask |= (1u << idx);
                }
                if ((rl->flags & RELIC_FLAG_DISCOVERED) != 0u) {
                    v->relics_seen |= (1u << idx);
                }
            }
        }

        if (s->arch_specs && s->arch_spec_count > 0u) {
            v->specs      = s->arch_specs;
            v->spec_count = s->arch_spec_count;
            v->live_specs = true;
        }

        v->can_reveal = sandbox_or_ed || !s->strict_story || c->reveal_all;
    } else {
        v->can_reveal = true;
    }

    for (uint32_t i = 0u; i < ED_CODEX_SHRINE_COUNT; ++i) {
        if ((v->shrines_lit & (1u << i)) != 0u) {
            v->shrine_phase[i] = SHRINE_PHASE_LIT;
            v->arrows_mask |= (1u << k_shrine_meta[i].unlock_arrow);
        }
    }

    v->relics_seen  |= v->relics_mask;
    v->shrines_count = cx_popcount(v->shrines_lit & 0xFu);
    v->relics_count  = cx_popcount(v->relics_mask & 0x3FFu);
    v->arrows_count  = cx_popcount(v->arrows_mask & BOW_ARROW_MASK_ALL);

    uint32_t inferred_ch = v->shrines_count + 1u;
    if (inferred_ch > 5u) inferred_ch = 5u;
    if (v->chapter < inferred_ch) v->chapter = inferred_ch;
}

static const HordeArchSpec *cx_spec_for(const CxView *v, uint32_t arch_id) {
    if (arch_id >= HORDE_ARCH_COUNT) arch_id = 0u;
    if (v->specs && arch_id < v->spec_count && v->specs[arch_id].hp > 0) {
        return &v->specs[arch_id];
    }
    return &k_default_arch_specs[arch_id];
}

static bool cx_chapter_unlocked(const EdCodex *c, const CxView *v, uint32_t idx) {
    return c->reveal_all || (idx == 0u) || (v->chapter >= (idx + 1u));
}

static bool cx_entry_unlocked(const EdCodex *c, const CxView *v, uint32_t idx) {
    if (c->reveal_all) return true;
    if (idx >= ED_CODEX_ENTRY_COUNT) return false;
    const EdCodexLoreItem *it = &c->entries[idx];
    if (it->lore_id == 20u) return true; /* South Overlook opening stele */
    if (it->lore_id == 14u) {
        return ((v->arrows_mask & (1u << ARROW_RIME)) != 0u) ||
               ((v->secrets_mask & (1u << 1u)) != 0u);
    }
    if (it->relic_idx >= 0 && it->relic_idx < (int32_t)ED_CODEX_RELIC_COUNT) {
        return (v->relics_seen & (1u << (uint32_t)it->relic_idx)) != 0u;
    }
    return false;
}

/* -------------------------------------------------------------------------- */
/* 4. Built-In Lore Defaults & JSON Loader                                    */
/* -------------------------------------------------------------------------- */

static void cx_populate_defaults(EdCodex *c) {
    cx_copy(c->title_name,     sizeof(c->title_name),     "SUNSTRING");
    cx_copy(c->title_epigraph, sizeof(c->title_epigraph), "THE HELD HOUR");
    cx_copy(c->lore_source,    sizeof(c->lore_source),    "built-in");
    c->lore_from_file = false;

    static const struct {
        uint32_t id; const char *num, *title, *sub, *body;
    } k_ch[ED_CODEX_CHAPTER_COUNT] = {
        { 1u, "I", "THE STILLED MEADOW", "Four chords hold the sky.",
          "Above Solen Vale, the Helion Orrery hangs motionless inside a ring of "
          "amber light. Four bronze cleats nail the last warm afternoon to the "
          "earth. You wake on the South Overlook with a bow strung in stolen "
          "sunlight and no memory of whose hands tied the knots." },
        { 2u, "II", "WHAT THE WATER KEEPS", "The valley does not blink.",
          "The first chain parts and the grass remembers how to bend. In the "
          "hollow below, Mirror Tarn lies flat as poured obsidian, cradling a "
          "sunken fourth ring and the quiet reflection of a sky that has waited "
          "four hundred autumns to grow dark." },
        { 3u, "III", "THE UNFINISHED WING", "They were never lanterns.",
          "High on Wind Ridge the chimes answer your string, and the shapes "
          "wheeling against the brass clouds wheel closer. The Unspent do not "
          "march out of spite—they are all the seasons and watchers barred from "
          "passing through the gate of dusk." },
        { 4u, "IV", "THE SEVENTH NAME", "Remember why you forgot.",
          "Six towers bore six names: Orin, Maren, Tove, Sela, Bram, and Vael. "
          "The seventh stone was scraped bare by its own keeper, who washed their "
          "grief in the Tarn so their fingers would stay steady when the hour "
          "finally had to be cut loose." },
        { 5u, "V", "LOOSE THE SUN", "Let the evening pass.",
          "All four cleats stand unbound. Beneath the Meridian Arch, Vael holds "
          "the final vow against a velvet eclipse and a blazing blood-gold "
          "corona. Behind you, the Dawn Legion lifts ivory shields. Draw once "
          "more—not to keep the day, but to grant it tomorrow." }
    };
    for (uint32_t i = 0u; i < ED_CODEX_CHAPTER_COUNT; ++i) {
        c->chapters[i].id = k_ch[i].id;
        cx_copy(c->chapters[i].num,   sizeof(c->chapters[i].num),   k_ch[i].num);
        cx_copy(c->chapters[i].title, sizeof(c->chapters[i].title), k_ch[i].title);
        cx_copy(c->chapters[i].sub,   sizeof(c->chapters[i].sub),   k_ch[i].sub);
        cx_copy(c->chapters[i].body,  sizeof(c->chapters[i].body),  k_ch[i].body);
    }

    static const struct {
        uint32_t id; int32_t ridx; EdCodexEntryKind kind; float x, y, z;
        const char *code, *title, *zone, *blessing, *hint, *line, *note;
    } k_it[ED_CODEX_ENTRY_COUNT] = {
        { 20u, -1, ED_CODEX_ENTRY_STELE, 2.5f, 4.05f, 29.5f,
          "M0", "SOUTH OVERLOOK", "Sunlit Overlook",
          "Opening Waystone · Inscribed beside the trailhead",
          "Stands just north of where you wake on the South Overlook.",
          "Count the shadows beneath the pine. They have not moved in four hundred autumns.",
          "Weathered limestone etched with a single bowstring arc pointing north "
          "toward the Meridian Arch. Beneath the moss, the chisel marks are still "
          "warm to the touch." },
        { 21u, 0, ED_CODEX_ENTRY_RELIC, 13.0f, 9.24f, 25.6f,
          "R1", "TWIN-STRING", "Sunlit Overlook · Tower I",
          "Perfect Draw looses a twin starlight arrow",
          "Crowning the First Watchtower east of the opening path.",
          "First Tower, Orin: We swore no child of Solen would learn the word for cold.",
          "Two braided cords of pale gold wound on an ivory spool. Orin drew the "
          "first anchor-line himself, swearing the winter outside the ridge would "
          "never cross the meadow." },
        { 22u, 1, ED_CODEX_ENTRY_RELIC, -14.0f, 8.83f, 18.8f,
          "R2", "GALE STRIDE", "Sunlit Overlook · Tower II",
          "Empowers double-jump, Gale-Dash, and sprint stride",
          "Atop the Second Watchtower overlooking the western approach.",
          "Second Tower, Maren: We broke the western spans at dusk. Nothing came home.",
          "A pair of bronze ankle-clasps feathered with sun-bleached reed. Maren "
          "kept watch over the severed bridge long after the embers stopped "
          "drifting across the gorge." },
        { 23u, 2, ED_CODEX_ENTRY_RELIC, -24.0f, 2.99f, -18.5f,
          "R3", "STARLIGHT SIPHON", "Mirror Tarn · West Reeds",
          "Restores vitality whenever an Unspent is freed",
          "Resting among the mossy reeds along Mirror Tarn's western shore.",
          "Do not mourn the quiet water. It cradles the Fourth Ring and tomorrow's sky.",
          "A hollow silver-bronze chalice that catches stray motes of released "
          "light. Each freed spirit returns a breath of warmth to the archer who "
          "unmade its tether." },
        { 24u, 3, ED_CODEX_ENTRY_RELIC, 54.0f, 7.94f, 28.0f,
          "R4", "ZEPHYR QUIVER", "Amber Grove · Tower III",
          "Faster bow draw and reduced Focus-Time drain",
          "Tucked deep in the saffron birch behind Hearth-Cleat.",
          "Third Tower, Tove: A beast that cannot rot grows heavy with unspent gold.",
          "Supple ochre leather lined with dry birch-leaf ash. Tove was the first "
          "to chart the Blight Beetles swelling along the grove's warm floor." },
        { 25u, 4, ED_CODEX_ENTRY_RELIC, 56.0f, 10.60f, -42.0f,
          "R5", "SUNFIRE HEART", "Wind Ridge · Tower V",
          "Increases max HP, blast radius, and Solar charge",
          "High on the far northeastern crest past Ridge-Cleat.",
          "Fifth Tower, Bram: Forgive us—we loved the last warm hour more than the living.",
          "A caged ember of burnished bronze that pulses like a slow drum. Even "
          "in the thin wind of the upper ridge, snow has never touched its rim." },
        { 26u, 5, ED_CODEX_ENTRY_RELIC, 6.5f, 8.50f, -13.0f,
          "R6", "TEMPEST ECHO", "Central Vale · Tower VII",
          "Critical weakpoint hits fork a chaining storm arc",
          "Perched atop the central watchtower between the Tarn and the Arch.",
          "Seventh Tower—name scraped clean. Only a bow leaned here, strung with stolen light.",
          "A notched tuning-ring scarred by lightning and a hurried knife. The "
          "stone dust beneath the erased name still smells of rain that never fell." },
        { 27u, 6, ED_CODEX_ENTRY_RELIC, -48.0f, 8.12f, 16.0f,
          "R7", "VORTEX LENS", "Mirror Tarn · West Bluff",
          "Widens Vortex pull and elemental combo blast radius",
          "High on the western bluff overlooking the quiet Tarn.",
          "Fourth Tower, Sela: The ash-born do not hate the light. They are only cold.",
          "A ring of ground obsidian fitted inside a brass gimbal. Looking through "
          "it bends candle-flames inward, as though every spark longed to gather." },
        { 28u, 7, ED_CODEX_ENTRY_RELIC, -6.0f, 3.18f, 60.0f,
          "R8", "IRONWOOD SPINE", "Sunlit Overlook · Far South",
          "Widens Perfect Release window, arrow speed, and pierce",
          "Behind the trailhead, near the southern rim of the meadow.",
          "First draw backward; even the sun retreats in order to rise.",
          "A seasoned riser-brace cut from the last winter-hardened oak of Solen. "
          "It remembers how to bend without breaking when the string pulls tight." },
        { 29u, 8, ED_CODEX_ENTRY_RELIC, 18.0f, 3.45f, -74.0f,
          "R9", "HELION PENDULUM", "Rift Sanctum · North Rim",
          "Refunds cooldowns and widens Orrery shockwaves",
          "Beyond the Meridian Arch, in the scorched northern hollow.",
          "Sixth Tower, Vael: I stand beneath the Arch until the Seventh returns with colder hands.",
          "A heavy brass plumb-bob cast to swing once per sunset. For four hundred "
          "years it has hung straight down, waiting for a single nudge." },
        { 30u, 9, ED_CODEX_ENTRY_RELIC, 0.0f, 14.90f, -48.0f,
          "R10", "SOLSTICE PRISM", "Meridian Arch · Crown",
          "Adds +2 Gale Volley arrows and slows combo decay",
          "Resting high upon the crown of the Meridian Arch itself.",
          "A dawn cannot enter a room that refuses to empty. Loose, and let it pass.",
          "A faceted lens of pale amber glass set squarely beneath Helion's "
          "turning rings. It splits a single shaft of noon into a quiet chorus." },
        { 14u, -1, ED_CODEX_ENTRY_STELE, -11.0f, -1.45f, -6.0f,
          "S0", "FOURTH RING", "Mirror Tarn · Submerged",
          "Attunes Astral-Rime [6] · Hidden Sanctum Stele",
          "Sleeps beneath the dark glass at the heart of Mirror Tarn.",
          "Here sleeps the first frost of four hundred years. It is kind.",
          "When the Six bound Helion, the fourth gimbal ring slipped free and "
          "sank into the Tarn. Around its bronze rim clings a gentle, silver-ivory "
          "rime—proof that winter was never the enemy." }
    };
    for (uint32_t i = 0u; i < ED_CODEX_ENTRY_COUNT; ++i) {
        EdCodexLoreItem *d = &c->entries[i];
        d->lore_id   = k_it[i].id;
        d->relic_idx = k_it[i].ridx;
        d->kind      = k_it[i].kind;
        d->x         = k_it[i].x;
        d->y         = k_it[i].y;
        d->z         = k_it[i].z;
        cx_copy(d->code,     sizeof(d->code),     k_it[i].code);
        cx_copy(d->title,    sizeof(d->title),    k_it[i].title);
        cx_copy(d->zone,     sizeof(d->zone),     k_it[i].zone);
        cx_copy(d->blessing, sizeof(d->blessing), k_it[i].blessing);
        cx_copy(d->hint,     sizeof(d->hint),     k_it[i].hint);
        cx_copy(d->line,     sizeof(d->line),     k_it[i].line);
        cx_copy(d->note,     sizeof(d->note),     k_it[i].note);
    }

    static const struct {
        uint32_t id; const char *title, *tag, *line;
    } k_sh[ED_CODEX_SHRINE_COUNT] = {
        { 10u, "HEARTH-CLEAT", "SOLAR FLARE ATTUNED",
          "We nailed noon to the meadow; even the moss is tired of burning." },
        { 11u, "RIDGE-CLEAT", "GALE VOLLEY ATTUNED",
          "Borrow the updraft, hold your breath, and ring the sky awake." },
        { 12u, "TARN-CLEAT", "STORM ARC ATTUNED",
          "What we called a lantern was a snare holding back a sigh." },
        { 13u, "SPIRE-CLEAT", "RIFT VORTEX ATTUNED",
          "You washed your grief in the Tarn so your aim would not shake." }
    };
    for (uint32_t i = 0u; i < ED_CODEX_SHRINE_COUNT; ++i) {
        c->shrines[i].lore_id = k_sh[i].id;
        cx_copy(c->shrines[i].title, sizeof(c->shrines[i].title), k_sh[i].title);
        cx_copy(c->shrines[i].tag,   sizeof(c->shrines[i].tag),   k_sh[i].tag);
        cx_copy(c->shrines[i].line,  sizeof(c->shrines[i].line),  k_sh[i].line);
    }
}

static bool cx_apply_lore_dict(EdCodex *c, NSDictionary *root) {
    if (![root isKindOfClass:[NSDictionary class]]) return false;

    NSDictionary *title = root[@"title"];
    if ([title isKindOfClass:[NSDictionary class]]) {
        cx_copy_ns(c->title_name,     sizeof(c->title_name),     title[@"name"]);
        cx_copy_ns(c->title_epigraph, sizeof(c->title_epigraph), title[@"epigraph"]);
    }

    NSDictionary *chapters = root[@"chapters"];
    if ([chapters isKindOfClass:[NSDictionary class]]) {
        for (uint32_t i = 0u; i < ED_CODEX_CHAPTER_COUNT; ++i) {
            NSString *key = [NSString stringWithFormat:@"%u", c->chapters[i].id];
            NSDictionary *ch = chapters[key];
            if ([ch isKindOfClass:[NSDictionary class]]) {
                cx_copy_ns(c->chapters[i].num,   sizeof(c->chapters[i].num),   ch[@"num"]);
                cx_copy_ns(c->chapters[i].title, sizeof(c->chapters[i].title), ch[@"title"]);
                cx_copy_ns(c->chapters[i].sub,   sizeof(c->chapters[i].sub),   ch[@"sub"]);
                cx_copy_ns(c->chapters[i].body,  sizeof(c->chapters[i].body),  ch[@"body"]);
            }
        }
    }

    NSDictionary *shrines = root[@"shrines"];
    if ([shrines isKindOfClass:[NSDictionary class]]) {
        for (uint32_t i = 0u; i < ED_CODEX_SHRINE_COUNT; ++i) {
            NSString *key = [NSString stringWithFormat:@"%u", c->shrines[i].lore_id];
            NSDictionary *sh = shrines[key];
            if ([sh isKindOfClass:[NSDictionary class]]) {
                cx_copy_ns(c->shrines[i].title, sizeof(c->shrines[i].title), sh[@"title"]);
                cx_copy_ns(c->shrines[i].tag,   sizeof(c->shrines[i].tag),   sh[@"tag"]);
                cx_copy_ns(c->shrines[i].line,  sizeof(c->shrines[i].line),  sh[@"line"]);
            }
        }
        /* Fourth Ring (id 14) also feeds the 12th Chronicle stele entry. */
        NSDictionary *r4 = shrines[@"14"];
        if ([r4 isKindOfClass:[NSDictionary class]]) {
            for (uint32_t i = 0u; i < ED_CODEX_ENTRY_COUNT; ++i) {
                if (c->entries[i].lore_id == 14u) {
                    cx_copy_ns(c->entries[i].title, sizeof(c->entries[i].title), r4[@"title"]);
                    cx_copy_ns(c->entries[i].line,  sizeof(c->entries[i].line),  r4[@"line"]);
                }
            }
        }
    }

    NSDictionary *monoliths = root[@"monoliths"];
    if ([monoliths isKindOfClass:[NSDictionary class]]) {
        for (uint32_t i = 0u; i < ED_CODEX_ENTRY_COUNT; ++i) {
            NSString *key = [NSString stringWithFormat:@"%u", c->entries[i].lore_id];
            NSDictionary *m = monoliths[key];
            if ([m isKindOfClass:[NSDictionary class]]) {
                cx_copy_ns(c->entries[i].title, sizeof(c->entries[i].title), m[@"title"]);
                cx_copy_ns(c->entries[i].line,  sizeof(c->entries[i].line),  m[@"line"]);
                cx_copy_ns(c->entries[i].note,  sizeof(c->entries[i].note),  m[@"note"]);
            }
        }
    }
    return true;
}

bool ed_codex_load_lore(EdCodex *c, const char *path_or_null) {
    if (!c) return false;
    cx_populate_defaults(c);

    @autoreleasepool {
        NSMutableArray<NSString *> *candidates = [NSMutableArray arrayWithCapacity:10];
        if (path_or_null && path_or_null[0] != '\0') {
            NSString *p = [NSString stringWithUTF8String:path_or_null];
            if (p) [candidates addObject:p];
        } else {
            [candidates addObject:@"assets/lore.json"];
            [candidates addObject:@"assets/levels/lore.json"];
            [candidates addObject:@"bow/assets/lore.json"];
            [candidates addObject:@"bow/assets/levels/lore.json"];
            [candidates addObject:@"../assets/lore.json"];
            [candidates addObject:@"../assets/levels/lore.json"];
            NSString *exeDir = [[NSBundle mainBundle] bundlePath];
            if (exeDir.length > 0) {
                [candidates addObject:[exeDir stringByAppendingPathComponent:@"assets/lore.json"]];
                [candidates addObject:[exeDir stringByAppendingPathComponent:@"assets/levels/lore.json"]];
                [candidates addObject:[exeDir stringByAppendingPathComponent:@"Contents/Resources/assets/levels/lore.json"]];
                [candidates addObject:[exeDir stringByAppendingPathComponent:@"../assets/levels/lore.json"]];
            }
        }

        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *path in candidates) {
            if (![fm fileExistsAtPath:path]) continue;
            NSData *data = [NSData dataWithContentsOfFile:path];
            if (!data || data.length == 0) continue;
            NSError *err = nil;
            id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
            if (!err && [json isKindOfClass:[NSDictionary class]]) {
                if (cx_apply_lore_dict(c, (NSDictionary *)json)) {
                    c->lore_from_file = true;
                    cx_copy(c->lore_source, sizeof(c->lore_source), [path UTF8String]);
                    return true;
                }
            }
        }
    }
    return false;
}

void ed_codex_init(EdCodex *c) {
    if (!c) return;
    memset(c, 0, sizeof(*c));
    c->initialized = true;
    c->tab         = ED_CODEX_TAB_CHRONICLE;
    (void)ed_codex_load_lore(c, NULL);
}

static void cx_ensure_init(EdCodex *c) {
    if (!c->initialized) {
        bool keep_open   = c->modal_open;
        bool keep_reveal = c->reveal_all;
        EdCodexTab keep_tab = (c->tab < ED_CODEX_TAB_COUNT) ? c->tab : ED_CODEX_TAB_CHRONICLE;
        ed_codex_init(c);
        c->modal_open = keep_open;
        c->reveal_all = keep_reveal;
        c->tab        = keep_tab;
    }
}

void ed_codex_open(EdCodex *c, EdCodexTab tab) {
    if (!c) return;
    cx_ensure_init(c);
    if (tab < ED_CODEX_TAB_COUNT) c->tab = tab;
    c->modal_open  = true;
    c->open_frames = 0u;
}

void ed_codex_close(EdCodex *c) {
    if (!c) return;
    c->modal_open  = false;
    c->open_frames = 0u;
}

bool ed_codex_toggle(EdCodex *c) {
    if (!c) return false;
    cx_ensure_init(c);
    c->modal_open  = !c->modal_open;
    c->open_frames = 0u;
    return c->modal_open;
}

void ed_codex_set_reveal_all(EdCodex *c, bool reveal) {
    if (!c) return;
    c->reveal_all = reveal;
}

bool ed_codex_handle_hotkey(EdCodex *c, const EdInput *in) {
    if (!c || !in) return false;
    if (in->mods != ED_MOD_NONE) return false;
    if (ed_ui_is_text_active()) return false;
    if (ed_ui_key_pressed(in, ED_KEY_J)) {
        (void)ed_codex_toggle(c);
        return true;
    }
    return false;
}

/* -------------------------------------------------------------------------- */
/* 5. Drawing & Interaction Helpers                                           */
/* -------------------------------------------------------------------------- */

static bool cx_hit_rect(const EdInput *in, EdRect r, EdRect clip, bool *out_hov) {
    EdRect vis = ed_ui_rect_intersect(r, clip);
    bool hov = (in != NULL) && vis.w > 0.0f && vis.h > 0.0f &&
               ed_ui_rect_contains(vis, in->mx, in->my);
    if (out_hov) *out_hov = hov;
    if (hov) ed_ui_set_cursor_hint(ED_CURSOR_HAND);
    return hov && ((in->pressed & ED_MB_LEFT) != 0u);
}

static void cx_apply_scroll(const EdInput *in, EdRect area, float content_h, float *scroll) {
    float max_s = fmaxf(0.0f, content_h - area.h);
    if (in && ed_ui_rect_contains(area, in->mx, in->my) && fabsf(in->scroll_y) > 0.001f) {
        float step = in->precise_scroll ? 1.0f : 28.0f;
        *scroll -= in->scroll_y * step;
    }
    *scroll = cx_clampf(*scroll, 0.0f, max_s);
}

static void cx_draw_scrollbar(EdRect area, float content_h, float scroll) {
    if (content_h <= area.h + 1.0f || area.h < 24.0f) return;
    float track_w = 3.0f;
    EdRect track = { area.x + area.w - track_w - 2.0f, area.y + 4.0f,
                     track_w, area.h - 8.0f };
    float frac   = cx_clampf(area.h / content_h, 0.14f, 1.0f);
    float th     = fmaxf(18.0f, track.h * frac);
    float max_s  = content_h - area.h;
    float t      = max_s > 0.0f ? cx_clampf(scroll / max_s, 0.0f, 1.0f) : 0.0f;
    EdRect thumb = { track.x, track.y + (track.h - th) * t, track_w, th };
    ed_ui_draw_rect(track, 1.5f, 0x22FFFFFFu, 0u, 0.0f);
    ed_ui_draw_rect(thumb, 1.5f, 0x88D4A24Cu, 0u, 0.0f);
}

static float cx_draw_pill(float x, float y, float h, const char *text,
                          uint32_t bg, uint32_t border, uint32_t fg, bool right_align) {
    if (!text || !text[0]) return 0.0f;
    float tw = ed_ui_measure_text(text, ED_FONT_UI_SM);
    float w  = ceilf(tw + 14.0f);
    float px = right_align ? (x - w) : x;
    EdRect r = { px, y, w, h };
    ed_ui_draw_rect(r, h * 0.5f, bg, border, (border >> 24u) ? 0.75f : 0.0f);
    ed_ui_label_at(r, text, ED_FONT_UI_SM, fg, 0);
    return w;
}

static void cx_draw_ornament_rule(float x, float y, float w, uint32_t line_col, uint32_t gem_col) {
    if (w < 20.0f) return;
    float dpr = ed_ui_get_dpr();
    float sy  = ed_ui_snap_pt(y, dpr);
    float cx  = x + w * 0.5f;
    float gap = 9.0f;
    ed_ui_draw_line((EdVec2){ x, sy }, (EdVec2){ cx - gap, sy }, 0.75f, line_col, false);
    ed_ui_draw_line((EdVec2){ cx + gap, sy }, (EdVec2){ x + w, sy }, 0.75f, line_col, false);
    ed_ui_draw_diamond((EdVec2){ cx, sy }, 3.5f, gem_col, 0u, 0.0f);
}

static void cx_draw_folio_frame(EdRect r, float rad, uint32_t fill, uint32_t border, bool corners) {
    ed_ui_draw_rect(r, rad, fill, border, 1.0f);
    if (r.w > 24.0f && r.h > 24.0f) {
        EdRect inner = { r.x + 4.0f, r.y + 4.0f, r.w - 8.0f, r.h - 8.0f };
        ed_ui_draw_rect(inner, fmaxf(2.0f, rad - 2.0f), 0u, CX_COL_GOLD_SUBTLE, 0.75f);
        if (corners) {
            float o = 4.0f;
            ed_ui_draw_diamond((EdVec2){ r.x + o,       r.y + o },       2.4f, CX_COL_GOLD_DIM, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ r.x + r.w - o, r.y + o },       2.4f, CX_COL_GOLD_DIM, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ r.x + o,       r.y + r.h - o }, 2.4f, CX_COL_GOLD_DIM, 0u, 0.0f);
            ed_ui_draw_diamond((EdVec2){ r.x + r.w - o, r.y + r.h - o }, 2.4f, CX_COL_GOLD_DIM, 0u, 0.0f);
        }
    }
}

/* Word-wraps `text` into `max_w` using `ed_ui_measure_text`. If `draw` is false,
 * only computes and returns the total height in logical points. */
static float cx_draw_wrapped(float x, float y, float max_w, float line_h,
                             const char *text, EdFontId font, uint32_t col,
                             int align, int max_lines, bool draw) {
    if (!text || !text[0] || max_w <= 12.0f) return 0.0f;

    char line[512];
    const char *p = text;
    int lines = 0;
    float cy = y;

    while (*p != '\0') {
        while (*p == ' ' || *p == '\t') ++p;
        if (*p == '\n') {
            ++p;
            cy += line_h * 0.65f;
            continue;
        }
        if (*p == '\0') break;

        size_t len = 0u;
        line[0] = '\0';

        while (*p != '\0' && *p != '\n') {
            const char *ws = p;
            while (*ws == ' ' || *ws == '\t') ++ws;
            if (*ws == '\0' || *ws == '\n') { p = ws; break; }
            const char *we = ws;
            while (*we != '\0' && *we != ' ' && *we != '\t' && *we != '\n') ++we;
            size_t wlen = (size_t)(we - ws);

            size_t need = (len > 0u ? 1u : 0u) + wlen;
            if (len + need >= sizeof(line)) break;

            char cand[512];
            size_t clen = len;
            if (len > 0u) {
                memcpy(cand, line, len);
                cand[clen++] = ' ';
            }
            memcpy(cand + clen, ws, wlen);
            clen += wlen;
            cand[clen] = '\0';

            if (len > 0u && ed_ui_measure_text(cand, font) > max_w) {
                break;
            }
            memcpy(line, cand, clen + 1u);
            len = clen;
            p = we;
        }

        if (len == 0u) break;
        if (draw) {
            ed_ui_label_at((EdRect){ x, cy, max_w, line_h }, line, font, col, align);
        }
        cy += line_h;
        ++lines;
        if (max_lines > 0 && lines >= max_lines) break;
        if (*p == '\n') ++p;
    }
    return cy - y;
}

static void cx_draw_stat_bar(float x, float y, float w, float h,
                             const char *label, const char *val_str,
                             float frac_lo, float frac_hi, uint32_t fill_col,
                             float label_w, float val_w) {
    ed_ui_label_at((EdRect){ x, y, label_w, h }, label, ED_FONT_UI_SM, CX_COL_STONE, -1);
    float bx = x + label_w + 4.0f;
    float bw = fmaxf(20.0f, w - label_w - val_w - 10.0f);
    float bh = 6.0f;
    float by = y + (h - bh) * 0.5f;

    ed_ui_draw_rect((EdRect){ bx, by, bw, bh }, 3.0f, CX_COL_VOID, CX_COL_GOLD_SUBTLE, 0.5f);
    float hi = cx_clampf(frac_hi, 0.0f, 1.0f);
    float lo = cx_clampf(frac_lo, 0.0f, hi);
    if (hi > 0.005f) {
        if (lo > 0.005f && lo < hi - 0.01f) {
            /* Range bar (e.g. speed_min .. speed_max) */
            ed_ui_draw_rect((EdRect){ bx, by, fmaxf(4.0f, bw * hi), bh },
                            3.0f, cx_alpha(fill_col, 0.45f), 0u, 0.0f);
            ed_ui_draw_rect((EdRect){ bx, by, fmaxf(4.0f, bw * lo), bh },
                            3.0f, fill_col, 0u, 0.0f);
        } else {
            ed_ui_draw_rect((EdRect){ bx, by, fmaxf(4.0f, bw * hi), bh },
                            3.0f, fill_col, 0u, 0.0f);
        }
    }
    if (val_str && val_w > 0.0f) {
        ed_ui_label_at((EdRect){ bx + bw + 6.0f, y, val_w, h },
                       val_str, ED_FONT_MONO, CX_COL_IVORY, 1);
    }
}

static void cx_draw_orrery_emblem(EdVec2 c, float r, float time_s, uint32_t col) {
    float pulse = 0.85f + 0.15f * sinf(time_s * 2.1f);
    ed_ui_draw_circle(c, r, 0u, cx_alpha(col, 0.55f), 1.0f);
    ed_ui_draw_circle(c, r * 0.64f, 0u, cx_alpha(col, 0.80f), 0.9f);
    ed_ui_draw_line((EdVec2){ c.x - r * 1.25f, c.y },
                    (EdVec2){ c.x + r * 1.25f, c.y }, 0.75f, cx_alpha(col, 0.45f), false);
    ed_ui_draw_diamond(c, r * 0.34f * pulse, col, 0u, 0.0f);
}

static void cx_draw_creature_sigil(EdVec2 c, float r, uint32_t arch_id, bool is_ally) {
    uint32_t ring = is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON;
    uint32_t core = is_ally ? CX_COL_DAWN        : CX_COL_EMBER;
    uint32_t bg   = is_ally ? 0x22F5C96Bu        : 0x26C93B42u;

    ed_ui_draw_circle(c, r, bg, cx_alpha(ring, 0.75f), 1.25f);
    ed_ui_draw_circle(c, r * 0.78f, 0u, cx_alpha(ring, 0.30f), 0.75f);

    switch (arch_id) {
        case HORDE_ARCH_SKITTERER: /* swift chevron-diamond */
            ed_ui_draw_diamond(c, r * 0.42f, core, ring, 1.0f);
            ed_ui_draw_line((EdVec2){ c.x - r * 0.55f, c.y + r * 0.20f },
                            (EdVec2){ c.x, c.y - r * 0.48f }, 1.2f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x + r * 0.55f, c.y + r * 0.20f },
                            (EdVec2){ c.x, c.y - r * 0.48f }, 1.2f, ring, false);
            break;
        case HORDE_ARCH_STALKER: /* antlered spire */
            ed_ui_draw_line((EdVec2){ c.x, c.y + r * 0.55f },
                            (EdVec2){ c.x, c.y - r * 0.25f }, 1.4f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y - r * 0.15f },
                            (EdVec2){ c.x - r * 0.48f, c.y - r * 0.58f }, 1.2f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y - r * 0.15f },
                            (EdVec2){ c.x + r * 0.48f, c.y - r * 0.58f }, 1.2f, ring, false);
            ed_ui_draw_diamond((EdVec2){ c.x, c.y - r * 0.05f }, r * 0.24f, core, 0u, 0.0f);
            break;
        case HORDE_ARCH_MANTA: /* wide swept wings */
            ed_ui_draw_line((EdVec2){ c.x - r * 0.68f, c.y - r * 0.12f },
                            (EdVec2){ c.x, c.y + r * 0.18f }, 1.6f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x + r * 0.68f, c.y - r * 0.12f },
                            (EdVec2){ c.x, c.y + r * 0.18f }, 1.6f, ring, false);
            ed_ui_draw_diamond(c, r * 0.26f, core, 0u, 0.0f);
            break;
        case HORDE_ARCH_BEARER: /* volatile magma-back orb */
            ed_ui_draw_circle(c, r * 0.46f, cx_alpha(core, 0.45f), core, 1.3f);
            ed_ui_draw_diamond(c, r * 0.22f, CX_COL_GOLD_BRIGHT, 0u, 0.0f);
            break;
        case HORDE_ARCH_COLOSSUS: /* heavy double-framed bastion */
            ed_ui_draw_rect((EdRect){ c.x - r * 0.42f, c.y - r * 0.42f, r * 0.84f, r * 0.84f },
                            3.0f, 0x44000000u, ring, 1.5f);
            ed_ui_draw_diamond(c, r * 0.32f, core, CX_COL_GOLD_BRIGHT, 0.8f);
            break;
        case HORDE_ARCH_RIFT_ARCHON: /* eclipse halo */
            ed_ui_draw_circle(c, r * 0.48f, CX_COL_VOID, CX_COL_VORTEX, 1.5f);
            ed_ui_draw_diamond((EdVec2){ c.x, c.y - r * 0.56f }, r * 0.18f, core, 0u, 0.0f);
            ed_ui_draw_diamond(c, r * 0.20f, CX_COL_CRIMSON_HI, 0u, 0.0f);
            break;
        case HORDE_ARCH_DAWN_SENTINEL: /* radiant shield & sun-diamond */
            ed_ui_draw_diamond(c, r * 0.54f, 0x33F5C96Bu, ring, 1.4f);
            ed_ui_draw_line((EdVec2){ c.x, c.y - r * 0.54f },
                            (EdVec2){ c.x, c.y + r * 0.54f }, 1.0f, core, false);
            ed_ui_draw_circle(c, r * 0.18f, core, 0u, 0.0f);
            break;
        default: /* Dawn Stag: crowned sun-antlers */
            ed_ui_draw_circle((EdVec2){ c.x, c.y - r * 0.26f }, r * 0.20f, core, 0u, 0.0f);
            ed_ui_draw_line((EdVec2){ c.x, c.y + r * 0.46f },
                            (EdVec2){ c.x - r * 0.50f, c.y - r * 0.34f }, 1.3f, ring, false);
            ed_ui_draw_line((EdVec2){ c.x, c.y + r * 0.46f },
                            (EdVec2){ c.x + r * 0.50f, c.y - r * 0.34f }, 1.3f, ring, false);
            break;
    }
}

/* -------------------------------------------------------------------------- */
/* 6. Tab 1 — Chronicle (Lore & Relics)                                       */
/* -------------------------------------------------------------------------- */

static uint32_t cx_draw_tab_chronicle(EdCodex *c, const CxView *v,
                                      const EdInput *in, EdRect r) {
    uint32_t act = ED_CODEX_ACT_NONE;
    float gap    = 12.0f;
    float left_w = cx_clampf(r.w * 0.33f, 220.0f, 300.0f);
    EdRect left  = { r.x, r.y, left_w, r.h };
    EdRect right = { r.x + left_w + gap, r.y, fmaxf(120.0f, r.w - left_w - gap), r.h };

    /* Keyboard Up/Down across 5 chapters + 12 entries (17 total) */
    if (in && in->mods == ED_MOD_NONE && !ed_ui_is_text_active()) {
        int cur = c->sel_is_entry ? (int)(ED_CODEX_CHAPTER_COUNT + c->sel_entry)
                                  : (int)c->sel_chapter;
        int tot = (int)(ED_CODEX_CHAPTER_COUNT + ED_CODEX_ENTRY_COUNT);
        int nxt = cur;
        if (ed_ui_key_pressed(in, ED_KEY_DOWN)) nxt = (cur + 1) % tot;
        if (ed_ui_key_pressed(in, ED_KEY_UP))   nxt = (cur + tot - 1) % tot;
        if (nxt != cur) {
            if (nxt < (int)ED_CODEX_CHAPTER_COUNT) {
                c->sel_is_entry = 0u;
                c->sel_chapter  = (uint8_t)nxt;
            } else {
                c->sel_is_entry = 1u;
                c->sel_entry    = (uint8_t)(nxt - (int)ED_CODEX_CHAPTER_COUNT);
            }
            c->scroll_chron_body = 0.0f;
            act |= ED_CODEX_ACT_SEL_CHANGED;
        }
    }

    /* ---- Left Column: Progress Bar + Reveal All + Scrollable Index ---- */
    ed_ui_draw_rect(left, ED_UI_RAD_CARD, CX_COL_PANEL, CX_COL_GOLD_LINE, 0.75f);

    float px = left.x + 12.0f;
    float pw = left.w - 24.0f;
    float py = left.y + 10.0f;

    char prog_lbl[48];
    snprintf(prog_lbl, sizeof(prog_lbl), "%u / %u Relics",
             v->relics_count, ED_CODEX_RELIC_COUNT);
    ed_ui_label_at((EdRect){ px, py, pw * 0.56f, 18.0f },
                   prog_lbl, ED_FONT_UI_SEMI, CX_COL_GOLD_BRIGHT, -1);

    if (v->can_reveal) {
        const char *rv_txt = c->reveal_all ? "Reveal: ON" : "Reveal All";
        float rw = ceilf(ed_ui_measure_text(rv_txt, ED_FONT_UI_SM) + 16.0f);
        EdRect rv = { px + pw - rw, py, rw, 18.0f };
        bool hov = false;
        if (cx_hit_rect(in, rv, left, &hov)) {
            c->reveal_all = !c->reveal_all;
            act |= ED_CODEX_ACT_REVEAL_TOGGLE;
        }
        uint32_t bg  = c->reveal_all ? CX_COL_GOLD_BG
                     : (hov ? CX_COL_CARD_HOV : CX_COL_VOID);
        uint32_t bdr = c->reveal_all ? CX_COL_GOLD : CX_COL_GOLD_SUBTLE;
        uint32_t fg  = c->reveal_all ? CX_COL_GOLD_BRIGHT
                     : (hov ? CX_COL_IVORY : CX_COL_ASH);
        ed_ui_draw_rect(rv, 9.0f, bg, bdr, 0.75f);
        ed_ui_label_at(rv, rv_txt, ED_FONT_UI_SM, fg, 0);
        if (hov) ed_ui_tooltip("Sandbox / Editor: preview undiscovered lore & relics");
    }

    py += 22.0f;
    float frac = (float)v->relics_count / (float)ED_CODEX_RELIC_COUNT;
    ed_ui_draw_rect((EdRect){ px, py, pw, 6.0f }, 3.0f, CX_COL_VOID, CX_COL_GOLD_SUBTLE, 0.5f);
    if (frac > 0.001f) {
        ed_ui_draw_rect((EdRect){ px, py, fmaxf(6.0f, pw * cx_clampf(frac, 0.0f, 1.0f)), 6.0f },
                        3.0f, CX_COL_GOLD, 0u, 0.0f);
    }
    py += 13.0f;
    ed_ui_draw_line((EdVec2){ px, py }, (EdVec2){ px + pw, py }, 0.75f, CX_COL_GOLD_SUBTLE, false);
    py += 6.0f;

    EdRect list_r = { left.x + 6.0f, py, left.w - 12.0f,
                      fmaxf(20.0f, (left.y + left.h - 8.0f) - py) };
    const float sec_h = 20.0f;
    const float row_h = 26.0f;
    const float row_g = 2.0f;
    float total_h = sec_h + (float)ED_CODEX_CHAPTER_COUNT * (row_h + row_g) + 8.0f
                  + sec_h + (float)ED_CODEX_ENTRY_COUNT   * (row_h + row_g) + 6.0f;
    cx_apply_scroll(in, list_r, total_h, &c->scroll_chron_list);

    ed_ui_push_clip(list_r);
    float ly = list_r.y - c->scroll_chron_list;
    float lw = list_r.w - (total_h > list_r.h ? 8.0f : 2.0f);

    ed_ui_label_at((EdRect){ list_r.x + 6.0f, ly, lw - 6.0f, sec_h },
                   "THE FIVE CHAPTERS", ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);
    ly += sec_h;

    for (uint32_t i = 0u; i < ED_CODEX_CHAPTER_COUNT; ++i) {
        EdRect rr = { list_r.x + 2.0f, ly, lw - 2.0f, row_h };
        bool sel  = (!c->sel_is_entry && c->sel_chapter == i);
        bool open = cx_chapter_unlocked(c, v, i);
        bool hov  = false;
        if (cx_hit_rect(in, rr, list_r, &hov)) {
            c->sel_is_entry = 0u;
            c->sel_chapter  = (uint8_t)i;
            c->scroll_chron_body = 0.0f;
            act |= ED_CODEX_ACT_SEL_CHANGED;
        }
        if (sel || hov) {
            ed_ui_draw_rect(rr, 4.0f, sel ? CX_COL_CARD_SEL : CX_COL_CARD_HOV,
                            sel ? CX_COL_GOLD_LINE : 0u, sel ? 0.75f : 0.0f);
        }
        if (sel) {
            ed_ui_draw_rect((EdRect){ rr.x, rr.y + 4.0f, 2.5f, rr.h - 8.0f },
                            1.0f, CX_COL_GOLD_BRIGHT, 0u, 0.0f);
        }
        ed_ui_draw_diamond((EdVec2){ rr.x + 12.0f, rr.y + rr.h * 0.5f }, 3.2f,
                           open ? CX_COL_GOLD : 0u,
                           open ? CX_COL_GOLD_BRIGHT : CX_COL_ASH_DIM, 0.9f);
        ed_ui_label_at((EdRect){ rr.x + 22.0f, rr.y, 24.0f, rr.h },
                       c->chapters[i].num, ED_FONT_MONO,
                       open ? CX_COL_GOLD : CX_COL_ASH, -1);
        ed_ui_label_at((EdRect){ rr.x + 48.0f, rr.y, fmaxf(20.0f, rr.w - 54.0f), rr.h },
                       open ? c->chapters[i].title : "UNWRITTEN CHAPTER",
                       sel ? ED_FONT_UI_SEMI : ED_FONT_UI_SM,
                       open ? (sel ? CX_COL_IVORY : CX_COL_STONE) : CX_COL_ASH, -1);
        ly += row_h + row_g;
    }

    ly += 8.0f;
    ed_ui_label_at((EdRect){ list_r.x + 6.0f, ly, lw - 6.0f, sec_h },
                   "RELICS & STELES (12)", ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);
    ly += sec_h;

    for (uint32_t i = 0u; i < ED_CODEX_ENTRY_COUNT; ++i) {
        const EdCodexLoreItem *it = &c->entries[i];
        EdRect rr = { list_r.x + 2.0f, ly, lw - 2.0f, row_h };
        bool sel  = (c->sel_is_entry && c->sel_entry == i);
        bool open = cx_entry_unlocked(c, v, i);
        bool got  = (it->relic_idx >= 0) &&
                    ((v->relics_mask & (1u << (uint32_t)it->relic_idx)) != 0u);
        bool hov  = false;
        if (cx_hit_rect(in, rr, list_r, &hov)) {
            c->sel_is_entry = 1u;
            c->sel_entry    = (uint8_t)i;
            c->scroll_chron_body = 0.0f;
            act |= ED_CODEX_ACT_SEL_CHANGED;
        }
        if (sel || hov) {
            ed_ui_draw_rect(rr, 4.0f, sel ? CX_COL_CARD_SEL : CX_COL_CARD_HOV,
                            sel ? CX_COL_GOLD_LINE : 0u, sel ? 0.75f : 0.0f);
        }
        if (sel) {
            ed_ui_draw_rect((EdRect){ rr.x, rr.y + 4.0f, 2.5f, rr.h - 8.0f },
                            1.0f, CX_COL_GOLD_BRIGHT, 0u, 0.0f);
        }
        uint32_t gem_fill = (got || (it->kind == ED_CODEX_ENTRY_STELE && open))
                          ? CX_COL_GOLD_BRIGHT
                          : (open ? cx_alpha(CX_COL_GOLD, 0.45f) : 0u);
        uint32_t gem_bdr  = open ? CX_COL_GOLD : CX_COL_ASH_DIM;
        if (it->kind == ED_CODEX_ENTRY_STELE) {
            ed_ui_draw_circle((EdVec2){ rr.x + 12.0f, rr.y + rr.h * 0.5f },
                              3.0f, gem_fill, gem_bdr, 0.9f);
        } else {
            ed_ui_draw_diamond((EdVec2){ rr.x + 12.0f, rr.y + rr.h * 0.5f },
                               3.2f, gem_fill, gem_bdr, 0.9f);
        }
        ed_ui_label_at((EdRect){ rr.x + 22.0f, rr.y, 28.0f, rr.h },
                       it->code, ED_FONT_MONO,
                       open ? CX_COL_GOLD : CX_COL_ASH, -1);
        const char *lbl = open ? it->title
                        : (it->kind == ED_CODEX_ENTRY_STELE ? "Sealed Stele" : "Undiscovered Relic");
        ed_ui_label_at((EdRect){ rr.x + 52.0f, rr.y, fmaxf(20.0f, rr.w - 58.0f), rr.h },
                       lbl, sel ? ED_FONT_UI_SEMI : ED_FONT_UI_SM,
                       open ? (sel ? CX_COL_IVORY : CX_COL_STONE) : CX_COL_ASH, -1);
        ly += row_h + row_g;
    }
    ed_ui_pop_clip();
    cx_draw_scrollbar(list_r, total_h, c->scroll_chron_list);

    /* ---- Right Column: Spacious Serif Reading Pane ---- */
    cx_draw_folio_frame(right, ED_UI_RAD_CARD, CX_COL_PANEL, CX_COL_GOLD_LINE, true);

    EdRect body_clip = { right.x + 10.0f, right.y + 10.0f,
                         right.w - 20.0f, right.h - 20.0f };
    float pad_x = cx_clampf(right.w * 0.065f, 18.0f, 38.0f);
    float rx    = right.x + pad_x;
    float rw    = fmaxf(80.0f, right.w - pad_x * 2.0f);

    /* Measure & draw inside scrollable reading pane */
    ed_ui_push_clip(body_clip);
    float ry = right.y + 26.0f - c->scroll_chron_body;
    float start_y = ry;

    if (!c->sel_is_entry) {
        uint32_t idx = c->sel_chapter < ED_CODEX_CHAPTER_COUNT ? c->sel_chapter : 0u;
        const EdCodexChapter *ch = &c->chapters[idx];
        bool natural = (idx == 0u) || (v->chapter >= (idx + 1u));
        bool open    = natural || c->reveal_all;

        char eyebrow[48];
        snprintf(eyebrow, sizeof(eyebrow), "CHAPTER %s", ch->num);
        (void)cx_draw_pill(rx, ry, 20.0f, eyebrow,
                           CX_COL_GOLD_BG, CX_COL_GOLD_LINE, CX_COL_GOLD_BRIGHT, false);
        const char *st = natural ? "RECORDED" : (open ? "PREVIEW" : "SEALED");
        (void)cx_draw_pill(rx + rw, ry, 20.0f, st,
                           natural ? CX_COL_GOLD_BG : CX_COL_VOID,
                           natural ? CX_COL_GOLD_LINE : CX_COL_GOLD_SUBTLE,
                           natural ? CX_COL_GOLD : CX_COL_ASH, true);
        ry += 38.0f;

        if (open) {
            ed_ui_label_at((EdRect){ rx, ry, rw, 26.0f },
                           ch->title, ED_FONT_SERIF, CX_COL_GOLD_BRIGHT, 0);
            ry += 30.0f;
            ed_ui_label_at((EdRect){ rx, ry, rw, 22.0f },
                           ch->sub, ED_FONT_SERIF, CX_COL_STONE, 0);
            ry += 34.0f;
            cx_draw_ornament_rule(rx + rw * 0.14f, ry, rw * 0.72f,
                                  CX_COL_GOLD_LINE, CX_COL_GOLD);
            ry += 28.0f;
            ry += cx_draw_wrapped(rx, ry, rw, 25.0f, ch->body,
                                  ED_FONT_SERIF, CX_COL_IVORY, -1, 0, true);
            ry += 28.0f;
            cx_draw_ornament_rule(rx + rw * 0.30f, ry, rw * 0.40f,
                                  CX_COL_GOLD_SUBTLE, CX_COL_GOLD_DIM);
            ry += 22.0f;

            char foot[96];
            if (idx == 0u) {
                snprintf(foot, sizeof(foot), "Solen Vale · Year 400 of the Held Hour");
            } else {
                snprintf(foot, sizeof(foot), "Unlocks upon unbinding %u of 4 Cleat-Shrines", idx);
            }
            ed_ui_label_at((EdRect){ rx, ry, rw, 18.0f },
                           foot, ED_FONT_UI_SM, CX_COL_ASH, 0);
            ry += 24.0f;
        } else {
            ry += 44.0f;
            ed_ui_label_at((EdRect){ rx, ry, rw, 26.0f },
                           "This Page Awaits the Turning Sky",
                           ED_FONT_SERIF, CX_COL_ASH, 0);
            ry += 36.0f;
            cx_draw_ornament_rule(rx + rw * 0.22f, ry, rw * 0.56f,
                                  CX_COL_GOLD_SUBTLE, CX_COL_ASH_DIM);
            ry += 26.0f;
            char hint[128];
            snprintf(hint, sizeof(hint),
                     "Unbind %u Cleat-Shrine%s to loosen the next chord of Solen Vale.",
                     idx, idx == 1u ? "" : "s");
            ry += cx_draw_wrapped(rx + 20.0f, ry, rw - 40.0f, 22.0f,
                                  hint, ED_FONT_SERIF, CX_COL_STONE, 0, 0, true);
        }
    } else {
        uint32_t idx = c->sel_entry < ED_CODEX_ENTRY_COUNT ? c->sel_entry : 0u;
        const EdCodexLoreItem *it = &c->entries[idx];
        bool open = cx_entry_unlocked(c, v, idx);
        bool got  = (it->relic_idx >= 0) &&
                    ((v->relics_mask & (1u << (uint32_t)it->relic_idx)) != 0u);
        bool is_stele = (it->kind == ED_CODEX_ENTRY_STELE);

        char eyebrow[96];
        snprintf(eyebrow, sizeof(eyebrow), "%s %s · %s",
                 is_stele ? "STELE" : "RELIC", it->code, it->zone);
        (void)cx_draw_pill(rx, ry, 20.0f, eyebrow,
                           CX_COL_GOLD_BG, CX_COL_GOLD_LINE, CX_COL_GOLD, false);

        const char *st = is_stele ? (open ? "INSCRIBED" : "SEALED")
                       : (got ? "COLLECTED" : (open ? "PREVIEW" : "UNDISCOVERED"));
        uint32_t st_bg  = (got || (is_stele && open)) ? CX_COL_GOLD_BG : CX_COL_VOID;
        uint32_t st_bdr = (got || (is_stele && open)) ? CX_COL_GOLD : CX_COL_GOLD_SUBTLE;
        uint32_t st_fg  = (got || (is_stele && open)) ? CX_COL_GOLD_BRIGHT : CX_COL_ASH;
        (void)cx_draw_pill(rx + rw, ry, 20.0f, st, st_bg, st_bdr, st_fg, true);
        ry += 38.0f;

        if (open) {
            ed_ui_label_at((EdRect){ rx, ry, rw, 26.0f },
                           it->title, ED_FONT_SERIF, CX_COL_GOLD_BRIGHT, 0);
            ry += 34.0f;
            cx_draw_ornament_rule(rx + rw * 0.14f, ry, rw * 0.72f,
                                  CX_COL_GOLD_LINE, CX_COL_GOLD);
            ry += 26.0f;

            /* Verbatim inscription from lore.json in a framed quote band */
            char quoted[ED_CODEX_LINE_CAP + 16];
            snprintf(quoted, sizeof(quoted), "“%s”", it->line);
            float qh = cx_draw_wrapped(rx + 18.0f, ry + 14.0f, rw - 36.0f, 25.0f,
                                       quoted, ED_FONT_SERIF, CX_COL_IVORY, 0, 0, false);
            EdRect qbox = { rx, ry, rw, qh + 28.0f };
            ed_ui_draw_rect(qbox, 6.0f, CX_COL_VOID, CX_COL_GOLD_SUBTLE, 0.75f);
            ed_ui_draw_rect((EdRect){ qbox.x, qbox.y + 8.0f, 2.5f, qbox.h - 16.0f },
                            1.0f, CX_COL_GOLD, 0u, 0.0f);
            (void)cx_draw_wrapped(rx + 18.0f, ry + 14.0f, rw - 36.0f, 25.0f,
                                  quoted, ED_FONT_SERIF, CX_COL_IVORY, 0, 0, true);
            ry += qbox.h + 22.0f;

            /* Archival note */
            ry += cx_draw_wrapped(rx, ry, rw, 22.0f, it->note,
                                  ED_FONT_SERIF, CX_COL_STONE, -1, 0, true);
            ry += 24.0f;

            /* Blessing & coordinates footer card */
            EdRect fcard = { rx, ry, rw, 58.0f };
            ed_ui_draw_rect(fcard, 6.0f, CX_COL_CARD, CX_COL_GOLD_SUBTLE, 0.75f);
            ed_ui_label_at((EdRect){ fcard.x + 14.0f, fcard.y + 9.0f, fcard.w - 28.0f, 15.0f },
                           is_stele ? "WAYSTONE NOTE" : "RELIC BLESSING",
                           ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);
            char coords[64];
            snprintf(coords, sizeof(coords), "(%.0f, %.0f, %.0f)", it->x, it->y, it->z);
            ed_ui_label_at((EdRect){ fcard.x + 14.0f, fcard.y + 9.0f, fcard.w - 28.0f, 15.0f },
                           coords, ED_FONT_MONO, CX_COL_ASH, 1);
            ed_ui_label_at((EdRect){ fcard.x + 14.0f, fcard.y + 28.0f, fcard.w - 28.0f, 20.0f },
                           it->blessing, ED_FONT_UI_SEMI, CX_COL_IVORY, -1);
            ry += fcard.h + 12.0f;
        } else {
            ry += 40.0f;
            ed_ui_label_at((EdRect){ rx, ry, rw, 26.0f },
                           is_stele ? "Unsealed Stele" : "Undiscovered Relic",
                           ED_FONT_SERIF, CX_COL_ASH, 0);
            ry += 34.0f;
            cx_draw_ornament_rule(rx + rw * 0.22f, ry, rw * 0.56f,
                                  CX_COL_GOLD_SUBTLE, CX_COL_ASH_DIM);
            ry += 26.0f;
            ry += cx_draw_wrapped(rx + 18.0f, ry, rw - 36.0f, 23.0f,
                                  it->hint, ED_FONT_SERIF, CX_COL_STONE, 0, 0, true);
            ry += 24.0f;
            ed_ui_label_at((EdRect){ rx, ry, rw, 18.0f },
                           "Press Q in the valley to call the Guiding Wind, or shoot distant relics to claim them.",
                           ED_FONT_UI_SM, CX_COL_ASH, 0);
            ry += 22.0f;
        }
    }

    float used_h = (ry - start_y) + 36.0f;
    ed_ui_pop_clip();
    cx_apply_scroll(in, body_clip, used_h, &c->scroll_chron_body);
    cx_draw_scrollbar(body_clip, used_h, c->scroll_chron_body);
    return act;
}

/* -------------------------------------------------------------------------- */
/* 7. Tab 2 — Shrines (The Four Cleats)                                       */
/* -------------------------------------------------------------------------- */

static uint32_t cx_draw_tab_shrines(EdCodex *c, const CxView *v,
                                    const EdInput *in, EdRect r) {
    uint32_t act = ED_CODEX_ACT_NONE;

    /* Top Dawn-Wave Progression Banner */
    float strip_h = 46.0f;
    EdRect strip  = { r.x, r.y, r.w, strip_h };
    ed_ui_draw_rect(strip, ED_UI_RAD_CARD, CX_COL_PANEL, CX_COL_GOLD_LINE, 0.75f);

    char hdr[64];
    snprintf(hdr, sizeof(hdr), "HELION TETHERS · %u / 4 UNBOUND", v->shrines_count);
    ed_ui_label_at((EdRect){ strip.x + 14.0f, strip.y + 6.0f, 260.0f, 17.0f },
                   hdr, ED_FONT_UI_SEMI, CX_COL_GOLD_BRIGHT, -1);

    char sub[80];
    if (v->ally_alive > 0u) {
        snprintf(sub, sizeof(sub), "Active Dawn Host: %u Watchers", v->ally_alive);
    } else {
        snprintf(sub, sizeof(sub), "Dawn Ally waves awaken with each severed cleat");
    }
    ed_ui_label_at((EdRect){ strip.x + 14.0f, strip.y + 23.0f, 300.0f, 16.0f },
                   sub, ED_FONT_UI_SM, CX_COL_STONE, -1);

    /* Right side: 60 -> 180 -> 500 -> 2,500 progression pills */
    float wx = strip.x + strip.w - 14.0f;
    float wy = strip.y + (strip_h - 22.0f) * 0.5f;
    for (int i = (int)ED_CODEX_SHRINE_COUNT - 1; i >= 0; --i) {
        bool lit = (v->shrines_count >= (uint32_t)(i + 1));
        float pw = cx_draw_pill(wx, wy, 22.0f, k_dawn_wave_steps[i],
                                lit ? CX_COL_GOLD_BG : CX_COL_VOID,
                                lit ? CX_COL_GOLD_BRIGHT : CX_COL_GOLD_SUBTLE,
                                lit ? CX_COL_GOLD_BRIGHT : CX_COL_ASH, true);
        wx -= pw;
        if (i > 0) {
            ed_ui_label_at((EdRect){ wx - 18.0f, wy, 18.0f, 22.0f },
                           "→", ED_FONT_UI_SM, lit ? CX_COL_GOLD : CX_COL_ASH_DIM, 0);
            wx -= 18.0f;
        }
    }
    if (wx - (strip.x + 310.0f) > 84.0f) {
        ed_ui_label_at((EdRect){ wx - 92.0f, wy, 84.0f, 22.0f },
                       "DAWN WAVE", ED_FONT_UI_SM, CX_COL_GOLD_DIM, 1);
    }

    /* Footer note for Fourth Ring & Helion Orrery */
    float foot_h = 26.0f;
    EdRect foot  = { r.x, r.y + r.h - foot_h, r.w, foot_h };
    ed_ui_draw_rect(foot, 5.0f, CX_COL_PANEL, CX_COL_GOLD_SUBTLE, 0.75f);
    ed_ui_label_at((EdRect){ foot.x + 12.0f, foot.y, foot.w - 24.0f, foot.h },
                   "Helion Orrery (0, 28.5, -48)  ·  Hidden Sanctum: Fourth Ring beneath Mirror Tarn (-11, -6) attunes Astral-Rime [6]",
                   ED_FONT_UI_SM, CX_COL_STONE, 0);

    /* 2x2 Grid of Cleat-Shrine Cards */
    float gap = 10.0f;
    EdRect grid = { r.x, r.y + strip_h + gap, r.w,
                    fmaxf(120.0f, r.h - strip_h - foot_h - gap * 2.0f) };
    float card_w = (grid.w - gap) * 0.5f;
    float card_h = fmaxf(176.0f, (grid.h - gap) * 0.5f);
    float total_h = card_h * 2.0f + gap;
    cx_apply_scroll(in, grid, total_h, &c->scroll_shrines);

    ed_ui_push_clip(grid);
    for (uint32_t i = 0u; i < ED_CODEX_SHRINE_COUNT; ++i) {
        const CxShrineMeta      *m  = &k_shrine_meta[i];
        const EdCodexShrineLore *sl = &c->shrines[i];
        uint32_t col = i & 1u;
        uint32_t row = i >> 1u;
        EdRect cr = { grid.x + (float)col * (card_w + gap),
                      grid.y + (float)row * (card_h + gap) - c->scroll_shrines,
                      card_w, card_h };

        bool unbound = ((v->shrines_lit & (1u << i)) != 0u);
        bool sel     = (c->sel_shrine == i);
        bool hov     = false;
        if (cx_hit_rect(in, cr, grid, &hov)) {
            c->sel_shrine = (uint8_t)i;
            act |= ED_CODEX_ACT_SEL_CHANGED;
        }

        uint32_t bdr = unbound ? (sel ? CX_COL_GOLD_BRIGHT : CX_COL_DAWN_LINE)
                               : (sel ? CX_COL_CRIMSON_HI  : CX_COL_CRIMSON_LINE);
        uint32_t bg  = hov ? CX_COL_CARD_HOV : CX_COL_PANEL;
        ed_ui_draw_rect(cr, ED_UI_RAD_CARD, bg, bdr, sel ? 1.25f : 0.9f);
        /* Top accent bar */
        ed_ui_draw_rect((EdRect){ cr.x + 12.0f, cr.y, cr.w - 24.0f, 2.0f },
                        1.0f, unbound ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON, 0u, 0.0f);

        float ix = cr.x + 14.0f;
        float iw = cr.w - 28.0f;
        float iy = cr.y + 12.0f;

        /* Small cleat ring emblem */
        EdVec2 ec = { ix + 13.0f, iy + 15.0f };
        uint32_t ecol = unbound ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON_HI;
        ed_ui_draw_circle(ec, 12.0f, unbound ? CX_COL_GOLD_BG : CX_COL_CRIMSON_BG, ecol, 1.1f);
        ed_ui_draw_diamond(ec, 4.2f, unbound ? CX_COL_GOLD_BRIGHT : 0u, ecol, 1.0f);

        /* Status badge (BOUND crimson vs UNBOUND radiant gold) */
        float bw = cx_draw_pill(ix + iw, iy + 2.0f, 20.0f,
                                unbound ? "UNBOUND" : "BOUND",
                                unbound ? CX_COL_DAWN_BG    : CX_COL_CRIMSON_BG,
                                unbound ? CX_COL_GOLD_BRIGHT: CX_COL_CRIMSON,
                                unbound ? CX_COL_GOLD_BRIGHT: CX_COL_CRIMSON_HI, true);

        /* Optional active phase badge when mid-puzzle/ritual */
        if (!unbound && (v->shrine_phase[i] == SHRINE_PHASE_PUZZLE ||
                         v->shrine_phase[i] == SHRINE_PHASE_RITUAL ||
                         v->shrine_phase[i] == SHRINE_PHASE_PURIFYING)) {
            const char *pt = (v->shrine_phase[i] == SHRINE_PHASE_PUZZLE) ? "PUZZLE"
                           : (v->shrine_phase[i] == SHRINE_PHASE_RITUAL) ? "RITUAL" : "PURIFYING";
            (void)cx_draw_pill(ix + iw - bw - 6.0f, iy + 2.0f, 20.0f,
                               pt, CX_COL_EMBER_BG, CX_COL_EMBER, CX_COL_GOLD_BRIGHT, true);
        }

        /* Title & zone/compass/coords */
        float tx = ix + 34.0f;
        float tw = fmaxf(60.0f, iw - 34.0f - bw - 8.0f);
        ed_ui_label_at((EdRect){ tx, iy - 1.0f, tw, 20.0f },
                       sl->title, ED_FONT_SERIF,
                       unbound ? CX_COL_GOLD_BRIGHT : CX_COL_IVORY, -1);

        char loc[96];
        if (v->has_player) {
            float dx = v->shrine_x[i] - v->player_x;
            float dz = v->shrine_z[i] - v->player_z;
            float dist = sqrtf(dx * dx + dz * dz);
            snprintf(loc, sizeof(loc), "%s · %s · %s %.0fm  (%.0f, %.0f)",
                     m->code, m->zone, cx_bearing_8(dx, dz), dist,
                     v->shrine_x[i], v->shrine_z[i]);
        } else {
            snprintf(loc, sizeof(loc), "%s · %s · %s  (%.0f, %.0f, %.0f)",
                     m->code, m->zone, m->compass,
                     v->shrine_x[i], v->shrine_y[i], v->shrine_z[i]);
        }
        ed_ui_label_at((EdRect){ tx, iy + 18.0f, iw - 34.0f, 15.0f },
                       loc, ED_FONT_MONO, CX_COL_STONE, -1);

        iy += 40.0f;
        ed_ui_draw_line((EdVec2){ ix, iy }, (EdVec2){ ix + iw, iy },
                        0.75f, CX_COL_GOLD_SUBTLE, false);
        iy += 8.0f;

        /* Reward & Dawn Ally wave pills */
        char rew[48];
        snprintf(rew, sizeof(rew), "Arrow: %s [%s]", m->reward_name, m->reward_key);
        float rw = cx_draw_pill(ix, iy, 20.0f, rew,
                                cx_alpha(m->accent, 0.16f),
                                cx_alpha(m->accent, 0.55f), m->accent, false);

        char wav[48];
        snprintf(wav, sizeof(wav), "%s · %s", m->wave_rank, m->wave_label);
        (void)cx_draw_pill(ix + rw + 6.0f, iy, 20.0f, wav,
                           unbound ? CX_COL_GOLD_BG : CX_COL_VOID,
                           unbound ? CX_COL_GOLD_LINE : CX_COL_GOLD_SUBTLE,
                           unbound ? CX_COL_GOLD_BRIGHT : CX_COL_STONE, false);
        iy += 26.0f;

        /* Trial line */
        ed_ui_label_at((EdRect){ ix, iy, iw, 15.0f },
                       m->trial, ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);
        iy += 19.0f;

        /* Mythic quote from lore.json + concise mythic context */
        char q[ED_CODEX_LINE_CAP + 8];
        snprintf(q, sizeof(q), "“%s”", sl->line);
        float qh = cx_draw_wrapped(ix, iy, iw, 18.0f, q,
                                   ED_FONT_UI_SEMI, CX_COL_IVORY, -1, 2, true);
        iy += qh + 5.0f;
        float rem = (cr.y + cr.h - 10.0f) - iy;
        if (rem >= 26.0f) {
            int ml = (int)floorf(rem / 15.0f);
            if (ml > 3) ml = 3;
            (void)cx_draw_wrapped(ix, iy, iw, 15.0f, m->myth,
                                  ED_FONT_UI_SM, CX_COL_STONE, -1, ml, true);
        }
    }
    ed_ui_pop_clip();
    cx_draw_scrollbar(grid, total_h, c->scroll_shrines);
    return act;
}

/* -------------------------------------------------------------------------- */
/* 8. Tab 3 — Quiver & Combos                                                 */
/* -------------------------------------------------------------------------- */

static uint32_t cx_draw_tab_quiver(EdCodex *c, const CxView *v,
                                   const EdInput *in, EdRect r) {
    uint32_t act = ED_CODEX_ACT_NONE;
    float gap    = 12.0f;
    float left_w = floorf((r.w - gap) * 0.58f);
    EdRect left  = { r.x, r.y, left_w, r.h };
    EdRect right = { r.x + left_w + gap, r.y, r.w - left_w - gap, r.h };

    /* ---- Left: 6 Magical Arrows (2 x 3 grid) ---- */
    char lhdr[64];
    snprintf(lhdr, sizeof(lhdr), "THE SIX ARROWS  ·  %u / 6 ATTUNED", v->arrows_count);
    ed_ui_label_at((EdRect){ left.x + 2.0f, left.y, left.w - 4.0f, 18.0f },
                   lhdr, ED_FONT_UI_SM, CX_COL_GOLD, -1);
    ed_ui_label_at((EdRect){ left.x + 2.0f, left.y, left.w - 4.0f, 18.0f },
                   "Keys 1–6", ED_FONT_MONO, CX_COL_ASH, 1);

    EdRect lgrid = { left.x, left.y + 22.0f, left.w, fmaxf(80.0f, left.h - 22.0f) };
    float cg = 8.0f;
    float cw = (lgrid.w - cg) * 0.5f;
    float ch = fmaxf(142.0f, (lgrid.h - cg * 2.0f) / 3.0f);
    float ltot = ch * 3.0f + cg * 2.0f;
    cx_apply_scroll(in, lgrid, ltot, &c->scroll_quiver_l);

    ed_ui_push_clip(lgrid);
    for (uint32_t i = 0u; i < ED_CODEX_ARROW_COUNT; ++i) {
        const CxArrowMeta *a = &k_arrow_meta[i];
        uint32_t col = i & 1u;
        uint32_t row = i >> 1u;
        EdRect cr = { lgrid.x + (float)col * (cw + cg),
                      lgrid.y + (float)row * (ch + cg) - c->scroll_quiver_l,
                      cw, ch };

        bool unlocked = ((v->arrows_mask & (1u << a->kind)) != 0u) || c->reveal_all;
        bool equipped = (v->active_arrow == a->kind);
        bool sel      = (c->sel_arrow == i);
        bool hov      = false;
        if (cx_hit_rect(in, cr, lgrid, &hov)) {
            c->sel_arrow = (uint8_t)i;
            act |= ED_CODEX_ACT_SEL_CHANGED | ED_CODEX_ACT_SELECT_ARROW;
        }

        uint32_t bdr = equipped ? CX_COL_GOLD_BRIGHT
                     : (sel ? cx_alpha(a->accent, 0.85f)
                            : (unlocked ? CX_COL_GOLD_LINE : CX_COL_GOLD_SUBTLE));
        uint32_t bg  = sel ? CX_COL_CARD_SEL : (hov ? CX_COL_CARD_HOV : CX_COL_PANEL);
        ed_ui_draw_rect(cr, ED_UI_RAD_CARD, bg, bdr, (equipped || sel) ? 1.2f : 0.75f);

        float ix = cr.x + 11.0f;
        float iw = cr.w - 22.0f;
        float iy = cr.y + 9.0f;

        /* Keycap [1..6] */
        EdRect kc = { ix, iy, 20.0f, 20.0f };
        ed_ui_draw_rect(kc, 4.0f, CX_COL_VOID,
                        unlocked ? cx_alpha(a->accent, 0.70f) : CX_COL_ASH_DIM, 0.9f);
        ed_ui_label_at(kc, a->key, ED_FONT_MONO,
                       unlocked ? a->accent : CX_COL_ASH, 0);

        /* Unlock badge */
        const char *bt = equipped ? "EQUIPPED" : (unlocked ? "UNLOCKED" : "LOCKED");
        float bw = cx_draw_pill(ix + iw, iy + 1.0f, 18.0f, bt,
                                unlocked ? CX_COL_GOLD_BG : CX_COL_CRIMSON_BG,
                                unlocked ? CX_COL_GOLD_LINE : CX_COL_CRIMSON_LINE,
                                unlocked ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON_HI, true);

        /* Arrow name & role */
        ed_ui_label_at((EdRect){ ix + 26.0f, iy, fmaxf(30.0f, iw - 28.0f - bw), 20.0f },
                       a->name, ED_FONT_UI_SEMI,
                       unlocked ? CX_COL_IVORY : CX_COL_STONE, -1);
        iy += 22.0f;

        char role_src[80];
        snprintf(role_src, sizeof(role_src), "%s · %s", a->role, a->source);
        ed_ui_label_at((EdRect){ ix, iy, iw, 14.0f },
                       role_src, ED_FONT_UI_SM,
                       unlocked ? cx_alpha(a->accent, 0.90f) : CX_COL_ASH, -1);
        iy += 19.0f;

        /* Stat bars: DMG / SPD / AoE */
        uint32_t bar_col = unlocked ? a->accent : CX_COL_ASH;
        cx_draw_stat_bar(ix, iy, iw, 14.0f, "DMG", a->dmg_s, 0.0f, a->dmg, bar_col, 30.0f, 36.0f);
        iy += 15.0f;
        cx_draw_stat_bar(ix, iy, iw, 14.0f, "SPD", a->spd_s, 0.0f, a->spd, bar_col, 30.0f, 36.0f);
        iy += 15.0f;
        cx_draw_stat_bar(ix, iy, iw, 14.0f, "AoE", a->aoe_s, 0.0f, a->aoe, bar_col, 30.0f, 36.0f);
        iy += 19.0f;

        /* Flavor text */
        float rem = (cr.y + cr.h - 7.0f) - iy;
        if (rem >= 14.0f) {
            int ml = (int)floorf(rem / 14.0f);
            if (ml > 3) ml = 3;
            (void)cx_draw_wrapped(ix, iy, iw, 14.0f, a->flavor,
                                  ED_FONT_UI_SM, unlocked ? CX_COL_STONE : CX_COL_ASH,
                                  -1, ml, true);
        }
    }
    ed_ui_pop_clip();
    cx_draw_scrollbar(lgrid, ltot, c->scroll_quiver_l);

    /* ---- Right: Elemental Combo Recipe Cards ---- */
    ed_ui_label_at((EdRect){ right.x + 2.0f, right.y, right.w - 4.0f, 18.0f },
                   "ELEMENTAL COMBOS & TECHNIQUES", ED_FONT_UI_SM, CX_COL_GOLD, -1);

    float foot_h = 24.0f;
    EdRect rlist = { right.x, right.y + 22.0f, right.w,
                     fmaxf(80.0f, right.h - 22.0f - foot_h - 6.0f) };
    float rg = 8.0f;
    float rh = fmaxf(78.0f, (rlist.h - rg * (float)(ED_CODEX_COMBO_COUNT - 1u)) /
                            (float)ED_CODEX_COMBO_COUNT);
    float rtot = rh * (float)ED_CODEX_COMBO_COUNT + rg * (float)(ED_CODEX_COMBO_COUNT - 1u);
    cx_apply_scroll(in, rlist, rtot, &c->scroll_quiver_r);

    ed_ui_push_clip(rlist);
    float ry = rlist.y - c->scroll_quiver_r;
    for (uint32_t i = 0u; i < ED_CODEX_COMBO_COUNT; ++i) {
        const CxComboMeta *cm = &k_combo_meta[i];
        EdRect cr = { rlist.x, ry, rlist.w - (rtot > rlist.h ? 6.0f : 0.0f), rh };
        ed_ui_draw_rect(cr, ED_UI_RAD_CARD, CX_COL_PANEL, CX_COL_GOLD_LINE, 0.75f);
        ed_ui_draw_rect((EdRect){ cr.x, cr.y + 10.0f, 2.5f, cr.h - 20.0f },
                        1.0f, cm->res_col, 0u, 0.0f);

        float ix = cr.x + 12.0f;
        float iw = cr.w - 22.0f;
        float iy = cr.y + 9.0f;

        /* Recipe formula pills: A [+ B] -> Result */
        float fx = ix;
        fx += cx_draw_pill(fx, iy, 19.0f, cm->lhs,
                           cx_alpha(cm->lhs_col, 0.16f),
                           cx_alpha(cm->lhs_col, 0.55f), cm->lhs_col, false);
        if (cm->rhs) {
            ed_ui_label_at((EdRect){ fx, iy, 14.0f, 19.0f }, "+", ED_FONT_UI_SM, CX_COL_ASH, 0);
            fx += 14.0f;
            fx += cx_draw_pill(fx, iy, 19.0f, cm->rhs,
                               cx_alpha(cm->rhs_col, 0.16f),
                               cx_alpha(cm->rhs_col, 0.55f), cm->rhs_col, false);
        }
        ed_ui_label_at((EdRect){ fx, iy, 18.0f, 19.0f }, "→", ED_FONT_UI_SM, CX_COL_GOLD, 0);
        fx += 18.0f;
        ed_ui_label_at((EdRect){ fx, iy, fmaxf(30.0f, (ix + iw) - fx), 19.0f },
                       cm->result, ED_FONT_UI_SEMI, cm->res_col, -1);

        iy += 24.0f;
        float rem = (cr.y + cr.h - 7.0f) - iy;
        int ml = (int)floorf(rem / 14.5f);
        if (ml < 1) ml = 1;
        if (ml > 3) ml = 3;
        (void)cx_draw_wrapped(ix, iy, iw, 14.5f, cm->desc,
                              ED_FONT_UI_SM, CX_COL_STONE, -1, ml, true);
        ry += rh + rg;
    }
    ed_ui_pop_clip();
    cx_draw_scrollbar(rlist, rtot, c->scroll_quiver_r);

    EdRect rfoot = { right.x, right.y + right.h - foot_h, right.w, foot_h };
    ed_ui_draw_rect(rfoot, 4.0f, CX_COL_PANEL, CX_COL_GOLD_SUBTLE, 0.75f);
    ed_ui_label_at((EdRect){ rfoot.x + 8.0f, rfoot.y, rfoot.w - 16.0f, rfoot.h },
                   "Shift: Gale-Dash  ·  E: Starstep  ·  RMB: Zoom  ·  Q: Wind",
                   ED_FONT_UI_SM, CX_COL_ASH, 0);
    return act;
}

/* -------------------------------------------------------------------------- */
/* 9. Tab 4 — Bestiary (8 Rigged Creatures)                                   */
/* -------------------------------------------------------------------------- */

static uint32_t cx_draw_tab_bestiary(EdCodex *c, const CxView *v,
                                     const EdInput *in, EdRect r) {
    uint32_t act = ED_CODEX_ACT_NONE;
    float gap    = 12.0f;
    float left_w = cx_clampf(r.w * 0.30f, 210.0f, 272.0f);
    EdRect left  = { r.x, r.y, left_w, r.h };
    EdRect right = { r.x + left_w + gap, r.y, fmaxf(140.0f, r.w - left_w - gap), r.h };

    if (in && in->mods == ED_MOD_NONE && !ed_ui_is_text_active()) {
        int cur = (int)(c->sel_creature % ED_CODEX_CREATURE_COUNT);
        int nxt = cur;
        if (ed_ui_key_pressed(in, ED_KEY_DOWN)) nxt = (cur + 1) % (int)ED_CODEX_CREATURE_COUNT;
        if (ed_ui_key_pressed(in, ED_KEY_UP))   nxt = (cur + (int)ED_CODEX_CREATURE_COUNT - 1) % (int)ED_CODEX_CREATURE_COUNT;
        if (nxt != cur) {
            c->sel_creature     = (uint8_t)nxt;
            c->scroll_best_body = 0.0f;
            act |= ED_CODEX_ACT_SEL_CHANGED;
        }
    }

    /* ---- Left: 6 Rift + 2 Dawn Roster ---- */
    ed_ui_draw_rect(left, ED_UI_RAD_CARD, CX_COL_PANEL, CX_COL_GOLD_LINE, 0.75f);
    EdRect list_r = { left.x + 8.0f, left.y + 10.0f, left.w - 16.0f, left.h - 20.0f };
    const float sec_h = 20.0f;
    const float row_h = 46.0f;
    const float row_g = 4.0f;
    float total_h = sec_h + 6.0f * (row_h + row_g) + 10.0f + sec_h + 2.0f * (row_h + row_g);
    cx_apply_scroll(in, list_r, total_h, &c->scroll_best_list);

    ed_ui_push_clip(list_r);
    float ly = list_r.y - c->scroll_best_list;
    float lw = list_r.w - (total_h > list_r.h ? 7.0f : 0.0f);

    for (uint32_t i = 0u; i < ED_CODEX_CREATURE_COUNT; ++i) {
        if (i == 0u) {
            ed_ui_label_at((EdRect){ list_r.x + 4.0f, ly, lw - 4.0f, sec_h },
                           "RIFT · THE UNSPENT (6)", ED_FONT_UI_SM, CX_COL_CRIMSON_HI, -1);
            ly += sec_h;
        } else if (i == 6u) {
            ly += 10.0f;
            ed_ui_label_at((EdRect){ list_r.x + 4.0f, ly, lw - 4.0f, sec_h },
                           "DAWN · THE WATCHERS (2)", ED_FONT_UI_SM, CX_COL_GOLD_BRIGHT, -1);
            ly += sec_h;
        }

        const CxCreatureMeta *cm = &k_creature_meta[i];
        const HordeArchSpec  *sp = cx_spec_for(v, cm->arch_id);
        EdRect rr = { list_r.x, ly, lw, row_h };
        bool sel  = (c->sel_creature == i);
        bool hov  = false;
        if (cx_hit_rect(in, rr, list_r, &hov)) {
            c->sel_creature     = (uint8_t)i;
            c->scroll_best_body = 0.0f;
            act |= ED_CODEX_ACT_SEL_CHANGED;
        }

        uint32_t fcol = cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON;
        uint32_t bg   = sel ? CX_COL_CARD_SEL : (hov ? CX_COL_CARD_HOV : CX_COL_CARD);
        uint32_t bdr  = sel ? fcol : CX_COL_GOLD_SUBTLE;
        ed_ui_draw_rect(rr, 5.0f, bg, bdr, sel ? 1.1f : 0.6f);
        if (sel) {
            ed_ui_draw_rect((EdRect){ rr.x, rr.y + 6.0f, 2.5f, rr.h - 12.0f },
                            1.0f, fcol, 0u, 0.0f);
        }

        cx_draw_creature_sigil((EdVec2){ rr.x + 22.0f, rr.y + rr.h * 0.5f },
                               13.0f, cm->arch_id, cm->is_ally);

        ed_ui_label_at((EdRect){ rr.x + 42.0f, rr.y + 6.0f, rr.w - 92.0f, 18.0f },
                       cm->name, ED_FONT_UI_SEMI,
                       sel ? CX_COL_IVORY : CX_COL_STONE, -1);
        ed_ui_label_at((EdRect){ rr.x + 42.0f, rr.y + 24.0f, rr.w - 50.0f, 15.0f },
                       cm->tier, ED_FONT_UI_SM,
                       cm->is_ally ? CX_COL_GOLD : CX_COL_ASH, -1);

        char hp_s[24];
        snprintf(hp_s, sizeof(hp_s), "%d HP", (int)sp->hp);
        ed_ui_label_at((EdRect){ rr.x + rr.w - 58.0f, rr.y + 6.0f, 50.0f, 18.0f },
                       hp_s, ED_FONT_MONO, CX_COL_ASH, 1);

        ly += row_h + row_g;
    }
    ed_ui_pop_clip();
    cx_draw_scrollbar(list_r, total_h, c->scroll_best_list);

    /* ---- Right: Creature Dossier & Live HordeArchSpec ---- */
    uint32_t sel_i = c->sel_creature < ED_CODEX_CREATURE_COUNT ? c->sel_creature : 0u;
    const CxCreatureMeta *cm = &k_creature_meta[sel_i];
    const HordeArchSpec  *sp = cx_spec_for(v, cm->arch_id);

    /* Compute dynamic max HP/speed/crit across active specs so live edits scale nicely */
    float max_hp = 900.0f, max_spd = 18.0f, max_crit = 4.0f;
    for (uint32_t i = 0u; i < HORDE_ARCH_COUNT; ++i) {
        const HordeArchSpec *s = cx_spec_for(v, i);
        if ((float)s->hp > max_hp)   max_hp   = (float)s->hp;
        if (s->speed_max > max_spd)  max_spd  = s->speed_max;
        if (s->crit_mult > max_crit) max_crit = s->crit_mult;
    }

    uint32_t frame_bdr = cm->is_ally ? CX_COL_DAWN_LINE : CX_COL_CRIMSON_LINE;
    cx_draw_folio_frame(right, ED_UI_RAD_CARD, CX_COL_PANEL, frame_bdr, true);

    EdRect bclip = { right.x + 10.0f, right.y + 10.0f, right.w - 20.0f, right.h - 20.0f };
    float rx = right.x + 24.0f;
    float rw = fmaxf(100.0f, right.w - 48.0f);

    ed_ui_push_clip(bclip);
    float ry = right.y + 20.0f - c->scroll_best_body;
    float start_y = ry;

    /* Header: sigil + serif name + faction & tier badges */
    cx_draw_creature_sigil((EdVec2){ rx + 26.0f, ry + 26.0f }, 24.0f, cm->arch_id, cm->is_ally);

    float bx = rx + rw;
    float fbw = cx_draw_pill(bx, ry + 2.0f, 20.0f,
                             cm->is_ally ? "DAWN ALLY" : "RIFT FOE",
                             cm->is_ally ? CX_COL_DAWN_BG : CX_COL_CRIMSON_BG,
                             cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON,
                             cm->is_ally ? CX_COL_DAWN : CX_COL_CRIMSON_HI, true);
    (void)cx_draw_pill(bx - fbw - 6.0f, ry + 2.0f, 20.0f, cm->tier,
                       CX_COL_VOID, CX_COL_GOLD_SUBTLE, CX_COL_STONE, true);

    char dims[80];
    snprintf(dims, sizeof(dims), "%s · H %.1fm · R %.2fm · %s",
             sp->is_flying ? "AIRBORNE" : "GROUNDED",
             sp->height, sp->radius,
             v->live_specs ? "LIVE SPEC" : "BASE SPEC");
    ed_ui_label_at((EdRect){ rx + 64.0f, ry + 28.0f, rw - 64.0f, 16.0f },
                   dims, ED_FONT_MONO, CX_COL_ASH, 1);

    ed_ui_label_at((EdRect){ rx + 64.0f, ry, fmaxf(60.0f, rw - 240.0f), 24.0f },
                   cm->name, ED_FONT_SERIF,
                   cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_IVORY, -1);
    ed_ui_label_at((EdRect){ rx + 64.0f, ry + 25.0f, fmaxf(60.0f, rw - 260.0f), 18.0f },
                   cm->epithet, ED_FONT_UI, CX_COL_STONE, -1);

    ry += 62.0f;
    cx_draw_ornament_rule(rx, ry, rw,
                          cm->is_ally ? CX_COL_GOLD_LINE : CX_COL_CRIMSON_LINE,
                          cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON_HI);
    ry += 14.0f;

    /* Live HordeArchSpec Stat Bars Card */
    EdRect scard = { rx, ry, rw, 128.0f };
    ed_ui_draw_rect(scard, 6.0f, CX_COL_CARD, CX_COL_GOLD_SUBTLE, 0.75f);
    float sx = scard.x + 14.0f;
    float sw = scard.w - 28.0f;
    float sy = scard.y + 10.0f;

    ed_ui_label_at((EdRect){ sx, sy, sw, 15.0f },
                   "ARCHETYPE VITALS  (HordeArchSpec)", ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);
    char arch_tag[32];
    snprintf(arch_tag, sizeof(arch_tag), "ARCH #%u", cm->arch_id);
    ed_ui_label_at((EdRect){ sx, sy, sw, 15.0f },
                   arch_tag, ED_FONT_MONO, CX_COL_ASH, 1);
    sy += 20.0f;

    uint32_t bar_col = cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_CRIMSON_HI;
    char s_hp[32], s_spd[32], s_crit[32], s_arm[40];
    snprintf(s_hp,   sizeof(s_hp),   "%d", (int)sp->hp);
    snprintf(s_spd,  sizeof(s_spd),  "%.1f–%.1f m/s", sp->speed_min, sp->speed_max);
    snprintf(s_crit, sizeof(s_crit), "%.1f×", sp->crit_mult);
    float dr = cx_clampf(1.0f - sp->armor_mult, 0.0f, 1.0f);
    if (dr > 0.01f) {
        snprintf(s_arm, sizeof(s_arm), "%.0f%% DR (%.2f×)", dr * 100.0f, sp->armor_mult);
    } else {
        snprintf(s_arm, sizeof(s_arm), "0%% (Unarmored)");
    }

    /* Mild sqrt curve on HP so 30..280 remain visually distinct next to 900. */
    float hp_frac = sqrtf(cx_clampf((float)sp->hp / max_hp, 0.0f, 1.0f));
    cx_draw_stat_bar(sx, sy, sw, 17.0f, "HP", s_hp, 0.0f, hp_frac, bar_col, 72.0f, 112.0f);
    sy += 19.0f;
    cx_draw_stat_bar(sx, sy, sw, 17.0f, "Speed", s_spd,
                     sp->speed_min / max_spd, sp->speed_max / max_spd,
                     CX_COL_GALE, 72.0f, 112.0f);
    sy += 19.0f;
    cx_draw_stat_bar(sx, sy, sw, 17.0f, "Crit Mult", s_crit,
                     0.0f, sp->crit_mult / max_crit, CX_COL_EMBER, 72.0f, 112.0f);
    sy += 19.0f;
    cx_draw_stat_bar(sx, sy, sw, 17.0f, "Armor", s_arm,
                     0.0f, dr, CX_COL_GOLD, 72.0f, 112.0f);
    sy += 21.0f;

    /* Compact spec strip */
    char meta_line[160];
    float hz = horde_arch_head_z(sp->head_part_id);
    if (sp->blast_r > 0.05f) {
        snprintf(meta_line, sizeof(meta_line),
                 "Weakpoint y=%.2fm r=%.2fm%s   ·   Death Blast %.0fm   ·   Score %u",
                 sp->head_y, sp->head_r, (fabsf(hz) > 0.01f ? " (offset)" : ""),
                 sp->blast_r, sp->score_val);
    } else if (cm->is_ally) {
        snprintf(meta_line, sizeof(meta_line),
                 "Crown y=%.2fm r=%.2fm   ·   Faction: Dawn   ·   Allied (No Friendly Fire)",
                 sp->head_y, sp->head_r);
    } else {
        snprintf(meta_line, sizeof(meta_line),
                 "Weakpoint y=%.2fm r=%.2fm   ·   Hover %.1fm   ·   Score %u",
                 sp->head_y, sp->head_r, sp->hover_y, sp->score_val);
    }
    ed_ui_label_at((EdRect){ sx, sy - 2.0f, sw, 15.0f },
                   meta_line, ED_FONT_MONO, CX_COL_ASH, -1);

    ry += scard.h + 12.0f;

    /* Weakpoint & Tactical Tip Card */
    float wp_h  = cx_draw_wrapped(rx + 14.0f, 0.0f, rw - 28.0f, 16.0f,
                                  cm->weakpoint, ED_FONT_UI_SEMI, CX_COL_IVORY, -1, 2, false);
    float tac_h = cx_draw_wrapped(rx + 14.0f, 0.0f, rw - 28.0f, 16.5f,
                                  cm->tactic, ED_FONT_UI, CX_COL_STONE, -1, 4, false);
    EdRect tcard = { rx, ry, rw, 28.0f + wp_h + 6.0f + tac_h + 10.0f };
    ed_ui_draw_rect(tcard, 6.0f, CX_COL_VOID,
                    cm->is_ally ? CX_COL_GOLD_LINE : cx_alpha(CX_COL_EMBER, 0.55f), 0.75f);
    ed_ui_draw_rect((EdRect){ tcard.x, tcard.y + 8.0f, 2.5f, tcard.h - 16.0f },
                    1.0f, cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_EMBER, 0u, 0.0f);

    float ty = tcard.y + 8.0f;
    ed_ui_label_at((EdRect){ rx + 14.0f, ty, rw - 28.0f, 15.0f },
                   cm->is_ally ? "FIELD ROLE & SYNERGY" : "WEAKPOINT & TACTICAL NOTE",
                   ED_FONT_UI_SM, cm->is_ally ? CX_COL_GOLD_BRIGHT : CX_COL_EMBER, -1);
    ty += 17.0f;
    ty += cx_draw_wrapped(rx + 14.0f, ty, rw - 28.0f, 16.0f,
                          cm->weakpoint, ED_FONT_UI_SEMI, CX_COL_IVORY, -1, 2, true);
    ty += 5.0f;
    (void)cx_draw_wrapped(rx + 14.0f, ty, rw - 28.0f, 16.5f,
                          cm->tactic, ED_FONT_UI, CX_COL_STONE, -1, 4, true);

    ry += tcard.h + 16.0f;

    /* Poetic SUNSTRING Lore (Serif) */
    ed_ui_label_at((EdRect){ rx, ry, rw, 15.0f },
                   "CHRONICLE NOTE", ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);
    ry += 18.0f;
    ry += cx_draw_wrapped(rx, ry, rw, 22.5f, cm->lore,
                          ED_FONT_SERIF, CX_COL_IVORY, -1, 0, true);
    ry += 12.0f;

    float used_h = (ry - start_y) + 22.0f;
    ed_ui_pop_clip();
    cx_apply_scroll(in, bclip, used_h, &c->scroll_best_body);
    cx_draw_scrollbar(bclip, used_h, c->scroll_best_body);
    return act;
}

/* -------------------------------------------------------------------------- */
/* 10. Top-Level Folio & Modal Entry Points                                   */
/* -------------------------------------------------------------------------- */

uint32_t ed_codex_draw_embedded(EdCodex *c, const EdCodexSnapshot *snap, EdRect rect) {
    if (!c || rect.w < 160.0f || rect.h < 120.0f) return ED_CODEX_ACT_NONE;
    cx_ensure_init(c);

    const EdInput *in = ed_ui_get_input();
    CxView v;
    cx_resolve_view(c, snap, &v);

    uint32_t act = ED_CODEX_ACT_NONE;

    /* Tab navigation hotkeys: [ / ] or Tab / Shift+Tab */
    if (in && !ed_ui_is_text_active()) {
        int cur = (int)c->tab;
        int nxt = cur;
        if (in->mods == ED_MOD_NONE && ed_ui_key_pressed(in, ED_KEY_RBRACKET)) {
            nxt = (cur + 1) % (int)ED_CODEX_TAB_COUNT;
        } else if (in->mods == ED_MOD_NONE && ed_ui_key_pressed(in, ED_KEY_LBRACKET)) {
            nxt = (cur + (int)ED_CODEX_TAB_COUNT - 1) % (int)ED_CODEX_TAB_COUNT;
        } else if (ed_ui_key_pressed(in, ED_KEY_TAB) &&
                   (in->mods == ED_MOD_NONE || in->mods == ED_MOD_SHIFT)) {
            int dir = (in->mods & ED_MOD_SHIFT) ? -1 : 1;
            nxt = (cur + (int)ED_CODEX_TAB_COUNT + dir) % (int)ED_CODEX_TAB_COUNT;
        }
        if (nxt != cur) {
            c->tab = (EdCodexTab)nxt;
            act |= ED_CODEX_ACT_TAB_CHANGED;
        }
    }

    /* Outer obsidian & antique-gold folio */
    cx_draw_folio_frame(rect, 8.0f, CX_COL_OBSIDIAN, CX_COL_GOLD_LINE, true);

    float pad = 14.0f;
    float ix  = rect.x + pad;
    float iw  = rect.w - pad * 2.0f;
    float iy  = rect.y + 10.0f;

    /* Banner strip */
    float ban_h = 34.0f;
    cx_draw_orrery_emblem((EdVec2){ ix + 14.0f, iy + ban_h * 0.5f },
                          11.0f, v.time_s, CX_COL_GOLD_BRIGHT);
    float title_w = ed_ui_measure_text(c->title_name, ED_FONT_SERIF);
    ed_ui_label_at((EdRect){ ix + 34.0f, iy, title_w + 8.0f, ban_h },
                   c->title_name, ED_FONT_SERIF, CX_COL_GOLD_BRIGHT, -1);

    char summary[112];
    snprintf(summary, sizeof(summary),
             "%u/4 Cleats · %u/10 Relics · %u/6 Arrows · [J / Esc]",
             v.shrines_count, v.relics_count, v.arrows_count);
    float sum_w = ed_ui_measure_text(summary, ED_FONT_MONO) + 12.0f;

    char epi[128];
    snprintf(epi, sizeof(epi), "·  %s  ·  FIELD CODEX", c->title_epigraph);
    float epi_x = ix + 44.0f + title_w;
    float epi_w = fmaxf(40.0f, (ix + iw - sum_w - 12.0f) - epi_x);
    ed_ui_label_at((EdRect){ epi_x, iy + 1.0f, epi_w, ban_h },
                   epi, ED_FONT_UI_SM, CX_COL_GOLD_DIM, -1);

    ed_ui_label_at((EdRect){ ix + iw - sum_w, iy, sum_w, ban_h },
                   summary, ED_FONT_MONO, CX_COL_STONE, 1);

    iy += ban_h + 4.0f;

    /* 4-Tab Antique-Gold Bar */
    static const char *const k_tab_labels[ED_CODEX_TAB_COUNT] = {
        "I · Chronicle",
        "II · Shrines",
        "III · Quiver & Combos",
        "IV · Bestiary"
    };
    float tab_h = 30.0f;
    EdRect tbar = { ix, iy, iw, tab_h };
    ed_ui_draw_rect(tbar, 5.0f, CX_COL_HEADER_BG, CX_COL_GOLD_SUBTLE, 0.75f);

    float tw = iw / (float)ED_CODEX_TAB_COUNT;
    for (uint32_t i = 0u; i < ED_CODEX_TAB_COUNT; ++i) {
        EdRect tr = { ix + (float)i * tw + 2.0f, iy + 2.0f, tw - 4.0f, tab_h - 4.0f };
        bool sel  = ((uint32_t)c->tab == i);
        bool hov  = false;
        if (cx_hit_rect(in, tr, tbar, &hov) && !sel) {
            c->tab = (EdCodexTab)i;
            act |= ED_CODEX_ACT_TAB_CHANGED;
        }
        if (sel) {
            ed_ui_draw_rect(tr, 4.0f, CX_COL_CARD_SEL, CX_COL_GOLD_LINE, 0.75f);
            ed_ui_draw_rect((EdRect){ tr.x + 14.0f, tr.y + tr.h - 2.0f, tr.w - 28.0f, 2.0f },
                            1.0f, CX_COL_GOLD_BRIGHT, 0u, 0.0f);
        } else if (hov) {
            ed_ui_draw_rect(tr, 4.0f, CX_COL_CARD_HOV, 0u, 0.0f);
        }
        ed_ui_label_at(tr, k_tab_labels[i],
                       sel ? ED_FONT_UI_SEMI : ED_FONT_UI,
                       sel ? CX_COL_GOLD_BRIGHT : (hov ? CX_COL_IVORY : CX_COL_STONE), 0);
    }

    iy += tab_h + 10.0f;
    EdRect content = { ix, iy, iw, fmaxf(60.0f, (rect.y + rect.h - 12.0f) - iy) };

    switch (c->tab) {
        case ED_CODEX_TAB_CHRONICLE:
            act |= cx_draw_tab_chronicle(c, &v, in, content);
            break;
        case ED_CODEX_TAB_SHRINES:
            act |= cx_draw_tab_shrines(c, &v, in, content);
            break;
        case ED_CODEX_TAB_QUIVER:
            act |= cx_draw_tab_quiver(c, &v, in, content);
            break;
        case ED_CODEX_TAB_BESTIARY:
        default:
            act |= cx_draw_tab_bestiary(c, &v, in, content);
            break;
    }
    return act;
}

uint32_t ed_codex_draw_modal(EdCodex *c, const EdCodexSnapshot *snap, bool *open) {
    if (!c) return ED_CODEX_ACT_NONE;
    bool *flag = open ? open : &c->modal_open;
    if (!(*flag)) {
        c->open_frames = 0u;
        return ED_CODEX_ACT_NONE;
    }
    cx_ensure_init(c);

    uint32_t act = ED_CODEX_ACT_NONE;
    bool was_open = *flag;

    if (ed_ui_modal_begin("ed_codex_modal", "SUNSTRING — Codex & Bestiary",
                          960.0f, 650.0f, flag)) {
        const EdInput *in = ed_ui_get_input();
        if (c->open_frames > 0u && in && in->mods == ED_MOD_NONE &&
            !ed_ui_is_text_active() && ed_ui_key_pressed(in, ED_KEY_J)) {
            *flag = false;
        }

        EdRect avail = ed_ui_avail_rect();
        /* Paint the dark-obsidian backdrop across the modal's inner body padding */
        EdRect body = { avail.x - 14.0f, avail.y - 10.0f,
                        avail.w + 28.0f, avail.h + 20.0f };
        ed_ui_draw_rect(body, 0.0f, CX_COL_OBSIDIAN, 0u, 0.0f);

        EdRect folio = { avail.x - 6.0f, avail.y - 2.0f,
                         avail.w + 12.0f, avail.h + 4.0f };
        act |= ed_codex_draw_embedded(c, snap, folio);
        ed_ui_modal_end();
    }

    if (was_open && !(*flag)) {
        c->modal_open  = false;
        c->open_frames = 0u;
        act |= ED_CODEX_ACT_CLOSED;
    } else if (*flag) {
        c->modal_open = true;
        if (c->open_frames < 0xFFFFFFFFu) ++c->open_frames;
    }
    return act;
}