#!/usr/bin/env python3
"""
bow / SUNSTRING — Bidirectional .cjson / .pjson <-> .glb Round-Trip Verifier

Pure Python 3 stdlib. Runs `export_glb.py --validate` on all 8 `.cjson`s and
all 23 `.pjson`s into `/tmp/opencode/glb_rt/`, re-imports all 8 creatures and
4 representative props through `import_glb.py --no-ground`, verifies vertex,
triangle, bone, and clip counts, bounding-box error (< 1e-4 m), skin weight
sums, and finite values, then deletes `/tmp/opencode/glb_rt/`.
"""

from __future__ import annotations

import json
import math
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

TOOLS_DIR = Path(__file__).resolve().parent
BOW_DIR = TOOLS_DIR.parent
ASSETS_DIR = BOW_DIR / "assets"
EXPORT_PY = TOOLS_DIR / "export_glb.py"
IMPORT_PY = TOOLS_DIR / "import_glb.py"
WORK_DIR = Path("/tmp/opencode/glb_rt")

EXPECTED_CJSON = 8
EXPECTED_PJSON = 23
BBOX_TOL = 1e-4
WEIGHT_TOL = 1e-3  # import_glb.py rounds each weight to 4 decimal places (max 4 * 0.5e-4 = 2e-4)

SAMPLE_PROPS = (
    "watcher_statue",
    "lore_monolith",
    "leyline_shrine",
    "fourth_ring",
)


def _run(cmd: list[str]) -> None:
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise AssertionError(
            f"command failed ({res.returncode}): {' '.join(cmd)}\n"
            f"stdout: {res.stdout}\nstderr: {res.stderr}"
        )


def _pos_bounds(positions: list[float]) -> tuple[list[float], list[float]]:
    xs = positions[0::3]
    ys = positions[1::3]
    zs = positions[2::3]
    return [min(xs), min(ys), min(zs)], [max(xs), max(ys), max(zs)]


def _bbox_err(a_pos: list[float], b_pos: list[float]) -> float:
    amin, amax = _pos_bounds(a_pos)
    bmin, bmax = _pos_bounds(b_pos)
    return max(
        max(abs(amin[k] - bmin[k]) for k in range(3)),
        max(abs(amax[k] - bmax[k]) for k in range(3)),
    )


def _check_finite(arr: list[Any], ctx: str) -> None:
    for i, v in enumerate(arr):
        if isinstance(v, bool) or not isinstance(v, (int, float)) or not math.isfinite(float(v)):
            raise AssertionError(f"{ctx}[{i}]: non-finite value {v!r}")


def _check_weights(weights: list[float], ctx: str) -> float:
    max_err = 0.0
    for i in range(0, len(weights), 4):
        w0, w1, w2, w3 = weights[i], weights[i + 1], weights[i + 2], weights[i + 3]
        if w0 < 0.0 or w1 < 0.0 or w2 < 0.0 or w3 < 0.0:
            raise AssertionError(f"{ctx}[v={i // 4}]: negative weight {(w0, w1, w2, w3)}")
        err = abs((w0 + w1 + w2 + w3) - 1.0)
        if err > max_err:
            max_err = err
        if err > WEIGHT_TOL:
            raise AssertionError(f"{ctx}[v={i // 4}]: weight sum err {err:.6f} > {WEIGHT_TOL}")
    return max_err


