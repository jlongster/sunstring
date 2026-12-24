# `blood-gpu-game` Architecture

An engineering deep-dive into **mote** and **SUNSTRING** (`bow/` **v15**, commit `e339c76`): two native, zero-SDL3, zero-Dawn Apple Silicon GPU programs written in **Blood `0.0.21`**, **C23 / Objective-C ARC**, and **Metal Shading Language (MSL) 3.2**.

The thesis of the whole repository is simple: keep simulation, rules, ECS, and gameplay strictly deterministic and capability-free in Blood (`caps: []`), push every hot loop across a flat, zero-padding `@repr(C, nopad)` C ABI into Apple's Unified Memory Architecture (UMA), and never let a third-party runtime, engine, or Python dependency stand between you and a 120 Hz frame.

---

## 1. Repository & Workspace Layout

The repo holds two independent Blood workspaces side by side:

```text
blood-gpu-game/
├── workspace.blood          # mote workspace: ["mote_core", "mote_mac"]
├── mote_core/               # Pure Blood 2D particle sim & locked 32/128/64 B ABI
├── mote_mac/                # Thin AppKit + Metal 3.2 host (1 .m, 1 .h)
├── shaders/mote.metal       # Fused simulate_splat, 16x16 hot_tile, Karis bloom, PBR Neutral
├── tools/                   # abi_smoke.c, build-mac.sh, check-linux.sh
│
└── bow/                     # SUNSTRING — 120 FPS 3D archery game + in-engine studio
    ├── workspace.blood      # ["vfx_core", "ecs_core", "bow_core", "bow_mac"]
    ├── vfx_core/            # Pure Blood VFX ABI, descriptors, zero-alloc VfxBatch queue
    ├── ecs_core/            # Pure Blood 4-tier ECS, BVH4, flow field, T3 scene graph
    ├── bow_core/            # Gameplay, combat, RPG, shrines, boss, story, mood, FFI
    ├── bow_mac/
    │   ├── src/main.blood   # CLI parser & entry point (bow_mac.main)
    │   └── mac/             # Flat C23/ObjC host (15 engine + 50 ed_* modules, 55 .h)
    ├── shaders/             # 23 .metal TUs, 7 .h (incl. lib/), shaders.json (6 metallibs)
    ├── tools/               # 11 zero-dep Python 3 scripts + 4 shell scripts
    └── assets/              # creatures.bcr (1,599,408 B), 8 .cjson, 27 .pjson,
                             # 35 .blend, 35 .glb, 18 .json (5 levels/10 prefabs/lore/waves/trailer)
```

### `mote` (Root Workspace — 2D 32M-Particle Demo)

`mote` is the proving ground for the stack (13 files, **3,202 LOC** total: 7 `.blood` / 1,285, 1 `.m` / 795, 1 `.c` / 177, 1 `.h` / 98, 1 `.metal` / 769, 2 `.sh` / 78). It runs 1M–32M live-preset GPU-resident particles (64M hard clamp; 8M default in `splat8` at 8 B/particle, or 16 B/particle in `splat16`/`point`/`streak`) with zero CPU particle traffic. Its fused `simulate_splat` kernel writes a single M1-safe packed `u32` atomic per pixel (`14b count | 18b sum_speed_q`, no 64-bit atomics), gated by an L1-resident, 3×3-dilated `16×16` `hot_tile` mask from the previous frame to prevent hotspot collapse above 2,048 hits/pixel. A log-density HDR resolve adds 2D density-gradient relief, `dt`-scaled EMA trails, 4-mip Karis bloom, and PBR Neutral tonemapping with TPDF dither. Both the `hot_tile` guard and the `@repr(C, nopad)` contract carried straight into `bow/`.

### `bow/` (*SUNSTRING* — 4-Member Blood `0.0.21` Workspace)

| Member | `caps` | `ffi` | Deps | Role |
|---|---|---|---|---|
| `vfx_core` | `[]` | none | — | Frozen VFX v3 ABI, 128-entry effect descriptors, zero-alloc `VfxBatch` queue, FP16 bit-packing |
| `ecs_core` | `[]` | none | — | 4-tier ECS storage, generational `EntityId`, `BVH4`, `256²` flow field, non-recursive scene graph |
| `bow_core` | `[]` | `bow_*` | `vfx_core`, `ecs_core` | 120 Hz sim, 6 arrow affinities, 3 difficulties, AI director, shrines, boss, RPG/save CRC32, mood, story, 70 `@export`s |
| `bow_mac` | entry | `bow_*`, `vfx_*`, `horde_*`, `audio_*`, `ed_*` | `bow_core` (`allow_ffi: true`) | CLI bootstrap + 65 compiled C23/ObjC TUs (`-std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror`) |

`bow_mac` links 12 Apple system frameworks and nothing else: `AppKit`, `Metal`, `QuartzCore`, `CoreVideo`, `CoreGraphics`, `Foundation`, `AVFoundation`, `AVFAudio`, `CoreText`, `ImageIO`, `CoreMedia`, and `UniformTypeIdentifiers`.

### Exact `bow/` File Counts & LOC

Counted across `bow/` at **v15** (commit `e339c76`, 336 tracked files) excluding `.git`, `.blood`, `build`, `__pycache__`, `*.app`, and `*.dSYM` (physical lines; `.blood` includes `workspace.blood` and the 4 `package.blood` manifests):

