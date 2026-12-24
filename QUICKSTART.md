# SUNSTRING: The Held Hour — Try It in 30 Seconds

*Blood 0.0.21 · Pure AppKit + Metal 3.2 · Zero SDL3/Dawn · 133 FPS base / 68 FPS @ 100k horde (M1 Pro, 1080p)*

## Launch

**Fastest:** double-click `~/projects/blood-gpu-game/bow/build/Sunstring.app` *(34 MB, standalone, signed — saves live in `~/Library/Application Support/bow/`).*

```bash
# Showcase gallery (79 s 1080p60 Master Trailer v2 + charts + renders)
open ~/projects/blood-gpu-game/renders/index.html

# CLI launches (from bow/)
cd ~/projects/blood-gpu-game/bow
./build/bow_mac                                        # Title screen → Story / Sandbox + live MAP: picker (click or A/D)
./build/bow_mac --demo-clash                           # Instant 4k Dawn vs 16k Rift battle
./build/bow_mac --editor                               # ⌘1 3D World Editor
./build/bow_mac --anim-editor                          # ⌘4 Animate & Rigging Studio
./build/bow_mac --playground                           # ⌘3 Creature Playground & Bow Tuner

# All 5 playable maps (also selectable live on the Title screen via MAP: or A/D / ←/→)
./build/bow_mac --level assets/levels/valley.json            # Solen Vale (default)
./build/bow_mac --level assets/levels/eclipse_caldera.json   # Eclipse Caldera (mood 3)
./build/bow_mac --level assets/levels/dawn_citadel.json      # Dawn Citadel (mood 0)
./build/bow_mac --level assets/levels/autumn_sanctuary.json  # Autumn Sanctuary (mood 1)
./build/bow_mac --level assets/levels/storm_spires.json      # Storm Spires (mood 2)

# 1-command master QA (12/12 checks, ~53 s; add --quick to skip E2E/editor shots)
bash tools/verify_all.sh
python3 tools/test_maps_physics.py                           # 5/5 map physics & LOS gate

# Earlier 2D GPU particle demo — mote (1M–64M particles; 8M default @ 120+ Hz)
~/projects/blood-gpu-game/build/mote_mac   # or: cd ~/projects/blood-gpu-game && ./tools/build-mac.sh --run
```

## 60-Second Controls

| Play & Movement | | Folios, Studio & Utility | |
| --- | --- | --- | --- |
| `Hold/Release LMB` | Draw & loose (`RMB` cancels) | `M` | 2D Tactical Map (click to focus/teleport) |
| `WASD` / `Shift` / `Space` | Move / Sprint / Jump | `J` / `⇧J` | Lore Codex & Bestiary / 12 Feats & Stats |
| `Q` or `X` / `Z` | Gale-Dash / Guiding-wind ribbon | `O` | Photo Mode (freeze, lenses, EV, PNG) |
| `K` | Spawn / toggle 2-faction Army Clash | `⌘,` | Settings, Difficulty & 51 Keybinds |
| `G` | God-mode free-fly (`E`/`Space` up, `C` down) | `` ` `` / `⌘K` | Dev Console / Command Palette |
| `-` `=` `H` `0` | Horde tier −/+, refill, clear | `Tab` or `F1` | Toggle Play ↔ 3D Editor (`⌘1`–`⌘6`) |
| `P` / `Esc` / `N` | Pause / close top modal / Mute | `?` / `⌘Q` | Shortcut sheet / Quit |

**6 Arrows (`1`–`6` or `Scroll`):** `1` **Starlight** *(pierce)* · `2` **Solar** *(molten-gold blast, 2 charges)* · `3` **Vortex** *(20 m gravity well)* · `4` **Gale** *(volley)* · `5` **Storm Arc** *(chain lightning)* · `6` **Astral-Rime** *(slow/freeze)*.

**Elemental Combos & Tech:**
- **Solar Collapse:** `3` Vortex → `2` Solar *(pack the swarm, detonate the core)*
- **Shatter-Arc:** `6` Astral-Rime → `5` Storm Arc *(freeze, then chain-shatter in amber-gold arcs)*
- **Sunfire Rain:** `2` Solar → `4` Gale *(ignite the vanguard, fan embers across the flank)*
- **Overcharge & Focus-Time:** release on the 160 ms golden glint for a Perfect Draw; hold `LMB` mid-air to slow time.

## 7 Coolest Things to Try First

1. **Shoot the Orrery & unbind a Cleat-Shrine.** Follow the `Z` wind ribbon to a shrine, snipe its resonance pylons to snap the crimson tether, and launch a `3`→`2` *Solar Collapse* into the Helion Orrery's pack.
2. **Unleash a massive battle.** Press `K` in Play for an instant Dawn-vs-Rift clash, or open `⌘6 Story` → Wave Designer and load ***Pelennor Clash 25k*** or ***Eclipse Apocalypse 100k*** (try `G` to fly over it).
3. **Live-blend a 23-bone stag into the horde.** Press `Tab` → `⌘4 Animate` → switch to `dawn_stag` → open `Blend2D`, drag the cursor around the Delaunay triangle, and hit **`Bake -> Horde`** (`⌘B`) to hot-reload live.
4. **Edit a shader visually, then in code.** Go to `⌘5 VFX` → `Graph` → pick ***Molten Obsidian*** → click **`In Code`** → tweak a line and press `⌘S` for live MSL 3.2 hot-reload.
5. **Reshape a valley in seconds.** Go to `⌘1 World` → `Gen` → try **`Spline`** scatter or **`Erode All`**, or load **`Eclipse Caldera`** (128-step `⌘Z` undo keeps you safe).
6. **Synthesize a war-horn & write lore.** Go to `⌘6 Story` → **`SFX Lab`** → **`Audition`** ***Dawn War-Horn*** (try `Mutate ±15%` or export `.wav`), then peek at the **`Lore`** writer with live `AD LINT` and Stele preview.
7. **Shoot a widescreen postcard.** Press `O` for Photo Mode, switch to **`2.39:1`** letterbox (tweak lens/EV/mood), and press **`C`** to save a PNG straight to your Desktop.

## Blender / glTF 2.0 & Further Reading

Zero-dependency Python 3 stdlib round-trip (`.cjson` rigged/animated creatures & `.pjson` static PBR props ↔ `.glb`, 35/35 verified):

```bash
python3 bow/tools/export_glb.py bow/assets/creatures/ash_wolf/ash_wolf.cjson -o ash_wolf.glb --validate
python3 bow/tools/import_glb.py bow/assets/props/lore_monolith.glb --mode prop -o out.pjson
```

- **[`MORNING_REPORT.md`](./MORNING_REPORT.md)** — full overnight summary, benchmarks, test matrix & trailer stats
- **[`ARCHITECTURE.md`](./ARCHITECTURE.md)** — Blood/C ABI, Metal 3.2 TBDR pass graph, 131k GPU horde, VFX & DSP
- **[`bow/EDITOR_GUIDE.md`](./bow/EDITOR_GUIDE.md)** — complete guide to all 50 in-engine editor & animation modules
