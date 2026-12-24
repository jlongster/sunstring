# SUNSTRING (`bow` v15)

A native 120 FPS first-person alpine-valley archery game built in **Blood 0.0.21** + pure **AppKit / Metal 3.2** (zero SDL3, zero Dawn).

## What's in v15 (5th Playable Map *Storm Spires*, `test_maps_physics.py` 5/5, `verify_all.sh` 12/12, 100/100 Tests)

- **5th Playable Map — *Storm Spires* (`assets/levels/storm_spires.json`, `mood: 2` Storm-Twilight):** 35/48 platforms (tall lightning-spire towers, ring/diagonal sky-bridges, 7 jump-pads, `min_margin = +2.54 m`), 4 shrines, 10 relics, 11 lore monoliths, elevated spawn bastion (`y = 11 m`, `eye_y = 12.72 m`, `pitch_deg = -3`) with an unobstructed sightline to the Helion Orrery and zero floating ballistas/monoliths. Registered in `validate_all_assets.py` (`REQUIRED_LEVELS`), the Title-screen 5-map cycle (`SOLEN VALE → ECLIPSE CALDERA → DAWN CITADEL → AUTUMN SANCTUARY → STORM SPIRES` in `host_mac.m`), the Editor `World → Gen → Level Presets` 3+2 button grid (`Valley | Caldera | Citadel` / `Sanctuary | Storm` in `ed_ws_world.m`, `clipped_labels=0` at 720p & 1080p), and `Cmd+K` → *Load Storm Spires* (`ed_core.m`).
- **Map Physics & Sightline Gate (`tools/test_maps_physics.py` — 5/5 PASS, 0 errors, 0 warnings):** Checks platform budgets, jump-pad ballistic apex margins (`g = 16.5`, `min_apex_margin = 1.00 m`), overhead occlusion, rim overlap, and spawn-to-Orrery LOS across all 5 maps. Shifted `eclipse_caldera.json` pads `1017–1020` (`cx = ±20.5`, `cz = 25 / -23`; `0.3 m` clear of towers `1003–1006`, `0.8 m` clear of bridges `1007`/`1008`) and `dawn_citadel.json` pads `2021`/`2022` (`cz = 25.8`; `0.4 m` clear of tower `2001` rim).
- **1-Command Master QA Runner (`tools/verify_all.sh` — 12/12 PASS in 53 s):** Runs `shader_abi_check.py` (23 TUs, 215 entries, 0 errors), `blood test --release` (**100/100**: `vfx_core` 12, `ecs_core` 21, `bow_core` 67), `blood check bow_mac` (`ok: check`), `validate_all_assets.py` (**124/124 PASS**, 5/5 levels, 0 blue verts), `test_maps_physics.py` (**5/5 PASS**), `test_glb_roundtrip.py` (**35/35 PASS**), `e2e_playtest.py --with-editor` (**26/26 PASS**, 25.4 s), `verify_editor.sh --require-shots` (**PASS**, 11/11 shots, 8/8 BCR1 `max|dM|=0`), `codesign --verify --deep --strict Sunstring.app`, and `Sunstring.app` `cwd="/"` headless smoke (`1,555,215` B). Supports `--quick` and `--fail-fast`.
- **v15 Metal Validation:** `MTL_DEBUG_LAYER=1` on `--level assets/levels/storm_spires.json --no-title --frames 6` (`1280×720`) and `--editor-shot world_gen` at both `1280x720@1` and `1920x1080@1`: **0 Metal validation errors**, `ui_overlaps=0 clipped_labels=0 scissor_oob=0 missing_glyphs=0 nan_verts=0`.

## What's in v14 ("FINAL SHINE" — Title 4-Map Picker, Zero Floating Bonus-Map Props, Caldera Sightline, 100/100 Tests)

- **Title-Screen 4-Map Selector (`hud_atlas.{h,m}`, `host_mac.m`):** Sleek antique-gold **`MAP: SOLEN VALE`** row (`HUD_ACT_CYCLE_MAP`) cycling `SOLEN VALE → ECLIPSE CALDERA → DAWN CITADEL → AUTUMN SANCTUARY → SOLEN VALE` via click, `Enter`/`Space`, or `A`/`D` / `←`/`→`, immediately loading the map and its live `BowMood` behind the Title screen (returning to `valley.json` snaps to mood 0 and clears the override for dynamic Story progression).
- **Zero Floating Props on All 4 Maps (`host_mac.m`, `ed_ws_world.m`, `ed_core.h`):** `[self reseatDeckRuins]` runs whenever platforms are replaced (`ed_cb_upload_platforms`, `--level`, Title-screen or Editor map switch), keeping each of the 4 `dawn_ballista`s only when a `PLAT_TOWER` contains `(x, z)` with `>= 1.2 m` margin (snapped to `top_y`, restoring all 4 exact `valley.json` placements when returning, and preserving user-spawned `seed >= 10000` instances). `seatedMonolithYForRelic:` seats every `lore_monolith` (and its discovery beam) flush on the current `PLAT_TOWER`/`PLAT_STEP` deck, Meridian Arch crown (`13.96 m` for R10), or `bow_terrain_height(x, z)`. Editor map presets (`Valley | Caldera | Citadel | Sanctuary`) now also sync and move the player spawn to `root["spawn"]` via `EdHostBridge.set_level_spawn`.
- **`eclipse_caldera.json` Spawn Sightline:** Raised spawn bastion `1001` (`top_y` `10.5 → 14.5 m`), `spawn` (`y: 14.5`, `eye_y: 16.22`, `pitch_deg: -3`), `M0` stele (`y: 14.5`), and front jump-pad `1016` (`top_y: 14.6`, `base_y: 14.3`) so the player looks cleanly over near sky-bridge `1007` (`13.8 m`) at the entire unobstructed Helion Orrery and eclipsed sun (all 6 jump-pads keep `>= 4.5 m` apex margin).
- **v14 QA & 1080p Horde Bench:** `shader_abi_check.py`: **PASS** (23 TUs, 215 entries, 0 errors); `blood test --release`: **100/100** (`vfx_core` 12, `ecs_core` 21, `bow_core` 67); `blood check bow_mac`: `ok: check`; `build-mac.sh`: **0 warnings, 0 errors**; `Sunstring.app` `codesign --verify --deep --strict` **PASS** before & after `cwd="/"` Finder-launch smoke (`--level assets/levels/autumn_sanctuary.json --no-title --frames 6`); `validate_all_assets.py`: **123/123 PASS** (0 blue verts); `e2e_playtest.py --with-editor`: **26/26 PASS** (25.2 s); `verify_editor.sh --require-shots`: **PASS** (11/11 shots, 8/8 BCR1 `max|dM|=0`); `MTL_DEBUG_LAYER=1` (`1280×720`, 6f) on Title + all 4 maps: **0 Metal validation errors**. 1080p `--bench-horde` (30f, load `15.93 21.06 23.29`): `0` **132.9 fps** (7.522 ms), `5k` **116.4 fps** (8.593 ms), `20k` **102.7 fps** (9.735 ms), `50k` **86.7 fps** (11.538 ms), `100k` **68.0 fps** (14.710 ms, 352.2 MB VRAM).

## What's in v13 (Every Button & Slider Live, 100% `.app` Write-Safe, `--level` 4 Maps, 24 Spawnable Ruins, 100/100 Blood Tests)