| Extension | Files | LOC | Breakdown |
|---|---:|---:|---|
| `.blood` | 43 | 36,069 | `bow_core` 23 (26,462) · `ecs_core` 11 (6,187) · `vfx_core` 6 (2,610) · `bow_mac` 2 (809) · `workspace.blood` 1 (1) |
| `.m` | 59 | 118,123 | `bow_mac/mac/` (14 engine + 45 `ed_*.m`) |
| `.c` | 6 | 9,672 | `audio_dsp.c` + 5 `ed_*.c` (`ed_bcr_pack`, `ed_rig_ik`, `ed_rig_proc`, `ed_skin`, `ed_undo`) |
| `.h` | 62 | 23,429 | `bow_mac/mac/` 55 (16,937; 37 `ed_*.h` = 11,912) · `shaders/` 7 (6,492) |
| `.metal` | 23 | 30,021 | 6 libraries: `bow` (1), `vfx` (6), `horde` (3), `pbr` (4), `game` (2), `editor` (7) |
| `.py` | 11 | 12,066 | `tools/` — 100% Python 3 stdlib, zero third-party packages (incl. `test_maps_physics.py`) |
| `.json` | 19 | 8,020 | `shaders/shaders.json` 1 (213) · `assets/` 18 (7,807) |
| **Core Total** | **223** | **237,400** | **7 tracked source/data extensions** |
| `.sh` | 4 | 1,084 | `build-mac.sh`, `package_app.sh`, `verify_editor.sh`, `verify_all.sh` |
| `.md` | 2 | 710 | `README.md` (355), `EDITOR_GUIDE.md` (355) |
| **All Text Total** | **229** | **239,194** | Plus `mote` at repo root: 13 files / 3,202 LOC |

The 50 in-engine editor implementation modules (`ed_*.m` + `ed_*.c`) account for **98,719 LOC** (plus 37 `ed_*.h` at 11,912 LOC). Binary/authored assets in `bow/assets/` add 1 `creatures.bcr` (1,599,408 B / 1,561.9 KiB), 8 `.cjson` (5 in `creatures/`, 3 in `creatures_extra/`), 27 `.pjson` (3 in `props/`, 24 in `props_ruins/` — 99 placed ruin instances), 35 `.blend`, and 35 `.glb`.

---

## 2. Blood `0.0.21` ↔ C23 / ObjC / MSL 3.2 ABI Contract

Three compilers read the same bytes without serialization: Blood `0.0.21`, Clang (`-std=c23`), and `xcrun metal` (`-std=metal3.2`). Six locked headers in `shaders/shaders.json` (`abi_headers`) define the entire seam: `host_mac.h`, `vfx_abi.h`, `horde_abi.h`, `game_abi.h`, `audio_abi.h`, and `ed_anim_abi.h`.

1. **Capability isolation (`caps: []`) & `std.Unsafe` quarantine.** `vfx_core`, `ecs_core`, and `bow_core` all declare `caps: []` — no filesystem, network, clock, or OS access. `vfx_core` and `ecs_core` contain **zero** `std.Unsafe` (even IEEE-754 `f32 → f16` packing and CRC32 over `BowSaveState[0..124)` are pure safe Blood). Inside `bow_core`, `std.Unsafe` is confined strictly to the two FFI boundary files (`ffi.blood` and `ed_ffi.blood`), plus `bow_mac/src/main.blood` for `argv`/C-string bootstrapping.
2. **`@repr(C, nopad)` scalar-only structs.** Every Blood↔C↔MSL struct uses `@repr(C, nopad) @derive(Copy)` with explicit 32-bit scalars (`f32`/`u32`/`i32`) and explicit padding fields, giving `alignof == 4` and zero implicit holes (with `BowConfig` at `alignof == 8` for `const char *` pointers, and GPU-only editor structs in `ed_anim_abi.h` aligned to 16 B). Both C23 and MSL 3.2 dual-compile the `*_abi.h` headers with `static_assert` / `_Static_assert` on every `sizeof`, `alignof`, and key `offsetof`.
3. **Zero 3-lane vectors.** MSL aligns `float3` to 16 B (size 16 B) while C `float[3]` is 12 B and `packed_float3` alters alignment. All 3-lane vectors and padded matrices (`float3`, `uint3`, `int3`, `half3`, `short3`, `ushort3`, `bfloat3`, `simd_*3`, `float3x3`, `float4x3`, `packed_*3`) are banned inside shared ABI structs and any struct transitively bound to `[[buffer(N)]]`.
4. **`u64`-packed `HordeEntityId` for `@export`.** Blood `0.0.21` `@export` passes structs indirectly by pointer rather than in registers. To keep the 8 B `HordeEntityId { uint32_t index; uint32_t gen; }` (`gen == 0` is `NIL`) a clean by-value scalar across the `ed_ffi.blood` boundary (25 `@export`s), `ed_core.h` packs it via `bow_ed_pack_eid(id) = (uint64_t)id.index | ((uint64_t)id.gen << 32)` into `bow_ed_entity_{spawn,despawn,get_trs,set_trs,tags}_u64`, and `ed_ffi.blood` unpacks it with `ed_unpack_entity_id`. In total `bow_core` exposes 70 `@export` symbols (`ffi.blood` 45 + `ed_ffi.blood` 25).
5. **Flat `bow_mac/mac/` header rule.** `bow_mac/package.blood` configures `include_dirs: ["mac"]` and lists all 65 `c_sources` flat inside `bow_mac/mac/` (no nested subdirectories), matching `shaders.json`'s `includes: ["bow_mac/mac", "shaders", "shaders/lib"]`. Every C23, ObjC, and MSL TU includes ABI headers by bare filename (`"horde_abi.h"`), avoiding Blood's `Link` path surprises and keeping `shader_abi_check.py` and `ShaderForge`'s ABI-header lock unambiguous.
6. **Key locked struct sizes** (all verified by compile-time assertions):

