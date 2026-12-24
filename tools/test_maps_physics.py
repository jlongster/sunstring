#!/usr/bin/env python3
"""Pure-Python-3-stdlib map geometry, jump-pad, bridge-clearance, and sightline verifier.

Checks every playable level `.json` in `bow/assets/levels/` (skipping non-map
data files `lore.json` and `waves.json`), plus any extra map JSON paths passed
on the command line.

Constants match `bow/bow_core/src/{sim,abi,world}.blood`:
  - GRAVITY           = 16.5 m/s^2
  - EYE_HEIGHT        = 1.72 m
  - PLAYER_RADIUS     = 0.45 m
  - BOW_MAX_PLATFORMS = 48
  - BOW_MAX_SHRINES   = 4
  - BOW_MAX_RELICS    = 10
  - BOW_MOOD_COUNT    = 5
  - BCR_ARCH_COUNT    = 8
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

GRAVITY = 16.5
EYE_HEIGHT = 1.72
PLAYER_RADIUS = 0.45
BOW_MAX_PLATFORMS = 48
BOW_MAX_SHRINES = 4
BOW_MAX_RELICS = 10
BOW_MOOD_COUNT = 5
BCR_ARCH_COUNT = 8

PLAT_TOWER = 0
PLAT_STEP = 1
PLAT_BRIDGE = 2
PLAT_JUMPPAD = 3

ORRERY_SIGHTLINE_TARGET = (0.0, 22.0, -48.0)
NON_MAP_FILES = {"lore.json", "waves.json"}

REQUIRED_TOP_KEYS = (
    "id",
    "name",
    "seed",
    "bounds",
    "spawn",
    "anchors",
    "zones",
    "shrines",
    "shrine_nodes",
    "relics",
    "spawn_zones",
)

REQUIRED_PLAT_KEYS = (
    "uid",
    "cx",
    "top_y",
    "cz",
    "base_y",
    "hx",
    "hz",
    "deck_thick",
    "kind",
    "launch_vy",
    "nudge_x",
    "nudge_z",
    "flags",
)


def is_num(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def is_finite_num(v: Any) -> bool:
    return is_num(v) and math.isfinite(float(v))


def load_json_strict(path: Path) -> Any:
    def reject_const(tok: str) -> Any:
        raise ValueError(f"non-finite JSON constant {tok!r}")

    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh, parse_constant=reject_const)


def check_all_finite(obj: Any, ctx: str, errs: List[str], limit: int = 12) -> int:
    bad = 0
    stack: List[Tuple[Any, str]] = [(obj, ctx)]
    while stack:
        cur, path = stack.pop()
        if isinstance(cur, dict):
            for k, v in cur.items():
                stack.append((v, f"{path}.{k}"))
        elif isinstance(cur, list):
            for i, v in enumerate(cur):
                stack.append((v, f"{path}[{i}]"))
        elif is_num(cur) and not math.isfinite(float(cur)):
            bad += 1
            if bad <= limit:
                errs.append(f"non-finite number at {path}: {cur!r}")
    return bad


def load_lore_ids(levels_dir: Optional[Path]) -> Set[int]:
    if levels_dir is None:
        return set()
    lore_path = levels_dir / "lore.json"
    if not lore_path.is_file():
        return set()
    try:
        d = load_json_strict(lore_path)
    except Exception:
        return set()
    ids: Set[int] = set()
    if isinstance(d, dict):
        for v in d.values():
            if isinstance(v, list):
                for item in v:
                    if isinstance(item, dict):
                        lid = item.get("id")
                        if isinstance(lid, int) and not isinstance(lid, bool):
                            ids.add(lid)
    return ids


def dist_point_to_aabb_xz(px: float, pz: float, cx: float, cz: float, hx: float, hz: float) -> float:
    dx = max(0.0, abs(px - cx) - hx)
    dz = max(0.0, abs(pz - cz) - hz)
    return math.hypot(dx, dz)


def aabb_overlap_xz(
    ax: float, az: float, ahx: float, ahz: float,
    bx: float, bz: float, bhx: float, bhz: float,
) -> bool:
    return (abs(ax - bx) < (ahx + bhx) - 1e-6) and (abs(az - bz) < (ahz + bhz) - 1e-6)


def segment_hits_aabb(
    p0: Tuple[float, float, float],
    p1: Tuple[float, float, float],
    bmin: Tuple[float, float, float],
    bmax: Tuple[float, float, float],
) -> Optional[float]:
    """Return earliest t in [0, 1] where segment p0->p1 hits AABB, else None."""
    tmin = 0.0
    tmax = 1.0
    for axis in range(3):
        o = p0[axis]
        d = p1[axis] - o
        lo = bmin[axis]
        hi = bmax[axis]
        if abs(d) < 1e-12:
            if o < lo or o > hi:
                return None
        else:
            inv = 1.0 / d
            t1 = (lo - o) * inv
            t2 = (hi - o) * inv
            if t1 > t2:
                t1, t2 = t2, t1
            if t1 > tmin:
                tmin = t1
            if t2 < tmax:
                tmax = t2
            if tmin > tmax:
                return None
    return tmin


def find_pad_target(
    pad_idx: int,
    pad: Dict[str, Any],
    plats: Sequence[Dict[str, Any]],
) -> Optional[Tuple[int, Dict[str, Any], float]]:
    """Find nearest target tower (preferring PLAT_TOWER, mildly biased by nudge).

    Matches `ed_level_doctor.m` while skipping the platform a deck-mounted pad
    is directly resting on so its actual destination tower is evaluated.
    """
    px, py, pz = float(pad["cx"]), float(pad["top_y"]), float(pad["cz"])
    nx, nz = float(pad["nudge_x"]), float(pad["nudge_z"])
    nlen = math.hypot(nx, nz)

    for pass_idx in (0, 1, 2):
        best: Optional[Tuple[int, Dict[str, Any], float]] = None
        best_score = float("inf")
        for j, cand in enumerate(plats):
            if j == pad_idx or cand["kind"] == PLAT_JUMPPAD:
                continue
            cx, cy, cz = float(cand["cx"]), float(cand["top_y"]), float(cand["cz"])
            hx, hz = float(cand["hx"]), float(cand["hz"])
            d = dist_point_to_aabb_xz(px, pz, cx, cz, hx, hz)
            # Skip the supporting deck directly underneath a deck-mounted pad.
            if d <= 1e-4 and abs(py - cy) <= 0.5:
                continue
            if pass_idx == 0 and cand["kind"] != PLAT_TOWER:
                continue
            if pass_idx == 1 and cy <= py + 0.5:
                continue
            score = d
            if nlen > 0.25:
                tx, tz = cx - px, cz - pz
                tlen = math.hypot(tx, tz)
                if tlen > 1e-3:
                    dot = (tx * nx + tz * nz) / (tlen * nlen)
                    score *= (1.0 - 0.35 * dot) if dot > 0.0 else (1.35 - 0.25 * dot)
            if score < best_score:
                best_score = score
                best = (j, cand, d)
        if best is not None:
            return best
    return None


def verify_map(
    path: Path,
    lore_ids: Set[int],
    min_apex_margin: float = 1.0,
) -> Dict[str, Any]:
    errs: List[str] = []
    warns: List[str] = []
    pad_reports: List[Dict[str, Any]] = []
    sightline_hits: List[str] = []
    occluded_pads: List[str] = []

    try:
        d = load_json_strict(path)
    except Exception as exc:
        return {
            "path": str(path),
            "name": path.name,
            "ok": False,
            "platforms": 0,
            "pads": 0,
            "min_apex_margin": None,
            "occluded_pads": 0,
            "sightline_hits": 0,
            "errors": [f"json parse: {exc}"],
            "warnings": [],
            "pad_reports": [],
        }

    if not isinstance(d, dict) or d.get("schema") != 1:
        errs.append(f"invalid root object or schema != 1 (got {d.get('schema') if isinstance(d, dict) else type(d).__name__})")
        return {
            "path": str(path),
            "name": path.name,
            "ok": False,
            "platforms": 0,
            "pads": 0,
            "min_apex_margin": None,
            "occluded_pads": 0,
            "sightline_hits": 0,
            "errors": errs,
            "warnings": [],
            "pad_reports": [],
        }

    # 1. Strict finiteness (0 NaN/Inf)
    check_all_finite(d, path.name, errs)

    # 2. Required schema keys & mood
    for k in REQUIRED_TOP_KEYS:
        if k not in d:
            errs.append(f"missing top-level key {k!r}")
    if "mood" in d:
        m = d["mood"]
        if isinstance(m, bool) or not isinstance(m, int) or not (0 <= m < BOW_MOOD_COUNT):
            errs.append(f"invalid mood={m!r} (expected 0..{BOW_MOOD_COUNT - 1})")

    # 3. Bounds
    bounds = d.get("bounds")
    walk_r = 115.0
    world_half = 128.0
    if not isinstance(bounds, dict):
        errs.append("bounds must be an object")
    else:
        wr = bounds.get("walk_radius")
        fh = bounds.get("flow_world_half")
        if not is_finite_num(wr) or float(wr) <= 0.0:
            errs.append(f"invalid bounds.walk_radius={wr!r}")
        else:
            walk_r = float(wr)
        if not is_finite_num(fh) or float(fh) <= 0.0:
            errs.append(f"invalid bounds.flow_world_half={fh!r}")
        else:
            world_half = float(fh)

    def check_xz(label: str, x: Any, z: Any, require_walk: bool = True) -> None:
        if not (is_finite_num(x) and is_finite_num(z)):
            errs.append(f"{label} has non-numeric/non-finite (x, z)=({x!r}, {z!r})")
            return
        fx, fz = float(x), float(z)
        if abs(fx) > world_half or abs(fz) > world_half:
            errs.append(f"{label} ({fx:.2f}, {fz:.2f}) outside flow_world_half={world_half:.1f}")
        elif require_walk and math.hypot(fx, fz) > walk_r + 1e-6:
            errs.append(f"{label} ({fx:.2f}, {fz:.2f}) r={math.hypot(fx, fz):.2f} > walk_radius={walk_r:.1f}")

    # 4. Spawn
    spawn = d.get("spawn")
    spawn_ok = False
    sx = sy = sz = eye_y = 0.0
    if not isinstance(spawn, dict):
        errs.append("spawn must be an object")
    else:
        if all(is_finite_num(spawn.get(k)) for k in ("x", "y", "z")):
            sx, sy, sz = float(spawn["x"]), float(spawn["y"]), float(spawn["z"])
            eye_y = float(spawn["eye_y"]) if is_finite_num(spawn.get("eye_y")) else sy + EYE_HEIGHT
            check_xz("spawn", sx, sz, require_walk=True)
            if abs((eye_y - sy) - EYE_HEIGHT) > 0.25:
                warns.append(f"spawn.eye_y - spawn.y = {eye_y - sy:.2f} (expected ~{EYE_HEIGHT:.2f})")
            spawn_ok = True
        else:
            errs.append("spawn missing finite x/y/z")

    # 5. Shrines, shrine_nodes, relics, and other point entities
    shrines = d.get("shrines", [])
    if not isinstance(shrines, list) or len(shrines) != BOW_MAX_SHRINES:
        errs.append(f"expected {BOW_MAX_SHRINES} shrines, got {len(shrines) if isinstance(shrines, list) else 'invalid'}")
        shrine_ids: Set[Any] = set()
    else:
        shrine_ids = set()
        for i, s in enumerate(shrines):
            if not isinstance(s, dict):
                errs.append(f"shrines[{i}] not an object")
                continue
            shrine_ids.add(s.get("id"))
            check_xz(f"shrines[{i}]", s.get("x"), s.get("z"))
            if lore_ids and s.get("lore_id") not in lore_ids:
                errs.append(f"shrines[{i}] unknown lore_id={s.get('lore_id')!r}")

    nodes = d.get("shrine_nodes", [])
    if not isinstance(nodes, list):
        errs.append("shrine_nodes must be a list")
    else:
        for i, nd in enumerate(nodes):
            if not isinstance(nd, dict):
                errs.append(f"shrine_nodes[{i}] not an object")
                continue
            if nd.get("shrine_id") not in shrine_ids:
                errs.append(f"shrine_nodes[{i}] invalid shrine_id={nd.get('shrine_id')!r}")
            check_xz(f"shrine_nodes[{i}]", nd.get("x"), nd.get("z"))

    relics = d.get("relics", [])
    if not isinstance(relics, list) or len(relics) != BOW_MAX_RELICS:
        errs.append(f"expected {BOW_MAX_RELICS} relics, got {len(relics) if isinstance(relics, list) else 'invalid'}")
    else:
        for i, r in enumerate(relics):
            if not isinstance(r, dict):
                errs.append(f"relics[{i}] not an object")
                continue
            check_xz(f"relics[{i}]", r.get("x"), r.get("z"))
            if lore_ids and r.get("lore_id") not in lore_ids:
                errs.append(f"relics[{i}] unknown lore_id={r.get('lore_id')!r}")

    for list_key in ("lore_monoliths", "onboarding_lanterns", "tower_braziers", "updrafts", "meadow_targets"):
        arr = d.get(list_key, [])
        if isinstance(arr, list):
            for i, item in enumerate(arr):
                if isinstance(item, dict) and "x" in item and "z" in item:
                    check_xz(f"{list_key}[{i}]", item.get("x"), item.get("z"))

    szones = d.get("spawn_zones", [])
    if not isinstance(szones, list):
        errs.append("spawn_zones must be a list")
    else:
        for i, sz_item in enumerate(szones):
            if not isinstance(sz_item, dict):
                errs.append(f"spawn_zones[{i}] not an object")
                continue
            if sz_item.get("faction") not in (0, 1):
                errs.append(f"spawn_zones[{i}] invalid faction={sz_item.get('faction')!r}")
            for a in sz_item.get("archetypes", []):
                if isinstance(a, bool) or not isinstance(a, int) or not (0 <= a < BCR_ARCH_COUNT):
                    errs.append(f"spawn_zones[{i}] invalid archetype={a!r}")
            check_xz(f"spawn_zones[{i}]", sz_item.get("x"), sz_item.get("z"), require_walk=False)

    # 6. Platforms: count, schema, unique uids, bounds
    raw_plats = d.get("platforms", [])
    valid_plats: List[Dict[str, Any]] = []
    seen_uids: Set[str] = set()
    if "platforms" in d and not isinstance(raw_plats, list):
        errs.append("platforms must be a list")
        raw_plats = []
    if len(raw_plats) > BOW_MAX_PLATFORMS:
        errs.append(f"platforms count {len(raw_plats)} > BOW_MAX_PLATFORMS ({BOW_MAX_PLATFORMS})")

    for i, pl in enumerate(raw_plats):
        if not isinstance(pl, dict):
            errs.append(f"platforms[{i}] not an object")
            continue
        missing = [k for k in REQUIRED_PLAT_KEYS if k not in pl]
        if missing:
            errs.append(f"platforms[{i}] missing keys {missing}")
            continue
        uid = pl.get("uid")
        if not isinstance(uid, (str, int)) or isinstance(uid, bool) or str(uid).strip() == "":
            errs.append(f"platforms[{i}] invalid uid={uid!r}")
        else:
            uid_s = str(uid)
            if uid_s in seen_uids:
                errs.append(f"duplicate platform uid={uid_s!r}")
            seen_uids.add(uid_s)

        kind = pl.get("kind")
        if isinstance(kind, bool) or kind not in (PLAT_TOWER, PLAT_STEP, PLAT_BRIDGE, PLAT_JUMPPAD):
            errs.append(f"platforms[{i}] (uid={uid}) invalid kind={kind!r}")
            continue

        num_keys = ("cx", "top_y", "cz", "base_y", "hx", "hz", "deck_thick", "launch_vy", "nudge_x", "nudge_z")
        if not all(is_finite_num(pl[k]) for k in num_keys):
            errs.append(f"platforms[{i}] (uid={uid}) has non-finite numeric field")
            continue

        cx, cz = float(pl["cx"]), float(pl["cz"])
        hx, hz = float(pl["hx"]), float(pl["hz"])
        top_y, base_y = float(pl["top_y"]), float(pl["base_y"])
        dt = float(pl["deck_thick"])
        if hx <= 0.0 or hz <= 0.0:
            errs.append(f"platform uid={uid} non-positive extents hx={hx}, hz={hz}")
            continue
        if top_y < base_y:
            errs.append(f"platform uid={uid} top_y={top_y} < base_y={base_y}")
        if kind == PLAT_BRIDGE and dt <= 0.0:
            errs.append(f"bridge uid={uid} deck_thick={dt} must be > 0")
        for sx_sign in (-1.0, 1.0):
            for sz_sign in (-1.0, 1.0):
                check_xz(f"platform uid={uid} corner", cx + sx_sign * hx, cz + sz_sign * hz, require_walk=True)
        valid_plats.append(pl)

    # 7. Spawn not buried inside any solid platform
    if spawn_ok:
        for pl in valid_plats:
            kind = pl["kind"]
            if kind == PLAT_JUMPPAD:
                continue
            cx, cz = float(pl["cx"]), float(pl["cz"])
            hx, hz = float(pl["hx"]), float(pl["hz"])
            if abs(sx - cx) < hx + PLAYER_RADIUS and abs(sz - cz) < hz + PLAYER_RADIUS:
                top_y = float(pl["top_y"])
                bot_y = (top_y - float(pl["deck_thick"])) if kind == PLAT_BRIDGE else float(pl["base_y"])
                if sy < top_y - 0.05 and (sy + EYE_HEIGHT) > bot_y + 0.05:
                    errs.append(
                        f"spawn ({sx:.2f}, {sy:.2f}, {sz:.2f}) buried inside platform uid={pl['uid']} "
                        f"(kind={kind}, y=[{bot_y:.2f}, {top_y:.2f}])"
                    )

    # 8. Jump-pad apex reachability & overhead bridge/deck occlusion
    min_margin: Optional[float] = None
    for i, pad in enumerate(valid_plats):
        if pad["kind"] != PLAT_JUMPPAD:
            continue
        uid = str(pad["uid"])
        px, py, pz = float(pad["cx"]), float(pad["top_y"]), float(pad["cz"])
        phx, phz = float(pad["hx"]), float(pad["hz"])
        vy = float(pad["launch_vy"])
        if vy <= 0.0:
            errs.append(f"jump-pad uid={uid} launch_vy={vy} must be > 0")
            continue
        apex = py + (vy * vy) / (2.0 * GRAVITY)

        tgt_info = find_pad_target(i, pad, valid_plats)
        tgt_uid: Optional[str] = None
        margin: Optional[float] = None
        if tgt_info is None:
            errs.append(f"jump-pad uid={uid} has no target tower/platform")
        else:
            _, tgt, hdist = tgt_info
            tgt_uid = str(tgt["uid"])
            tgt_y = float(tgt["top_y"])
            margin = apex - tgt_y
            if min_margin is None or margin < min_margin:
                min_margin = margin
            if margin < min_apex_margin - 1e-6:
                errs.append(
                    f"jump-pad uid={uid} -> uid={tgt_uid}: apex={apex:.2f}m < "
                    f"target.top_y={tgt_y:.2f}m + {min_apex_margin:.2f}m (margin={margin:+.2f}m, vy={vy:.1f})"
                )

        # Horizontal occlusion under any bridge/deck with y_pad < y_deck < apex
        blockers: List[str] = []
        for j, other in enumerate(valid_plats):
            if j == i or other["kind"] == PLAT_JUMPPAD:
                continue
            ox, oz = float(other["cx"]), float(other["cz"])
            ohx, ohz = float(other["hx"]), float(other["hz"])
            if not aabb_overlap_xz(px, pz, phx, phz, ox, oz, ohx, ohz):
                continue
            otop = float(other["top_y"])
            obot = (otop - float(other["deck_thick"])) if other["kind"] == PLAT_BRIDGE else float(other["base_y"])
            # Overhead bridge/deck: slab sits above the pad and starts below the pad's apex.
            if other["kind"] == PLAT_BRIDGE or obot > py + 0.05:
                if otop > py + 0.05 and obot < apex:
                    ov_x = (phx + ohx) - abs(px - ox)
                    ov_z = (phz + ohz) - abs(pz - oz)
                    blockers.append(
                        f"uid={other['uid']}(kind={other['kind']}, y=[{obot:.2f},{otop:.2f}], ov={ov_x:.2f}x{ov_z:.2f}m)"
                    )
            elif otop > py + 0.5:
                # Grounded tower/step: error if pad center is buried inside; warn on rim graze.
                if abs(px - ox) < ohx and abs(pz - oz) < ohz:
                    blockers.append(f"uid={other['uid']}(kind={other['kind']}, buried, y=[{obot:.2f},{otop:.2f}])")
                else:
                    ov_x = (phx + ohx) - abs(px - ox)
                    ov_z = (phz + ohz) - abs(pz - oz)
                    warns.append(
                        f"jump-pad uid={uid} rim overlaps solid uid={other['uid']} (kind={other['kind']}) "
                        f"by {min(ov_x, ov_z):.2f}m"
                    )
        if blockers:
            msg = f"jump-pad uid={uid} (y={py:.2f}, apex={apex:.2f}) occluded under {', '.join(blockers)}"
            occluded_pads.append(msg)
            errs.append(msg)

        pad_reports.append({
            "uid": uid,
            "target_uid": tgt_uid,
            "y": round(py, 2),
            "launch_vy": round(vy, 2),
            "apex": round(apex, 2),
            "margin": round(margin, 2) if margin is not None else None,
            "occluded_by": blockers,
        })

    # 9. Orrery sightline: spawn eye -> (0, 22, -48)
    if spawn_ok:
        p0 = (sx, eye_y, sz)
        p1 = ORRERY_SIGHTLINE_TARGET
        for pl in valid_plats:
            kind = pl["kind"]
            if kind == PLAT_JUMPPAD:
                continue
            cx, cz = float(pl["cx"]), float(pl["cz"])
            hx, hz = float(pl["hx"]), float(pl["hz"])
            top_y = float(pl["top_y"])
            bot_y = (top_y - float(pl["deck_thick"])) if kind == PLAT_BRIDGE else float(pl["base_y"])
            t_hit = segment_hits_aabb(
                p0, p1,
                (cx - hx, bot_y, cz - hz),
                (cx + hx, top_y, cz + hz),
            )
            if t_hit is not None:
                hx_p = p0[0] + (p1[0] - p0[0]) * t_hit
                hy_p = p0[1] + (p1[1] - p0[1]) * t_hit
                hz_p = p0[2] + (p1[2] - p0[2]) * t_hit
                label = "bridge" if kind == PLAT_BRIDGE else f"platform(kind={kind})"
                msg = (
                    f"{label} uid={pl['uid']} blocks spawn->Orrery sightline "
                    f"at t={t_hit:.3f} ({hx_p:.1f}, {hy_p:.2f}, {hz_p:.1f})"
                )
                sightline_hits.append(msg)
                errs.append(msg)

    return {
        "path": str(path),
        "name": path.name,
        "id": d.get("id"),
        "mood": d.get("mood"),
        "ok": len(errs) == 0,
        "platforms": len(raw_plats),
        "pads": len(pad_reports),
        "min_apex_margin": round(min_margin, 2) if min_margin is not None else None,
        "occluded_pads": len(occluded_pads),
        "sightline_hits": len(sightline_hits),
        "errors": errs,
        "warnings": warns,
        "pad_reports": pad_reports,
    }


def default_levels_dir() -> Optional[Path]:
    script_rel = Path(__file__).resolve().parent.parent / "assets" / "levels"
    if script_rel.is_dir():
        return script_rel
    cwd_rel = Path.cwd() / "bow" / "assets" / "levels"
    if cwd_rel.is_dir():
        return cwd_rel
    cwd_direct = Path.cwd() / "assets" / "levels"
    if cwd_direct.is_dir():
        return cwd_direct
    return None


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description="Verify bow level JSON schema, bounds, jump-pad physics, bridge clearance, and Orrery sightline."
    )
    ap.add_argument("extra_maps", nargs="*", type=Path, help="Extra map .json file(s) to verify")
    ap.add_argument("--levels-dir", type=Path, default=None, help="Directory of default level .json files")
    ap.add_argument("--only-cli", action="store_true", help="Check only extra_maps passed on the CLI")
    ap.add_argument("--min-apex-margin", type=float, default=1.0, help="Required jump-pad apex margin in meters (default: 1.0)")
    ap.add_argument("--verbose", "-v", action="store_true", help="Print per-jump-pad apex report")
    ap.add_argument("--json", action="store_true", help="Emit JSON report")
    args = ap.parse_args(argv)

    levels_dir = args.levels_dir.resolve() if args.levels_dir else default_levels_dir()
    targets: List[Path] = []
    seen_paths: Set[Path] = set()

    def add_target(p: Path) -> None:
        rp = p.resolve()
        if rp not in seen_paths:
            seen_paths.add(rp)
            targets.append(rp)

    if not args.only_cli:
        if levels_dir is None or not levels_dir.is_dir():
            print("error: could not locate bow/assets/levels (pass --levels-dir or --only-cli)", file=sys.stderr)
            return 2
        for p in sorted(levels_dir.glob("*.json")):
            if p.name in NON_MAP_FILES:
                continue
            add_target(p)

    for p in args.extra_maps:
        if not p.is_file():
            print(f"error: map file not found: {p}", file=sys.stderr)
            return 2
        add_target(p)

    if not targets:
        print("error: no map files to verify", file=sys.stderr)
        return 2

    lore_ids = load_lore_ids(levels_dir)
    results = [verify_map(p, lore_ids, min_apex_margin=args.min_apex_margin) for p in targets]
    all_ok = all(r["ok"] for r in results)

    if args.json:
        print(json.dumps({"ok": all_ok, "count": len(results), "maps": results}, indent=2))
    else:
        for r in results:
            tag = "PASS" if r["ok"] else "FAIL"
            mm = f"{r['min_apex_margin']:+.2f}m" if r["min_apex_margin"] is not None else "n/a"
            mood_s = str(r["mood"]) if r.get("mood") is not None else "-"
            print(
                f"[{tag}] {r['name']:<24} mood={mood_s} plats={r['platforms']:2d}/{BOW_MAX_PLATFORMS} "
                f"pads={r['pads']} min_margin={mm:>7} occl={r['occluded_pads']} los_hit={r['sightline_hits']}"
            )
            if args.verbose:
                for pr in r["pad_reports"]:
                    ms = f"{pr['margin']:+.2f}m" if pr["margin"] is not None else "n/a"
                    print(
                        f"       pad {pr['uid']} -> {pr['target_uid']}: "
                        f"y={pr['y']:.2f} vy={pr['launch_vy']:.1f} apex={pr['apex']:.2f} margin={ms}"
                    )
            for w in r["warnings"]:
                print(f"  WARN  {w}")
            for e in r["errors"]:
                print(f"  ERROR {e}")
        passed = sum(1 for r in results if r["ok"])
        print(f"Summary: {passed}/{len(results)} maps PASS (g={GRAVITY}, min_apex_margin={args.min_apex_margin:.2f}m)")

    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
