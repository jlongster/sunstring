#import <Foundation/Foundation.h>

#include "game_data.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

/* ============================================================================
 * Small Helpers
 * ============================================================================ */

static void copy_cstr(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0u) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t n = strlen(src);
    if (n >= cap) n = cap - 1u;
    memcpy(dst, src, n);
    dst[n] = '\0';
}

static void copy_nsstr(char *dst, size_t cap, id obj) {
    if (![obj isKindOfClass:[NSString class]]) return;
    const char *utf8 = [(NSString *)obj UTF8String];
    if (utf8) copy_cstr(dst, cap, utf8);
}

static bool json_f32(NSDictionary *d, NSString *key, float *out) {
    id v = d[key];
    if (![v isKindOfClass:[NSNumber class]]) return false;
    double dv = [(NSNumber *)v doubleValue];
    if (!isfinite(dv)) return false;
    float fv = (float)dv;
    if (!isfinite(fv)) return false;
    *out = fv;
    return true;
}

static bool json_u32(NSDictionary *d, NSString *key, uint32_t *out) {
    id v = d[key];
    if (![v isKindOfClass:[NSNumber class]]) return false;
    double dv = [(NSNumber *)v doubleValue];
    if (!isfinite(dv) || dv < 0.0 || dv > 4294967295.0) return false;
    *out = (uint32_t)[(NSNumber *)v unsignedLongLongValue];
    return true;
}

static bool json_pos3(NSDictionary *d, float *x, float *y, float *z) {
    id pos = d[@"pos"];
    if ([pos isKindOfClass:[NSArray class]] && [(NSArray *)pos count] >= 3u) {
        NSArray *a = (NSArray *)pos;
        if ([a[0] isKindOfClass:[NSNumber class]] &&
            [a[1] isKindOfClass:[NSNumber class]] &&
            [a[2] isKindOfClass:[NSNumber class]]) {
            double dx = [a[0] doubleValue];
            double dy = [a[1] doubleValue];
            double dz = [a[2] doubleValue];
            if (isfinite(dx) && isfinite(dy) && isfinite(dz)) {
                *x = (float)dx;
                *y = (float)dy;
                *z = (float)dz;
                return true;
            }
        }
    }
    bool ok = false;
    if (json_f32(d, @"px", x) || json_f32(d, @"x", x)) ok = true;
    if (json_f32(d, @"py", y) || json_f32(d, @"y", y)) ok = true;
    if (json_f32(d, @"pz", z) || json_f32(d, @"z", z)) ok = true;
    return ok;
}

static NSString *resolve_asset_path(const char *explicit_path, NSString *rel_subpath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (explicit_path && explicit_path[0] != '\0') {
        NSString *p = [[NSString stringWithUTF8String:explicit_path] stringByExpandingTildeInPath];
        return (p && [fm fileExistsAtPath:p]) ? p : nil;
    }
    NSString *exeDir = [[[NSProcessInfo processInfo].arguments.firstObject stringByResolvingSymlinksInPath]
                        stringByDeletingLastPathComponent];
    NSString *bundleRes = [[NSBundle mainBundle] resourcePath];
    NSMutableArray<NSString *> *cands = [NSMutableArray arrayWithCapacity:6];
    [cands addObject:rel_subpath];
    [cands addObject:[@"bow" stringByAppendingPathComponent:rel_subpath]];
    [cands addObject:[@".." stringByAppendingPathComponent:rel_subpath]];
    if (exeDir.length > 0) {
        [cands addObject:[exeDir stringByAppendingPathComponent:rel_subpath]];
        [cands addObject:[[exeDir stringByDeletingLastPathComponent] stringByAppendingPathComponent:rel_subpath]];
    }
    if (bundleRes.length > 0) {
        [cands addObject:[bundleRes stringByAppendingPathComponent:rel_subpath]];
    }
    for (NSString *c in cands) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    return nil;
}

static NSDictionary *read_json_dict(NSString *path, const char *label) {
    if (!path) return nil;
    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&err];
    if (!data || data.length == 0u) {
        if (label) fprintf(stderr, "bow: [game_data] failed reading %s (%s)\n",
                           label, err.localizedDescription.UTF8String ?: "empty");
        return nil;
    }
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        if (label) fprintf(stderr, "bow: [game_data] invalid JSON in %s (%s)\n",
                           label, err.localizedDescription.UTF8String ?: "not an object");
        return nil;
    }
    return (NSDictionary *)obj;
}

static uint32_t popcount_u32(uint32_t v) {
    uint32_t c = 0u;
    while (v != 0u) {
        v &= (v - 1u);
        c++;
    }
    return c;
}

/* ============================================================================
 * 1. Lore Table
 * ============================================================================ */

static void lore_upsert(BowLoreTable *t,
                        uint32_t id,
                        BowLoreKind kind,
                        const char *num,
                        const char *title,
                        const char *sub,
                        const char *line) {
    BowLoreEntry *slot = NULL;
    for (uint32_t i = 0u; i < t->entry_count; i++) {
        if (t->entries[i].id == id) {
            slot = &t->entries[i];
            break;
        }
    }
    if (!slot) {
        if (t->entry_count >= BOW_LORE_MAX_ENTRIES) return;
        slot = &t->entries[t->entry_count++];
        memset(slot, 0, sizeof(*slot));
    }
    slot->id = id;
    slot->kind = kind;
    if (num)   copy_cstr(slot->num,   sizeof(slot->num),   num);
    if (title) copy_cstr(slot->title, sizeof(slot->title), title);
    if (sub)   copy_cstr(slot->sub,   sizeof(slot->sub),   sub);
    if (line)  copy_cstr(slot->line,  sizeof(slot->line),  line);
}