| Header | Notable Structs (bytes) |
|---|---|
| `host_mac.h` | `BowInput` 32 · `BowProp` 32 · `BowStats` 32 · `BowEvent` 32 · `BowArrow` 48 · `BowPlatform` 48 · `BowFrame` 528 · `BowConfig` 304 |
| `vfx_abi.h` | `VfxHeader` 64 · `VfxEmitterCmd` 64 · `VfxForceField` 48 · `VfxProxyLight` 32 · `VfxDistorter` 48 · `VfxEffectDesc` 128 · `VfxFrameGpu` 512 · `VfxBatch` 43,136 (ring stride 43,264 = 169×256 B; `VFX_ABI_HASH = 0xD794479A`) |
| `horde_abi.h` | `HordeEntityId` 8 · `HordeTrs32` 32 · `HordeDeltaCmd` 32 · `HordeArrowSeg` 64 · `HordeArchSpec` 64 · `HordeBvh4Node` 128 · `HordeFrameGpu` 640 (stride 768) · `HordeReadbackSlot` 16,640 · `HordeBatch` 146,944 (574×256 B, every sub-array 256 B-aligned) |
| `game_abi.h` | `BowMood` 384 · `BowHudState` 256 · `BowSaveState` 128 · `BowShrine` 64 · `BowBossState` 64 · `BowHudQuad` 64 · `BowRelic` 48 · `BowShrineNode`/`BowOrb`/`BowPopup` 32 |
| `audio_abi.h` | `BowAudioEvent` 32 · `BowAudioFrame` 64 (1 cache line) |
| `ed_anim_abi.h` | `EdPrim` 64 · `EdGizmoFrame` 192 · `EdOverlayFrame` 192 · `EdLabStageGpu` 128 · `EdHordeInspectOut` 512 · `BowEdMood` 112 |

7. **Static enforcement (`tools/shader_abi_check.py`).** Runs before builds and in QA to verify: **(a)** zero 3-lane/padded-matrix types in ABI and `[[buffer(N)]]`-reachable structs; **(b)** zero duplicate `[[buffer(N)]]`/`[[texture(N)]]`/`[[sampler(N)]]` slots per entry point; **(c)** Metal slot bounds (`buffer < 31`, warn `25..30`, `texture < 128`, `sampler < 16`, no unresolved symbolic slots); **(d)** Apple TBDR HSR hygiene (errors on `discard_fragment()` in `*opaque*`, warns elsewhere outside the dying/foliage/impostor allowlist); and **(e)** function-constant index uniqueness (`HORDE_IS_DYING=0`, `VFX_SPLAT_1XU32=1`, `DEBUG_VIEW=10`) plus `isfinite`/`isnan`/`isinf` linting on `math="fast"` TUs.

---

## 3. Frame Pipeline (`P0–P8`)

Every frame runs on a 3-slot triple-buffered UMA ring (`SP_FRAMES_IN_FLIGHT = 3`), with `bow_v3_step` ingesting the `F-2` `HordeCombatReadback` + `HordeHitEvent` ring slot and writing `BowFrame`, `VfxBatch`, and `HordeBatch`. Passes are tuned for Apple Silicon TBDR (tile-based deferred rendering) with memoryless 4× MSAA and explicit `MTLFence` synchronization:

```text
  CPU (120 Hz): bow_v3_step (Blood) ──► BowFrame / VfxBatch / HordeBatch (3-slot UMA ring)
                                              │
  ┌───────────────────────────────────────────▼──────────────────────────────────────────┐
  │ P0  Pre-Scene Compute (fenced: _fHorde ──► _fPre)                                    │
  │     P0a: horde_sim (deltas, HGrid RTS scan, step, arrow CCD, cull/LOD, DeathEvents)  │
  │     P0b: vfx.P0.pre_compute (death_bridge, emit, A2/A3/A4/A5 sim, 16x9x16 clusters)  │
  └───────────────────────────────────────────┬──────────────────────────────────────────┘
                                              ▼
  ┌──────────────────────────────────────────────────────────────────────────────────────┐
  │ P1  bow.P1.shadow  ──► 2048x2048 Depth16Unorm directional shadow map                 │
  │     (terrain/props/hero props, horde S-LOD0..2, up to 2,048 A4 hero shards)          │
  └───────────────────────────────────────────┬──────────────────────────────────────────┘
                                              ▼
  ┌──────────────────────────────────────────────────────────────────────────────────────┐
  │ P2  bow.P2.main_msaa  ──► 4x MSAA memoryless TBDR                                    │
  │     1. World opaques      z ∈ [0.04, 1.0]  (zero discard for HSR; _hdrTex.a = 0)     │
  │        + Horde LOD0..3    z ∈ [0.04, 1.0]  (_hdrTex.a = -0.5 / -0.7 / -1.0)          │
  │     2. Alpha-cutout       z ∈ [0.04, 1.0]  (foliage cards, after opaques; .a = 0)    │
  │     3. Bow viewmodel      z ∈ [0.00, 0.04] (BEFORE transparents; _hdrTex.a = +1.0)   │
  │     4. In-pass transp.    z ∈ [0.04, 1.0]  (RGB-only write mask! preserves .a)       │
  │        (VFX A2/A5, shrine beams, wind guide, ally volleys, 16k motes, orbs, seals)   │
  │     Resolve ──► 1x _hdrTex (RGBA16F)  +  1x _depthTex (Depth32F, Min-resolve!)       │
  └───────────────────────────┬───────────────────────────────────────┬──────────────────┘
                              ▼                                       ▼
  ┌──────────────────────────────────────────┐  ┌────────────────────────────────────────┐
  │ P2b post_gtao_vol.metal (compute)        │  │ P3  bow.P3.horde_lod4 (1x splat)       │
  │     • Half-res GTAO (RG16F, 2x4 half)    │  │     vfx.P3.compute_splat (A0/A1 +      │
  │       + bilateral blur (_gtaoA/_gtaoB)   │  │     16x16 hot_tile + QuadRef handoff)  │
  │     • Quarter-res 12-step volumetric sun │  ├────────────────────────────────────────┤
  │       shafts + blur (_volA/_volB)        │  │ P4  vfx.P4.half_fx (RGBA16F, A3 puffs) │
  └───────────────────────────┬──────────────┘  │ P5  vfx.P5.distort (RGB=Add, A=Min)    │
                              │                 │ P6  vfx.P6.resolve_splat ([[color(0)]] │
                              │                 │     programmable blend, RGB-only)      │
                              │                 │ P7  vfx.P7.bloom_{down,up} (5-mip      │
                              │                 │     RG11B10F Jimenez; or 3-mip legacy) │
                              └────────┬────────┴─────────────────────┬──────────────────┘
                                       ▼                              ▼
  ┌──────────────────────────────────────────────────────────────────────────────────────┐
  │ P8  Acquire CAMetalDrawable LAST (minimum 120 Hz presentation latency)               │
  │     • bow.P8.composite: depth-masked UV warp + 3-tap CA, GTAO/vol, AgX tonemap       │
  │       (vfx_agx_tonemap), vignette, reticle, TPDF dither, CoreText SDF HUD            │
  │     • bow.P8.editor (when active): terrain brush, 3D gizmos, anim overlay, ed_ui SDF │
  └──────────────────────────────────────────────────────────────────────────────────────┘
```

