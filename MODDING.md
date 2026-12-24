# *SUNSTRING* (`bow`) — Modding, Creator & Pipeline Guide

Practical, exact-command reference for adding creatures, hero props, maps, prefabs, shaders, VFX, waves, SFX, and lore to *SUNSTRING*. Every Python tool in `bow/tools/` is pure Python 3 stdlib (zero third-party dependencies).

> **Working directory:** Unless noted otherwise, run all commands below from `bow/`.
> For full in-engine editor shortcuts and UI details, see `bow/EDITOR_GUIDE.md`.

---

## Core Conventions & Art Direction

- **Coordinate space (Metal / glTF 2.0):** right-handed, **`+Y` up**, **`+Z` forward**, **1 unit = 1 m**, **CCW** front-face winding, grounded at **`Y = 0`**.
  - Converting directly from Blender (`+Z` up, `-Y` forward): `(bx, by, bz) → (bx, bz, -by)`.
  - Exporting `.glb` from **Blender 5.3** with **Transform → `+Y Up`** enabled already matches *SUNSTRING*'s Metal space.
- **Zero-blue palette (enforced):** *SUNSTRING* forbids pastel/sci-fi blue and cyan crystals.
  - **Corrupted / Rift:** charred obsidian, stained bone, blood crimson, molten magma-ember, eclipse void.
  - **Purified / Dawn:** alabaster ivory, burnished bronze, radiant sunlight gold.
  - `tools/validate_all_assets.py` rejects any vertex (sRGB `0..255`) matching either rule:
    - `b > 110 && b > r * 1.35 && b > g * 1.10`
    - `b > 80 && (b - max(r, g)) > 20`
  - `prop_loader.m` also clamps stray blue-dominant non-glow prop vertices at load time and remaps `mat_id = 3` glow to crimson-ember / purified gold.

---

## 1. Add or Edit a Creature (`.glb` ↔ `.cjson` → `creatures.bcr`)

### `BCR1` Limits & Archetype Slots

`tools/pack_creatures.py` compiles 8 skeletal creatures into a single 16 B-aligned little-endian `BCR1` binary (`creatures.bcr`) for Metal 3.2 GPU BAT skinning (`32 B` `SkinnedVert32`, `24 B` = `3 × half4` row-major `3×4` bone matrix per bone per frame).

| Constraint | Value |
| --- | --- |
| Archetype slots | `0..7` (unique; all 8 required for `validate_all_assets.py`) |
| Bones per rig | `1..28` (`BCR_MAX_BONES = 28`), up to 4 weights/vert summing to `1.0` (`255` packed) |
| LODs | `3` (`lod 0..2`), `<= 65,535` vertices per LOD |
| Clips (`4` required) | `idle` (loop, 24f), `run` (loop, 24f), `attack` (one-shot, 24f), `hit` (one-shot, 16f) |
| Per-vertex `meta[4]` | `[mat_id, part_id, emissive_u8, flags]` |

| `arch` | Canonical Name | Directory | Faction |
| --- | --- | --- | --- |
| `0` | `ash_wolf` | `assets/creatures/ash_wolf/` | Rift |
| `1` | `wendigo` | `assets/creatures/wendigo/` | Rift |
| `2` | `wyvern` | `assets/creatures/wyvern/` | Rift |
| `3` | `blight_beetle` | `assets/creatures/blight_beetle/` | Rift |
| `4` | `behemoth` | `assets/creatures/behemoth/` | Rift |
| `5` | `dawn_sentinel` | `assets/creatures_extra/dawn_sentinel/` | Dawn |
| `6` | `dawn_stag` | `assets/creatures_extra/dawn_stag/` | Dawn |
| `7` | `rift_archon` | `assets/creatures_extra/rift_archon/` | Rift |

**Creature `mat_id` (`meta[0]`, `0..4`):**

| `mat_id` | Surface |
| --- | --- |
| `0` | Hide / Fur |
| `1` | Bone / Armor |
| `2` | Ember |
| `3` | Magma-Weakpoint |
| `4` | Membrane / Cloak |

