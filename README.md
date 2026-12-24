# bow (v5)

A native 120 FPS first-person golden-hour alpine valley archery game built in **Blood 0.0.21** + pure **AppKit / Metal 3.2** (zero SDL3, zero Dawn).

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

`build-mac.sh` runs ShaderForge (`tools/shader_abi_check.py` + `tools/shader_build.py --out build`) to build `bow.metallib`, `vfx.metallib`, `horde.metallib`, `pbr.metallib`, and `shaders.manifest.json` in parallel with `bow_mac`, then atomically moves `bow_mac` (and `creatures.bcr`) into `build/`.

## Arrow Types

| Key | Arrow | Role |
| --- | --- | --- |
| `1` | **Piercing** | High-velocity skewer through multiple enemies (default) |
| `2` | **Solar** | Explosive detonation blast (up to 2 charges) |
| `3` | **Vortex** | Gravity well that pulls and clusters the horde (cooldown) |
| `4` | **Volley** | Multi-arrow spread/rain for crowd clearing (cooldown) |

## Enemy Archetypes

| ID | Archetype | Profile |
| --- | --- | --- |
| 0 | **Cinder Skitterer** | Fast ground-swarm dart |
| 1 | **Hollow Stalker** | Tall chevron hunter with a cyan headshot weakpoint |
| 2 | **Rift Manta** | Flying crescent that crashes like a meteor on death |
| 3 | **Rift Bearer** | Hovering volatile mine that triggers chain blasts |
| 4 | **Obsidian Colossus** | Heavy armored titan |

## Controls

- `Hold LMB` / `Release LMB` — draw and loose arrow (click-to-lock does not fire)
- `RMB` — cancel draw without firing
- `1`–`4` or `Scroll Wheel` — select / cycle arrow type
- `-` / `=` — step horde tier down / up
- `H` — refill / cycle horde
- `0` — clear horde to 0
- `M` — toggle weakpoint magnetism
- `V` — toggle GPU VFX
- `B` — cycle ShaderForge debug view (`0` Off, `1` Albedo, `2` Normal, `3` Roughness, `4` AO, `5` Shadow, `6` Lighting, `7` LOD, `8` Clusters)
- `WASD` / Arrow keys — walk (`Shift` sprint, `Space` jump)
- `G` — toggle **God Mode** free-fly (shows `[GOD]` in window title): `WASD` move, `Space` / `E` fly up, `C` / `Ctrl` fly down, `Shift` fast fly
- `Mouse` — look (locks on focus/click)
- `R` — respawn at the overlook `(0, 34)` and reset state
- `F` — toggle fullscreen
- `Esc` — unlock cursor (press again while unlocked, or `Q`, to quit)

Target rings score **10** (gold bullseye), **8** (crimson), **6** (slate), and **4** (cream).

## CLI Flags

| Flag | Description |
| --- | --- |
| `--horde <N\|1k\|5k\|20k\|50k\|100k>` | Initial horde target (default `5000`, max `131072`) |
| `--no-horde` | Disable GPU horde subsystem |
| `--no-vfx` | Disable GPU VFX subsystem (falls back to 3-mip bloom & legacy pollen/bursts) |
| `--vfx-showcase` | Enable showcase A0/A1 particle density |
| `--native-res` | Disable the `1920×1080` internal 3D/VFX cap in windowed mode |
| `--arrow <1..4>` | Starting arrow type (`1` Pierce, `2` Solar, `3` Vortex, `4` Volley) |
| `--shot <path>` | Render headless and write a PPM (`P6`) screenshot |
| `--frames <n>` | Frame count (default `8` shot, `120` bench, `60` bench-horde) |
| `--width <n>` / `--height <n>` | Window or headless resolution (default `1280×720`) |
| `--cam <x> <z> <yaw> <pitch>` | Initial ground camera pose (degrees) |
| `--cam3 <x> <y> <z> <yaw> <pitch>` | Initial 3D camera pose (degrees; auto-enables God Mode if `--god` or `y > terrain + 3`) |
| `--god` | Start in God Mode free-fly |
| `--creatures <path>` | Override path to packed `creatures.bcr` (auto-discovers `assets/creatures.bcr`) |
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
blood test --release bow_core
./build/bow_mac --shot out.ppm --width 1920 --height 1080 --cam 0 34 0 -4
./build/bow_mac --shot orrery.ppm --width 1920 --height 1080 --demo-orrery
./build/bow_mac --shot blast.ppm --width 1920 --height 1080 --horde 5k --demo-blast
./build/bow_mac --bench-horde 0,1k,5k,20k,50k,100k --frames 60 --width 1920 --height 1080
```

## Benchmarks (Apple M1 Pro, 16-core GPU, 1920×1080)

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