- **Split-viewport depth (`z ∈ [0, 0.04]` vs `[0.04, 1.0]`).** Instead of clearing depth or running a second render pass (which would spill TBDR tile memory), the first-person bow and arrow draw into `z ∈ [0.0, 0.04]` and the world draws into `z ∈ [0.04, 1.0]` (`z_win = 0.04 + 0.96 * z_ndc`, `near = 0.12 m`, `far = 520 m`). The viewmodel draws *after* opaques/cutouts and *before* transparents, so it never clips into walls yet still occludes world-space VFX cleanly.
- **`Min`-resolved 1× `_depthTex`.** `P2` resolves `_msaaDepth` with `MTLMultisampleDepthResolveFilterMin` (closest sample wins), preventing background depth leaks around silhouette edges during GTAO, volumetrics, soft-particle intersections, LOD4 splats, and the editor's terrain brush.
- **`_hdrTex.a` semantic channel.** Because `_hdrTex` is signed floating-point, its alpha doubles as a free per-pixel mask — no extra G-buffer needed: `+1.0` viewmodel, `0.0` world/foliage, `-0.5` Dawn ally (`HORDE_HDR_ALPHA_ALLY`), `-0.7` Rift enemy body (`HORDE_HDR_ALPHA_BODY`), `-1.0` enemy weakpoint (`HORDE_HDR_ALPHA_WEAKPOINT`). Every in-pass transparent and `P6` programmable-blend resolve sets an RGB-only write mask so the mask survives intact to `P8`, where distortion refuses to warp the viewmodel.
- **Cached 14×`1024²` PBR & IBL bank (`pbr_textures.{h,m}`).** Zero external image files ship in the repo. On first launch, a single command buffer compute-bakes a 2-fetch PBR bank — `pbrAlbedoAo` (`1024²×14` `RGBA8Unorm_sRGB` view over `RGBA8Unorm` storage), `pbrNrmRh` (`1024²×14` `RGBA8Unorm`: tangent XY, roughness, height), 4×`512²` foliage cards (`folAlbedoA` + `folNrmRt` with SSS), `512²` `detailNrm`, `256²` `RG16Float` GGX `brdfLut`, and a `128²` 6-mip `RGBA16Float` `skyIbl` cubemap — and caches the raw payload under `~/Library/Caches/bow/pbr` (keyed by `PbrCacheHeader` hash) for fast blit-load on subsequent boots.
- **`ShaderForge` (`tools/shader_build.py` + `shader_pipeline.{h,m}`).** Compiles the 23 `.metal` TUs declared in `shaders/shaders.json` into 6 `.metallib`s (`metal3.2`, `min_os: 15.0`, `-O3`, `preserve_invariance`, `-Wall -Wextra -Werror`) using a content-addressed AIR cache (256 MiB cap) and strict variant budgets (`max_air_tus: 32`, `max_total_psos: 192`). At runtime, `ShaderPipeline` loads libraries via `NSData → dispatch_data_t → newLibraryWithData:` (bypassing `newLibraryWithURL:` caching), persists per-library `MTLBinaryArchive` caches under `~/Library/Caches/bow/shaders/` keyed by `(lib_name, device.registryID, macOS buildVersion, lib_hash)` with atomic `.tmp → rename()` and 256 MiB LRU pruning, pre-warms PSOs across 4 priority tiers (`BOOT`, `VISIBLE`, `OPTIONAL`, `SPECULATIVE`), and runs **live hot-reload**: `sp_poll_reload` stats tracked `.metal`/`.h` files every 250 ms (150 ms debounce, ABI-header lock), spawns `shader_build.py --single <lib>`, rebuilds PSOs off-thread all-or-nothing, swaps atomically at the frame boundary, and retains replaced PSOs in a **4-frame retirement ring** (keeping last-good on error).

---

## 4. GPU VFX (6 Pools `A0–A5`) & 131k 2-Faction GPU Horde

### GPU VFX (`vfx_abi.h`, `vfx_mac.m`, `shaders/vfx_*.metal`)

Six specialized GPU-resident pools share a single `vfx.pool_heap`, fed by `VfxBatch` (up to 512 emitter commands/frame with `[448..512)` reserved for `VFX_PRIO_HERO`, 64 force fields, 64 proxy lights binned into a `16×9×16 = 2,304`-cell `uint2` bitmask cluster grid over `0.5..220 m`, and 64 distorters) plus a 16,384-slot GPU→GPU secondary event queue (spark bounce 8,192, ember shatter 4,096, firework 2,048, water splash 2,048):