void bow_lore_init_defaults(BowLoreTable *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->schema = 1u;
    out->loaded_from_file = false;

    copy_cstr(out->title_name,     sizeof(out->title_name),     "SUNSTRING");
    copy_cstr(out->title_epigraph, sizeof(out->title_epigraph), "THE HELD HOUR");
    copy_cstr(out->title_cta,      sizeof(out->title_cta),      "PLAY STORY");
    copy_cstr(out->title_sandbox,  sizeof(out->title_sandbox),  "SANDBOX \xC2\xB7 HORDE");
    copy_cstr(out->title_editor,   sizeof(out->title_editor),   "EDITOR [TAB]");
    copy_cstr(out->title_quit,     sizeof(out->title_quit),     "QUIT");

    copy_cstr(out->victory_title,  sizeof(out->victory_title),  "DAWN RESTORED");
    copy_cstr(out->victory_sub,    sizeof(out->victory_sub),    "The hour is loosed. Good morning, Solen.");
    copy_cstr(out->defeat_title,   sizeof(out->defeat_title),   "THE HOUR TURNS BACK");
    copy_cstr(out->defeat_sub,     sizeof(out->defeat_sub),     "The string falls silent. Draw again.");

    /* Chapters 1..5 */
    lore_upsert(out, 1u, BOW_LORE_CHAPTER, "I",   "THE STILLED MEADOW",   "Four chords hold the sky.",    "");
    lore_upsert(out, 2u, BOW_LORE_CHAPTER, "II",  "WHAT THE WATER KEEPS", "The valley does not blink.",   "");
    lore_upsert(out, 3u, BOW_LORE_CHAPTER, "III", "THE UNFINISHED WING",  "They were never lanterns.",    "");
    lore_upsert(out, 4u, BOW_LORE_CHAPTER, "IV",  "THE SEVENTH NAME",     "Remember why you forgot.",     "");
    lore_upsert(out, 5u, BOW_LORE_CHAPTER, "V",   "LOOSE THE SUN",        "Let the evening pass.",        "");

    /* Shrines 10..14 */
    lore_upsert(out, 10u, BOW_LORE_SHRINE, "", "HEARTH-CLEAT", "SOLAR FLARE ATTUNED",
                "We nailed noon to the meadow; even the moss is tired of burning.");
    lore_upsert(out, 11u, BOW_LORE_SHRINE, "", "RIDGE-CLEAT",  "GALE VOLLEY ATTUNED",
                "Borrow the updraft, hold your breath, and ring the sky awake.");
    lore_upsert(out, 12u, BOW_LORE_SHRINE, "", "TARN-CLEAT",   "STORM ARC ATTUNED",
                "What we called a lantern was a snare holding back a sigh.");
    lore_upsert(out, 13u, BOW_LORE_SHRINE, "", "SPIRE-CLEAT",  "RIFT VORTEX ATTUNED",
                "You washed your grief in the Tarn so your aim would not shake.");
    lore_upsert(out, 14u, BOW_LORE_SHRINE, "", "FOURTH RING",  "ASTRAL-RIME ATTUNED",
                "Here sleeps the first frost of four hundred years. It is kind.");

    /* Monoliths / Relics 20..30 */
    lore_upsert(out, 20u, BOW_LORE_MONOLITH, "", "SOUTH OVERLOOK", "",
                "Count the shadows beneath the pine. They have not moved in four hundred autumns.");
    lore_upsert(out, 21u, BOW_LORE_MONOLITH, "", "TWIN-STRING", "RELIC BOUND",
                "First Tower, Orin: We swore no child of Solen would learn the word for cold.");
    lore_upsert(out, 22u, BOW_LORE_MONOLITH, "", "GALE STRIDE", "RELIC BOUND",
                "Second Tower, Maren: We broke the western spans at dusk. Nothing came home.");
    lore_upsert(out, 23u, BOW_LORE_MONOLITH, "", "STARLIGHT SIPHON", "RELIC BOUND",
                "Do not mourn the quiet water. It cradles the Fourth Ring and tomorrow's sky.");
    lore_upsert(out, 24u, BOW_LORE_MONOLITH, "", "ZEPHYR QUIVER", "RELIC BOUND",
                "Third Tower, Tove: A beast that cannot rot grows heavy with unspent gold.");
    lore_upsert(out, 25u, BOW_LORE_MONOLITH, "", "SUNFIRE HEART", "RELIC BOUND",
                "Fifth Tower, Bram: Forgive us\xE2\x80\x94we loved the last warm hour more than the living.");
    lore_upsert(out, 26u, BOW_LORE_MONOLITH, "", "TEMPEST ECHO", "RELIC BOUND",
                "Seventh Tower\xE2\x80\x94name scraped clean. Only a bow leaned here, strung with stolen light.");
    lore_upsert(out, 27u, BOW_LORE_MONOLITH, "", "VORTEX LENS", "RELIC BOUND",
                "Fourth Tower, Sela: The ash-born do not hate the light. They are only cold.");
    lore_upsert(out, 28u, BOW_LORE_MONOLITH, "", "IRONWOOD SPINE", "RELIC BOUND",
                "First draw backward; even the sun retreats in order to rise.");
    lore_upsert(out, 29u, BOW_LORE_MONOLITH, "", "HELION PENDULUM", "RELIC BOUND",
                "Sixth Tower, Vael: I stand beneath the Arch until the Seventh returns with colder hands.");
    lore_upsert(out, 30u, BOW_LORE_MONOLITH, "", "SOLSTICE PRISM", "RELIC BOUND",
                "A dawn cannot enter a room that refuses to empty. Loose, and let it pass.");

    /* Secrets 40..43 */
    lore_upsert(out, 40u, BOW_LORE_SECRET, "", "FOUR-RING TRIAL", "SECRET DISCOVERED",
                "Initiates rang all four straw suns before one leaf touched the turf.");
    lore_upsert(out, 41u, BOW_LORE_SECRET, "", "MIRROR OF THE TARN", "SECRET DISCOVERED",
                "The pond remembers Helion's second face, buried beneath the glass.");
    lore_upsert(out, 42u, BOW_LORE_SECRET, "", "ECLIPSE SYZYGY", "SECRET DISCOVERED",
                "Stand where the wound swallows the sun, and strike straight through.");
    lore_upsert(out, 43u, BOW_LORE_SECRET, "", "THE TENTH CHORD", "SECRET DISCOVERED",
                "Ten echoes bound to one string; the Six Watchers remember your name.");

    /* Bosses 50..53 */
    lore_upsert(out, 50u, BOW_LORE_BOSS, "", "VAELOR, THE BOUND MONOLITH", "KEEPER OF THE SPIRE-CLEAT", "");
    lore_upsert(out, 51u, BOW_LORE_BOSS, "", "VAEL, THE FIRST-SWORN",      "SIXTH WATCHER \xC2\xB7 VOW OF KEEPING", "");
    lore_upsert(out, 52u, BOW_LORE_BOSS, "", "THE THREE SEALS",            "KEEP \xC2\xB7 NAME \xC2\xB7 STAY", "");
    lore_upsert(out, 53u, BOW_LORE_BOSS, "", "HEART OF THE ORRERY",        "THE HELD HOUR", "");

    /* Prompts 60..68 */
    lore_upsert(out, 60u, BOW_LORE_PROMPT, "", "", "", "HOLD LMB TO DRAW \xC2\xB7 RELEASE");
    lore_upsert(out, 61u, BOW_LORE_PROMPT, "", "", "", "RELEASE ON THE GLINT");
    lore_upsert(out, 62u, BOW_LORE_PROMPT, "", "", "", "WASD MOVE \xC2\xB7 SHIFT DASH / SPRINT");
    lore_upsert(out, 63u, BOW_LORE_PROMPT, "", "", "", "PRESS Q TO CALL THE WIND");
    lore_upsert(out, 64u, BOW_LORE_PROMPT, "", "", "", "STEP ON THE RUNE RING");
    lore_upsert(out, 65u, BOW_LORE_PROMPT, "", "", "", "LOOSE AT THE HEART");
    lore_upsert(out, 66u, BOW_LORE_PROMPT, "", "", "", "Loose.");
    lore_upsert(out, 67u, BOW_LORE_PROMPT, "", "", "", "IMMUNE \xE2\x80\x94 BREAK THE SEALS");
    lore_upsert(out, 68u, BOW_LORE_PROMPT, "", "", "", "SANDBOX ONLY \xE2\x80\x94 TOGGLE IN PAUSE");
}

