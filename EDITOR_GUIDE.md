# *SUNSTRING* (`bow`) — In-Engine Editor Guide

Everything lives inside the running Metal game — zero export round-trips, zero separate app to wait on, and a live 100k+ GPU horde right behind translucent Retina docks. Press `Tab` to stop playing and start sculpting, rigging, profiling, or directing; press `Tab` again to drop straight back into the fight.

---

## 1. Launching & Play-In-Editor (PIE)

| Way In | What It Does |
| --- | --- |
| `Tab` or `F1` | Toggle **Play / Edit** (PIE) at any moment |
| `⇧Tab` | **Play From Here** — spawn at the current editor camera |
| `F8` | **Eject / Simulate (SIE)** — fly freely while the live sim keeps running |
| `--editor` | Boot straight into Edit mode (`⌘1 World`) |
| `--playground` | Boot straight into the Creature Playground (`⌘3 Playground`) |
| `--anim-editor` | Boot straight into the Animate & Rigging Studio (`⌘4 Animate`) |

- **PIE isolation:** entering Play runs on a separate `WorldV3` handle so combat, explosions, and experiments never corrupt your authored scene. Toggle **PIE Keep Changes** from `⌘K` when you *do* want to keep live tweaks.
- **Persistence & safety:** `⌘S` saves the active domain, `⌥⌘S` saves all domains, and Edit mode autosaves every 60 s (with 5 rolling backups and APFS-safe atomic `fsync` + rename writes). Undo/Redo (`⌘Z` / `⇧⌘Z`) holds 128 steps in a 16 MiB ring keyed by persistent 64-bit UIDs.
- **Clean viewport:** `G` toggles **Game View** (hides docks & overlays); `⌘\` collapses or restores docks.

---

## 2. 3D Viewport Navigation

The 3D scene renders full-bleed behind the docks, with constant-size 96 pt Retina gizmos drawn post-tonemap in `P8`.

| Action | Mouse / Trackpad |
| --- | --- |
| **Flycam** | Hold `RMB` + `W`/`A`/`S`/`D` (move), `Q`/`E` (down/up) |
| **Fly speed** | Scroll wheel while holding `RMB` (0.5 – 240 m/s) |
| **Orbit** | `⌥` + `LMB` or `⌥` + `MMB` drag |
| **Pan** | `MMB` drag, or `⌥⇧` + `LMB`/`MMB` drag |
| **Dolly / Zoom** | `⌥` + `RMB` drag, scroll wheel, or trackpad pinch / 2-finger |
| **Focus selection** | `F` (smooth lerp to the selected object, entity, or hero creature) |
| **Transform tools** | `Q` Select · `W` Move · `E` Rotate · `R` Scale (World/Local & Grid Snap in `⌘K`) |

---

## 3. The 6 Workspaces (`⌘1`–`⌘6`)

### `⌘1` World — Level, Terrain, Prefabs & Assets
- **Left dock (3 tabs):** **Outliner** (props, platforms, shrines, spawners, nested groups up to depth 7), **Prefabs**, and **Assets**.
- **Terrain tools (`B`):** sculpt height deltas, paint multi-layer splat maps, and scatter instanced foliage/props with `[` / `]` brush sizing and 3-frame staggered GPU sync on stroke end.
- **Fast layout:** `⌘D` duplicates, `⌘↓` snaps to ground, `⌘G` groups.

### `⌘2` ECS — Live Inspector, 131k GPU Horde, Profiler & AI FSM
- **2-domain Outliner:** filter CPU entities and the 131k-cap GPU Horde with a compact search DSL: `tier:T0..T3`, `+tag`, `-tag`, `arch:<name|0..7>`, `#index[:gen]`, `r<dist`. Includes 4 pinned/watched slots, 8 archetype groups, and a paged 64-slot browser.
- **3D GPU ray-pick & gizmo:** click any creature in the horde (F-2 readback with optimistic hold) to inspect live pos/vel/HP/state/LOD/scale/part mask, move it with a 3D gizmo, or fire `HordeDeltaCmd` actions (Kill, Damage, Heal, Impulse, Teleport, Change State, LOD Pin) with exact ABA generation safety.
- **Bottom dock (6 tabs):** **Profiler**, **Systems** (toggle/step 12 CPU systems + 11 GPU pass timings), **Memory & Pools**, **Events** (512-entry live ring), **Replay** (`.keys`), and **AI FSM** (16-state live node graph).
- **Sim transport & overlays:** `F5` Pause, `F6` Step 1 tick, `F7` Freeze AI, `F8` SIE, time-scale slider (`0–2x`), and 7 debug overlays on `⌥1`–`⌥7` (FlowField, Terrain SDF, BVH4, HGrid, Colliders, LOD Tint, Overdraw) plus `⌥8` to cycle shader debug views.