| Pool | Kind | Capacity | Render Path |
|---|---|---|---|
| `A0` | Procedural ambient / Orrery & knoll dust | 1,000,000 default (500k–1.5M; 65,536 knoll dust) | `P3` compute splat → `P6` `[[color(0)]]` resolve |
| `A1` | Micro-embers & burst particles | 1,048,576 default / 16 MiB (2M showcase / 32 MiB) | `P3` splat; `> 2.25 px` hands off to 32,768 `QuadRef`s |
| `A2` | Stretched capsule sparks | 65,536 (ping-pong ×2) | `P2` 4× MSAA premul transparent |
| `A3` | 6-way lit smoke / dust / fire / plasma puffs | 16,384 | `P4` half-res `RGBA16Float` |
| `A4` | Opaque mesh particles (4 arch × 2 LOD = 8 buckets) | 51,200 (2,048 Orrery + 16,384 leaves + 32,768 debris ring) | `P1` shadow (2,048 cap) + `P2` opaque (32,768 vis cap) |
| `A5` | Ribbons & lightning bolts | 864 strips / 26,624 nodes (`96×64 + 512×32 + 256×16`) + 64 bolts (4,096 segs) | `P2` transparent |

Horde kills feed directly into `P0b` via the GPU-only `death_bridge` (`BowDeathEvent`, 32 B) with proportional per-frame budgets (2,048 shards, 65,536 embers, 4,096 sparks) so a 10,000-kill chain blast stays lush instead of blowing the frame budget.

### 131k 2-Faction GPU Horde (`horde_abi.h`, `horde_host.m`, `shaders/horde_*.metal`)