- **100% Signed-`.app` Write-Safety & Read Overlay:** `ed_core_resolve_write_path` / `ed_core_resolve_read_path` route all 12 editor save sites (layout, domain saves, backups, autosave, levels/hmap/splat/prefabs, atmosphere, materials, bow tuner, wave designer, replays, shader editor, anim rigs, splines) plus `hud_atlas.bin` cache writes to `~/Library/Application Support/bow` when running from a bundled `.app`. Verified from `cwd="/"` for both `--story` and `--editor-shot world`: bundle file list identical and `codesign --verify --deep --strict` stays valid before & after.
- **Every Button, Slider & Keybind Live:** `setKey:down:` queries `ed_core_keybinds()` for all Play actions; `sp_set_hot_reload`, windowed `internal_res`, bidirectional `weakpoint_magnetism`, and windowed `ui_scale` are wired live; `ed_ws_world_get_light_rig()` feeds `vfxBatch->lights[]` (capped at `VFX_MAX_LIGHTS`); Material Studio callbacks and `EdHostBridge.spawn_ruin` (all 24 ruin props) are live.
- **`--level <path>` Across All 4 Maps (with Elevated Spawn):** Loads `valley.json`, `eclipse_caldera.json` (Blood Eclipse `mood: 3`), `dawn_citadel.json` (`mood: 0`), and `autumn_sanctuary.json` (Amber Dusk `mood: 1`), applying platforms, mood, and the level's `spawn` (`x/y/z/yaw_deg/pitch_deg`) via `bow_v3_set_pose3` in `resetPoseToSpawn` so elevated-bastion maps spawn cleanly atop their deck.
- **100/100 Blood Tests (`ed_ffi_tests.blood`):** Added 7 new `bow_core` editor-FFI tests (`vfx_core` 12 + `ecs_core` 21 + `bow_core` 67 = **100/100**).
- **v13 QA & 1080p Horde Bench:** `shader_abi_check.py`: **PASS** (23 TUs, 215 entries, 0 errors); `blood check bow_mac`: `ok`; `build-mac.sh`: **0 warnings, 0 errors**; `validate_all_assets.py`: **123/123 PASS** (0 blue verts); `test_glb_roundtrip.py`: **35/35 PASS**; `e2e_playtest.py --with-editor`: **26/26 PASS** (25.0 s); `verify_editor.sh --require-shots`: **PASS** (11/11 shots, 8/8 BCR1 `max|dM|=0`); `MTL_DEBUG_LAYER=1` on `world`, `lights`, `shader_graph`, `keybinds`, `settings`, and `--level assets/levels/eclipse_caldera.json`: **0 Metal errors, 0 overlaps/clips**. 1080p `--bench-horde` (30f, load `15.70 21.86 25.67`): `0` **132.0 fps** (7.575 ms), `5k` **116.1 fps** (8.613 ms), `20k` **103.2 fps** (9.688 ms), `50k` **86.3 fps** (11.594 ms), `100k` **67.6 fps** (14.798 ms, 352.2 MB VRAM).

## What's in v12 (50 Editor Modules: SFX Lab, 2D Blendspace, Light Rig, Lore Writer, Shader-Graph Titles & Monument Clearance)

- **Procedural SFX Lab (`ed_sfx_lab`):** Live waveform + ADSR envelope synthesizer inside `Story → SFX Lab` (`--editor-shot sfx_lab`) with peak/RMS/render-time readouts, Audition, Random, Mutate ±15%, 48 kHz/16-bit `.wav` export, JSON save/load, and 8 *SUNSTRING* presets.
- **2D Animation Blendspace (`ed_blendspace`):** Interactive 2D Delaunay & 1D Speed/Strafe blendspace inside `Animate → Blend2D` (`--editor-shot blendspace`) with live cursor, Auto-Orbit, barycentric clip weights, phase readout, and unclipped coordinate readout.
- **Light Rig Studio (`ed_light_rig`):** Scene point-light & 3-Point Studio rig inside `World → Sky & ToD → Lights` (`--editor-shot lights`) with 3D viewport radius/target gizmos, up to 32 lights, 6 *SUNSTRING* presets, Kelvin ramp, intensity/radius/pulse/flicker controls with live sparkline, and JSON save/load.
- **Lore Writer (`ed_lore_editor`):** In-engine `lore.json` authoring workspace inside `Story → Lore` (`--editor-shot lore_ed`) with search/category filter, `+New` / `Dup` / `Delete`, 32-step undo/redo, live art-direction lint (`AD LINT`), signed-`.app` Application Support save routing, and live Georgia-serif *Stele Card* / *Codex Page* / *Subtitle Banner* preview.
- **Shader-Graph Titles & Monument Clearance:** Crisp, readable node titles across all nodes in `ed_shader_graph` (`--editor-shot shader_graph`), plus procedural tree/boulder exclusion around both `eclipse_monolith_gate`s (`r = 5.5 m`) and `dawn_war_tent`s (`r = 4.0 m`) in `host_mac.m`.
- **v12 QA & 1080p Horde Bench (50 `ed_*.{c,m}` modules, 35 Blender assets, 99 placed ruins):** `blood test --release`: **93/93** (`vfx_core` 12, `ecs_core` 21, `bow_core` 60); `blood check bow_mac`: `ok`; `build-mac.sh`: **0 warnings, 0 errors**; `validate_all_assets.py`: **123/123 PASS** (0 blue verts); `test_glb_roundtrip.py`: **35/35 PASS**; `e2e_playtest.py --with-editor`: **26/26 PASS**; `verify_editor.sh --require-shots`: **PASS** (11/11 shots, 8/8 BCR1 `max|dM|=0`); `MTL_DEBUG_LAYER=1` on `sfx_lab`, `blendspace`, `lights`, `lore_ed`, `shader_graph`: **0 Metal errors, 0 overlaps/clips** (both 720p and 1080p); `Sunstring.app` (34 MB) packaged, Finder-launched from `cwd="/"`, and `codesign --verify --deep --strict` clean before & after. 1080p `--bench-horde` (30f): `0` **132.2 fps** (7.565 ms), `5k` **117.3 fps**, `20k` **104.2 fps**, `50k` **86.5 fps**, `100k` **68.2 fps** (14.665 ms, 352.2 MB VRAM).

## What's in v11 (Visual MSL Shader Graph, 12 Feats, Live Bow Tuner FFI, 3 Difficulties, PR7 — 46 Editor Modules, 35 Blender Assets)