### `⌘3` Playground — Creature Lab
- **128 m Studio Disc or In-World:** isolated AA-grid diorama stage with 3 lighting presets (Golden-Hour, Neutral 18% grey, Dark-Studio) and turntable (`T`).
- **8-archetype roster:** 5 core archetypes plus `dawn_sentinel`, `dawn_stag`, and `rift_archon`, showing `BCR`/`PROC` badges and tri/vert/bone counts straight from `creatures.bcr`.
- **Hero & Pack mode:** spawn `1 / 10 / 100 / 500 / 2,000` creatures (Vogel spiral, optional Mix, or 2-faction Ally-vs-Horde skirmish), plus a draggable 3D Player Lure and up to 4 test platforms/obstacles.
- **Live tuning:** undoable sliders for every `HordeArchSpec` & `HordeArchVisual` field (HP, speed, scale, hitbox, weakpoint, crit/armor, tint, emissive, roughness bias, rim), saved atomically to `assets/creatures/specs.json` (`⌘S`).
- **Bottom dock (2 tabs):** **Actions** (force Idle/Run/Attack/Hit/Fuse/Dying, break/restore Spires 1–3, Solar Blast, Vortex, fire test arrows at Body or Weakpoint, and **Jump In & Shoot** on `P`) and **AI FSM Graph** (click any of the 16 states to force-transition the hero or whole pack).
- **1-click handoff:** press `⌘E` to jump straight into `⌘4 Animate` with the selected creature.

### `⌘4` Animate — Rigging & Animation Studio
Full creature rigging, skinning, keyframing, procedural motion, and live GPU horde baking on a shared 28-bone rig (`Idle / Run / Attack / Hit` + 8 scratch takes). Bottom dock toggles between **Dope**, **Split**, **Curves**, and **Graph** (the live Animation Blend/State Graph). See §4 below for the highlights.

### `⌘5` VFX — Effects, Orrery, Moods, ShaderForge & Material Studio
- Edit and live-upload the `VfxEffectDesc` catalog and spawn hero VFX on demand.
- Preview Orrery tiers, hit-age, and eruption states.
- Author and switch up to 8 lighting **Moods**, inspect 10 shader debug views, hot-reload Metal shaders (`⇧⌘R`), and open the **Material Studio** (3D Shader-Ball, §7).

### `⌘6` Story — Campaign, Audio Mixer, Director & CamSeq
- **Campaign & 1-click Cheat Bar:** Acts/Chapters 1–5, 4 Cleat-Shrines, 10 Relics, live serif lore-card preview & inline editing, unlock all 6 arrows, God Mode, Heal, Boss P1–P3, Victory/Defeat, and 2-faction Army Clash controls (Dawn Sentinels/Stags vs. Rift Horde/Archons).
- **5-Bus Audio Mixer & Soundboard:** `MASTER / SFX / MUSIC / AMB / REVERB` with mute/solo, dB readout, stereo peak-hold meters, `trailer_intensity` slider, and a 24-pad × 2-bank (48-cue) SFX soundboard.
- **Bottom dock (4 tabs):** **Split**, **Director** (editable 8-node pacing curve + live history), **CamSeq** (cinematic camera spline & MP4 recorder), and **Quest Graph** (interactive *SUNSTRING* story node graph).

---

## 4. 15 Ways `Animate` (`⌘4`) Beats Blender