Default capacity is **`HORDE_MAX_CAP = 131,072` (`2¹⁷`)** (stretch `262,144`). Each entity occupies **56 B** across five planar, `Private`/`Untracked` SoA streams with **256 B-staggered base offsets** to avoid SLC set-aliasing on Apple Silicon — totaling **7.0 MiB at 131k** (~29% of an M1 Pro's 24 MiB SLC):

| Stream | Bytes/Entity | Contents |
|---|---:|---|
| `cull[N]` (`EnemyCull16`) | 16 B | `float4 pos_r` (`xyz` world root, `w` radius; `<= 0` = dead) |
| `vis[N]` (`EnemyVis16`) | 16 B | `rot_scale`, `anim_state` (`phase:10 \| speed:6 \| state:4 \| arch:3 \| lod:2 \| rsv:7`), `fx_mask`, `death_fuse` |
| `vel[N]` (`EnemyVel16`) | 16 B | `half4 vel_disp`, `ai_bits` (16-state branchless LUT FSM, squad, hit octant, flags), + 4 B |
| `hp[N]` (`atomic_int`) | 4 B | Unique kill ownership via `atomic_fetch_sub` |
| `gen[N]` (`uint`) | 4 B | ABA guard matching `HordeEntityId.gen` (1,024-slot quarantine FIFO) |

- **8 archetypes (`arch:3`) & 2 factions.** The 3-bit `arch` field indexes `FACTION_RIFT` (`0`, corrupted Unspent): `0` Ash Wolf, `1` Hollow Wendigo, `2` Gale Wyvern (flying), `3` Blight Beetle (volatile), `4` Elder Behemoth (titan), `7` Rift Archon (flying caster); and `FACTION_DAWN` (`1`, allied army): `5` Dawn Sentinel (melee guardian), `6` Dawn Stag (radiant charger).
- **Spatial indexing, `terrain_sdf` & flow field.** A 4-tier hierarchical grid (`HGRID_TOTAL_CELLS = 148,480`: `L0` `256²` @ 1 m, `L1` `128²` @ 2 m, `L2` `32²` @ 8 m, `AIR` `64×16×64` @ 4 m) is compacted with an exact 2-level RTS prefix sum (`145 × 1,024 = 148,480`, zero remainder) plus a `32²` macro-grid for long-ray arrow CCD (up to 128 segments/frame, 16 sorted pierce hits/arrow in threadgroup memory). Separation uses Jacobi PBD (`K ≤ 16`) inside 65 m and density gradients beyond. Navigation reads a `512×512` `RGBA16Float` `terrain_sdf` (`{h, sdf, gx, gz}`, 0.5 m/texel over `[-128, +128] m`, live-updatable via `horde_update_terrain_sdf`), a `256×256` `RG8Snorm` flow field (1.0 m/texel, staged blit when `FLAG_FLOW_DIRTY`), a `512×512` `R8Unorm` contact AO map, and a `512×256` `R32Float` 1-frame-old Hi-Z buffer.
- **Strict math (`horde_sim.metal`).** `shaders.json` marks `horde_sim.metal` (along with `impostor_bake.metal` and `ed_horde_inspect.metal`) as `"math": "safe"`, which `shader_build.py` compiles with `-fmetal-math-mode=safe -fmetal-math-fp32-functions=precise` (MSL 3.2's strict no-fast-math mode, equivalent to `-fno-fast-math`), so `isfinite`/`isnan` guards and CCD ray math are never folded away. (`vfx_sim`, `vfx_splat`, `vfx_post`, and `post_gtao_vol` use `"relaxed"`.)
- **`BCR1` format & 4-bone BAT skinning (`creature_pack.{h,m}`, `tools/pack_creatures.py`).** `assets/creatures.bcr` (`BCR_MAGIC = 0x31524342`, `"BCR1"`, v1, 16 B-aligned sections) packs: a 64 B `BcrHeader`, `8 × 192 B = 1,536 B` of `BcrArchMeta` (up to `BCR_MAX_BONES = 28`, 3 mesh LODs `LOD0..2` + `LOD3` billboard quad, 4 clips: `idle`/`run`/`attack`/`hit`), 32 B `SkinnedVert32C` vertices (`pos_ao` FP16×4, `nrm_oct` snorm16×2, `color_rgba` sRGB+roughness, 4 `uint8` joints, 4 `uint8` weights summing to 255 sorted descending, `meta[4]`), `uint16` indices, and the **Bone Animation Texture/Buffer (BAT)**: `3 × half4 = 24 B/bone/frame` (row-major 3×4 FP16 skin matrices). Distant entities drop to `LOD3` (8×8 hemi-octahedral impostor atlas, 32×32/view = `256²`/slice) and `LOD4` (1× compute splat in `P3`).
- **`head_z` weakpoint packing.** `HordeArchSpec.head_part_id` (offset 60) packs the part index (`0..7`) in bits `0..7` and the signed `int16` forward/back weakpoint offset `head_z` in millimeters (clamped to `[-32, +32] m`) in bits `16..31` via `horde_arch_pack_head` / `horde_arch_head_z` — keeping `HordeArchSpec` frozen at 64 B while letting `creature_pack_apply_arch_specs` give quadrupeds and wyverns accurate forward-slung headshots (`HORDE_EPS_CRIT = 0.35 m`).
- **Tier-1 zero-stall live BAT hot-swap.** `horde_hot_swap_bat` (and full-pack `horde_hot_swap_pack`) never calls `waitUntilCompleted`. Editing a pose or clip in the Animation Studio allocates a fresh untracked Shared `MTLBuffer` (`horde.bat_hotswap`), patches the archetype's `firstMat` slice, swaps the pointer for the next frame, and drops the old buffer into `horde_host.m`'s **4-frame deferred retirement ring** — updating 100k live creatures with zero GPU stall.

---

## 5. 64-Voice 48 kHz Procedural Audio DSP

All sound is synthesized in real time at **48 kHz** with zero sample files (`audio_abi.h`, `audio_dsp.c`, `audio_mac.{h,m}`). `audio_mac.m` is a thin `AVAudioEngine` + `AVAudioSourceNode` wrapper; the render callback runs pure C23 `audio_dsp.c` with **zero ObjC/ARC, `malloc`, locks, or syscalls**, plus ARM64 flush-to-zero (`dsp_enter_ftz()`).

- **Lock-free transport (120 Hz → 48 kHz).**
  - **Events:** `1,024 × 32 B` lock-free SPSC ring (`BowAudioEvent`, `alignas(128)` `ring_head` / `ring_tail` to prevent false sharing). Up to 64 events/frame from `bow_core`, with slots `[48..64)` reserved for `AUDIO_PRIO_HERO`.
  - **Continuous state:** wait-free triple-buffered 64 B `BowAudioFrame` (`alignas(128) _Atomic uint32_t tb_shared`: bits `0..1` = index, bit `2` = dirty), carrying 13 continuous floats (listener pose, draw, speed, altitude, combat/trailer intensity, mood blend, Orrery distance, focus time, wind gust), both 32-bit faction counts, and packed `state_bits`.
  - **Atomic `reset_requested`:** `audio_dsp_request_reset` performs a `memory_order_release` store to `_Atomic bool reset_requested`; the audio thread consumes it at the top of the next render callback via `atomic_exchange_explicit(..., false, memory_order_acq_rel)` and invokes `dsp_reset_rt_state` for an RT-safe "Stop All" (voices, envelopes, and delay lines).
- **Synthesis & 5-bus mixer.** 64 polyphonic SFX voices (`BOW_AUDIO_MAX_VOICES = 64`) cover 47 active cues (`SFX_COUNT = 48`, D tonal center, including Karplus-Strong plucked strings, 5 footstep surfaces, coalesced `SFX_HORDE_SHATTER`, and 42–55 ms `-18 dB` `VACUUM_DIP` triggers), paired with a 5-layer reactive music engine (including 4 dedicated KS harp/koto lines and a Layer-5 brass braam / choir-formant supersaw), 4 ambient shrine chime voices, and an **8×8 Hadamard FDN alpine-valley reverb** (38 ms pre-delay, early reflections, 4 allpasses/ch, modulated delay lines, `+12 st` dual-window Dawn shimmer). Six logical cue-routing tags (`AUDIO_BUS_FOLEY/SFX/FEEDBACK/CREATURES/AMBIENCE/MUSIC`) fold into the lock-free **5-bus mixer** (`BOW_MIX_MASTER`, `BOW_MIX_SFX` [covers Foley/SFX/Feedback/Creatures], `BOW_MIX_MUSIC`, `BOW_MIX_AMBIENCE`, `BOW_MIX_REVERB`) with atomic per-bus gains and live L/R peak, RMS, and gain-reduction meters, finishing with a 30 Hz DC blocker, 10 kHz warmth filter, and 72-sample lookahead limiter.
- **PCM tap → 512-pt FFT.** `audio_mac_set_pcm_tap` streams rendered stereo PCM out of the IO thread (used both by CamSeq MP4 WAV capture via a lock-free SPSC ring in `host_mac.m` and by `ed_audio_viz.{h,m}`). `ed_audio_viz.m` runs a zero-dependency, in-file **512-point radix-2 Cooley-Tukey FFT** with a precomputed Hann window and twiddle tables to drive a 32-band log-spaced spectrum analyzer.

---

## 6. 50-Module In-Engine 3D Editor & Animation/Rigging Studio

Compiled directly into `bow_mac` (50 `ed_*` implementation modules: 45 `.m` + 5 `.c` = 98,719 LOC, plus 37 `ed_*.h` at 11,912 LOC and the 7-TU `editor.metallib`; 100% signed-`.app` write-safe via `ed_core_resolve_{write,read}_path` → `~/Library/Application Support/bow`), the editor renders in `bow.P8.editor` with zero overhead when in `ED_MODE_PLAY`.

- **Zero-dep CoreText SDF UI (`ed_ui.{h,m}`, `ed_ui.metal`).** Immediate-mode Metal 3.2 UI emitting 64 B `EdPrim` rounded-rect/SDF primitives backed by a `1024×1024` `R8Unorm` CoreText glyph atlas (2 px gutter, DPR-aware rebuild after draining the 3-frame semaphore), complete with tooltips, toasts, `Cmd+K` command palette, and `?` shortcut sheet.
- **4-tier input firewall (`ed_core.m`).** Prevents editor input from ever leaking into gameplay (and zeroes `BowInput` in `ED_MODE_EDIT` or when captured). Keyboard gating blocks at active text input (Tier 1) and open modals (Tier 1b); pointer `mouseDown` latches a single `drag_owner` across four precedence tiers: `ED_OWNER_MODAL` → `ED_OWNER_UI` (panels/popups/active widget) → `ED_OWNER_GIZMO` (3D transform gizmo) → `ED_OWNER_CAM` (or `ED_OWNER_GAME` during Playground jump-in).
- **6 workspaces (`Cmd+1`–`Cmd+6`).**
  1. `ED_WS_WORLD` (`ed_ws_world.m`) — Outliner, Prefabs, Assets, Tactical Map, terrain sculpting/splat painting, splines, world gen, Level Doctor, Light Rig Studio.
  2. `ED_WS_ECS` (`ed_ws_ecs.m`) — CPU & GPU-horde inspector (`ed_horde_pick_cs`), system masks/time-scale/step-once, event log, BVH/HGrid overlays, profiler, AI FSM, replay.
  3. `ED_WS_PLAYGROUND` (`ed_ws_lab.m`) — Isolated `lab_stage.metal` turntable/disc, creature showcase, jump-in combat testing, Bow Tuner.
  4. `ED_WS_ANIMATE` (`ed_ws_anim.m`) — Full rigging, skinning, sculpting, keyframing, 2D Delaunay blendspace, procedural gait, and live BAT hot-swap studio.
  5. `ED_WS_VFX` (`ed_ws_vfx.m`) — Live `VfxEffectDesc` authoring, node/curve tools, Orrery preview, material studio, visual MSL shader graph, and shader code editor.
  6. `ED_WS_STORY` (`ed_ws_story.m`) — Chapters, shrines, lore/codex, Lore Writer, wave designer, atmosphere/mood, Procedural SFX Lab, audio mixer/FFT, camera sequencer.
- **Bonus & supporting tools (all 50 modules accounted for: 6 `ed_ws_*` + 44 below).** Core/infra: `ed_core`, `ed_ui`, `ed_gizmo`, `ed_undo` (80 B `EdUndoEntry`), `ed_persist`, `ed_settings`, `ed_keybinds`, `ed_console`, `ed_graph`. World/content: `ed_terrain`, `ed_spline`, `ed_world_gen`, `ed_level_doctor`, `ed_light_rig`, `ed_prefabs`, `ed_assets`, `ed_tactical_map`, `ed_wave_designer`, `ed_codex`, `ed_lore_editor`, `ed_feats`. Look-dev/audio/capture: `ed_mat_studio`, `ed_shader_editor`, `ed_shader_graph`, `ed_atmos_studio`, `ed_bow_tuner`, `ed_sfx_lab`, `ed_audio_viz`, `ed_photo`, `ed_camseq`, `ed_profiler`, `ed_replay`. Rig/anim/mesh: `ed_rig_io`, `ed_rig_ik`, `ed_rig_proc`, `ed_rig_templates`, `ed_skin`, `ed_sculpt_mesh`, `ed_vpaint`, `ed_bcr_pack`, `ed_anim_overlay`, `ed_anim_tools`, `ed_anim_compare`, `ed_blendspace`.
- **Animation & Rigging Studio (`ed_rig.h`, `ed_rig_*.{c,m}`, `ed_skin.c`, `ed_sculpt_mesh.m`, `ed_bcr_pack.c`).**
  - `EdRig` holds up to 28 `EdBone`s (256 B each), unquantized 48 B `EdLodVert` authoring meshes, 4 clips (up to 512 frames + 8 scratch takes), 96 B 12-DOF delta-from-rest `EdKeyTrks`, animation layers, `EdPinSpan`s, `EdSpringCfg`, `EdBreathCfg`, and auto-mirror pairing (`.L/.R`, `_L/_R`, `_FL_/_FR_`, etc.). Full-clip evaluation to `baked_f16` runs in `< 0.15 ms`, with gimbal (`81.4°`) and matrix-lerp shrink (`> 35°/frame`) warnings, foot-skate/CoM/arc/onion-skin overlays, and side-by-side clip compare.
  - `EdWeldGraph` builds a LOD0 position-welded adjacency graph + `BVH4` so skinning, smoothing, and sculpting stay strictly seam-safe across split UV/normal vertices.
  - **IK / FABRIK (`ed_rig_ik.c`):** per-`EdLimbChain` mode switching between FK (`0`), analytic 2-bone IK with soft-IK (`ds = 0.06 * Lmax`) (`1`), and multi-bone FABRIK (`2`), plus procedural gaits/springs (`ed_rig_proc.c`) and rig templates (`ed_rig_templates.m`).
  - **Inverse-LBS sculpt (`ed_sculpt_mesh.{h,m}`):** 6 seam-safe brush modes (including Pinch/Crease and Flatten) raycast the *posed* mesh and project stroke deltas back into bind space via exact 3×3 inverse-LBS (`ed_sculpt_inv_lbs_delta`), falling back to a **Tikhonov-damped pseudoinverse** on near-singular blended skin matrices.
  - **In-engine `BCR1` packing & `SUNSTRING ↔ Blender` glTF 2.0:** `ed_bcr_pack.c` compiles `BCR1` directly in C for live hot-swap and atomic save. Offline, zero-dependency `tools/export_glb.py` and `tools/import_glb.py` round-trip `.cjson` (skinned, animated, `inverseBindMatrices`, `LINEAR` TRS samplers, `extras.sunstring`) and `.pjson` (static PBR props) to/from binary glTF 2.0 `.glb` in matching right-handed `+Y` up, `+Z` forward coordinates.
- **Standalone `Sunstring.app` (`tools/package_app.sh`).** Builds a double-clickable, ad-hoc-signed macOS bundle at `build/Sunstring.app` using APFS `clonefile` (`cp -c`, ~0 MB extra disk) without touching `build/bow_mac`. `Contents/MacOS/Sunstring` is the cloned Mach-O binary; `host_mac.m` `chdir`s into `Contents/Resources/` where `build/` (`.metallib`s, `shaders.manifest.json`, `hud_atlas.bin`, `creatures.bcr`) and `assets/` mirror the repo layout.

---

## 7. Verification & Asset Pipeline

Every tool in `bow/tools/` is pure Python 3 stdlib or Bash — zero `pip install`, zero `numpy`, zero `pygltflib`.

| Gate / Tool | What It Verifies or Produces |
|---|---|
| **100 Blood tests** (`blood test --release`) | **86 unit/QA/FFI + 14 PBT** across the 3 `caps: []` libraries: `vfx_core` **12** (8 unit + 4 PBT), `ecs_core` **21** (9 `ecs` + 7 `scene` + 5 PBT), `bow_core` **67** (62 unit/QA/FFI + 5 PBT, incl. 11 `sim`, 10 `world_v3`, 10 `qa_tests`, 7 `ed_ffi_tests`, 4 `progression`, 3 each `player_rpg`/`shrines`/`story`). |
| `tools/shader_abi_check.py` | Static 3-lane vector ban, binding-slot collision & range checks, TBDR HSR `discard_fragment()` hygiene, function-constant collision check, and `fast`-math NaN/Inf lint. |
| `tools/e2e_playtest.py` | 6-stage automated QA runner (JSON report): `shader_abi_check.py`, `blood test --release` (all 3 libs), `MTL_DEBUG_LAYER=1` headless smoke (`title`, `story`, `sandbox`, `clash`, `shrine_0..3`, `finale_1..4`, `no-vfx`, `no-horde`), `--dump-wav` `volumedetect` (peak `<= -1.0 dBFS`, non-silent), `--record` 2 s MP4 `ffprobe` (H.264 + AAC), and optional `--with-editor` `--editor-shot` + `ed_audit`. |
| `tools/verify_all.sh` | 1-command 12-step macOS master QA runner (Bash 3.2+, `--quick` / `--fail-fast`): `shader_abi_check.py`, `blood test --release` (3 libs, 100/100), `blood check bow_mac`, `validate_all_assets.py` (124/124), `test_maps_physics.py` (5/5), `test_glb_roundtrip.py` (35/35), `e2e_playtest.py --with-editor` (26/26), `verify_editor.sh --require-shots`, `codesign --verify --deep --strict Sunstring.app`, and `Sunstring.app` `cwd="/"` headless smoke. |
| `tools/test_maps_physics.py` | Pure-stdlib physics & sightline verifier across all 5 playable maps (`valley`, `eclipse_caldera`, `dawn_citadel`, `autumn_sanctuary`, `storm_spires`): platform budget (`<= 48`), jump-pad ballistic apex margins (`g = 16.5`, `>= 1.00 m`), overhead occlusion, solid-rim overlap, and spawn-to-Orrery LOS. |
| `tools/verify_editor.sh` | 3-stage editor gate: `[1/3]` `shader_abi_check.py`, `[2/3]` 8-creature Rig / IK / Skin / `BCR1` round-trip check, `[3/3]` `--editor-shot` + `ed_audit` matrix. |
| `tools/validate_all_assets.py` | Validates every file in `bow/assets/`: `.cjson` (arch `0..7`, `1..28` bones, weights sum to 1.0, 0 degenerate tris, 0 blue-crystal verts), `.pjson` (CCW winding, positive signed volume, base `y == 0`), `.glb` (chunks + `import_glb.py` smoke), `creatures.bcr` (8/8 present, 16 B alignment, FP16 finiteness, weights sum `== 255`), `.prefab.json`, levels, `waves.json`, `lore.json`, `sunstring_trailer.json`, and `.blend` headers. |
| `tools/test_glb_roundtrip.py` | Exports all 8 `.cjson` + 27 `.pjson` (35/35) via `export_glb.py --validate`, re-imports all 8 creatures + 4 representative props via `import_glb.py --no-ground`, and asserts vertex/tri/bone/clip counts, bbox error `< 1e-4 m`, skin weight sums, and finiteness. |
| `tools/make_trailer.py` + `tools/trailer_score.py` | Captures real 1080p60 gameplay/editor shots from `assets/trailer/sunstring_trailer.json` via `bow_mac --record --script`, composites story cards and cuts (0.8 s smash-to-black, 0.15 s Dawn flash, 5 s outro), and mixes real synced `bow_mac` procedural audio (`~0.85`) with a beat-synced 48 kHz stereo score stem (`~0.75`) synthesized in `< 2 s` by `trailer_score.py`'s embedded C99 DSP engine. |