- **Visual MSL 3.2 Shader Graph (`ed_shader_graph`):** Node-based PBR surface graph inside `VFX → Graph` (`Cmd+K` → *Visual Shader Graph (MSL)*, `--editor-shot shader_graph`) with 21 node types, 4 presets (*Molten Obsidian*, *Gilded Alabaster*, *Eclipse Corona*, *Mossy Limestone*), type-colored cubic-Bezier wires, cycle rejection, live 64×64 preview swatch, MSL 3.2 emission + optional `xcrun` syntax check, and JSON/`.metal` export.
- **12 *SUNSTRING* Feats & Lifetime Run-Stats Ledger (`ed_feats`):** Dark-obsidian & antique-gold folio with SDF medallions, 12 tracked feats, lifetime stats (freed, arrows loosed, crits, shrines, best time, best grade), FIFO golden-hour unlock toasts (suppressed in `--shot`/`--editor-shot`/`--bench`), and atomic JSON persistence at `~/Library/Application Support/bow/feats.json` (`auto_persist = false` in headless/shot mode). Press `Shift+J` in Play mode (leaving `K` for 2-faction army clash) or `Cmd+K` → *Feats & Achievements* (`--editor-shot feats`). Wired into `ed_core_should_lock_cursor()` and the topmost-first `Esc` chain (`palette → shortcuts → settings → feats → codex → tacmap → photo`).
- **6 New `bow_core` v11 FFI Calls & 3 Difficulty Presets:** Wired `bow_v6_set_relic_found` (fixes `P1-6`), `bow_v6_set_shrine_lit` (both `1` and `0`), `bow_ed_set_arrow_tuning` & `bow_ed_reset_arrow_tuning` (from `ed_ws_lab_get_bow_tuner()`'s `on_apply` callback as exact ratios vs *Balanced* = `1.0` identity), and `bow_v6_set_difficulty` / `bow_v6_get_difficulty` (*Story* `0.55×` dmg, *Watcher* `1.0×`, *Eclipse* `1.5×` dmg & score) in `ed_settings` → *Controls*.
- **PR7 Landmarks (35 Blender Assets, 99 Placed Ruins):** Added `oathwood_bow_shrine` (2), `dawn_war_tent` (2), `ancient_bridge_pylon` (4), and `eclipse_monolith_gate` (2) — bringing the repo to **35** `.blend`/`.glb` assets (8 rigged `.cjson` creatures + 27 `.pjson` props, 0 blue vertices) and **46** `ed_*.{c,m}` editor modules.
- **v11 QA & 1080p Horde Bench:** `blood test --release`: **93/93** (`vfx_core` 12, `ecs_core` 21, `bow_core` 60); `validate_all_assets.py`: **123/123 PASS** (0 blue verts); `test_glb_roundtrip.py`: **35/35 PASS**; `e2e_playtest.py --with-editor`: **26/26 PASS**; `verify_editor.sh --require-shots`: **PASS** (11/11 shots, 8/8 BCR1 `max|dM|=0`); `MTL_DEBUG_LAYER=1` on `shader_graph` & `feats`: **0 errors, 0 overlaps/clips**; `Sunstring.app` packaged, Finder-launched from `cwd="/"`, and `codesign --verify --deep --strict` clean. 1080p `--bench-horde` (30f): `0` **131.7 fps** (7.595 ms), `5k` **116.8 fps**, `20k` **103.4 fps**, `50k` **86.5 fps**, `100k` **68.0 fps** (14.715 ms, 352.2 MB VRAM).

## What's in v10 GOLD MASTER (44 Editor Modules, 31 Blender Assets, P0/P1 Audit Fixes, Standalone `Sunstring.app`)

- **P0/P1 Audit Fixes & macOS Lifecycle:** RT-safe atomic audio reset (`audio_dsp_request_reset` / `audio_mac_request_reset` — zero `atomic_init` on the audio thread, SPSC ring drain), native `Sunstring` + `Window` `NSMenu` and `NSApplicationDelegate` clean shutdown, `⌘H`/`⌥⌘H`/`⌘M`/`⌘W`/`⌃⌘F` passthrough while preserving `⌘Q` (`BTN_QUIT`), topmost-first `Esc` modal dismissal chain (`palette → shortcuts → settings → codex → tacmap → photo`), Photo Mode cursor-lock/modal-isolation fixes, `O`/`M`/`J` gated on `!in_game_menu`, and `assets/creatures_extra` loading in the Animation Studio (`--editor-shot anim_stag` displays the rigged 23-bone `dawn_stag` with `dM=0 OK`).
- **Standalone Finder-Launchable `Sunstring.app` (32 MB, down from 66 MB):** Direct Mach-O executable (`Contents/MacOS/Sunstring`) with `chdir(resourcePath)` startup fallback, `resourcePath` fallbacks for metallibs/shaders/packs, bundled `shaders/` + ABI headers + helper scripts, `*.blend` sources excluded, and zero writes inside the signed bundle (verified by launching from `cwd="/"` with `--editor-shot shader_code` and re-verifying `codesign --verify --deep --strict`).
- **3 New Editor Modules (44 Total `ed_*.{c,m}`):** Spline Scatter Tool (`ed_spline`, `--editor-shot spline`), Auto-Rig Templates & Clip Polish (`ed_rig_templates`, `--editor-shot rig_tpl`), and Rebindable Keybinds (`ed_keybinds`, 51 actions with conflict detection, `--editor-shot keybinds`), plus `Cmd+K` entries and `--editor-shot anim_stag`.
- **PR6 Monuments, Level, Prefabs & Bidirectional GLB I/O (31 Blender Assets, 89 Placed Ruins):** Added `titan_sun_arrow` (2), `rift_ribcage_arch` (2), `ruined_colonnade` (3), and `sun_altar_dais` (2) — bringing the repo to **31** `.blend`/`.glb` assets (8 rigged `.cjson` creatures + 23 `.pjson` props, 0 blue vertices), **4** levels (adding `autumn_sanctuary.json`), and **10** prefabs (adding `archery_range`, `birch_grove_ring`, `sanctuary_gate`, `sniper_bastion`). Added `tools/export_glb.py` and `tools/test_glb_roundtrip.py` (31/31 exported & validated, 8 creatures + 4 props re-imported cleanly).
- **Gold Master QA:** `blood test --release`: **89/89** (`vfx_core` 12, `ecs_core` 21, `bow_core` 56); `validate_all_assets.py`: **111/111 PASS** (0 blue verts); `test_glb_roundtrip.py`: **31/31 PASS**; `e2e_playtest.py --with-editor`: **26/26 PASS**; `verify_editor.sh --require-shots`: **PASS** (11/11 shots, 8/8 BCR1 round-trip `max|dM|=0`); `MTL_DEBUG_LAYER=1` smoke on `spline`, `rig_tpl`, `anim_stag`, `keybinds`, `doctor`: **5/5 PASS** (0 Metal validation errors, 0 UI overlaps/clips/OOB/missing glyphs/NaN verts).

## What's in v9 (41 Editor Modules, Codex & Bestiary, Tactical Map, Settings, Atmos Studio, Bow Tuner, Doctors & PR5)

- **Lore Codex & 8-Creature Bestiary (`ed_codex`):** Press `J` in Play mode (or `Cmd+K` → *Lore Codex & Bestiary*, `--editor-shot codex` / `bestiary`) for the dark-obsidian & antique-gold 4-tab folio (*Chronicle*, *Shrines*, *Quiver & Combos*, *Bestiary*) loaded from `lore.json` and fed by live `WorldV3` shrines/relics/arrows/chapter plus live `HordeArchSpec[8]` stats.
- **Interactive 2D Tactical Map (`ed_tactical_map`) & Persistent Settings (`ed_settings`):** Press `M` in Play mode for the topographic valley map with shrine/relic/platform/flow/SDF overlays and click-to-focus/teleport (`--editor-shot tacmap`). Press `⌘,` (or Pause → *Settings*) for Graphics, Controls, Audio, Editor, and Keybinds (`--editor-shot settings`). Both (plus `J` Codex and `O` Photo Mode) cleanly unlock the cursor and block gameplay input while open.
- **Atmosphere Studio (`ed_atmos_studio`), Bow Tuner (`ed_bow_tuner`), Mesh Sculpt (`ed_sculpt_mesh`), Level & Anim Doctors (`ed_level_doctor`, `ed_anim_compare`):** **41** `ed_*.{c,m}` editor modules total. Live 2D Sun-Arc dial, 6 mood presets, 2-mood blend, and 3-way Lift/Gamma/Gain color grading wired into `host_mac.m` via `ed_atmos_apply_to_mood` (strict bit-exact identity when untouched; `--editor-shot atmos`), ballistic arc & affinity tuner (`--editor-shot bow_tuner`), one-click Level Doctor (`--editor-shot doctor`), and Animation QA / foot-skate / loop-seam / BAT doctor (`--editor-shot anim_qa`).
- **PR5 Sculpted Ruins (27 Blender Assets, 80 Placed Ruins):** Added `dawn_ballista` (4 watchtower mounts), `fallen_orrery_gear` (3), `watcher_bell_frame` (2), and `magma_fissure_vent` (6) — bringing the repo to **27** `.blend`/`.glb` assets (8 rigged creatures + 19 `.pjson` props, 0 blue vertices).
- **Victory / Defeat End-Cards & QA:** Dark-obsidian translucent scrim cards with antique-gold/bronze hairline borders, hidden bow viewmodel, and zero corrupted crimson tethers on Victory. Unit + property-based tests: **89/89** (`vfx_core` 12, `ecs_core` 21, `bow_core` 56); `e2e_playtest.py --with-editor`: **26/26 PASS**; `verify_editor.sh --require-shots`: **PASS** (11/11 shots, 8/8 BCR1 round-trip `max|dM|=0`); `build/Sunstring.app` packaged & `codesign --verify --deep --strict` clean.

## What's in v8 (Landmarks, Shader Editor, Wave Designer, World Gen, Photo Mode, Vertex Paint & `Sunstring.app`)

- **8 New Blender Landmark Props (48 placed instances):** `fallen_colossus_skull`, `watcher_banner`, `stone_lantern`, `rift_obelisk`, `golden_waygate`, `watcher_cairn`, `obsidian_spire_cluster`, and `ancient_sundial` under `assets/props_ruins/`, plus `dawn_citadel.json` and `eclipse_caldera.json` level presets and `waves.json`.
- **In-Engine MSL 3.2 Shader Code Editor (`ed_shader_editor`):** Syntax-highlighted live editor, file browser with line counts, find, snippets, diagnostics, and `Cmd+S` save/hot-reload inside `VFX` (`--editor-shot shader_code`).
- **Wave & Formation Designer (`ed_wave_designer`) + Audio Visualizer (`ed_audio_viz`):** Preset editor, 2-faction ratio bar, and 2D tactical formation radar in `Story` (`--editor-shot waves`), paired with a lock-free real-time PCM tap from `audio_mac` into the oscilloscope/FFT/LUFS visualizer.
- **Procedural World Generator (`ed_world_gen`):** Level presets (Valley/Caldera/Citadel), hydraulic & thermal erosion, feature stamps, auto-biome splat, and auto-scatter in `World` (`--editor-shot world_gen`).
- **Photo Mode (`ed_photo`) & 3D Vertex Paint (`ed_vpaint`):** Press `O` in Play mode (or `Cmd+K` → *Toggle Photo Mode*, `--editor-shot photo`) for freeze/slow-mo, FOV/prime lenses, roll, exposure EV, mood picker, rule-of-thirds/golden-ratio grids, 2.39:1 letterbox, and PNG capture. Live 3D creature vertex-color/roughness/emissive/`mat_id` painting with X-symmetry and LOD1/2 propagation lives in `Animate → Tools`.
- **Double-Clickable `build/Sunstring.app`:** `bash tools/package_app.sh` builds an ad-hoc-signed macOS bundle with `AppIcon.icns` using APFS `cp -c` clones (~0 MB extra disk).
- **HUD Screen Flags & QA:** Added `--demo-pause`, `--demo-victory`, and `--demo-defeat`. Unit tests: **75/75** (`vfx_core` 8, `ecs_core` 16, `bow_core` 51); `e2e_playtest.py --with-editor`: **26/26 PASS**; `verify_editor.sh --require-shots`: **PASS** (8/8 BCR1 round-trip `max|dM|=0`, 11/11 shots).

## What's in v7 (In-Engine 3D Editor & Animation Studio)

See **[EDITOR_GUIDE.md](EDITOR_GUIDE.md)** for the full workspace, shortcut, and workflow reference.

- **Instant Play ↔ Edit (`Tab` / `F1`):** Toggle between gameplay and the 6-workspace native-Retina Metal 3.2 editor (`World`, `ECS`, `Playground`, `Animate`, `VFX`, `Story`) at any time, or click `EDITOR [TAB]` on the Title/Pause screen. Launch directly with `--editor`, `--anim-editor`, or `--playground`.
- **Drop-Down Developer Console (`` ` ``):** Toggles in both Play and Edit modes (`` Shift+` `` for tall view) with 30 built-in commands, inline CVars, log filters, history, and Tab autocomplete.
- **Live World, PBR & Studio Stage (`editor.metallib`):** Terrain sculpting/splat painting (with 4-frame-safe VB retirement and live `splatOv0/1` overrides), live 14-material `EdMatOverride` shader-ball studio, 128 m AA-grid Creature Lab & Animation Studio stage (X-ray bones, motion arcs, onion-skinning, weight-paint heatmap), deep CPU/GPU/SLC profiler, and deterministic `.keys` input-tape replay (`--record-keys` / `--replay`).
- **Headless Editor Capture & Audit:** `--editor-shot <target>` (`world`, `world_brush`, `ecs`, `playground`, `anim_pose`, `anim_curves`, `anim_weight`, `vfx`, `story`, `palette`, `help`, `console`, `materials`, `quest_graph`) with `--shot-size <WxH@dpr>`, `--shot-out <path_or_dir>`, and `--force-render-cap` writes sRGB PNGs via ImageIO and prints an `ed_audit` line.

## What's in v6 (*SUNSTRING*)

- **Full Game Loop, Story & Title Screen:** Launches into a live **Title Screen** with a sweeping 48 s valley orbit camera (`PLAY STORY` / `SANDBOX` / `QUIT`, or `Enter` / `1` / `2`). Includes `STORY`, `SANDBOX`, `PAUSED` (`Esc` / `P`), `VICTORY`, and `DEFEAT` modes, 4 Leyline Shrines with shootable resonance pylons, 10 lore monoliths/relics, a multi-phase Helion Orrery finale, and atomic CRC-32 save persistence (`~/Library/Application Support/bow/save.json`).
- **Art Direction & 5 Dynamic Moods (`BowMood`):** Zero bright blue/cyan crystals. Rift/Unspent forces and corrupted shrines use charred obsidian, soot-stained bone, dried-blood umber, smoldering blood-crimson, and molten magma-ember; Dawn allies, purified shrines, and the player use alabaster-ivory, burnished bronze/gold, and radiant pale sunlight-gold. `BowMood` (384 B, bound at `[[buffer(12)]]` in `P2` VS/FS and `P8` FS) drives Golden Hour (`0`), Amber Dusk (`1`), Storm Twilight (`2`), Blood Eclipse (`3`), and Radiant Dawn (`4`).
- **8 Creature Archetypes & 2-Faction Army Clashes:** `build-mac.sh` packs `assets/creatures` + `assets/creatures_extra` into `build/creatures.bcr` (`0` Ash Wolf, `1` Wendigo, `2` Wyvern, `3` Blight Beetle, `4` Behemoth, `5` Dawn Sentinel ally, `6` Dawn Stag ally, `7` Rift Archon). Press `K` (or pass `--demo-clash` / `--allies <N|Nk>`) to unleash Dawn vs Rift battles with arcing golden allied arrow volleys.
- **Hero Props, Ruins, Beams & Weather (`game.metallib`):** Sculpted `.pjson` hero props (`leyline_shrine`, `lore_monolith`, `resonance_pylon`) plus optional `assets/props_ruins/` (`fourth_ring` half-submerged in the Mirror Tarn at `(-12.5, -0.35, -7.5)`, `watcher_statue`, `ruin_arch_broken`, `ancient_brazier`) rendered in `P1` shadow and `P2` opaque, alongside `P2` RGB-only transparent shrine sky-beams/tethers, guiding-wind ribbons (`Z`), allied arrow volleys, 16,384 weather motes, Spirit Orbs, and Finale Phase-2 Boss Seal Nodes.
- **Native-Retina HUD (`hud_atlas` + `hud.metal`):** CoreText 1024² SDF glyph atlas rendered in a single instanced premultiplied-alpha draw in `P8` at full drawable resolution (hide with `--hide-hud`).
- **48 kHz Procedural Audio (`audio_dsp.c` + `audio_mac.m`):** Zero-asset 64-voice C23 synth, 8×8 Hadamard FDN canyon reverb, reactive D-modal music, and `AVAudioEngine` host (`N` to mute, `--no-audio` to disable, `--dump-wav <path>` for a 20 s offline escalating demo WAV).
- **Deterministic Headless MP4/WAV Recording (`--record` + `--script`):** Fixed-timestep (`30` or `60` fps) raw BGRA pipe straight to `ffmpeg` (`libx264`, zero `.ppm` files) paired with sample-exact `audio_offline_step` 48 kHz stereo WAV, muxed to AAC 256 kbps MP4 with optional JSON camera/event scripting (`--script <path.json>`).

## What's in v5

- **GPU-Baked PBR & Sky IBL (`PbrTexBank`):** Single-command-buffer boot bake from `pbr.metallib` producing 14 mipmapped 1024² PBR materials (`pbrAlbedoAo` sRGB view + `pbrNrmRh`), 4 mipmapped 512² foliage cards (`folAlbedoA` + `folNrmRt`), a 512² micro-detail normal/roughness/AO map, a 256² GGX split-sum BRDF LUT, a 128² 6-mip prefiltered sky IBL cubemap, and 16× anisotropic filtering. Export an 8×5 PPM contact sheet with `--dump-pbr <path>`.
- **UV-Mapped World Props, Foliage Cards & Lush Meadow (`WorldMeshBankV5`):** Tangent-framed 48 B `WorldVertV5` meshes split into opaque (backface-culled, full TBDR HSR) and alpha-cutout foliage card slices (double-sided, drawn after opaques with `_hdrTex.a = 0`), plus ~5,000 scattered meadow wildflowers, ~2,800 pond-shore reeds and tall-grass tufts, and **85,000** wind-swaying meadow grass blades (up from 45,000, denser near the clearing, path, and pond).
- **Half-Res GTAO & Volumetric Sun Shafts (`post_gtao_vol.metal`):** Half-res `RG16Float` GTAO (3 slices × 4 steps + separable depth-aware bilateral blur, skipping the `z < 0.04` viewmodel) and quarter-res `RGBA16Float` shadow-mapped volumetric golden-hour sun shafts (16-step IGN raymarch + bilateral blur), synchronized via `_fAoVol` and composited in `P8`. Toggle with `--no-gtao` / `--no-vol`.
- **ShaderForge Build, Disk Cache & Live Hot-Reload:** `tools/shader_abi_check.py` + `tools/shader_build.py` compile `bow`, `vfx`, `horde`, and `pbr` `.metallib`s plus `build/shaders.manifest.json`. At runtime, `ShaderPipeline` caches PSOs in `MTLBinaryArchive` under `~/Library/Caches/bow/shaders/`, specializes zero-cost debug views via `[[function_constant(10)]]` (press `B` to cycle `0..8`, or pass `--debug-view <0..10>`), and polls `.metal`/`.h` edits in windowed mode for live all-or-nothing hot-reload (disable with `--no-hot-reload`).

## What's in v4

- **5 Rigged Creatures (`creatures.bcr`):** Packed articulated creature meshes and animations across all 5 horde archetypes (Cinder Skitterer, Hollow Stalker, Rift Manta, Rift Bearer, Obsidian Colossus), built from `assets/creatures/*.cjson` via `tools/pack_creatures.py` (or copied from `assets/creatures.bcr`, overridable with `--creatures <path>`).
- **Elevated Archer Platforms & Jump-Pads:** Procedural ancient limestone-and-timber watchtowers (battered masonry, corner buttresses, open-edge decks with low corner merlons and pulsing amber fire braziers), beveled jump-steps with warm-ivory edge cues, pillar-free stone-and-timber sky-bridges, and 16-gon jump-pads with pulsing electric-cyan & gold inlaid rune rings. Ground creatures are strictly excluded from tower/step footprints (both at spawn and after PBD separation) and prowl/face upward at the base when you shoot from above.
- **God Mode Free-Fly & High-Altitude Overview:** Press `G` (or pass `--god` / `--cam3`) to fly freely across the valley with height-attenuated atmospheric fog and a ground-anchored directional shadow frustum.
- **VFX Governor Warmup Fix:** `vfx_update_governor` ignores initial/post-resize/post-reset warmup spikes and clamps single-frame hitches so `budget_q` stays at `1.000` when GPU time is under `4.8 ms`.

## Core v3 Architecture

- **Massive GPU Horde (up to 131,072 enemies):** GPU-resident SoA simulation, 4-tier hierarchical grid, 256×256 CPU-updated flow field, 512×512 terrain/obstacle SDF, continuous arrow CCD, weakpoint magnetism, LOD0–2 faceted meshes, 8×8 hemi-octahedral LOD3 impostors, LOD4 depth-tested compute splats, and 512×512 ground contact AO with a closed-loop 120 Hz LOD governor.
- **Helion Orrery & GPU VFX:** Procedural orbiting obsidian-and-gold Orrery at `(0, 28.5, -48)` with multi-tier detonation shockwaves, 1M+ A0/A1 compute-splatted particles, A2 stretched sparks, A3 6-way lit half-res puffs, A4 instanced mesh debris/leaves, A5 ribbons/bolts, horde death-event bridge, 16×9×16 clustered proxy lights, 256×256 pond ripples, half-res screen distortion, and 5-mip Jimenez bloom with an AIMD GPU-time governor.
- **Single-CB `P0`–`P8` Frame Graph:** `MTLFence`-synchronized compute/shadow/4× MSAA TBDR (memoryless color & depth, `Min`-resolved `Depth32Float`, `2048² Depth16Unorm` shadows), signed `_hdrTex.a` mask (`+1` viewmodel, `-0.7/-1.0` enemy), `1920×1080` aspect-preserving internal resolution cap in windowed mode (override with `--native-res`), and late `[layer nextDrawable]` acquisition.
- **Combat Feel:** 4 arrow types, 160 ms Perfect Draw window, hitstop, combo multiplier (`x1`–`x20`), and color-coded hitmarkers (white normal, gold bullseye/kill/Orrery, cyan crit/headshot).

## Build & Run (macOS, Apple Silicon)

```bash
cd ~/projects/blood-gpu-game/bow
./tools/build-mac.sh --run
```

`build-mac.sh` runs ShaderForge (`tools/shader_abi_check.py` + `tools/shader_build.py --out build`) to build `bow.metallib`, `vfx.metallib`, `horde.metallib`, `pbr.metallib`, `game.metallib`, `editor.metallib`, and `shaders.manifest.json` in parallel with `bow_mac`, then atomically moves `bow_mac` (and 8-archetype `creatures.bcr`) into `build/`.

## Arrow Affinities

| Key | Arrow | Role |
| --- | --- | --- |
| `1` | **Starlight (Pierce)** | High-velocity skewer through multiple enemies (default) |
| `2` | **Solar** | Explosive molten-gold detonation blast (up to 2 charges) |
| `3` | **Vortex** | Gravity well that pulls and clusters the horde (cooldown) |
| `4` | **Gale (Volley)** | Multi-arrow spread/rain for crowd clearing (cooldown) |
| `5` | **Storm Arc** | White-gold/crimson chain-lightning arc |
| `6` | **Astral-Rime** | Slowing/freezing crowd-control shot |

## Creature Archetypes

| ID | Archetype | Faction | Profile |
| --- | --- | --- | --- |
| 0 | **Ash Wolf** | Rift | Fast ground-swarm pack hunter |
| 1 | **Wendigo** | Rift | Tall horned stalker with weakpoint |
| 2 | **Wyvern** | Rift | Flying winged predator |
| 3 | **Blight Beetle** | Rift | Grounded volatile bug (chain blasts) |
| 4 | **Behemoth** | Rift | Heavy armored obsidian titan |
| 5 | **Dawn Sentinel** | Dawn (Ally) | Alabaster-and-bronze shield guardian |
| 6 | **Dawn Stag** | Dawn (Ally) | Swift radiant antlered charger |
| 7 | **Rift Archon** | Rift | Hovering/flying elite caster |

## Controls

- `Hold LMB` / `Release LMB` — draw and loose arrow (click-to-lock does not fire)
- `RMB` — cancel draw without firing
- `1`–`6` or `Scroll Wheel` — select / cycle arrow affinity
- `Q` / `X` — Gale-Dash
- `Z` — pulse guiding-wind ribbon
- `K` — spawn / toggle 2-faction Dawn Ally vs Rift Horde clash
- `M` — toggle interactive 2D Tactical Map (unlocks cursor; `M` / `Esc` to close)
- `J` — toggle Lore Codex & Bestiary (unlocks cursor; `J` / `Esc` to close)
- `O` — toggle Photo Mode (freeze/slow-mo, lenses, grids, letterbox, PNG capture)
- `⌘,` — toggle persistent Settings modal (Graphics, Controls, Audio, Editor, Keybinds)
- `N` — mute / unmute procedural audio
- `Tab` / `F1` — toggle Play ↔ 3D Editor (`Shift+Tab` plays from editor camera; see [EDITOR_GUIDE.md](EDITOR_GUIDE.md))
- `` ` `` — toggle drop-down developer console in Play or Editor (`` Shift+` `` toggles tall view)
- `P` / `Esc` — pause / resume (unlocks cursor for clickable menu; `Cmd+Q` quits)
- `-` / `=` — step horde tier down / up
- `H` — refill / cycle horde
- `0` — clear horde to 0
- `V` — toggle GPU VFX
- `B` — cycle ShaderForge debug view (`0` Off, `1` Albedo, `2` Normal, `3` Roughness, `4` AO, `5` Shadow, `6` Lighting, `7` LOD, `8` Clusters)
- `WASD` / Arrow keys — walk (`Shift` sprint, `Space` jump)
- `G` — toggle **God Mode** free-fly (shows `[GOD]` in window title): `WASD` move, `Space` / `E` fly up, `C` / `Ctrl` fly down, `Shift` fast fly
- `Mouse` — look (locks in gameplay; free cursor on Title/Pause/Victory/Defeat)
- `R` — respawn at the overlook `(0, 34)` and reset state
- `F` — toggle fullscreen