`import_glb.py` auto-matches animation names by alias (`idle/stand/breath/rest/pose`, `run/sprint/gallop/walk/trot/fly`, `attack/atk/bite/slash/strike/claw/lunge/slam/shoot`, `hit/hurt/damage/flinch/stagger/recoil`).

### Step-by-Step Pipeline

1. **Export from Blender 5.3:** face the creature along `-Y` (so `+Y Up` export yields `+Z` forward), apply scale/rotation, keep `<= 28` deform bones, paint zero-blue vertex colors (`COLOR_0`), and export **glTF Binary (`.glb`)** with `+Y Up`, Skinning, and Animations enabled.
2. **Import `.glb` → `.cjson`:**
   ```bash
   python3 tools/import_glb.py assets/creatures/ash_wolf/ash_wolf.glb \
     --mode creature --arch 0 --fps 24 \
     -o assets/creatures/ash_wolf/ash_wolf.cjson
   ```
   Optional flags: `--name NAME`, `--scale 1.0`, `--rotate-y DEG`, `--no-ground`, `--quiet`.
3. **Pack `creatures.bcr` (CLI):**
   ```bash
   python3 tools/pack_creatures.py \
     --in assets/creatures --in assets/creatures_extra \
     --out assets/creatures.bcr
   # Optional synthetic pack/round-trip self-test:
   python3 tools/pack_creatures.py --self-test
   ```
   (`./tools/build-mac.sh` also packs automatically into `build/creatures.bcr`.)