def main() -> int:
    cjsons = sorted(ASSETS_DIR.rglob("*.cjson"))
    pjsons = sorted(ASSETS_DIR.rglob("*.pjson"))
    if len(cjsons) != EXPECTED_CJSON:
        raise AssertionError(f"expected {EXPECTED_CJSON} .cjson files, found {len(cjsons)}")
    if len(pjsons) != EXPECTED_PJSON:
        raise AssertionError(f"expected {EXPECTED_PJSON} .pjson files, found {len(pjsons)}")

    if WORK_DIR.exists():
        shutil.rmtree(WORK_DIR)
    glb_dir = WORK_DIR / "glb"
    rt_dir = WORK_DIR / "reimport"
    glb_dir.mkdir(parents=True, exist_ok=True)
    rt_dir.mkdir(parents=True, exist_ok=True)

    try:
        # 1. Batch export + strict self-validation of all 8 .cjson (all LODs) + 19 .pjson.
        _run([
            sys.executable, str(EXPORT_PY),
            "--batch", str(ASSETS_DIR),
            "--out-dir", str(glb_dir),
            "--lod", "all",
            "--validate",
            "--quiet",
        ])
        exported = sorted(glb_dir.glob("*.glb"))
        if len(exported) != EXPECTED_CJSON + EXPECTED_PJSON:
            raise AssertionError(f"expected {EXPECTED_CJSON + EXPECTED_PJSON} .glb files, got {len(exported)}")

        # Also smoke-check --lod 0, --blender-coords, and --color-format u8 on ash_wolf.
        wolf_src = next(p for p in cjsons if p.stem == "ash_wolf")
        _run([
            sys.executable, str(EXPORT_PY), str(wolf_src),
            "-o", str(WORK_DIR / "ash_wolf_zup_u8.glb"),
            "--lod", "0", "--blender-coords", "--color-format", "u8",
            "--validate", "--quiet",
        ])

        # 2. Re-import all 8 creatures through import_glb.py and compare.
        max_c_bbox = 0.0
        max_w_err = 0.0
        max_mat_err = 0.0
        max_col_err = 0
        for src_p in cjsons:
            src = json.loads(src_p.read_text(encoding="utf-8"))
            glb_p = glb_dir / f"{src_p.stem}.glb"
            out_p = rt_dir / f"{src_p.stem}.cjson"
            fps = float(src["clips"][0].get("fps", 24.0))
            _run([
                sys.executable, str(IMPORT_PY), str(glb_p),
                "--mode", "creature",
                "--arch", str(src["arch"]),
                "--fps", str(fps),
                "--no-ground",
                "--quiet",
                "-o", str(out_p),
            ])
            dst = json.loads(out_p.read_text(encoding="utf-8"))

            if dst["bone_count"] != src["bone_count"]:
                raise AssertionError(f"{src_p.stem}: bone_count {dst['bone_count']} != {src['bone_count']}")
            if len(dst["clips"]) != len(src["clips"]):
                raise AssertionError(f"{src_p.stem}: clip count {len(dst['clips'])} != {len(src['clips'])}")
            for sc, dc in zip(src["clips"], dst["clips"]):
                if dc["name"] != sc["name"] or dc["frames"] != sc["frames"]:
                    raise AssertionError(
                        f"{src_p.stem}: clip mismatch {dc['name']}:{dc['frames']} vs {sc['name']}:{sc['frames']}"
                    )
                _check_finite(dc["bones"], f"{src_p.stem}.clip[{dc['name']}].bones")
                for a, b in zip(sc["bones"], dc["bones"]):
                    d = abs(float(a) - float(b))
                    if d > max_mat_err:
                        max_mat_err = d

            if len(dst["lods"]) != len(src["lods"]):
                raise AssertionError(f"{src_p.stem}: lod count mismatch")
            for sl, dl in zip(src["lods"], dst["lods"]):
                li = sl["lod"]
                sv, dv = len(sl["positions"]) // 3, len(dl["positions"]) // 3
                st, dt = len(sl["indices"]) // 3, len(dl["indices"]) // 3
                if dv != sv or dt != st:
                    raise AssertionError(f"{src_p.stem} LOD{li}: {dv}v/{dt}t != {sv}v/{st}t")
                _check_finite(dl["positions"], f"{src_p.stem}.L{li}.positions")
                _check_finite(dl["normals"], f"{src_p.stem}.L{li}.normals")
                _check_finite(dl["weights"], f"{src_p.stem}.L{li}.weights")
                _check_finite(dl["ao"], f"{src_p.stem}.L{li}.ao")
                be = _bbox_err(sl["positions"], dl["positions"])
                if be >= BBOX_TOL:
                    raise AssertionError(f"{src_p.stem} LOD{li}: bbox err {be:.6e} >= {BBOX_TOL}")
                max_c_bbox = max(max_c_bbox, be)
                max_w_err = max(max_w_err, _check_weights(dl["weights"], f"{src_p.stem}.L{li}.weights"))
                sc_col, dc_col = sl["colors"], dl["colors"]
                for i in range(0, len(sc_col), 4):
                    for k in range(3):  # RGB (alpha is roughness, stored in _ROUGHNESS)
                        ce = abs(int(sc_col[i + k]) - int(dc_col[i + k]))
                        if ce > max_col_err:
                            max_col_err = ce

        # 3. Re-import 4 props through import_glb.py and compare.
        pjson_by_stem = {p.stem: p for p in pjsons}
        max_p_bbox = 0.0
        for stem in SAMPLE_PROPS:
            src_p = pjson_by_stem[stem]
            src = json.loads(src_p.read_text(encoding="utf-8"))
            glb_p = glb_dir / f"{stem}.glb"
            out_p = rt_dir / f"{stem}.pjson"
            _run([
                sys.executable, str(IMPORT_PY), str(glb_p),
                "--mode", "prop",
                "--no-ground",
                "--quiet",
                "-o", str(out_p),
            ])
            dst = json.loads(out_p.read_text(encoding="utf-8"))
            sv, dv = len(src["positions"]) // 3, len(dst["positions"]) // 3
            st, dt = len(src["indices"]) // 3, len(dst["indices"]) // 3
            if dv != sv or dt != st:
                raise AssertionError(f"{stem}: {dv}v/{dt}t != {sv}v/{st}t")
            _check_finite(dst["positions"], f"{stem}.positions")
            _check_finite(dst["normals"], f"{stem}.normals")
            _check_finite(dst["uvs"], f"{stem}.uvs")
            _check_finite(dst["ao"], f"{stem}.ao")
            be = _bbox_err(src["positions"], dst["positions"])
            if be >= BBOX_TOL:
                raise AssertionError(f"{stem}: bbox err {be:.6e} >= {BBOX_TOL}")
            max_p_bbox = max(max_p_bbox, be)

        print(
            f"PASS: exported+validated {len(cjsons)} .cjson + {len(pjsons)} .pjson = {len(exported)} .glb "
            f"(+ zup/u8 smoke); re-imported {len(cjsons)} creatures (all 3 LODs, 4 clips) + {len(SAMPLE_PROPS)} props | "
            f"max_bbox_err: creature={max_c_bbox:.2e}m prop={max_p_bbox:.2e}m | "
            f"max_weight_sum_err={max_w_err:.2e} | max_skin_mat_err={max_mat_err:.2e} | max_rgb_err={max_col_err}"
        )
        return 0
    finally:
        if WORK_DIR.exists():
            shutil.rmtree(WORK_DIR)


if __name__ == "__main__":
    sys.exit(main())