Target rings score **10** (gold bullseye), **8** (crimson), **6** (slate), and **4** (cream).

## CLI Flags

| Flag | Description |
| --- | --- |
| `--horde <N\|1k\|5k\|20k\|50k\|100k>` | Initial horde target (default `5000`, max `131072`) |
| `--no-horde` | Disable GPU horde subsystem |
| `--no-vfx` | Disable GPU VFX subsystem (falls back to 3-mip bloom & legacy pollen/bursts) |
| `--vfx-showcase` | Enable showcase A0/A1 particle density |
| `--native-res` | Disable the `1920×1080` internal 3D/VFX cap in windowed mode |
| `--editor` / `--anim-editor` / `--playground` | Launch straight into the `World`, `Animate`, or `Playground` editor workspace |
| `--editor-shot <target>` | Headless editor PNG capture + `ed_audit` line (4 warmup frames) |
| `--shot-size <WxH@dpr>` | Logical point size and Retina scale for `--editor-shot` (e.g. `1512x982@2`) |
| `--shot-out <path_or_dir>` | Output `.png` file or directory (`<dir>/<target>.png`) for `--editor-shot` |
| `--force-render-cap` | Apply the `1920×1080` internal 3D resolution cap even in headless mode |
| `--replay <path.keys>` / `--record-keys <path.keys>` | Play back or record a deterministic `.keys` input tape |
| `--story` / `--sandbox` / `--no-title` | Skip the Title Screen and launch straight into Story or Sandbox |
| `--mood <0..4>` | Override `BowMood` (`0` Golden Hour, `1` Amber Dusk, `2` Storm Twilight, `3` Blood Eclipse, `4` Radiant Dawn) |
| `--allies <N\|Nk>` | Initial allied Dawn army count |
| `--demo-title` | Start on the live-orbit Title Screen (including headless `--shot`) |
| `--demo-clash` | Spawn 4,000 Dawn Allies vs 16,000 Rift Horde clashing in the valley |
| `--demo-shrine <0..3>` | Frame Leyline Shrine `0..3` with its pylons and sky-beam |
| `--demo-finale <1\|2\|3\|4>` | Jump to Eclipse finale phase `1..3` or `4` (Radiant Dawn) |
| `--no-audio` | Disable live `AVAudioEngine` output |
| `--dump-wav <path>` | Render a 20 s offline escalating 48 kHz stereo demo WAV and exit |
| `--record <out.mp4>` | Deterministic headless MP4 capture with synced 48 kHz procedural audio |
| `--record-fps <30\|60>` | Fixed framerate for `--record` (default `60`) |
| `--script <path.json>` | Timed JSON camera/mood/horde/ally/action keyframe script |
| `--trailer-intensity <0..1>` | Override procedural music/audio `trailer_intensity` |
| `--hide-hud` / `--hide-bow` | Hide the Retina HUD and/or first-person bow viewmodel |
| `--arrow <1..6>` | Starting arrow affinity (`1` Starlight .. `6` Rime) |
| `--shot <path>` | Render headless and write a PPM (`P6`) screenshot |
| `--frames <n>` | Frame count (default `8` shot, `120` bench, `60` bench-horde) |
| `--width <n>` / `--height <n>` | Window or headless resolution (default `1280×720`) |
| `--cam <x> <z> <yaw> <pitch>` | Initial ground camera pose (degrees) |
| `--cam3 <x> <y> <z> <yaw> <pitch>` | Initial 3D camera pose (degrees; auto-enables God Mode if `--god` or `y > terrain + 3`) |
| `--god` | Start in God Mode free-fly |
| `--creatures <path>` | Override path to packed `creatures.bcr` (auto-discovers `assets/creatures.bcr`) |
| `--level <path>` | Load a level JSON (`valley.json`, `eclipse_caldera.json`, `dawn_citadel.json`, `autumn_sanctuary.json`, `storm_spires.json` under `assets/levels/`), applying platforms, mood, and elevated `spawn` |
| `--draw <0..1>` | Headless bow-draw pose capture |
| `--demo-shoot` | Headless archery target bullseye demo |
| `--demo-orrery` | Headless Helion Orrery core-hit detonation capture |
| `--demo-blast` | Headless Solar arrow detonation into the surging horde |
| `--bench` | Headless GPU-time benchmark (`p50`/`p95`/`p99`) |
| `--bench-horde <csv>` | Sweep horde counts (e.g. `0,1k,5k,20k,50k,100k`), 15 warmup + `--frames` |
| `--seed <n>` | Deterministic world seed (decimal or `0x` hex) |
| `--debug-view <0..10>` | Start with shader debug view (`0` Off .. `8` Clusters, `9` Metallic, `10` Height) |
| `--no-gtao` | Disable half-res GTAO pass (binds neutral `(1, 1000)` dummy) |
| `--no-vol` | Disable volumetric sun-shaft pass (binds neutral `(0, 0, 0, 0)` dummy) |
| `--no-hot-reload` | Disable ShaderForge live `.metal`/`.h` hot-reload polling in windowed mode |
| `--dump-pbr <path>` | Bake PBR textures headless and write an 8×5 PPM (`P6`) contact sheet |
| `--shader <path>` | Override path to `bow.metallib` |