4. **Rig, sculpt, paint & polish in `⌘4 Animate`:**
   ```bash
   ./build/bow_mac --anim-editor
   ```
   - **Auto-Rig Templates (`⌘4 → Tools → Rig` or `⌘K → Auto-Rig Templates`):** 5 `BCR1`-ready auto-fit skeletons (**Biped**, **Quadruped**, **Wyvern**, **Hexapod**, **Archon**, all `<= 28` bones) plus 1-click clip-polish ops (Breathing, Anticipation, Overlap, Hit-React, 4-Clip Starter Set, Mirror L→R).
   - **3D Mesh Sculpt:** seam-safe bind-pose sculpting on posed meshes (Grab/Move, Inflate/Deflate, Smooth, Pinch/Crease, Flatten, Scale-Part) with X-Symmetry, Lock Ground (`y >= 0`), Auto-Recompute Normals, and 1-click **Propagate → LOD1/2**.
   - **3D Vertex Paint:** paint `sRGB` color, roughness, emissive, `mat_id 0..4`, and crevice AO directly onto `LOD0` (7 modes + 9 curated zero-blue swatches).
   - **Blend2D (2D Animation Blend-Space):** 1D/2D phase-matched Delaunay mixer (up to 12 sample points, auto-seeded from `Idle/Run/Attack/Hit`, optional 28-bit upper-body bone mask) with 1-click **Bake to New Clip**.
   - **QA Doctor (`⌘4 → Tools`):** checks foot-skate (**Plant Feet**), ground penetration (**Lift to Floor**), loop-seam continuity `0..100` / `A+–C` (**Heal Seam**), `>3σ` pop/jerk spikes, and BAT FP16 budget (`bones * frames * 24 B`).
   - **Bake → Horde (`⌘B`):** verifies `dM` / FP16 skinning accuracy, atomically packs `creatures.bcr`, and live-swaps the running GPU horde with no restart (or run `reload_creatures` in the `` ` `` console).
5. **Round-trip back to Blender (`export_glb.py`):**
   Use **Export `.glb`** inside `⌘4 → Tools → Rig`, or run the CLI (exact inverse of `import_glb.py`, preserving skin, `inverseBindMatrices`, all 4 clips, custom vertex metadata, and `extras.sunstring`):
   ```bash
   # Default glTF +Y-up (exact inverse of import_glb.py)
   python3 tools/export_glb.py assets/creatures/ash_wolf/ash_wolf.cjson \
     --lod 0 -o /tmp/ash_wolf.glb --validate

   # Export all 3 LODs, or +Z-up for importers with "+Y Up" disabled
   python3 tools/export_glb.py assets/creatures/ash_wolf/ash_wolf.cjson \
     --lod all --blender-coords --color-format float -o /tmp/ash_wolf_all.glb --validate

   # Batch-export every .cjson and .pjson under assets/
   python3 tools/export_glb.py --batch assets --out-dir /tmp/glb_out --validate

   # Verify full bidirectional round-trip accuracy
   python3 tools/test_glb_roundtrip.py
   ```

---

## 2. Add a Hero Prop (`.pjson`)

Hero props live in `assets/props/` (gameplay landmarks) and `assets/props_ruins/` (ruins/set-dressing) and are loaded by `bow_mac/mac/prop_loader.m`.

### Geometry & Material Rules

- **Coords & orientation:** Metal space `(bx, bz, -by)` from Blender; **base at `Y = 0`** (`bounds_min.y == 0`, auto-grounded by `import_glb.py` unless `--no-ground`), **`+Z` forward**, **CCW winding** matching vertex normals with positive signed volume, zero degenerate triangles.
- **Limits:** `<= 262,144` vertices, `<= 1,048,576` indices, finite floats only, zero blue-crystal vertices.
- **Required `.pjson` keys:** `version`, `name`, `bounds_min`, `bounds_max`, `positions`, `normals`, `uvs`, `ao`, `colors`, `meta`, `indices`.
- **`part_id = 0` for static props:** `meta[1]` stores a 2-bit `part_id` (`0 = base`, `1 = ring`, `2 = core` for animated shrine/orrery sub-parts). Because `import_glb.py` increments `part_id` once per glTF mesh node, **join static prop geometry into a single mesh node** in Blender before exporting so every vertex gets `part_id = 0`.
- **Prop `mat_id` (`meta[0]`, mapped from glTF material slot index `0..4`):**

| `mat_id` | Surface | Engine PBR Mapping |
| --- | --- | --- |
| `0` | Carved limestone / ashlar | `PBR_MAT_ASHLAR_STONE` |
| `1` | Burnished bronze / gold trim | `PBR_MAT_FORGED_METAL` (rune trim) |
| `2` | Cushion moss | `PBR_MAT_MOSS` (moss cap) |
| `3` | Rune / crystal glow (emissive) | Remapped crimson-ember / gold (zero blue/cyan) |
| `4` | Charred obsidian / dark tablet | `PBR_MAT_CLIFF_ROCK` |

### Import, Export & Spawn

```bash
# Convert .glb -> .pjson (auto-grounds base Y=0)
python3 tools/import_glb.py assets/props_ruins/my_obelisk.glb \
  --mode prop --scale 1.0 --rotate-y 0 \
  -o assets/props_ruins/my_obelisk.pjson

# Optional round-trip back to .glb
python3 tools/export_glb.py assets/props_ruins/my_obelisk.pjson \
  -o /tmp/my_obelisk.glb --validate

# Validate winding, base Y=0, bounds, and zero-blue palette
python3 tools/validate_all_assets.py
```

In-engine, press `Tab` → **`⌘1 World` → `Assets`** (left dock) to use **Import `.glb`…** (invokes `tools/import_glb.py` via `NSOpenPanel`) or click **Spawn in World** on any `.pjson`.

---

## 3. Create a New Playable Map & Prefab

### Level JSON (`assets/levels/*.json`)

Shipped maps: `valley.json` (Solen Vale), `eclipse_caldera.json`, `dawn_citadel.json`, `autumn_sanctuary.json`, and `storm_spires.json`. (`lore.json` and `waves.json` share the folder and are skipped by `test_maps_physics.py`.)

- **Required top-level keys:** `id`, `name`, `seed`, `bounds`, `spawn`, `anchors`, `zones`, `shrines`, `shrine_nodes`, `relics`, `spawn_zones` (plus `schema: 1`, optional `mood`, `platforms`, `palette`, `dawn_army_tiers`).
- **Hard simulation constants** (`bow_core/src/{sim,abi,world}.blood`):
  - `GRAVITY = 16.5 m/s²`, `EYE_HEIGHT = 1.72 m`, `PLAYER_RADIUS = 0.45 m`, `flow_world_half = 128.0 m` (`walk_radius = 115.0 m`).
  - `4` shrines (`BOW_MAX_SHRINES`), `10` relics (`BOW_MAX_RELICS`), **`<= 48` platforms** (`BOW_MAX_PLATFORMS`).
  - Keep the spawn-to-Orrery sightline corridor toward `(0, 22, -48)` unobstructed; all `lore_id` references must exist in `assets/levels/lore.json`.
- **Lighting `mood` (`0..4`):**

| `mood` | Name |
| --- | --- |
| `0` | Golden Hour |
| `1` | Amber Dusk |
| `2` | Storm Twilight |
| `3` | Blood / Astral Eclipse |
| `4` | Radiant Dawn |

- **Minimal header, `spawn`, and `platforms[]` entry:**
  ```json
  {
    "schema": 1,
    "id": "my_basin",
    "name": "My Basin",
    "seed": 88217,
    "mood": 2,
    "bounds": {
      "walk_radius": 115.0,
      "ridge_onset_r": 68.0,
      "flow_world_half": 128.0,
      "shadow_half": 74.0,
      "protected_corridor": { "x_min": -9.0, "x_max": 9.0, "z_min": -52.0, "z_max": 38.0 },
      "tree_free_corridor": { "x_min": -13.0, "x_max": 13.0, "z_min": -60.0, "z_max": 38.0 }
    },
    "spawn": { "x": 0.0, "y": 4.39, "z": 34.0, "eye_y": 6.11, "yaw_deg": 0.0, "pitch_deg": 2.0 },
    "platforms": [
      {
        "uid": 1001, "cx": 0.0, "top_y": 6.0, "cz": 12.0, "base_y": 0.0,
        "hx": 3.0, "hz": 3.0, "deck_thick": 0.6, "kind": 3,
        "launch_vy": 18.0, "nudge_x": 0.0, "nudge_z": -4.0, "flags": 0
      }
    ]
  }
  ```
  Platform `kind`: `0` = `tower`, `1` = `step`, `2` = `bridge`, `3` = `jumppad`. All 13 keys shown above are required on every platform.

### Prefabs (`assets/prefabs/*.prefab.json`)

Reusable `BowProp` + `BowPlatform` clusters stamped from **`⌘1 World` → `Prefabs`** (supports yaw rotation matching `+Z → (sin yaw, cos yaw)`, uniform scale, terrain-conforming Y snap or level-locked placement, and automatic foundation `base_y` sink):

```json
{
  "schema": 1,
  "id": "my_outpost",
  "name": "My Outpost",
  "category": "Gameplay",
  "description": "Small raised step with a target and boulder backstop.",
  "default_sink": 1.2,
  "conform_terrain": true,
  "props": [
    { "kind": "target",  "dx": 0.0, "dy": -0.06, "dz": -4.0, "scale": 1.0, "yaw": 0.0, "tint": 0.5, "radius": 0.65 },
    { "kind": "boulder", "dx": 0.0, "dy": -0.28, "dz": -6.5, "scale": 1.3, "yaw": 0.4, "tint": 0.5, "radius": 1.10 }
  ],
  "platforms": [
    { "kind": "step", "dx": 0.0, "dz": 4.0, "top_dy": 0.45, "base_dy": -1.2, "hx": 2.4, "hz": 1.5, "deck_thick": 0.0, "launch_vy": 0.0, "nudge_x": 0.0, "nudge_z": 0.0, "flags": ["block_creatures"], "keep_level": false }
  ]
}
```
- Valid `props[].kind`: `pine`, `autumn`, `boulder`, `arch`, `stone`, `target`.
- Valid `platforms[].kind`: `tower`, `step`, `bridge`, `jumppad`.

### Sculpting, Checking & Launching

- **`⌘1 World → Gen` (World Generator):** undoable hydraulic-droplet & thermal erosion, 7 feature stamps (Ridge, Plateau, Crater, Mesa, Valley Carve, Smooth All, Reset Deltas), 4 auto-biome PBR splat painters (Lush Alpine, Scorched Eclipse, Autumn Gold, Frost-Kissed), and forest/rock auto-scatter — with platform, spawn, and arch protection masks.
- **`⌘1 World → Gen → Spline` (Spline Scatter):** up to 8 named 3D Catmull-Rom splines (64 pts each, arc-length-uniform spacing, 4 presets) with undo-backed **Bake to Props**.
- **`⌘1 World` → Level Doctor:** 1-click map check (up to 256 findings) for floating/buried/OOB/duplicate props, shrine/relic counts, sightline corridor, and jump-pad reachability (analytical apex + 120 Hz arc), with 1-click auto-fixes (Ground, Clamp, Nudge, Remove, Boost).
- **Verify & boot from CLI:**
  ```bash
  # Check all maps in assets/levels/ (or just one with --only-cli)
  python3 tools/test_maps_physics.py --verbose
  python3 tools/test_maps_physics.py --only-cli --min-apex-margin 1.0 assets/levels/my_basin.json

  # Full asset tree check (also flags stray/unaccounted files under assets/)
  python3 tools/validate_all_assets.py
  python3 tools/validate_all_assets.py --skip-smoke --json

  # Launch directly into your map (add --editor to boot in Edit mode)
  ./build/bow_mac --level assets/levels/my_basin.json --editor
  ```

---

## 4. Author Shaders, VFX, Waves, SFX & Lore

### Shaders & VFX (`⌘5 VFX` + `ShaderForge`)

1. Open **`⌘5 → Graph`** (`⌘K → Visual Shader Graph (MSL)`): 20 node types + singleton `PBR Surface`, 4 *SUNSTRING* presets (default *Molten Obsidian*), live 64×64 PBR shader-ball preview, and optional `xcrun metal` syntax check. Exports to `shaders/user/user_surface.metal` (or `~/Desktop/` inside a `.app`).
2. Click **In Code** to hand the generated MSL 3.2 straight into **`⌘5 → Code`** (the in-engine Shader Code Editor, with a recursive `shaders/` picker, `⌘F`, and snippets).
3. Press **`⌘S`** to perform an atomic save (`fsync` + rename) and trigger live **`ShaderForge`** hot-reload. Compile diagnostics appear as inline gutter badges and a clickable strip. (You can also press **`⇧⌘R`** or run `reload_shaders` in the `` ` `` console.)
4. Also in `⌘5`: live-edit `VfxEffectDesc` presets, tune the 14 `PbrTexBank` overrides in **Material Studio** (`assets/materials/overrides.json`), and grade lighting in **`Mood → Atmos`** (`assets/moods.json`).

### Waves (`assets/levels/waves.json`)

Edit visually in **`⌘6 → Waves`** (`⌘K → Wave & Formation Designer`, up to 16 presets, 2D tactical preview, 1-click **Spawn / Test Wave**) or directly in `assets/levels/waves.json`:

```json
{
  "name": "First Skirmish",
  "rift_count": 120,
  "dawn_count": 24,
  "formation": "Line",
  "mood": 0,
  "center_x": 0.0,
  "center_z": -10.0,
  "radius": 28.0,
  "facing_deg": 0.0,
  "seed": 1001,
  "arch_pct": [65.0, 15.0, 5.0, 15.0, 0.0, 75.0, 25.0, 0.0]
}
```
- Valid `formation` values: `Line`, `Wedge`, `Pincer`, `Phalanx`, `Surround`, `Cavalry Flank` (lowercase / `cavalry_flank` also accepted).
- `arch_pct` has 8 entries matching `arch 0..7` (6 Rift + 2 Dawn, auto-normalized per faction in the designer).

### Procedural SFX Lab (`⌘6 Story`)

Instant 48 kHz stereo synth (up to `4.0 s`, soft-knee limiter `<= -1.0 dBFS`): 2 oscillators (Sine, Tri, PolyBLEP Saw/Square, FM-Bell, Karplus-Pluck), pitch envelope, White/Pink/Crackle noise, resonant TPT-ZDF SVF filter (LP/BP/HP), ADSR + Hold, soft-clip drive, and stereo ping-pong delay with `+1 oct` shimmer. Includes 8 *SUNSTRING* presets (D tonal center), **Audition / Randomize / Mutate `±15%`**, atomic **`.sfx.json`** Save/Load (default `~/Desktop/sunstring_sfx_<slug>.sfx.json`), and atomic **48 kHz 16-bit stereo `.wav`** export.

### Lore Writer (`assets/levels/lore.json` + `AD LINT`)

Open **Lore Writer** in **`⌘6 Story`** to edit `assets/levels/lore.json` (`schema: 1`) across all 8 categories: `chapters`, `shrines`, `monoliths`, `secrets`, `bosses`, `dawn`, `prompts`, and `endings`. Includes a live Georgia-serif preview (`Stele Card | Codex Page | Subtitle Banner`), atomic saves that preserve unknown JSON keys and immediately reload the in-game Codex (`J`), and the **`AD LINT`** pill flagging off-palette/retired terms (`blue crystal`, `cyan`, `skitterer`, `manta`).

### Signed `.app` User-Override Folder

When running the packaged `Sunstring.app`, the editor never mutates `Contents/Resources/` (preserving its code signature). Writes and overrides are transparently routed to:

```text
~/Library/Application Support/bow/
├── creatures.bcr      # Bake -> Horde override
├── lore.json          # Lore Writer override
├── lights.json        # Dynamic Light Rig override (⌘1 → Sky & ToD → Lights)
├── settings.json      # Graphics, controls, difficulty, audio, editor prefs
├── keybinds.json      # Remapped keybinds (⌘, → Keybinds)
├── feats.json         # Feats & lifetime run stats (⇧J)
└── <rel/asset/path>   # Overlay mirror for bundle-relative editor saves
```

One-off file exports (`.glb`, `.metal`, `.sfx.json`, `.wav`, screenshots, profiler CSV/JSON, `.gputrace`) default to `~/Desktop/` inside the `.app`.

---

## 5. Rebuild, Package & Verify

### Build (macOS + Xcode Metal toolchain)

Compiles `ShaderForge` (`shader_abi_check.py` + MSL 3.2 → `build/{bow,vfx,horde,pbr,game,editor}.metallib` + `shaders.manifest.json`) and `blood build bow_mac --release` in parallel, then packs `build/creatures.bcr`:

```bash
./tools/build-mac.sh
./tools/build-mac.sh --run
./tools/build-mac.sh --shot /tmp/check.png -- --level assets/levels/storm_spires.json --mood 2
./tools/build-mac.sh --bench
```

### Package `Sunstring.app`

Creates a double-clickable, ad-hoc-signed `build/Sunstring.app` using APFS `cp -c` clones (~0 MB extra disk space, leaving `build/bow_mac` untouched):

```bash
bash tools/package_app.sh
bash tools/package_app.sh --out build/Sunstring.app --icon ../renders/bow_v14_title.png --version 1.0.0
bash tools/package_app.sh --dry-run
```

### Verify (1-Command Master QA)

Runs all 10 gates: (1) `shader_abi_check.py`, (2) `blood test --release {vfx_core,ecs_core,bow_core}`, (3) `blood check bow_mac`, (4) `validate_all_assets.py`, (5) `test_maps_physics.py`, (6) `test_glb_roundtrip.py`, (7) `e2e_playtest.py --with-editor`, (8) `verify_editor.sh --require-shots`, (9) `codesign --verify --deep --strict Sunstring.app`, and (10) `Sunstring.app` `cwd="/"` headless smoke render:

```bash
bash tools/verify_all.sh
bash tools/verify_all.sh --quick --fail-fast   # skips e2e_playtest & editor screenshot passes
```
Flags: `--quick`, `--fail-fast`, `--root DIR`, `--bin PATH`, `--app PATH`, `--no-color`.

### Capture the Real-Footage Trailer (`make_trailer.py`)

Drives `./build/bow_mac --record` from `assets/trailer/sunstring_trailer.json`, mixes synced procedural in-game audio (`0.85`) with `tools/trailer_score.py` (`0.75`), encodes H.264 MP4, and writes a `6×4` contact sheet:

```bash
# Validate manifest & print commands without capturing
python3 tools/make_trailer.py --dry-run

# Fast 720p30 preview (or render a subset of 1-based shots)
python3 tools/make_trailer.py --draft --only 1-3

# Full 1080p60 master with optional 3.0 s editor flash
python3 tools/make_trailer.py --resume --include-editor \
  --out ../renders/sunstring_trailer_1080p60.mp4 \
  --contact-sheet ../renders/trailer_master_sheet.png
```