1. **3 instant lenses (`1` Pose / `2` Bind / `3` Weight):** one shared `EdBone[28]` and zero mode-switch amnesia — your bone selection stays intact as you flip between posing, adjusting rest bones (with deform preservation), and painting weights.
2. **IK, FABRIK & foot-pinning (`P` / `⇧P`):** grab a limb for instant IK/FABRIK solving, pin a foot in place with `P`, watch the live foot-skate meter and dope-sheet contact bars, and bake the pinned span with `⇧P`.
3. **Draggable 3D motion arcs (`T`):** keyframe dots float right on the bone's 3D trajectory. Drag a dot directly in the viewport to re-solve IK/FK on that frame, with optional proportional falloff (`O`) across neighboring frames.
4. **Onion-skinning (`H` / `C`):** crisp in-viewport ghost frames before and after the playhead, plus **Cycle-Check Ghosts** (`C`) so stride seams jump out immediately.
5. **Exp-Map & Swing-Twist F-curves (``⌥` ``):** inline Bezier graph editor synced to the dope sheet with Exponential-Map, Swing-Twist, and unwrapped Euler views (complete with an 81.4° gimbal-warning band, 7 ease-preset chips, handle menu `V`, and a `>35°/frame` matrix-lerp shrink warning).
6. **Persistent Tween Machine (`⇧E`):** always-ready `-150%` to `+150%` breakdown/overshoot slider right in the bottom toolbar — non-compounding, with a 1-click **WS** (World-Space) toggle.
7. **1-click Seamless Loop:** closes start/end pose and velocity discontinuities cleanly, backed by a loop ghost in the dope sheet.
8. **1-click Opposite-Phase Cycle:** animate one half of a walk or run and mirror it half a cycle later (`M` toggles X-Mirror; `⇧M` swaps the mirrored pose).
9. **Spring / jiggle layers (8-layer stack):** combine **Base**, **Override**, **Additive** (up to `2.0x`), and **Spring** layers with per-layer weight, Mute/Solo/Lock, 28-bit bone masks, breathing, clip-level Push Pose exaggeration (`0–2.5x`), overlap lag, and 1-click **Bake → Base**.
10. **1-click Gait & Starter-Clip Generator:** spin up grounded procedural locomotion and starter clips in the **Proc & Lib** tab, then sculpt on top.
11. **Smart Keyframe Reducer (`Tools → Reduce`):** iterative error-bounded RDP simplification per bone track that automatically preserves endpoints, locked keys, local extrema, and foot contacts.
12. **Pose Library & Live Blender (`Tools → Poses`):** 5 seeded starter poses, `-50%` to `+150%` geodesic overshoot blending, and atomic `poses.json` sidecars (plus **Events** with up to 32 markers/clip, `events.json`, and 1-click footstep auto-detection).
13. **Cross-Creature Retargeter (`Tools → Retarget`):** semantic bone auto-mapping with manual pair overrides, rest-pose rotation-delta conjugation, and hip/limb scaling across archetypes.
14. **Never-fails Auto-Skin + 3D Weight-Paint:** geodesic + soft-visibility 1-click auto-skinning (with rigid-island & part-lock options and smoothing passes), 5 weight brushes + eyedropper, X-mirror, auto-normalize, contour heatmap, top-4 dropped-weight warning, Skin Audit, and a **Live Bend-Test Wiggle** while you paint.
15. **1-click live hot-reload into the 100k GPU horde (`⌘B`):** verifies `dM` / `f16` skinning accuracy, packs `creatures.bcr` atomically, and pushes Tier-1 BAT patches or 4-frame-safe Tier-2 full-pack swaps straight into the running GPU horde — no restart, no re-import.

---

## 5. Prefabs (`⌘1 → Prefabs`)

Save reusable clusters of `BowProp` + `BowPlatform` objects as human-readable `*.prefab.json` files (atomic APFS writes). When stamping:
- Rotate yaw (matching `bow_core`'s `+Z → (sin yaw, cos yaw)`) and apply uniform scale.
- Choose **per-item terrain-conforming Y snap** for ruins/props, or **level-locked** placement for bridges and twin towers, with automatic min-corner foundation `base_y` sink.

---

## 6. Asset Browser & `import_glb.py` (`⌘1 → Assets`)

Scans `assets/{creatures,creatures_extra,props,props_ruins,prefabs,levels,replays,trailer,materials}`, top-level `assets/*.bcr`, and `shaders/`. Metadata (size, mtime, and fast tri/vert/bone counts for `.cjson`, `.pjson`, `.bcr`) is cached without heavy JSON tree allocations.

- Filter by category chip, search, sort, and inspect.
- 1-click actions: **Spawn in World**, **Open in Playground**, **Open in Animate**, **Load Level**, **Reveal in Finder**, and **Import `.glb`…** (opens `NSOpenPanel` and invokes `tools/import_glb.py`).
- **CLI usage** (pure Python 3 stdlib, zero dependencies; glTF 2.0 right-handed `+Y` up / `+Z` forward matches `bow` directly):

```bash
# Static prop -> .pjson
python3 tools/import_glb.py assets/props/lore_monolith.glb --mode prop -o out.pjson

# Skinned creature -> .cjson (3x4 row-major M_metal per bone per frame)
python3 tools/import_glb.py assets/creatures/ash_wolf/ash_wolf.glb --mode creature --arch 0 -o out.cjson
```

---

## 7. Material Studio — 3D Shader-Ball (`⌘5 → Materials`)

Open from `⌘5 VFX` or `⌘K → Open Materials Studio`. Browses all **21 GPU-baked assets** in `PbrTexBank`:
- `14 × 1024²` PBR materials (`PBR_MAT_*`, 11 mips)
- `4 × 512²` foliage cards (`FOL_*`, 10 mips)
- `1 × 512²` `detailNrm`, `1 × 256²` `brdfLut`, `1 × 128²` `skyIbl` cubemap

Renders a live offscreen `256²` / `384²` `RGBA8Unorm_sRGB` 3D shader-ball via `ed_mat_preview.metal`, with 14 live-editable `EdMatOverride` records saved atomically to `assets/materials/overrides.json`, plus hooks to re-bake PBR and export a contact-sheet PNG.

---

## 8. Deterministic Replay (`.keys`) (`⌘2 → Replay`)

Records and plays back `BowInput` tapes in `assets/replays/<name>.keys` (`BKEY` 64 B header, 32 B/tick inputs, 16 B digest checkpoints every 120 ticks, and full-payload 64-bit FNV-1a verification).
- Pause, step-once, loop, scrub, and adjust playback speed (`0.25x–4x`).
- Built-in **first-diverging-tick detector** compares live simulation digests against recorded checkpoints.

---

## 9. Deep GPU/CPU Profiler & `.gputrace` (`⌘2 → Profiler`)

Open from `⌘2 ECS → Profiler` or `⌘K → Profiler` (and cycle the compact HUD overlay with `F3`).

- **300-frame timeline:** stacked 12-pass bars or GPU/CPU mode, selectable scale (`Auto / 12 / 20 / 33 ms`), click-to-pin frame inspection, and `8.33 ms` (120 Hz) / `16.67 ms` (60 Hz) budgets.
- **`P0–P8` flamegraph (12 slices):** `P0a Horde`, `P0b VFX`, `P1 Shadow`, `P2 Main 4xMSAA`, `P3 Splat3D`, `P4 HalfFX`, `P5 Distort`, `P6 Resolve`, `P7 Bloom`, `GTAO/Vol`, `P8 Composite`, `UI/HUD`. Click to isolate a pass.
- **Live percentiles:** `p50 / p95 / p99`, 1% low FPS, and frame-drop counters (`>8.33 ms`, `>16.67 ms`).
- **24 MiB M1 Pro SLC estimator & VRAM bars:** tracks hot working-set residency (`Resident` ≤ 80%, `Tight` 80–100%, `Spilling` > 100%), estimated hit rate, memoryless TBDR savings, and per-category VRAM vs. `MTLDevice` limits.
- **Thermal badge:** live `NSProcessInfo` state (`Nominal / Fair / Serious / Critical`).
- **1-click exports:** CSV & JSON dump to `~/Desktop/sunstring_prof_<ts>.{csv,json}`.
- **1-click `.gputrace`:** launch with `MTL_CAPTURE_ENABLED=1`, then click capture in the Profiler (or run `⌘K → Capture .gputrace`) to write `~/Desktop/sunstring_<ts>.gputrace` for Xcode's Metal Debugger.

---

## 10. Interactive Node Graphs (`ed_graph`)

All three graphs share the same pan/zoom canvas: `MMB` or `⌥`-drag to pan, scroll/pinch for cursor-centered zoom (`0.25x–2.5x`), `F` to fit all, and drag any node to rearrange (positions persist across live updates). Active transitions pulse along smooth cubic-Bezier wires.

| Graph | Where to Find It | What Clicking a Node Does |
| --- | --- | --- |
| **AI FSM Graph** | `⌘2 ECS → AI FSM`, `⌘3 Playground → AI FSM Graph`, or `⌘K → AI FSM Graph` | Shows all 16 `AI_STATE_*` states with live highlight & state timer. Clicking sends a `HordeDeltaCmd` `META` override to force-transition the selected GPU creature (or Playground hero/pack). |
| **Anim Blend Graph** | `⌘4 Animate → Graph` (bottom toolbar), or `⌘K → Anim Blend Graph` | Shows `Idle ↔ Run/Fly ↔ Attack ↔ Hit` + the 8-layer stack → Final Pose with live weights, FPS, frame progress, and `0.25 s` crossfade. Click a clip to switch/crossfade, or a layer to make it active. |
| **Story Quest Graph** | `⌘6 Story → Quest Graph`, or `⌘K → Story Quest Graph` | Maps `Prologue → 4 Cleat-Shrines (Hearth/Ridge/Tarn/Spire) → Fourth Ring → Vael P1 → Three Seals P2 → Heart P3 → Radiant Dawn` with glowing completed/active/locked states. Click any beat to jump chapters, purify/reset a shrine, trigger a boss phase, or fire Radiant Dawn. |

---

## 11. `CamSeq` Cinematic Recorder (`⌘6 → CamSeq`)

- Up to 64 keyframes evaluated with **centripetal Catmull-Rom** position splines and **SQUAD** quaternion rotation, plus per-key FOV, roll, ease, and `event_trigger` callbacks.
- 3D spline and camera-frustum preview right in the viewport.
- Saves/loads JSON (default `assets/story/trailer.camseq.json`) and exports **1080p60 HEVC MP4** (default `build/trailer_1080p60.mp4`).

---

## 12. Drop-Down Developer Console (`` ` ``)

Press `` ` `` in **either Play or Edit mode** (`⇧` + `` ` `` toggles compact 42% vs. tall 72% height). Features a 1,024-line ring buffer, `ALL/INFO/WARN/ERR/SHADER/ECS/AUDIO` filter chips, inline search, clipboard copy, 128-entry `↑`/`↓` history, `Tab` autocomplete with ghost suffix, and a live CVar registry.

| Command | Usage | Description |
| --- | --- | --- |
| `help` | `[filter]` | List commands |
| `clear` | | Clear log buffer |
| `echo` | `<text...>` | Print a line |
| `history` | | Show command history |
| `copy` | `[all]` | Copy log to clipboard |
| `cvar` | `[list\|reset\|name] [val]` | Inspect or set CVars |
| `spawn` | `<arch> [n] [dist]` | Spawn creatures ahead |
| `horde` | `<N\|Nk>` | Set Rift horde target |
| `allies` | `<N\|Nk>` | Set Dawn ally target |
| `clash` | `[count]` | Toggle/start 2-faction clash |
| `killall` | | Clear all creatures |
| `god` | `[on\|off]` | Toggle God Mode free-fly |
| `tp` | `<x> [y] <z>` | Teleport player |
| `mood` | `<auto\|0..4>` | Override lighting mood |
| `chapter` | `<1..5>` | Jump story chapter |
| `purify` | `<0..3\|all>` | Purify shrine(s) |
| `unlock` | | Unlock all arrows & upgrades |
| `boss` | `[1..4]` | Trigger finale boss phase |
| `dawn` | | Trigger Radiant Dawn finale |
| `orrery` | `[core\|0..3]` | Hit Orrery core or set tier |
| `timescale` | `<0..8>` | Set simulation time scale |
| `debugview` | `<0..10>` | Set shader debug view |
| `reload_shaders` | | Hot-reload Metal shaders |
| `reload_creatures` | | Hot-reload `creatures.bcr` |
| `save` | `[path]` | Save game/editor state |
| `load` | `[path]` | Load game/editor state |
| `shot` | `[path.png]` | Capture screenshot |
| `record` | `<out.mp4\|stop> [30\|60]` | Start/stop MP4 capture |
| `replay` | `<rec\|stop\|play\|load\|save>` | Control `.keys` input tape |
| `stats` | | Print frame/ECS/GPU stats |

---

## 13. Command Palette (`⌘K`)

Press `⌘K` from anywhere to fuzzy-jump across workspaces, tools, PIE, shaders, and story beats (MRU-ordered):
- `>` **Commands & Tools:** workspaces, PIE, Undo/Redo, Save, Bake, **Materials Studio**, **Prefabs Library**, **Asset Browser**, **Pose Library**, **Replay Recorder**, **Profiler**, **AI FSM Graph**, **Anim Blend Graph**, **Story Quest Graph**, **Shader Code Editor**, **Visual Shader Graph (MSL)**, **Feats & Achievements**, **World Generator / Erosion**, **Wave & Formation Designer**, **Load Eclipse Caldera**, **Load Dawn Citadel**, **Capture .gputrace**, World/Local, Grid Snap, Sim controls.
- `/` **Shaders:** Recompile Shaders + Debug Views `0–9` (Final Lit, Albedo, World Normal, Roughness, Metallic/AO, Depth, Shadow Cascade, GTAO, Emissive, Overdraw).
- `#` **Story:** Jump to Chapters 1–5, Unlock All 6 Arrows, Spawn Dawn Army, Trigger 2-Faction Army Clash, Trigger Victory / Defeat.

---

## 14. Full Shortcut Table

Press `?` in-editor at any time for the live cheat sheet (validated conflict-free at startup).

### Global & Viewport
| Key | Action | Key | Action |
| --- | --- | --- | --- |
| `Tab` / `F1` | Toggle Play / Edit | `⌘S` | Save Active Domain |
| `⇧Tab` | Play From Here | `⌥⌘S` | Save All Domains |
| `⌘1`–`⌘6` | Switch Workspace | `⌘B` | Bake `creatures.bcr` |
| `⌘K` | Command Palette | `⇧⌘R` | Recompile Shaders |
| `?` | Shortcut Cheat Sheet | `⌘\` | Collapse / Restore Docks |
| `` ` `` | Developer Console (``⇧` `` tall) | `F3` | Cycle Perf Overlay |
| `⌘Z` / `⇧⌘Z` | Undo / Redo | `Esc` | Cancel / Close / Deselect |
| `Q` / `W` / `E` / `R` | Select / Move / Rotate / Scale | `F` / `G` | Focus Selection / Game View |
| `O` / `M` / `J` | Photo Mode / Tactical Map / Lore Codex | `⌘,` | Settings & Keybinds |
| `⇧J` (`Shift+J`) | Feats & Run-Stats Ledger | | |

### World (`⌘1`), ECS (`⌘2`) & Playground (`⌘3`)
| Context | Key | Action | Context | Key | Action |
| --- | --- | --- | --- | --- | --- |
| World | `⌘D` | Duplicate Selection | ECS | `F5` / `F6` | Pause / Step 1 Tick |
| World | `⌘↓` | Snap to Ground | ECS | `F7` / `F8` | Freeze AI / Eject (SIE) |
| World | `⌘G` | Group Selection | ECS | `⌥1`–`⌥7` | Debug Overlays (Flow, SDF, BVH4, HGrid, Colliders, LOD, Overdraw) |
| World | `[` / `]` | Decrease / Increase Brush | ECS | `⌥8` | Cycle Debug View |
| World | `B` | Toggle Terrain Brush | Playground | `P` / `T` / `⌘E` | Jump In & Shoot / Turntable / Edit Rig in Animate |

### Animate (`⌘4`)
| Key | Action | Key | Action |
| --- | --- | --- | --- |
| `1` / `2` / `3` | Lens: Pose / Bind / Weight | `⇧E` | Tween Machine |
| `Space` | Play / Pause Clip | `P` / `⇧P` | Pin/Unpin Bone / Bake Pin Range |
| `,` / `.` | Previous / Next Frame | `T` | Toggle 3D Motion Arc |
| `⇧,` / `⇧.` | Previous / Next Keyframe | `O` | Proportional Falloff |
| `K` | Insert Keyframe | `M` / `⇧M` | Toggle X-Mirror / Swap Mirror Pose |
| `I` | Toggle Interval Edit | `H` / `C` | Onion Ghosts / Cycle-Check Ghosts |
| ``⌥` `` | Toggle Curve Drawer | `V` | Handle Mode Menu |
---

## 15. Additional Studio Tools & macOS Packaging

### Shader Code Editor (`⌘5 → Code`, `⌘K → Shader Code Editor`)
- Live in-engine MSL 3.2 and C-header editor (`ed_shader_editor`) in an expanded `380 pt` bottom dock, opening `shaders/bow.metal` by default with a recursive, filterable `shaders/` file picker.
- Virtualized monospace buffer with syntax highlighting, `⌘F` find, 64-step undo/redo, clipboard (`⌘C`/`⌘V`/`⌘X`), and a quick snippet menu (GGX tint, Fresnel rim, FBM noise, debug return).
- `⌘S` performs an atomic save (`fsync` + rename) and triggers ShaderForge hot-reload; `sp_last_error` diagnostics populate inline gutter badges, scrollbar ticks, and a clickable diagnostic strip.
- Headless capture: `--editor-shot shader_code`.

### World Generator & Bonus Maps (`⌘1 → Gen`, `⌘K → World Generator / Erosion`)
- Available as the **Gen** tab in both the right-hand **Inspector** and **Terrain Brush** panels (`ed_world_gen`), fully undoable via `⌘Z` / `⇧⌘Z` with platform, spawn, and arch protection masks.
- Includes **hydraulic-droplet & thermal erosion**, **7 feature stamps** (Ridge, Plateau, Crater, Mesa, Valley Carve, Smooth All, Reset Deltas), **4 auto-biome PBR splat painters** (Lush Alpine, Scorched Eclipse, Autumn Gold, Frost-Kissed), and **auto-scatter** for forests and rocks.
- **Level Presets** load `valley.json` (Solen Vale) plus the three bonus maps: **`eclipse_caldera.json`** (Eclipse Caldera), **`dawn_citadel.json`** (Dawn Citadel), and **`autumn_sanctuary.json`** (Autumn Sanctuary, `⌘K → Load Autumn Sanctuary`).
- Headless capture: `--editor-shot world_gen`.

### Wave & Formation Designer (`⌘6 → Waves`, `⌘K → Wave & Formation Designer`)
- Visual encounter editor (`ed_wave_designer`) for up to 16 named wave presets stored atomically in `assets/levels/waves.json`.
- Configures Rift & Dawn counts, auto-normalized 8-archetype composition sliders (6 Rift + 2 Dawn), **6 formations** (Line, Wedge, Pincer, Phalanx, Surround, Cavalry Flank), spawn center/radius/facing/seed/mood, a 2D top-down tactical preview (Local and draggable full-Valley modes), and 1-click **Spawn / Test Wave**.
- Headless capture: `--editor-shot waves`.

### Audio Oscilloscope, FFT & Loudness (`⌘6 Story`)
- Lock-free, allocation-free 48 kHz visualizer (`ed_audio_viz`) embedded in the Story audio panel: zero-crossing-triggered stereo oscilloscope (Overlay/Split, Freeze), **32-band log-spaced spectrum analyzer** (512-point radix-2 FFT, Hann window, peak-hold caps), L/R VU/dBFS meters, K-weighted momentary (400 ms) & short-term (3 s) LUFS-approx readouts, and 1-click **Export 10s Preview WAV**.

### Packaging `Sunstring.app` (`tools/package_app.sh`)
Builds a double-clickable, ad-hoc-signed macOS bundle at `build/Sunstring.app` (using APFS `cp -c` clones for ~0 MB extra disk space, without modifying `build/bow_mac`), bundling `bow_mac`, `*.metallib`, `shaders.manifest.json`, `creatures.bcr`, `hud_atlas.bin` (if present), and `assets/`:

```bash
./tools/package_app.sh [--out PATH] [--icon PNG] [--version X.Y.Z] [--dry-run]
```

## 16. v8 / v9 Authoring, Diagnostics & Capture Tools

### Photo Mode (`O`)
- Minimal floating corner drawer (`ed_photo`) with `H` to hide UI, `Enter` / `C` to snap, and `Esc` to exit.
- Freeze / slow-mo presets (`0.0x`, `0.05x`, `0.25x`, `1.0x`), FOV `24°–105°` with `18 / 35 / 50 / 85 mm` prime chips, camera roll (`±45°`), exposure (`±2 EV`), `BowMood` quick-pick, Hide Bow / Hide HUD toggles, and Rule-of-Thirds, Golden-Ratio, and `2.39:1` letterbox overlays.
- Captures full-resolution sRGB PNGs via ImageIO to `~/Desktop/sunstring_<YYYYMMDD_HHMMSS>.png` (collision-safe).

### 3D Vertex-Color Paint (`⌘4 Animate`)
- Live posed-mesh brush (`ed_vpaint`) painting directly onto `EdRig.lods[0]` (`sRGB` color, roughness, emissive, `mat_id` `0..4`, and crevice AO), marking `mesh_dirty_mask` for immediate `Bake -> Horde` (`ed_bcr_splice_pack`).
- 7 modes: Color, Tint/Multiply, Roughness, Emissive, Material ID, seam-aware Smooth/Blur (via `EdWeldGraph`), and Eyedropper, plus 9 curated palette swatches.

### 3D Mesh Sculpt (`⌘4 Animate`)
- Seam-safe bind-pose sculpting on posed creatures (`ed_sculpt_mesh`) using `EdWeldGraph` and inverse-LBS delta projection so split UV/hard-edge corners never tear.
- 6 modes: Grab/Move, Inflate/Deflate, Smooth, Pinch/Crease, Flatten, and Scale-Part, with pose-independent X-Symmetry, Lock Ground (`y >= 0`), Auto-Recompute Normals, 1-click **Propagate -> LOD1/2**, undo snapshot, and Reset to `.cjson`.

### Tactical Map (`M`)
- Interactive 2D top-down valley map (`ed_tactical_map`) baked once from `[-128, +128] m` terrain into a cached `256×256` hillshaded sRGB texture with `2 m / 10 m` contours, Mirror Tarn shoreline, path, and `115 m` walk-radius ring.
- Toggleable FlowField arrows, SDF obstacle mask, platforms/jump-pads, shrines (bound/purified), relics, landmarks, Orrery, and player view-cone, with `1×–6×` cursor-anchored zoom, RMB/MMB pan, hover tooltips, and click-to-focus/teleport.

### Settings (`⌘,`)
- Persistent preferences (`ed_settings`) saved atomically to `~/Library/Application Support/bow/settings.json`.
- Covers **Graphics** (quality presets, internal resolution, GTAO, volumetric sun, bloom, VFX, `budget_q` lock, VSync), **Controls** (sensitivity, invert Y, base FOV, weakpoint magnetism, head-bob, shake, damage popups, plus **Difficulty**: `Story / Watcher / Eclipse`, defaulting to `Watcher`), **Audio** (Master/SFX/Music/Ambience/Reverb + mute), **Editor** (UI scale, auto-save, shader hot-reload, grid snap), and **Keybinds** (click-to-rebind with conflict detection and per-tab reset).

### Level Doctor (`⌘1 World`)
- 1-click map check (`ed_level_doctor`) scanning props, platforms, shrines, relics, and the spawn-to-arch sightline corridor for up to 256 categorized Error / Warning / Info findings with 1-click auto-fixes (Ground, Clamp, Nudge, Remove, Boost).
- Catches floating/buried, out-of-bounds, NaN/degenerate, and duplicate/overlapping props, shrine/relic grounding and counts, and jump-pad reachability (analytical apex + 120 Hz ballistic arc).

### Atmosphere & Color-Grading Studio (`⌘5 → Mood → Atmos`)
- Embedded in the VFX right-dock **Mood** tab (`ed_atmos_studio`) alongside an **Atmos / Raw** toggle (keeping the Helion Orrery tuner and raw `BowEdMood` sliders one click away).
- Features an interactive 2D polar Sun-Arc / Sky-Dome dial, `0..24 h` Time-of-Day scrubber with live **Animate Cycle**, 6 cinematic presets (Golden Hour, Amber Dusk, Storm Twilight, Blood Eclipse, Radiant Dawn, Ash & Ember), a 2-mood blend scrubber (slerp sun dir, log-EV exposure), 3-way Lift/Gamma/Gain wheels + Temp/Tint/Sat/Contrast/EV and atmosphere trims, and atomic Save/Load to `assets/moods.json` (bit-exact identity when untouched).

### Bow & Ballistics Tuner (`⌘3 → Bow Tuner`)
- Bottom-dock tab in Playground (`ed_bow_tuner`, alongside **Actions** and **AI FSM Graph**; auto-expands the bottom dock to `360 pt` when active) for tuning all 6 arrows (Starlight, Solar, Vortex, Gale Volley, Storm Arc, Astral-Rime).
- Includes 3 quick presets (Balanced, Longbow Sniper, Unhinged Arcade), a live `120 m` 2D ballistic trajectory canvas (`25% / 60% / 100% / Perfect` arcs, drop-at-`50 m`, flight time, apex, hover probe, AoE blast circle), draw-tension response curves (Linear, Ease-Out, Compound-Bow Let-Off), and atomic Save/Load to `assets/bow_tuning.json`.

### Animation Quality Doctor (`⌘4 → Tools`)
- Clip diagnostics and diff analyzer (`ed_anim_compare`) across all 8 creature archetypes: foot-skate detector (1-click **Plant Feet**), ground-penetration check (1-click **Lift to Floor**), loop-seam continuity score `0..100` / `A+–C` (1-click **Heal Seam**), and `>3σ` pop/jerk spike detector with **Jump to Frame**.
- Also provides side-by-side 2-clip velocity/energy/angular sparklines and a BAT memory & FP16 quantization-error budget (`bones * frames * 24 B`).

### v10 Gold Master Additions (44 `ed_*` Modules)
- **Spline Scatter Tool (`ed_spline`, `⌘1 → Gen → Spline`, `⌘K → Spline Scatter Tool`):** up to 8 named 3D Catmull-Rom/centripetal splines (64 points each) with arc-length-uniform spacing, 4 presets (Avenue, Circle Ring, S-Curve Trail, Perimeter Arc), live draggable 3D handles & ghost ticks, atomic JSON Save/Load, and undo-backed **Bake to Props** (`--editor-shot spline`).
- **Auto-Rig Templates & `.glb` Export (`ed_rig_templates`, `⌘4 → Tools → Rig`, `⌘K → Auto-Rig Templates`):** 5 BCR1-ready auto-fit skeleton templates (Biped, Quadruped, Wyvern, Hexapod, Archon; all ≤ 28 bones), 1-click procedural clip-polish ops (Breathing, Anticipation, Overlap, Hit-React, 4-Clip Starter Set, Mirror L→R), and 1-click **Export `.glb`** via `tools/export_glb.py --validate` (`--editor-shot rig_tpl`, `--editor-shot anim_stag`).
- **Interactive Keybind Remapper (`ed_keybinds`, `⌘, → Keybinds`, `⌘K → Keybinds`):** 51 actions across Play, Editor, Animate, and Camera with search, category pills, click-to-rebind (`Esc` cancels without closing Settings, `Backspace` clears), live per-category conflict badges + smart **Swap**, and atomic persistence to `~/Library/Application Support/bow/keybinds.json` (`--editor-shot keybinds`).
- **Lore Codex & Bestiary (`ed_codex`, `J` in Play mode):** in-game Chronicle, Quiver/Combo Compendium, and 8-archetype Bestiary (`--editor-shot codex`, `--editor-shot bestiary`).
- **All 44 `ed_*.{c,m}` modules** are compiled into `bow_mac/package.blood` under `-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror`; `Animate` also loads/saves `assets/creatures_extra/` (Dawn Sentinel, Dawn Stag, Rift Archon), and `.app`-bundle exports default to `~/Desktop/` (with `creatures.bcr` overrides in `~/Library/Application Support/bow/`).

### v11 Additions (46 `ed_*` Modules)
- **Visual Shader Graph (`ed_shader_graph`, `⌘5 → Graph`, `⌘K → Visual Shader Graph (MSL)`):** node-based MSL 3.2 material/shader graph in a `390 pt` bottom dock beside `Code` and `Log` (20 node types + singleton `PBR Surface`, 4 *SUNSTRING* presets defaulting to *Molten Obsidian*, cycle-safe topological sort, live 64×64 PBR shader-ball preview on image slot 7, optional `xcrun metal` syntax check, `Copy` MSL, `.metal` export to `shaders/user/user_surface.metal` or `~/Desktop/` inside `.app`, and **In Code** handoff to the Shader Code Editor; `--editor-shot shader_graph`).
- **Feats & Run-Stats Ledger (`ed_feats`, `Shift+J` / `⇧J`, `⌘K → Feats & Achievements`):** dark-obsidian & antique-gold folio tracking 12 *SUNSTRING* feats (*First Chord*, *Four Knots Cut*, *Solar Collapse*, *Eagle's Perch*, *Deadeye*, *Stillness*, *Dawn's Vanguard*, *Pelennor*, *Archivist*, *Sunstring*, *Eclipse-Born*, *Worldsmith*) with an `X / 12` progress bar, lifetime run stats (total freed, arrows loosed, crits, shrines unbound, best victory time, best grade), queued `3.8 s` top-right golden-hour unlock toasts, and atomic persistence to `~/Library/Application Support/bow/feats.json` (disabled in headless / `--editor-shot`; `--editor-shot feats`).
- **All 46 `ed_*.{c,m}` modules** are compiled into `bow_mac/package.blood` under `-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror`.

### v12 Additions (50 `ed_*` Modules)
- **Procedural SFX & Synth Lab (`ed_sfx_lab`, `⌘6 Story`):** instant 48 kHz stereo synth engine (up to `4.0 s`, zero allocations per render, soft-knee limiter `<= -1.0 dBFS`) with 2 oscillators (Sine, Tri, PolyBLEP Saw/Square, FM-Bell, Karplus-Pluck), pitch envelope, White/Pink/Crackle noise, resonant TPT-ZDF SVF filter (LP/BP/HP), ADSR + Hold, soft-clip drive, and stereo ping-pong delay with `+1 oct` shimmer tail. Includes 8 *SUNSTRING* presets (D tonal center, mapped to `SFX_*` cues), Audition / Randomize / Mutate `±15%`, a live 256-point stereo waveform & ADSR canvas, atomic 48 kHz 16-bit WAV export, and atomic `.sfx.json` Save/Load.
- **2D Animation Blend-Space (`ed_blendspace`, `⌘4 Animate`):** 1D/2D phase-matched clip mixer with up to 12 draggable sample points (auto-seeded from `Idle`, `Run`, `Attack`, `Hit`), automatic Bowyer-Watson Delaunay triangulation with convex-hull projection fallback, damped harmonic spring cursor, Auto-Orbit Lissajous preview, shortest-path NLERP/SLERP pose blending with optional 28-bit bone-mask upper-body split, and 1-click **Bake to New Clip** ready for `Bake -> Horde`.
- **Dynamic Light & 3-Point Studio-Rig Designer (`ed_light_rig`, `⌘1 → Sky & ToD → Lights`):** sleek `Sky | Lights` sub-tab in the World right dock supporting up to 32 named scene point/torch lights (`1800–10000 K` Tanner-Helland blackbody, intensity, radius, flicker, Steady / Torch Flicker / Heartbeat / Rift Arc pulse modes, `cast_halo`) evaluated to linear-HDR `VfxProxyLight` records. Includes 6 *SUNSTRING* presets, 1-click **Seed Valley Braziers** (8 curated valley lights, auto-seeded on first open if `lights.json` does not exist), 3D wireframe radius spheres & billboarded bulb icons via `ed_gizmo`, a 3-Point Studio Rig (Key / Fill / Rim with interactive 2D dome dial and 4 presets: Hero Golden, Neutral, Dramatic Rim, Eclipse), and atomic Save/Load to `assets/levels/lights.json` (or `~/Library/Application Support/bow/lights.json` inside `.app`).
- **Story, Lore & Stele Writer (`ed_lore_editor`, `⌘6 Story`):** live `assets/levels/lore.json` (schema 1) editor covering all 8 categories (chapters, shrines, monoliths, secrets, bosses, dawn, prompts, endings) with category filter, search, dirty/lint dots, `+New` / Duplicate / Delete / Revert, a multi-line UTF-8 body editor (word-wrap, selection, clipboard, 32-step undo/redo, char/word/read-time badge), a live Georgia-serif preview card (`Stele Card | Codex Page | Subtitle Banner`), an art-direction lint pill (`blue crystal`, `cyan`, `skitterer`, `manta`), an `on_saved` hook to reload `ed_codex`, and atomic saves preserving unknown JSON keys (routed to `~/Library/Application Support/bow/lore.json` inside a signed `.app`).
- **Difficulty & Feats Access:** `Story / Watcher / Eclipse` difficulty modes (`Watcher` default, saved in `settings.json`; winning on `Eclipse` unlocks *Eclipse-Born*), plus `Shift+J` (`⇧J`) to toggle the **Feats & Run-Stats Ledger** (`ed_feats`).
- **All 50 `ed_*.{c,m}` modules** are compiled into `bow_mac/package.blood` under `-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror`.

### Full Asset Validator (`tools/validate_all_assets.py`)
Pure Python 3 stdlib check covering every file under `bow/assets/` (`.cjson`, `.pjson`, `.glb` + `import_glb.py` smoke test, `creatures.bcr`, `.prefab.json`, levels, `waves.json`, `lore.json`, `sunstring_trailer.json`, `.blend` headers, and stray/unaccounted files):

```bash
python3 bow/tools/validate_all_assets.py [--json] [--skip-smoke]
```