## Headless & Tests

```bash
blood test --release vfx_core && blood test --release ecs_core && blood test --release bow_core  # 12 + 21 + 67 = 100
python3 tools/e2e_playtest.py --with-editor --json /tmp/qa_v14.json
bash tools/verify_editor.sh --require-shots
bash tools/package_app.sh
./build/bow_mac --shot out.ppm --width 1920 --height 1080 --cam 0 34 0 -4
./build/bow_mac --shot orrery.ppm --width 1920 --height 1080 --demo-orrery
./build/bow_mac --shot blast.ppm --width 1920 --height 1080 --horde 5k --demo-blast
./build/bow_mac --bench-horde 0,1k,5k,20k,50k,100k --frames 60 --width 1920 --height 1080
```

## Benchmarks (Apple M1 Pro, 16-core GPU, 1920×1080)

### v14 (99 Sculpted Ruins, 35 Blender Assets, 50 Editor Modules, 100/100 Tests, Full PBR/GTAO/Volumetrics/VFX)

Measured headless on **v14** with `./build/bow_mac --bench-horde 0,5k,20k,50k,100k --frames 30 --width 1920 --height 1080 --no-audio` (8/8 `creatures.bcr` at 1,561.9 KiB, VFX on, Metal 3.2; load averages `15.93 21.06 23.29`):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 7.522 | 7.742 | 7.771 | 132.9 | 0.150 | 0.650 | 352.2 |
| `5k` | 5,000 | on | 8.593 | 8.725 | 8.784 | 116.4 | 0.150 | 0.650 | 352.2 |
| `20k` | 20,000 | on | 9.735 | 9.935 | 9.940 | 102.7 | 0.150 | 0.650 | 352.2 |
| `50k` | 50,000 | on | 11.538 | 11.790 | 11.823 | 86.7 | 0.150 | 0.650 | 352.2 |
| `100k` | 100,000 | on | 14.710 | 14.899 | 14.911 | 68.0 | 0.150 | 0.650 | 352.2 |