static void lore_parse_section(BowLoreTable *out, id section, BowLoreKind kind) {
    if (![section isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *dict = (NSDictionary *)section;
    for (id key in dict) {
        if (![key isKindOfClass:[NSString class]]) continue;
        NSInteger iv = [(NSString *)key integerValue];
        if (iv <= 0 || iv > 65535) continue;
        uint32_t eid = (uint32_t)iv;
        id val = dict[key];
        if (kind == BOW_LORE_PROMPT && [val isKindOfClass:[NSString class]]) {
            lore_upsert(out, eid, kind, NULL, NULL, NULL, [(NSString *)val UTF8String]);
            continue;
        }
        if (![val isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *ed = (NSDictionary *)val;
        const char *num   = [ed[@"num"]   isKindOfClass:[NSString class]] ? [ed[@"num"]   UTF8String] : NULL;
        const char *title = [ed[@"title"] isKindOfClass:[NSString class]] ? [ed[@"title"] UTF8String] : NULL;
        const char *sub   = [ed[@"sub"]   isKindOfClass:[NSString class]] ? [ed[@"sub"]   UTF8String]
                          : ([ed[@"tag"]  isKindOfClass:[NSString class]] ? [ed[@"tag"]   UTF8String] : NULL);
        const char *line  = [ed[@"line"]  isKindOfClass:[NSString class]] ? [ed[@"line"]  UTF8String] : NULL;
        lore_upsert(out, eid, kind, num, title, sub, line);
    }
}

bool bow_lore_load(const char *path_or_null, BowLoreTable *out) {
    if (!out) return false;
    bow_lore_init_defaults(out);
    @autoreleasepool {
        NSString *path = resolve_asset_path(path_or_null, @"assets/levels/lore.json");
        if (!path) return false;
        NSDictionary *root = read_json_dict(path, "lore.json");
        if (!root) return false;

        uint32_t schema = 1u;
        if (json_u32(root, @"schema", &schema)) out->schema = schema;

        if ([root[@"title"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *td = root[@"title"];
            copy_nsstr(out->title_name,     sizeof(out->title_name),     td[@"name"]);
            copy_nsstr(out->title_epigraph, sizeof(out->title_epigraph), td[@"epigraph"]);
            copy_nsstr(out->title_cta,      sizeof(out->title_cta),      td[@"cta"]);
            copy_nsstr(out->title_sandbox,  sizeof(out->title_sandbox),  td[@"sandbox"]);
            copy_nsstr(out->title_editor,   sizeof(out->title_editor),   td[@"editor"]);
            copy_nsstr(out->title_quit,     sizeof(out->title_quit),     td[@"quit"]);
        }
        if ([root[@"endings"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *ed = root[@"endings"];
            copy_nsstr(out->victory_title, sizeof(out->victory_title), ed[@"victory_title"]);
            copy_nsstr(out->victory_sub,   sizeof(out->victory_sub),   ed[@"victory_sub"]);
            copy_nsstr(out->defeat_title,  sizeof(out->defeat_title),  ed[@"defeat_title"]);
            copy_nsstr(out->defeat_sub,    sizeof(out->defeat_sub),    ed[@"defeat_sub"]);
        }

        lore_parse_section(out, root[@"chapters"],  BOW_LORE_CHAPTER);
        lore_parse_section(out, root[@"shrines"],   BOW_LORE_SHRINE);
        lore_parse_section(out, root[@"monoliths"], BOW_LORE_MONOLITH);
        lore_parse_section(out, root[@"secrets"],   BOW_LORE_SECRET);
        lore_parse_section(out, root[@"bosses"],    BOW_LORE_BOSS);
        lore_parse_section(out, root[@"prompts"],   BOW_LORE_PROMPT);

        out->loaded_from_file = true;
        return true;
    }
}

const BowLoreEntry *bow_lore_find(const BowLoreTable *table, uint32_t id) {
    if (!table || id == 0u) return NULL;
    for (uint32_t i = 0u; i < table->entry_count; i++) {
        if (table->entries[i].id == id) return &table->entries[i];
    }
    return NULL;
}

const char *bow_lore_prompt(const BowLoreTable *table, uint32_t id) {
    const BowLoreEntry *e = bow_lore_find(table, id);
    if (!e || e->line[0] == '\0') return NULL;
    return e->line;
}

const BowLoreEntry *bow_lore_boss_for_phase(const BowLoreTable *table, uint32_t boss_phase) {
    if (!table) return NULL;
    switch (boss_phase) {
        case BOSS_PHASE_P1_VAEL:    return bow_lore_find(table, 51u);
        case BOSS_PHASE_P2_SEALS:   return bow_lore_find(table, 52u);
        case BOSS_PHASE_P3_HEART:
        case BOSS_PHASE_FINAL_SHOT: return bow_lore_find(table, 53u);
        default:                    return bow_lore_find(table, 50u);
    }
}

/* ============================================================================
 * 2. Valley Level Data
 * ============================================================================ */

void bow_valley_init_defaults(BowValleyData *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->schema = 1u;
    out->loaded_from_file = false;

    out->spawn_x = 0.0f;
    out->spawn_y = 4.39f;
    out->spawn_z = 34.0f;
    out->spawn_yaw = 0.0f;
    out->spawn_pitch = 0.0349066f; /* +2.0 deg */

    out->orrery_x = 0.0f;
    out->orrery_y = 28.5f;
    out->orrery_z = -48.0f;
    out->orrery_r = 6.5f;

    /* 4 Leyline Cleat-Shrines (§3.2) */
    const BowShrine def_shrines[BOW_MAX_SHRINES] = {
        { .px =  38.0f, .py = 3.57f, .pz =  14.0f, .radius = 3.2f, .id = 0u, .unlock_arrow = ARROW_SOLAR,  .lore_id = 10u },
        { .px =  42.0f, .py = 5.34f, .pz = -24.0f, .radius = 3.2f, .id = 1u, .unlock_arrow = ARROW_GALE,   .lore_id = 11u },
        { .px = -11.0f, .py = 0.21f, .pz = -20.0f, .radius = 3.2f, .id = 2u, .unlock_arrow = ARROW_STORM,  .lore_id = 12u },
        { .px = -42.0f, .py = 5.50f, .pz = -34.0f, .radius = 3.2f, .id = 3u, .unlock_arrow = ARROW_VORTEX, .lore_id = 13u },
    };
    memcpy(out->shrines, def_shrines, sizeof(def_shrines));
    out->shrine_count = BOW_MAX_SHRINES;

    /* 10 Relics (§3.3) */
    static const struct { float x, y, z; uint32_t lore; } def_rel[BOW_MAX_RELICS] = {
        {  13.0f,  9.5f,  25.6f, 21u },
        { -14.0f,  9.5f,  18.8f, 22u },
        { -24.0f,  1.8f, -18.5f, 23u },
        {  54.0f,  6.2f,  28.0f, 24u },
        {  56.0f,  7.5f, -42.0f, 25u },
        {   6.5f, 10.2f, -13.0f, 26u },
        { -48.0f,  6.0f,  16.0f, 27u },
        {  -6.0f,  8.0f,  60.0f, 28u },
        {  18.0f, 10.0f, -74.0f, 29u },
        {   0.0f, 14.9f, -48.0f, 30u },
    };
    for (uint32_t i = 0u; i < BOW_MAX_RELICS; i++) {
        out->relics[i] = (BowRelic){
            .px = def_rel[i].x, .py = def_rel[i].y, .pz = def_rel[i].z,
            .pickup_r = 3.0f, .glow = 1.0f, .hit_r = 1.15f,
            .id = i, .kind = i, .lore_id = def_rel[i].lore, .flags = 0u,
        };
    }
    out->relic_count = BOW_MAX_RELICS;

    out->opening_stele = (BowValleyPoint){ .x = 2.5f, .y = 4.2f, .z = 29.5f, .radius = 3.0f, .id = 0u, .lore_id = 20u };

    out->lanterns[0] = (BowValleyPoint){ .x =  3.2f, .y = 4.95f, .z = 16.0f, .radius = 0.95f, .id = 0u };
    out->lanterns[1] = (BowValleyPoint){ .x = -1.5f, .y = 1.65f, .z = -2.0f, .radius = 0.95f, .id = 1u };
    out->lantern_count = 2u;

    static const struct { const char *name; float x0, x1, z0, z1; } def_zones[5] = {
        { "Sunlit Overlook", -40.0f, 40.0f,  14.0f,  80.0f },
        { "Mirror Tarn",     -65.0f, -2.0f, -26.0f,  20.0f },
        { "Amber Grove",      18.0f, 65.0f, -12.0f,  36.0f },
        { "Wind Ridge",       18.0f, 65.0f, -56.0f, -12.0f },
        { "Rift Sanctum",    -62.0f, 22.0f, -88.0f, -26.0f },
    };
    for (uint32_t i = 0u; i < 5u; i++) {
        out->zones[i].id = i + 1u;
        copy_cstr(out->zones[i].name, sizeof(out->zones[i].name), def_zones[i].name);
        out->zones[i].min_x = def_zones[i].x0;
        out->zones[i].max_x = def_zones[i].x1;
        out->zones[i].min_z = def_zones[i].z0;
        out->zones[i].max_z = def_zones[i].z1;
    }
    out->zone_count = 5u;
}

bool bow_valley_load(const char *path_or_null, BowValleyData *out) {
    if (!out) return false;
    bow_valley_init_defaults(out);
    @autoreleasepool {
        NSString *path = resolve_asset_path(path_or_null, @"assets/levels/valley.json");
        if (!path) return false;
        NSDictionary *root = read_json_dict(path, "valley.json");
        if (!root) return false;

        uint32_t schema = 1u;
        if (json_u32(root, @"schema", &schema)) out->schema = schema;

        if ([root[@"spawn"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *sp = root[@"spawn"];
            json_pos3(sp, &out->spawn_x, &out->spawn_y, &out->spawn_z);
            json_f32(sp, @"yaw", &out->spawn_yaw);
            json_f32(sp, @"pitch", &out->spawn_pitch);
        }
        if ([root[@"orrery"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *od = root[@"orrery"];
            json_pos3(od, &out->orrery_x, &out->orrery_y, &out->orrery_z);
            json_f32(od, @"radius", &out->orrery_r);
        }

        if ([root[@"shrines"] isKindOfClass:[NSArray class]]) {
            NSArray *arr = root[@"shrines"];
            uint32_t cnt = 0u;
            for (id item in arr) {
                if (cnt >= BOW_MAX_SHRINES) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *sd = (NSDictionary *)item;
                BowShrine s = out->shrines[cnt];
                s.id = cnt;
                json_pos3(sd, &s.px, &s.py, &s.pz);
                json_f32(sd, @"radius", &s.radius);
                json_f32(sd, @"yaw", &s.yaw);
                json_u32(sd, @"id", &s.id);
                json_u32(sd, @"unlock_arrow", &s.unlock_arrow);
                json_u32(sd, @"lore_id", &s.lore_id);
                json_u32(sd, @"flags", &s.flags);
                if (s.unlock_arrow >= ARROW_KIND_COUNT_V6) s.unlock_arrow = ARROW_STARLIGHT;
                if (s.radius <= 0.1f) s.radius = 3.2f;
                out->shrines[cnt++] = s;
            }
            if (cnt > 0u) out->shrine_count = cnt;
        }

        id nodesObj = root[@"shrine_nodes"] ?: root[@"nodes"];
        if ([nodesObj isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)nodesObj;
            uint32_t cnt = 0u;
            for (id item in arr) {
                if (cnt >= BOW_MAX_SHRINE_NODES) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *nd = (NSDictionary *)item;
                BowShrineNode n;
                memset(&n, 0, sizeof(n));
                n.r_hit = 1.15f;
                n.hp = 100.0f;
                json_pos3(nd, &n.px, &n.py, &n.pz);
                if (!json_f32(nd, @"r_hit", &n.r_hit)) json_f32(nd, @"radius", &n.r_hit);
                json_f32(nd, @"yaw", &n.yaw);
                json_f32(nd, @"hp", &n.hp);
                if (!json_u32(nd, @"meta", &n.meta)) {
                    uint32_t sid = 0u, kind = 0u, state = 0u, order = 0u, fl = 0u;
                    json_u32(nd, @"shrine_id", &sid);
                    json_u32(nd, @"kind", &kind);
                    json_u32(nd, @"state", &state);
                    json_u32(nd, @"order", &order);
                    json_u32(nd, @"flags", &fl);
                    n.meta = bow_snode_pack_meta(sid, kind, state, order, fl);
                }
                out->nodes[cnt++] = n;
            }
            out->node_count = cnt;
        }

        if ([root[@"relics"] isKindOfClass:[NSArray class]]) {
            NSArray *arr = root[@"relics"];
            uint32_t cnt = 0u;
            for (id item in arr) {
                if (cnt >= BOW_MAX_RELICS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *rd = (NSDictionary *)item;
                BowRelic r = out->relics[cnt];
                r.id = cnt;
                json_pos3(rd, &r.px, &r.py, &r.pz);
                json_f32(rd, @"pickup_r", &r.pickup_r);
                json_f32(rd, @"hit_r", &r.hit_r);
                json_f32(rd, @"yaw", &r.yaw);
                json_f32(rd, @"glow", &r.glow);
                json_u32(rd, @"id", &r.id);
                json_u32(rd, @"kind", &r.kind);
                json_u32(rd, @"lore_id", &r.lore_id);
                json_u32(rd, @"flags", &r.flags);
                if (r.pickup_r <= 0.1f) r.pickup_r = 3.0f;
                if (r.hit_r <= 0.1f) r.hit_r = 1.15f;
                out->relics[cnt++] = r;
            }
            if (cnt > 0u) out->relic_count = cnt;
        }

        if ([root[@"opening_stele"] isKindOfClass:[NSDictionary class]]) {
            NSDictionary *st = root[@"opening_stele"];
            json_pos3(st, &out->opening_stele.x, &out->opening_stele.y, &out->opening_stele.z);
            json_f32(st, @"radius", &out->opening_stele.radius);
            json_u32(st, @"lore_id", &out->opening_stele.lore_id);
        }

        if ([root[@"lanterns"] isKindOfClass:[NSArray class]]) {
            uint32_t cnt = 0u;
            for (id item in (NSArray *)root[@"lanterns"]) {
                if (cnt >= BOW_VALLEY_MAX_LANTERNS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *ld = (NSDictionary *)item;
                BowValleyPoint p = { .radius = 0.95f, .id = cnt };
                json_pos3(ld, &p.x, &p.y, &p.z);
                json_f32(ld, @"radius", &p.radius);
                json_u32(ld, @"id", &p.id);
                json_u32(ld, @"flags", &p.flags);
                out->lanterns[cnt++] = p;
            }
            if (cnt > 0u) out->lantern_count = cnt;
        }

        if ([root[@"braziers"] isKindOfClass:[NSArray class]]) {
            uint32_t cnt = 0u;
            for (id item in (NSArray *)root[@"braziers"]) {
                if (cnt >= BOW_VALLEY_MAX_BRAZIERS) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *bd = (NSDictionary *)item;
                BowValleyPoint p = { .radius = 1.8f, .id = cnt };
                json_pos3(bd, &p.x, &p.y, &p.z);
                json_f32(bd, @"radius", &p.radius);
                json_u32(bd, @"id", &p.id);
                json_u32(bd, @"flags", &p.flags);
                out->braziers[cnt++] = p;
            }
            out->brazier_count = cnt;
        }

        if ([root[@"zones"] isKindOfClass:[NSArray class]]) {
            uint32_t cnt = 0u;
            for (id item in (NSArray *)root[@"zones"]) {
                if (cnt >= BOW_VALLEY_MAX_ZONES) break;
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *zd = (NSDictionary *)item;
                BowValleyZone z;
                memset(&z, 0, sizeof(z));
                z.id = cnt + 1u;
                json_u32(zd, @"id", &z.id);
                copy_nsstr(z.name, sizeof(z.name), zd[@"name"]);
                json_f32(zd, @"min_x", &z.min_x);
                json_f32(zd, @"max_x", &z.max_x);
                json_f32(zd, @"min_z", &z.min_z);
                json_f32(zd, @"max_z", &z.max_z);
                out->zones[cnt++] = z;
            }
            if (cnt > 0u) out->zone_count = cnt;
        }

        out->loaded_from_file = true;
        return true;
    }
}

/* ============================================================================
 * 3. Atomic Save Persistence
 * ============================================================================ */

uint32_t bow_save_crc32(const BowSaveState *state) {
    if (!state) return 0u;
    const uint8_t *bytes = (const uint8_t *)state;
    const size_t len = offsetof(BowSaveState, crc32); /* 124 B */
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0u; i < len; i++) {
        crc ^= (uint32_t)bytes[i];
        for (int b = 0; b < 8; b++) {
            uint32_t mask = (uint32_t)-(int32_t)(crc & 1u);
            crc = (crc >> 1u) ^ (0xEDB88320u & mask);
        }
    }
    return ~crc;
}

void bow_save_init_defaults(BowSaveState *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->magic         = BOW_SAVE_MAGIC;
    out->version       = BOW_SAVE_VERSION;
    out->seed          = 1u;
    out->mode          = BOW_MODE_STORY;
    out->arrow_mask    = 1u << ARROW_STARLIGHT;
    out->cp_x          = 0.0f;
    out->cp_y          = 4.39f;
    out->cp_z          = 34.0f;
    out->cp_yaw        = 0.0f;
    out->hp            = 100.0f;
    out->run_time_s    = 0.0f;
    out->settings_bits = SAVE_SET_MAGNET | (1u << SAVE_SET_QUALITY_SHIFT);
    out->master_vol    = 0.85f;
    out->music_vol     = 0.70f;
    out->mouse_sens    = 1.0f;
    out->crc32         = bow_save_crc32(out);
}

bool bow_save_validate(const BowSaveState *s) {
    if (!s) return false;
    if (s->magic != BOW_SAVE_MAGIC || s->version != BOW_SAVE_VERSION) return false;
    if (s->mode >= BOW_MODE_COUNT) return false;
    if (s->shrines_lit > 0xFu || s->shrines_puz > 0xFu) return false;
    if (s->arrow_mask == 0u || s->arrow_mask > BOW_ARROW_MASK_ALL) return false;
    if (s->relics_mask > 0x3FFu || s->ever_relics > 0x3FFu) return false;
    if (!isfinite(s->cp_x) || !isfinite(s->cp_y) || !isfinite(s->cp_z) || !isfinite(s->cp_yaw)) return false;
    if (fabsf(s->cp_x) > 512.0f || fabsf(s->cp_y) > 256.0f || fabsf(s->cp_z) > 512.0f) return false;
    if (!isfinite(s->hp) || s->hp < 0.0f || s->hp > 1000.0f) return false;
    if (!isfinite(s->run_time_s) || s->run_time_s < 0.0f || s->run_time_s > 1.0e8f) return false;
    if (!isfinite(s->master_vol) || s->master_vol < 0.0f || s->master_vol > 2.0f) return false;
    if (!isfinite(s->music_vol)  || s->music_vol  < 0.0f || s->music_vol  > 2.0f) return false;
    if (!isfinite(s->mouse_sens) || s->mouse_sens < 0.05f || s->mouse_sens > 10.0f) return false;
    return s->crc32 == bow_save_crc32(s);
}

static NSString *save_resolve_path(const char *path_or_null) {
    if (path_or_null && path_or_null[0] != '\0') {
        return [[NSString stringWithUTF8String:path_or_null] stringByExpandingTildeInPath];
    }
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *base = dirs.firstObject;
    if (base.length == 0u) {
        base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    }
    return [[base stringByAppendingPathComponent:@"bow"] stringByAppendingPathComponent:@"save.json"];
}

bool bow_save_default_path(char *buf, size_t cap) {
    if (!buf || cap == 0u) return false;
    @autoreleasepool {
        NSString *p = save_resolve_path(NULL);
        const char *u = p.UTF8String;
        if (!u || strlen(u) >= cap) {
            buf[0] = '\0';
            return false;
        }
        copy_cstr(buf, cap, u);
        return true;
    }
}

static uint32_t f32_to_bits(float f) {
    uint32_t u = 0u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

static float bits_to_f32(uint32_t u) {
    float f = 0.0f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

static bool save_decode_file(NSString *path, BowSaveState *out) {
    NSDictionary *d = read_json_dict(path, NULL);
    if (!d) return false;

    BowSaveState s;
    memset(&s, 0, sizeof(s));

    bool ok = true;
    ok = ok && json_u32(d, @"magic",             &s.magic);
    ok = ok && json_u32(d, @"version",           &s.version);
    ok = ok && json_u32(d, @"seed",              &s.seed);
    ok = ok && json_u32(d, @"mode",              &s.mode);
    ok = ok && json_u32(d, @"shrines_lit",       &s.shrines_lit);
    ok = ok && json_u32(d, @"shrines_puz",       &s.shrines_puz);
    ok = ok && json_u32(d, @"arrow_mask",        &s.arrow_mask);
    ok = ok && json_u32(d, @"relics_mask",       &s.relics_mask);
    ok = ok && json_u32(d, @"secrets_mask",      &s.secrets_mask);
    ok = ok && json_u32(d, @"codex_mask",        &s.codex_mask);
    ok = ok && json_u32(d, @"ever_relics",       &s.ever_relics);
    ok = ok && json_u32(d, @"onboarding_done",   &s.onboarding_done);
    ok = ok && json_f32(d, @"cp_x",              &s.cp_x);
    ok = ok && json_f32(d, @"cp_y",              &s.cp_y);
    ok = ok && json_f32(d, @"cp_z",              &s.cp_z);
    ok = ok && json_f32(d, @"cp_yaw",            &s.cp_yaw);
    ok = ok && json_f32(d, @"hp",                &s.hp);
    ok = ok && json_f32(d, @"run_time_s",        &s.run_time_s);
    ok = ok && json_u32(d, @"score",             &s.score);
    ok = ok && json_u32(d, @"freed",             &s.freed);
    ok = ok && json_u32(d, @"best_score_0",      &s.best_score_0);
    ok = ok && json_u32(d, @"best_score_1",      &s.best_score_1);
    ok = ok && json_u32(d, @"best_score_2",      &s.best_score_2);
    ok = ok && json_u32(d, @"best_grade_medals", &s.best_grade_medals);
    ok = ok && json_u32(d, @"best_time_ms_0",    &s.best_time_ms_0);
    ok = ok && json_u32(d, @"best_time_ms_1",    &s.best_time_ms_1);
    ok = ok && json_u32(d, @"best_time_ms_2",    &s.best_time_ms_2);
    ok = ok && json_u32(d, @"settings_bits",     &s.settings_bits);
    ok = ok && json_f32(d, @"master_vol",        &s.master_vol);
    ok = ok && json_f32(d, @"music_vol",         &s.music_vol);
    ok = ok && json_f32(d, @"mouse_sens",        &s.mouse_sens);
    ok = ok && json_u32(d, @"crc32",             &s.crc32);
    if (!ok) return false;

    /* Restore exact IEEE-754 float bits when consistent with the readable JSON
     * numbers, preventing decimal-rounding drift from breaking CRC-32. */
    id fb = d[@"f32_bits"];
    if ([fb isKindOfClass:[NSArray class]] && [(NSArray *)fb count] == 9u) {
        NSArray *arr = (NSArray *)fb;
        float *ptrs[9] = {
            &s.cp_x, &s.cp_y, &s.cp_z, &s.cp_yaw,
            &s.hp, &s.run_time_s, &s.master_vol, &s.music_vol, &s.mouse_sens,
        };
        for (NSUInteger i = 0u; i < 9u; i++) {
            if (![arr[i] isKindOfClass:[NSNumber class]]) return false;
            uint32_t bits = (uint32_t)[(NSNumber *)arr[i] unsignedLongLongValue];
            float exact = bits_to_f32(bits);
            if (!isfinite(exact)) return false;
            float tol = 1e-4f * (1.0f + fabsf(*ptrs[i]));
            if (fabsf(exact - *ptrs[i]) > tol) return false;
            *ptrs[i] = exact;
        }
    }

    if (!bow_save_validate(&s)) return false;
    *out = s;
    return true;
}

static bool write_bytes_atomic(NSString *path, NSData *data) {
    NSString *dir = [path stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    if (dir.length > 0u && ![fm fileExistsAtPath:dir]) {
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err]) {
            fprintf(stderr, "bow: [save] mkdir failed for %s: %s\n",
                    dir.UTF8String, err.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
    }

    NSString *tmpPath = [NSString stringWithFormat:@"%@.tmp.%d", path, (int)getpid()];
    const char *tmpC = tmpPath.fileSystemRepresentation;
    const char *dstC = path.fileSystemRepresentation;
    if (!tmpC || !dstC) return false;

    int fd = open(tmpC, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        fprintf(stderr, "bow: [save] open(%s) failed: %s\n", tmpC, strerror(errno));
        return false;
    }

    const uint8_t *p = (const uint8_t *)data.bytes;
    size_t rem = (size_t)data.length;
    while (rem > 0u) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            fprintf(stderr, "bow: [save] write failed: %s\n", strerror(errno));
            close(fd);
            unlink(tmpC);
            return false;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }

#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) != 0) {
        (void)fsync(fd);
    }
#else
    (void)fsync(fd);
#endif
    if (close(fd) != 0) {
        unlink(tmpC);
        return false;
    }

    /* Best-effort backup of an existing valid save before atomic replace. */
    if ([fm fileExistsAtPath:path]) {
        BowSaveState prev;
        if (save_decode_file(path, &prev)) {
            NSString *bakPath = [path stringByAppendingString:@".bak"];
            [fm removeItemAtPath:bakPath error:nil];
            [fm copyItemAtPath:path toPath:bakPath error:nil];
        }
    }

    if (rename(tmpC, dstC) != 0) {
        fprintf(stderr, "bow: [save] rename(%s -> %s) failed: %s\n", tmpC, dstC, strerror(errno));
        unlink(tmpC);
        return false;
    }
    return true;
}

bool bow_save_load(const char *path_or_null, BowSaveState *out, BowSaveStatus *out_status) {
    if (!out) {
        if (out_status) *out_status = BOW_SAVE_IO_ERROR;
        return false;
    }
    bow_save_init_defaults(out);
    @autoreleasepool {
        NSString *path = save_resolve_path(path_or_null);
        if (!path) {
            if (out_status) *out_status = BOW_SAVE_IO_ERROR;
            return false;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            if (out_status) *out_status = BOW_SAVE_MISSING;
            return false;
        }

        BowSaveState loaded;
        if (save_decode_file(path, &loaded)) {
            *out = loaded;
            if (out_status) *out_status = BOW_SAVE_OK;
            return true;
        }

        /* Primary save is corrupt — quarantine a copy and try .bak. */
        fprintf(stderr, "bow: [save] corrupt save at %s; attempting backup recovery\n", path.UTF8String);
        NSString *corruptPath = [path stringByAppendingString:@".corrupt"];
        [fm removeItemAtPath:corruptPath error:nil];
        [fm copyItemAtPath:path toPath:corruptPath error:nil];

        NSString *bakPath = [path stringByAppendingString:@".bak"];
        if ([fm fileExistsAtPath:bakPath] && save_decode_file(bakPath, &loaded)) {
            *out = loaded;
            if (out_status) *out_status = BOW_SAVE_RECOVERED_BACKUP;
            fprintf(stderr, "bow: [save] recovered valid save from %s\n", bakPath.UTF8String);
            return true;
        }

        bow_save_init_defaults(out);
        if (out_status) *out_status = BOW_SAVE_CORRUPT_RESET;
        fprintf(stderr, "bow: [save] no valid backup; reset to defaults\n");
        return false;
    }
}

bool bow_save_write(const char *path_or_null, const BowSaveState *in) {
    if (!in) return false;
    @autoreleasepool {
        BowSaveState s = *in;
        s.magic       = BOW_SAVE_MAGIC;
        s.version     = BOW_SAVE_VERSION;
        if (s.mode >= BOW_MODE_COUNT) s.mode = BOW_MODE_STORY;
        s.shrines_lit &= 0xFu;
        s.shrines_puz &= 0xFu;
        s.arrow_mask   = (s.arrow_mask & BOW_ARROW_MASK_ALL) | (1u << ARROW_STARLIGHT);
        s.relics_mask &= 0x3FFu;
        s.ever_relics  = (s.ever_relics | s.relics_mask) & 0x3FFu;
        if (!isfinite(s.cp_x)) s.cp_x = 0.0f;
        if (!isfinite(s.cp_y)) s.cp_y = 4.39f;
        if (!isfinite(s.cp_z)) s.cp_z = 34.0f;
        if (!isfinite(s.cp_yaw)) s.cp_yaw = 0.0f;
        if (!isfinite(s.hp) || s.hp < 0.0f) s.hp = 100.0f;
        if (s.hp > 1000.0f) s.hp = 1000.0f;
        if (!isfinite(s.run_time_s) || s.run_time_s < 0.0f) s.run_time_s = 0.0f;
        if (!isfinite(s.master_vol)) s.master_vol = 0.85f;
        if (!isfinite(s.music_vol))  s.music_vol  = 0.70f;
        if (!isfinite(s.mouse_sens)) s.mouse_sens = 1.0f;
        if (s.master_vol < 0.0f) s.master_vol = 0.0f;
        if (s.master_vol > 2.0f) s.master_vol = 2.0f;
        if (s.music_vol  < 0.0f) s.music_vol  = 0.0f;
        if (s.music_vol  > 2.0f) s.music_vol  = 2.0f;
        if (s.mouse_sens < 0.05f) s.mouse_sens = 0.05f;
        if (s.mouse_sens > 10.0f) s.mouse_sens = 10.0f;
        s.crc32 = bow_save_crc32(&s);

        NSArray<NSNumber *> *f32Bits = @[
            @(f32_to_bits(s.cp_x)),
            @(f32_to_bits(s.cp_y)),
            @(f32_to_bits(s.cp_z)),
            @(f32_to_bits(s.cp_yaw)),
            @(f32_to_bits(s.hp)),
            @(f32_to_bits(s.run_time_s)),
            @(f32_to_bits(s.master_vol)),
            @(f32_to_bits(s.music_vol)),
            @(f32_to_bits(s.mouse_sens)),
        ];

        NSDictionary *dict = @{
            @"magic":             @(s.magic),
            @"version":           @(s.version),
            @"seed":              @(s.seed),
            @"mode":              @(s.mode),
            @"shrines_lit":       @(s.shrines_lit),
            @"shrines_puz":       @(s.shrines_puz),
            @"arrow_mask":        @(s.arrow_mask),
            @"relics_mask":       @(s.relics_mask),
            @"secrets_mask":      @(s.secrets_mask),
            @"codex_mask":        @(s.codex_mask),
            @"ever_relics":       @(s.ever_relics),
            @"onboarding_done":   @(s.onboarding_done),
            @"cp_x":              @(s.cp_x),
            @"cp_y":              @(s.cp_y),
            @"cp_z":              @(s.cp_z),
            @"cp_yaw":            @(s.cp_yaw),
            @"hp":                @(s.hp),
            @"run_time_s":        @(s.run_time_s),
            @"score":             @(s.score),
            @"freed":             @(s.freed),
            @"best_score_0":      @(s.best_score_0),
            @"best_score_1":      @(s.best_score_1),
            @"best_score_2":      @(s.best_score_2),
            @"best_grade_medals": @(s.best_grade_medals),
            @"best_time_ms_0":    @(s.best_time_ms_0),
            @"best_time_ms_1":    @(s.best_time_ms_1),
            @"best_time_ms_2":    @(s.best_time_ms_2),
            @"settings_bits":     @(s.settings_bits),
            @"master_vol":        @(s.master_vol),
            @"music_vol":         @(s.music_vol),
            @"mouse_sens":        @(s.mouse_sens),
            @"f32_bits":          f32Bits,
            @"crc32":             @(s.crc32),
        };

        NSError *err = nil;
        NSJSONWritingOptions opts = NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys;
        NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:opts error:&err];
        if (!data) {
            fprintf(stderr, "bow: [save] JSON encode failed: %s\n",
                    err.localizedDescription.UTF8String ?: "unknown");
            return false;
        }
        NSString *path = save_resolve_path(path_or_null);
        return path ? write_bytes_atomic(path, data) : false;
    }
}

uint32_t bow_save_compute_grade(float elapsed_s,
                                uint32_t freed_count,
                                uint32_t relics_mask,
                                uint32_t shrines_lit_mask,
                                uint32_t run_flags) {
    uint32_t pts = 0u;
    uint32_t shrines = popcount_u32(shrines_lit_mask & 0xFu);
    uint32_t relics  = popcount_u32(relics_mask & 0x3FFu);
    pts += shrines * 10u; /* up to 40 */
    pts += relics * 3u;   /* up to 30 */
    if (isfinite(elapsed_s) && elapsed_s > 0.0f) {
        if (elapsed_s <= 720.0f)       pts += 20u; /* <= 12 min */
        else if (elapsed_s <= 1080.0f) pts += 14u; /* <= 18 min */
        else if (elapsed_s <= 1500.0f) pts += 8u;  /* <= 25 min */
    }
    if (freed_count >= 500u)      pts += 10u;
    else if (freed_count >= 200u) pts += 6u;
    else if (freed_count >= 50u)  pts += 3u;
    if ((run_flags & RUN_FLAG_NO_DEATH) != 0u) pts += 10u;

    if (pts >= 85u) return BOW_GRADE_S;
    if (pts >= 65u) return BOW_GRADE_A;
    if (pts >= 45u) return BOW_GRADE_B;
    return BOW_GRADE_C;
}