### v13 (99 Sculpted Ruins, 35 Blender Assets, 50 Editor Modules, 100/100 Tests, Full PBR/GTAO/Volumetrics/VFX)

Measured headless on **v13** with `./build/bow_mac --bench-horde 0,5k,20k,50k,100k --frames 30 --width 1920 --height 1080 --no-audio` (8/8 `creatures.bcr` at 1,561.9 KiB, VFX on, Metal 3.2; load averages `15.70 21.86 25.67`):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 7.575 | 7.814 | 7.846 | 132.0 | 0.150 | 0.650 | 352.2 |
| `5k` | 5,000 | on | 8.613 | 8.736 | 8.840 | 116.1 | 0.150 | 0.650 | 352.2 |
| `20k` | 20,000 | on | 9.688 | 9.839 | 9.922 | 103.2 | 0.150 | 0.650 | 352.2 |
| `50k` | 50,000 | on | 11.594 | 11.714 | 11.793 | 86.3 | 0.150 | 0.650 | 352.2 |
| `100k` | 100,000 | on | 14.798 | 14.913 | 14.945 | 67.6 | 0.150 | 0.650 | 352.2 |

### v12 (99 Sculpted Ruins, 35 Blender Assets, 50 Editor Modules, 93/93 Tests, Full PBR/GTAO/Volumetrics/VFX)

Measured headless on **v12** with `./build/bow_mac --bench-horde 0,5k,20k,50k,100k --frames 30 --width 1920 --height 1080 --no-audio` (8/8 `creatures.bcr` at 1,561.9 KiB, VFX on, Metal 3.2; background `mds_stores` 186.2% CPU, `mediaanalysisd` 29.8%, load averages `22.20 26.90 29.95`):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 7.565 | 7.750 | 7.785 | 132.2 | 0.150 | 0.650 | 352.2 |
| `5k` | 5,000 | on | 8.527 | 8.599 | 8.699 | 117.3 | 0.150 | 0.650 | 352.2 |
| `20k` | 20,000 | on | 9.597 | 9.695 | 9.706 | 104.2 | 0.150 | 0.650 | 352.2 |
| `50k` | 50,000 | on | 11.566 | 11.667 | 11.671 | 86.5 | 0.150 | 0.650 | 352.2 |
| `100k` | 100,000 | on | 14.665 | 14.778 | 14.815 | 68.2 | 0.150 | 0.650 | 352.2 |

### v10 GOLD MASTER (89 Sculpted Ruins, 31 Blender Assets, 44 Editor Modules, 89/89 Tests, Full PBR/GTAO/Volumetrics/VFX)

Measured headless on **v10** with `./build/bow_mac --bench-horde 0,5k,20k,50k,100k --frames 30 --width 1920 --height 1080 --no-audio` (8/8 `creatures.bcr` at 1,561.9 KiB, 337 props, 85k grass, VFX on, Metal 3.2; **note:** background `mediaanalysisd` at 48.6% CPU, `mdworker_shared` at 35.9%/18.7%, `mds_stores` at 2.3%, load averages `18.51 16.95 18.21`):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 12.396 | 17.810 | 18.429 | 80.7 | 0.150 | 0.650 | 351.6 |
| `5k` | 5,000 | on | 13.739 | 19.046 | 19.612 | 72.8 | 0.150 | 0.650 | 351.6 |
| `20k` | 20,000 | on | 15.892 | 19.491 | 22.856 | 62.9 | 0.150 | 0.650 | 351.6 |
| `50k` | 50,000 | on | 19.692 | 25.235 | 25.495 | 50.8 | 0.150 | 0.650 | 351.6 |
| `100k` | 100,000 | on | 25.931 | 34.912 | 35.114 | 38.6 | 0.150 | 0.650 | 351.6 |

### v9 (80 Sculpted Ruins, 27 Blender Assets, 41 Editor Modules, 89/89 Tests, Full PBR/GTAO/Volumetrics/VFX)

Measured headless on **v9** with `./build/bow_mac --bench-horde 0,5k,20k,50k,100k --frames 30 --width 1920 --height 1080 --no-audio` (8/8 `creatures.bcr` at 1,561.9 KiB, 337 props, 85k grass, VFX on, Metal 3.2):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 11.520 | 16.931 | 17.793 | 86.8 | 0.150 | 0.650 | 351.0 |
| `5k` | 5,000 | on | 13.940 | 16.598 | 18.401 | 71.7 | 0.150 | 0.650 | 351.0 |
| `20k` | 20,000 | on | 16.275 | 20.282 | 20.617 | 61.4 | 0.150 | 0.650 | 351.0 |
| `50k` | 50,000 | on | 19.944 | 22.520 | 22.726 | 50.1 | 0.150 | 0.650 | 351.0 |
| `100k` | 100,000 | on | 26.002 | 29.551 | 34.662 | 38.5 | 0.150 | 0.650 | 351.0 |

### v8 (48 New Landmarks, 8/8 Creatures, 33 Editor Modules, Full PBR/GTAO/Volumetrics/VFX)

Measured headless on **v8** with `./build/bow_mac --bench-horde 0,5k,20k,50k,100k --frames 30 --width 1920 --height 1080 --no-audio` (8/8 `creatures.bcr` at 1,561.9 KiB, 337 props, 85k grass, VFX on, Metal 3.2):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 7.538 | 10.904 | 11.792 | 132.7 | 0.150 | 0.650 | 350.2 |
| `5k` | 5,000 | on | 9.407 | 15.469 | 15.829 | 106.3 | 0.150 | 0.650 | 350.2 |
| `20k` | 20,000 | on | 9.624 | 9.684 | 9.684 | 103.9 | 0.150 | 0.650 | 350.2 |
| `50k` | 50,000 | on | 11.656 | 11.732 | 11.755 | 85.8 | 0.150 | 0.650 | 350.2 |
| `100k` | 100,000 | on | 14.746 | 14.922 | 27.268 | 67.8 | 0.150 | 0.650 | 350.2 |

### v6 (*SUNSTRING*: 8/8 Creatures, 2-Faction Army, Hero Props/Beams/Weather, SDF HUD, 5 Moods, Perf)

Measured headless on **v6** (8/8 GPU BAT-skinned `creatures.bcr` at 1,561.9 KiB, 4× aniso, hex-grad/triplanar fast paths, 2×4 `half` GTAO, 12-step volumetrics, `game.metallib` hero props/ruins/beams/16k weather motes, and CoreText SDF HUD) with `--bench-horde 0,1k,5k,20k,50k,100k --frames 60 --width 1920 --height 1080` (15 warmup + 60 frames, `MTL_DEBUG_LAYER` off, Blood 0.0.21, Metal 3.2):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | vs v5 p50 | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 9.947 | 10.257 | 10.270 | 100.5 | -1.364 ms (-12.1%) | 0.150 | 0.650 | 335.1 |
| `1k` | 1,000 | on | 10.520 | 10.870 | 10.907 | 95.1 | -1.517 ms (-12.6%) | 0.150 | 0.650 | 335.1 |
| `5k` | 5,000 | on | 11.037 | 11.353 | 11.453 | 90.6 | -1.258 ms (-10.2%) | 0.150 | 0.650 | 335.1 |
| `20k` | 20,000 | on | 12.041 | 12.345 | 12.380 | 83.0 | -1.153 ms (-8.7%) | 0.150 | 0.650 | 335.1 |
| `50k` | 50,000 | on | 14.118 | 15.661 | 15.754 | 70.8 | -0.726 ms (-4.9%) | 0.150 | 0.650 | 335.1 |
| `100k` | 100,000 | on | 17.300 | 17.527 | 17.585 | 57.8 | -0.219 ms (-1.3%) | 0.150 | 0.650 | 335.1 |

- **vs v5 base (11.311 ms / 88.4 FPS):** v6 cuts 1.364 ms (-12.1%, +12.1 FPS) at 0 horde and beats v5 across every tier through 100k for only +9.5 MB VRAM (1.61 ms remains above the 8.33 ms / 120 FPS target at 1080p with full PBR + GTAO + volumetrics).
- **Audio & capture smoke:** `--dump-wav` (20.0 s, 48 kHz stereo `pcm_f32le`): 0 NaN/Inf, mean `-15.5 dB`, peak `-1.47 dBFS`. `--record` (1280×720, 30 fps, 60 frames): valid H.264 + AAC (48 kHz stereo) MP4, 2.00 s.

### v5 (AAA PBR, Foliage Cards, 85k Grass, GTAO, Volumetrics, ShaderForge)

Measured headless on **v5** (14×1024² PBR + 4×512² foliage cards + 85k grass + half-res GTAO + quarter-res volumetric sun shafts + 5/5 GPU BAT-skinned `creatures.bcr` + 35 sculpted platforms) with `--bench-horde 0,1k,5k,20k,50k,100k --frames 60 --width 1920 --height 1080` (15 warmup + 60 frames, `MTL_DEBUG_LAYER` off, Blood 0.0.21, Metal 3.2):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 11.311 | 11.416 | 11.636 | 88.4 | 0.150 | 0.650 | 325.6 |
| `1k` | 1,000 | on | 12.037 | 12.072 | 12.098 | 83.1 | 0.150 | 0.650 | 325.6 |
| `5k` | 5,000 | on | 12.295 | 12.332 | 12.368 | 81.3 | 0.150 | 0.650 | 325.6 |
| `20k` | 20,000 | on | 13.194 | 13.345 | 13.415 | 75.8 | 0.150 | 0.650 | 325.6 |
| `50k` | 50,000 | on | 14.844 | 15.017 | 15.094 | 67.4 | 0.150 | 0.650 | 325.6 |
| `100k` | 100,000 | on | 17.519 | 17.646 | 17.703 | 57.1 | 0.150 | 0.650 | 325.6 |

- **PBR texture cache (`PbrTexBank`, 163.00 MB VRAM):** cold GPU bake `10,901.5 ms` wall (`964.1 ms` GPU across 21 CBs, max CB `209.7 ms`, cache save `231.5 ms`); warm disk-cache HIT `35.3–53.1 ms` wall (`4.1–5.8 ms` GPU).
- **ShaderForge (`tools/shader_build.py`, 14 TUs / 4 metallibs):** cold `3,440.3 ms` (`0/14` `.air` hits, 4 linked); 1-TU incremental `1,935.6 ms` (`13/14` hits, 1 linked); warm `530.9 ms` (`14/14` hits, 0 linked, 4 unchanged).

### v4 Baseline

Measured headless on **v4** (5/5 GPU BAT-skinned `creatures.bcr` + 35 elevated platforms) with `--bench-horde 0,1k,5k,20k,50k,100k --frames 60 --width 1920 --height 1080` (15 warmup + 60 frames, `MTL_DEBUG_LAYER` off, Blood 0.0.21, Metal 3.2):

| Config | Alive | VFX | p50 (ms) | p95 (ms) | p99 (ms) | Implied FPS | `budget_q` | `lod_bias` | VRAM (MB) |
| --- | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `0` | 0 | on | 3.681 | 3.724 | 3.747 | 271.7 | 1.000 | 1.150 | 150.8 |
| `1k` | 1,000 | on | 4.030 | 4.084 | 4.094 | 248.2 | 1.000 | 1.150 | 150.8 |
| `5k` | 5,000 | on | 4.504 | 4.547 | 4.565 | 222.0 | 1.000 | 1.150 | 150.8 |
| `20k` | 20,000 | on | 5.011 | 5.114 | 5.153 | 199.6 | 1.000 | 0.650 | 150.8 |
| `50k` | 50,000 | on | 5.938 | 6.228 | 6.308 | 168.4 | 0.150 | 0.650 | 150.8 |
| `100k` | 100,000 | on | 7.722 | 7.829 | 7.861 | 129.5 | 0.150 | 0.650 | 150.8 |

