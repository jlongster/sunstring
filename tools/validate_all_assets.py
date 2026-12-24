#!/usr/bin/env python3
"""
bow — Full Asset Validator (`bow/tools/validate_all_assets.py`)

Pure Python 3 stdlib (zero third-party dependencies). Validates every single
asset under `bow/assets/`:
  - `.cjson`  : schema, unique arch 0..7, bone_count 1..28, finite numbers,
                skin weights in [0,1] summing to 1.0, valid joints/indices,
                0 degenerate triangles, 0 blue-crystal vertices.
  - `.pjson`  : schema, finite numbers, valid indices, 0 degenerate triangles,
                CCW winding vs vertex normals + positive signed volume,
                base y == 0, bounds consistency, 0 blue-crystal vertices.
  - `.glb`    : glTF 2.0 binary magic/version/length/4B-aligned chunks, valid
                JSON chunk & BIN buffer bounds + `import_glb.py` smoke test on
                2 props + 1 creature written to a temporary directory.
  - `creatures.bcr` : BCR1 header, version 1, arch_count == 8, 8/8 present == 1,
                16 B-aligned sections within file bounds, valid LOD/clip slices,
                finite FP16 vertex positions, weights sum == 255, 0 blue verts.
  - `.prefab.json` : schema, finite numbers, valid prop/platform entries.
  - Levels (`valley.json`, `eclipse_caldera.json`, `dawn_citadel.json`):
                schema, finite numbers, bounds/spawn/anchors, 4 shrines,
                10 relics, shrine_nodes, platforms, spawn_zones, lore_id refs.
  - `waves.json`, `lore.json`, `sunstring_trailer.json` : schema & invariants.
  - `.blend`  : non-empty & valid Blender/gzip/zstd header.
  - Unaccounted files check so no stray/unknown asset slips through.

Usage:
    python3 bow/tools/validate_all_assets.py
    python3 bow/tools/validate_all_assets.py --json
    python3 bow/tools/validate_all_assets.py --skip-smoke
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

# Constants matching creature_pack.h / horde_abi.h / game_abi.h / import_glb.py
BCR_MAGIC = 0x31524342  # "BCR1"
BCR_VERSION = 1
BCR_ARCH_COUNT = 8
BCR_MAX_BONES = 28
BCR_LOD_COUNT = 3
BCR_CLIP_COUNT = 4
BCR_HEADER_FMT = "<16I"
BCR_ARCH_META_FMT = "<4I 4f 4f 4f 4f 12I 3If 3If 3If 3If"
BCR_VERT_FMT = "<4e2h4B4B4B4BI"
BCR_BONE_MAT_BYTES = 24

GLB_MAGIC = 0x46546C67       # "glTF"
GLB_VERSION = 2
GLB_CHUNK_JSON = 0x4E4F534A  # "JSON"
GLB_CHUNK_BIN = 0x004E4942   # "BIN\0"

HORDE_MAX_CAP = 131072
HORDE_WORLD_HALF = 128.0
BOW_MOOD_COUNT = 5
BOW_MAX_SHRINES = 4
BOW_MAX_RELICS = 10
BOW_MAX_PLATFORMS = 48

EXPECTED_CLIPS = ("idle", "run", "attack", "hit")
VALID_PROP_KINDS = {"pine", "autumn", "boulder", "arch", "stone", "target"}
VALID_PLAT_KINDS = {"tower", "step", "bridge", "jumppad"}
VALID_FORMATIONS = {
    "Line", "Wedge", "Pincer", "Phalanx", "Surround", "Cavalry Flank",
    "line", "wedge", "pincer", "phalanx", "surround", "cavalry_flank",
}
REQUIRED_LEVELS = ("valley.json", "eclipse_caldera.json", "dawn_citadel.json", "autumn_sanctuary.json", "storm_spires.json")

CJSON_KEYS = {
    "version", "name", "arch", "bone_count", "bone_names", "head_bone",
    "head_local", "head_radius", "bounds_min", "bounds_max", "radius",
    "height", "clips", "lods",
}
CJSON_LOD_KEYS = {
    "lod", "positions", "normals", "ao", "colors",
    "joints", "weights", "meta", "indices",
}
PJSON_KEYS = {
    "version", "name", "bounds_min", "bounds_max", "positions",
    "normals", "uvs", "ao", "colors", "meta", "indices",
}


def is_num(v: Any) -> bool:
    return not isinstance(v, bool) and isinstance(v, (int, float))


def is_finite_num(v: Any) -> bool:
    return is_num(v) and math.isfinite(float(v))


def check_all_finite(obj: Any, ctx: str, errs: list[str], limit: int = 8) -> int:
    bad = 0
    stack: list[tuple[Any, str]] = [(obj, ctx)]
    while stack:
        cur, path = stack.pop()
        if isinstance(cur, float):
            if not math.isfinite(cur):
                bad += 1
                if len(errs) < limit:
                    errs.append(f"{path}: non-finite float {cur!r}")
        elif isinstance(cur, dict):
            for k, v in cur.items():
                stack.append((v, f"{path}.{k}"))
        elif isinstance(cur, list):
            for i, v in enumerate(cur):
                if isinstance(v, (dict, list)):
                    stack.append((v, f"{path}[{i}]"))
                elif isinstance(v, float) and not math.isfinite(v):
                    bad += 1
                    if len(errs) < limit:
                        errs.append(f"{path}[{i}]: non-finite float {v!r}")
    return bad


def is_blue_crystal_rgb(r: float, g: float, b: float) -> bool:
    """Matches prop_loader.m's guard plus a tighter blue/cyan-dominant check."""
    if b > 110.0 and b > r * 1.35 and b > g * 1.10:
        return True
    if b > 80.0 and (b - max(r, g)) > 20.0:
        return True
    return False


def load_json_strict(path: Path) -> Any:
    def _reject_const(tok: str) -> Any:
        raise ValueError(f"non-finite JSON constant {tok!r}")
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh, parse_constant=_reject_const)


def validate_cjson(path: Path, seen_arches: dict[int, str]) -> tuple[list[str], dict[str, int]]:
    errs: list[str] = []
    stats = {"verts": 0, "tris": 0, "degen": 0, "blue": 0, "bad_w": 0}
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"], stats

    if not isinstance(d, dict):
        return ["root must be object"], stats
    missing = sorted(CJSON_KEYS - set(d.keys()))
    if missing:
        errs.append(f"missing keys: {missing}")
        return errs, stats

    if d["version"] != 1:
        errs.append(f"version={d['version']!r} != 1")
    arch = d["arch"]
    if isinstance(arch, bool) or not isinstance(arch, int) or not (0 <= arch < BCR_ARCH_COUNT):
        errs.append(f"invalid arch={arch!r}")
    elif arch in seen_arches:
        errs.append(f"duplicate arch={arch} (also {seen_arches[arch]})")
    else:
        seen_arches[arch] = path.name

    bc = d["bone_count"]
    if isinstance(bc, bool) or not isinstance(bc, int) or not (1 <= bc <= BCR_MAX_BONES):
        errs.append(f"invalid bone_count={bc!r}")
        return errs, stats
    if not isinstance(d["bone_names"], list) or len(d["bone_names"]) != bc:
        errs.append(f"bone_names len != bone_count ({bc})")
    hb = d["head_bone"]
    if isinstance(hb, bool) or not isinstance(hb, int) or not (0 <= hb < bc):
        errs.append(f"head_bone={hb!r} out of [0, {bc})")

    for k in ("head_local", "bounds_min", "bounds_max"):
        v = d[k]
        if not isinstance(v, list) or len(v) != 3 or not all(is_finite_num(x) for x in v):
            errs.append(f"{k} must be 3 finite numbers")
    for k in ("head_radius", "radius", "height"):
        if not is_finite_num(d[k]) or float(d[k]) <= 0.0:
            errs.append(f"{k}={d[k]!r} must be > 0")

    clips = d["clips"]
    if not isinstance(clips, list) or len(clips) != BCR_CLIP_COUNT:
        errs.append(f"expected {BCR_CLIP_COUNT} clips, got {len(clips) if isinstance(clips, list) else type(clips).__name__}")
    else:
        for ci, cl in enumerate(clips):
            if not isinstance(cl, dict):
                errs.append(f"clip[{ci}] not object")
                continue
            if cl.get("name") != EXPECTED_CLIPS[ci]:
                errs.append(f"clip[{ci}].name={cl.get('name')!r} != {EXPECTED_CLIPS[ci]!r}")
            fr = cl.get("frames")
            fps = cl.get("fps")
            if isinstance(fr, bool) or not isinstance(fr, int) or fr <= 0:
                errs.append(f"clip[{ci}].frames invalid: {fr!r}")
                continue
            if not is_finite_num(fps) or float(fps) <= 0.0:
                errs.append(f"clip[{ci}].fps invalid: {fps!r}")
            bones = cl.get("bones")
            exp_len = fr * bc * 12
            if not isinstance(bones, list) or len(bones) != exp_len:
                errs.append(f"clip[{ci}].bones len={len(bones) if isinstance(bones, list) else 'bad'} != {exp_len}")
            elif not all(is_finite_num(x) for x in bones):
                errs.append(f"clip[{ci}].bones contains non-finite value")

    lods = d["lods"]
    if not isinstance(lods, list) or len(lods) != BCR_LOD_COUNT:
        errs.append(f"expected {BCR_LOD_COUNT} lods")
        return errs, stats

    for li, ld in enumerate(lods):
        if not isinstance(ld, dict):
            errs.append(f"lod[{li}] not object")
            continue
        lm = sorted(CJSON_LOD_KEYS - set(ld.keys()))
        if lm:
            errs.append(f"lod[{li}] missing keys: {lm}")
            continue
        pos = ld["positions"]
        nrm = ld["normals"]
        ao = ld["ao"]
        col = ld["colors"]
        jnt = ld["joints"]
        wts = ld["weights"]
        meta = ld["meta"]
        idx = ld["indices"]
        if not isinstance(pos, list) or len(pos) == 0 or len(pos) % 3 != 0:
            errs.append(f"lod[{li}].positions invalid length")
            continue
        nv = len(pos) // 3
        if nv > 65535:
            errs.append(f"lod[{li}] nv={nv} > 65535")
        if (len(nrm) != nv * 3 or len(ao) != nv or len(col) != nv * 4 or
                len(jnt) != nv * 4 or len(wts) != nv * 4 or len(meta) != nv * 4):
            errs.append(f"lod[{li}] attribute length mismatch for nv={nv}")
            continue
        if not isinstance(idx, list) or len(idx) == 0 or len(idx) % 3 != 0:
            errs.append(f"lod[{li}].indices invalid length")
            continue

        if not (all(is_finite_num(x) for x in pos) and
                all(is_finite_num(x) for x in nrm) and
                all(is_finite_num(x) for x in ao) and
                all(is_finite_num(x) for x in wts)):
            errs.append(f"lod[{li}] contains non-finite vertex float")
            continue

        bad_j = 0
        bad_c = 0
        for i in range(nv):
            i4 = i * 4
            r, g, b, a = col[i4], col[i4 + 1], col[i4 + 2], col[i4 + 3]
            if not (0 <= r <= 255 and 0 <= g <= 255 and 0 <= b <= 255 and 0 <= a <= 255):
                bad_c += 1
            elif is_blue_crystal_rgb(r, g, b):
                stats["blue"] += 1
            w0, w1, w2, w3 = wts[i4], wts[i4 + 1], wts[i4 + 2], wts[i4 + 3]
            if w0 < -1e-5 or w1 < -1e-5 or w2 < -1e-5 or w3 < -1e-5 or abs((w0 + w1 + w2 + w3) - 1.0) > 1e-2:
                stats["bad_w"] += 1
            for k in range(4):
                jv = jnt[i4 + k]
                if isinstance(jv, bool) or not isinstance(jv, int) or not (0 <= jv < bc):
                    bad_j += 1
        if bad_c:
            errs.append(f"lod[{li}] {bad_c} out-of-range RGBA8 colors")
        if bad_j:
            errs.append(f"lod[{li}] {bad_j} out-of-range joint indices")

        bad_idx = 0
        for t in range(0, len(idx), 3):
            i0, i1, i2 = idx[t], idx[t + 1], idx[t + 2]
            if not (0 <= i0 < nv and 0 <= i1 < nv and 0 <= i2 < nv):
                bad_idx += 1
                continue
            if i0 == i1 or i1 == i2 or i2 == i0:
                stats["degen"] += 1
                continue
            ax = pos[3 * i1] - pos[3 * i0]
            ay = pos[3 * i1 + 1] - pos[3 * i0 + 1]
            az = pos[3 * i1 + 2] - pos[3 * i0 + 2]
            bx = pos[3 * i2] - pos[3 * i0]
            by = pos[3 * i2 + 1] - pos[3 * i0 + 1]
            bz = pos[3 * i2 + 2] - pos[3 * i0 + 2]
            cx = ay * bz - az * by
            cy = az * bx - ax * bz
            cz = ax * by - ay * bx
            if cx * cx + cy * cy + cz * cz < 1e-14:
                stats["degen"] += 1
        if bad_idx:
            errs.append(f"lod[{li}] {bad_idx} out-of-range triangle indices")

        stats["verts"] += nv
        stats["tris"] += len(idx) // 3

    if stats["bad_w"]:
        errs.append(f"{stats['bad_w']} verts with weights not summing to 1.0")
    if stats["degen"]:
        errs.append(f"{stats['degen']} degenerate triangles")
    if stats["blue"]:
        errs.append(f"{stats['blue']} blue-crystal vertices")
    return errs, stats


def validate_pjson(path: Path) -> tuple[list[str], dict[str, Any]]:
    errs: list[str] = []
    stats: dict[str, Any] = {"verts": 0, "tris": 0, "degen": 0, "blue": 0, "cw": 0, "min_y": 0.0}
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"], stats

    if not isinstance(d, dict):
        return ["root must be object"], stats
    missing = sorted(PJSON_KEYS - set(d.keys()))
    if missing:
        return [f"missing keys: {missing}"], stats
    if d["version"] != 1:
        errs.append(f"version={d['version']!r} != 1")

    pos = d["positions"]
    nrm = d["normals"]
    uvs = d["uvs"]
    ao = d["ao"]
    col = d["colors"]
    meta = d["meta"]
    idx = d["indices"]
    if not isinstance(pos, list) or len(pos) == 0 or len(pos) % 3 != 0:
        return ["positions invalid length"], stats
    nv = len(pos) // 3
    if (len(nrm) != nv * 3 or len(uvs) != nv * 2 or len(ao) != nv or
            len(col) != nv * 4 or len(meta) != nv * 4):
        return [f"attribute length mismatch for nv={nv}"], stats
    if not isinstance(idx, list) or len(idx) == 0 or len(idx) % 3 != 0:
        return ["indices invalid length"], stats

    if not (all(is_finite_num(x) for x in pos) and
            all(is_finite_num(x) for x in nrm) and
            all(is_finite_num(x) for x in uvs) and
            all(is_finite_num(x) for x in ao)):
        return ["contains non-finite vertex float"], stats

    bmin, bmax = d["bounds_min"], d["bounds_max"]
    if (not isinstance(bmin, list) or len(bmin) != 3 or not all(is_finite_num(x) for x in bmin) or
            not isinstance(bmax, list) or len(bmax) != 3 or not all(is_finite_num(x) for x in bmax)):
        errs.append("bounds_min/bounds_max must be 3 finite numbers")
    else:
        for axis in range(3):
            vals = pos[axis::3]
            if abs(min(vals) - bmin[axis]) > 0.02 or abs(max(vals) - bmax[axis]) > 0.02:
                errs.append(f"bounds axis {axis} mismatch vs positions")

    min_y = min(pos[1::3])
    stats["min_y"] = min_y
    if abs(min_y) > 1e-3:
        errs.append(f"base min_y={min_y:.5f} != 0.0")

    bad_c = 0
    for i in range(nv):
        i4 = i * 4
        r, g, b, a = col[i4], col[i4 + 1], col[i4 + 2], col[i4 + 3]
        if not (0 <= r <= 255 and 0 <= g <= 255 and 0 <= b <= 255 and 0 <= a <= 255):
            bad_c += 1
        elif is_blue_crystal_rgb(r, g, b):
            stats["blue"] += 1
    if bad_c:
        errs.append(f"{bad_c} out-of-range RGBA8 colors")

    bad_idx = 0
    svol = 0.0
    for t in range(0, len(idx), 3):
        i0, i1, i2 = idx[t], idx[t + 1], idx[t + 2]
        if not (0 <= i0 < nv and 0 <= i1 < nv and 0 <= i2 < nv):
            bad_idx += 1
            continue
        if i0 == i1 or i1 == i2 or i2 == i0:
            stats["degen"] += 1
            continue
        p0x, p0y, p0z = pos[3 * i0], pos[3 * i0 + 1], pos[3 * i0 + 2]
        p1x, p1y, p1z = pos[3 * i1], pos[3 * i1 + 1], pos[3 * i1 + 2]
        p2x, p2y, p2z = pos[3 * i2], pos[3 * i2 + 1], pos[3 * i2 + 2]
        ax, ay, az = p1x - p0x, p1y - p0y, p1z - p0z
        bx, by, bz = p2x - p0x, p2y - p0y, p2z - p0z
        cx, cy, cz = ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx
        if cx * cx + cy * cy + cz * cz < 1e-14:
            stats["degen"] += 1
            continue
        nx = nrm[3 * i0] + nrm[3 * i1] + nrm[3 * i2]
        ny = nrm[3 * i0 + 1] + nrm[3 * i1 + 1] + nrm[3 * i2 + 1]
        nz = nrm[3 * i0 + 2] + nrm[3 * i1 + 2] + nrm[3 * i2 + 2]
        if cx * nx + cy * ny + cz * nz < 0.0:
            stats["cw"] += 1
        svol += (p0x * (p1y * p2z - p1z * p2y) +
                 p0y * (p1z * p2x - p1x * p2z) +
                 p0z * (p1x * p2y - p1y * p2x)) / 6.0

    stats["verts"] = nv
    stats["tris"] = len(idx) // 3
    if bad_idx:
        errs.append(f"{bad_idx} out-of-range triangle indices")
    if stats["degen"]:
        errs.append(f"{stats['degen']} degenerate triangles")
    if stats["cw"]:
        errs.append(f"{stats['cw']}/{stats['tris']} triangles wound CW vs vertex normals")
    if svol <= 0.0:
        errs.append(f"non-positive signed volume {svol:.4f}")
    if stats["blue"]:
        errs.append(f"{stats['blue']} blue-crystal vertices")
    return errs, stats


def validate_glb(path: Path) -> list[str]:
    errs: list[str] = []
    raw = path.read_bytes()
    if len(raw) < 20:
        return [f"file too small ({len(raw)} B)"]
    magic, ver, total_len = struct.unpack_from("<III", raw, 0)
    if magic != GLB_MAGIC:
        return [f"bad magic 0x{magic:08X} != 0x{GLB_MAGIC:08X}"]
    if ver != GLB_VERSION:
        errs.append(f"version={ver} != 2")
    if total_len != len(raw):
        errs.append(f"header length={total_len} != file size={len(raw)}")
        return errs

    off = 12
    chunk_idx = 0
    gltf: dict[str, Any] | None = None
    bin_len = 0
    while off < total_len:
        if off + 8 > total_len:
            errs.append(f"truncated chunk header at {off}")
            break
        clen, ctype = struct.unpack_from("<II", raw, off)
        off += 8
        if clen % 4 != 0:
            errs.append(f"chunk[{chunk_idx}] length {clen} not 4-byte aligned")
        if off + clen > total_len:
            errs.append(f"chunk[{chunk_idx}] overruns file ({off + clen} > {total_len})")
            break
        payload = raw[off:off + clen]
        off += clen
        if chunk_idx == 0:
            if ctype != GLB_CHUNK_JSON:
                errs.append(f"chunk[0] type 0x{ctype:08X} != JSON")
            else:
                try:
                    parsed = json.loads(payload.decode("utf-8"))
                    if not isinstance(parsed, dict):
                        errs.append("JSON chunk root is not an object")
                    else:
                        gltf = parsed
                except Exception as exc:
                    errs.append(f"JSON chunk decode: {exc}")
        elif ctype == GLB_CHUNK_BIN:
            if chunk_idx != 1:
                errs.append(f"BIN chunk at unexpected index {chunk_idx}")
            bin_len = clen
        chunk_idx += 1

    if gltf is not None:
        asset = gltf.get("asset")
        if not isinstance(asset, dict) or asset.get("version") != "2.0":
            errs.append(f"asset.version={asset.get('version') if isinstance(asset, dict) else None!r} != '2.0'")
        meshes = gltf.get("meshes")
        if not isinstance(meshes, list) or len(meshes) == 0:
            errs.append("no meshes in glTF")
        bufs = gltf.get("buffers", [])
        if isinstance(bufs, list) and bufs:
            b0 = bufs[0]
            if isinstance(b0, dict) and "uri" not in b0:
                bl = b0.get("byteLength", 0)
                if not isinstance(bl, int) or bl > bin_len:
                    errs.append(f"buffer[0].byteLength={bl} > BIN chunk {bin_len}")
    return errs


def validate_bcr(path: Path) -> tuple[list[str], dict[str, int]]:
    errs: list[str] = []
    info = {"arch_count": 0, "present": 0, "verts": 0, "indices": 0, "bone_mats": 0, "blue": 0}
    if not path.is_file():
        return ["missing creatures.bcr"], info
    raw = path.read_bytes()
    hdr_sz = struct.calcsize(BCR_HEADER_FMT)
    meta_sz = struct.calcsize(BCR_ARCH_META_FMT)
    vert_sz = struct.calcsize(BCR_VERT_FMT)
    if len(raw) < hdr_sz:
        return [f"file too small ({len(raw)} B)"], info

    hdr = struct.unpack_from(BCR_HEADER_FMT, raw, 0)
    magic, ver, arch_cnt, tot_v, tot_i, tot_bm, v_off, i_off, b_off, _flags = hdr[:10]
    info.update(arch_count=arch_cnt, verts=tot_v, indices=tot_i, bone_mats=tot_bm)
    if magic != BCR_MAGIC:
        return [f"bad magic 0x{magic:08X} != BCR1"], info
    if ver != BCR_VERSION:
        errs.append(f"version={ver} != 1")
    if arch_cnt != BCR_ARCH_COUNT:
        errs.append(f"arch_count={arch_cnt} != {BCR_ARCH_COUNT}")
    if len(raw) < hdr_sz + arch_cnt * meta_sz:
        errs.append("truncated arch meta table")
        return errs, info

    for name, off, size in (
        ("verts", v_off, tot_v * vert_sz),
        ("indices", i_off, tot_i * 2),
        ("bones", b_off, tot_bm * BCR_BONE_MAT_BYTES),
    ):
        if off % 16 != 0:
            errs.append(f"{name}_offset={off} not 16B-aligned")
        if off + size > len(raw):
            errs.append(f"{name} section overruns file ({off + size} > {len(raw)})")
    if errs:
        return errs, info

    present_cnt = 0
    for a in range(arch_cnt):
        m = struct.unpack_from(BCR_ARCH_META_FMT, raw, hdr_sz + a * meta_sz)
        present, bc, hb = m[0], m[1], m[2]
        if present != 1:
            errs.append(f"arch[{a}] present={present} != 1")
            continue
        present_cnt += 1
        if not (1 <= bc <= BCR_MAX_BONES):
            errs.append(f"arch[{a}] bone_count={bc} out of [1, {BCR_MAX_BONES}]")
        if hb >= bc:
            errs.append(f"arch[{a}] head_bone={hb} >= bone_count={bc}")
        floats = m[4:20]
        if not all(math.isfinite(x) for x in floats):
            errs.append(f"arch[{a}] non-finite bounds/head/radius")
        for li in range(BCR_LOD_COUNT):
            ioff, icnt, bv, vcnt = m[20 + li * 4: 24 + li * 4]
            if icnt == 0 or icnt % 3 != 0 or ioff + icnt > tot_i:
                errs.append(f"arch[{a}].lod[{li}] invalid index slice ({ioff}, {icnt})")
            if vcnt == 0 or bv + vcnt > tot_v:
                errs.append(f"arch[{a}].lod[{li}] invalid vert slice ({bv}, {vcnt})")
        for ci in range(BCR_CLIP_COUNT):
            fm, fc, _loop, fps = m[32 + ci * 4: 36 + ci * 4]
            if fc == 0 or fm + fc * bc > tot_bm or not math.isfinite(fps) or fps <= 0.0:
                errs.append(f"arch[{a}].clip[{ci}] invalid ({fm}, {fc}, fps={fps})")
    info["present"] = present_cnt

    # Validate every SkinnedVert32C (finite FP16 pos/ao, weight sum == 255, 0 blue)
    bad_fp = 0
    bad_w = 0
    for vi in range(tot_v):
        v = struct.unpack_from(BCR_VERT_FMT, raw, v_off + vi * vert_sz)
        if not (math.isfinite(v[0]) and math.isfinite(v[1]) and math.isfinite(v[2]) and math.isfinite(v[3])):
            bad_fp += 1
        if is_blue_crystal_rgb(v[6], v[7], v[8]):
            info["blue"] += 1
        if v[14] + v[15] + v[16] + v[17] != 255:
            bad_w += 1
    if bad_fp:
        errs.append(f"{bad_fp} verts with non-finite FP16 pos/ao")
    if bad_w:
        errs.append(f"{bad_w} verts with packed weights != 255")
    if info["blue"]:
        errs.append(f"{info['blue']} blue-crystal packed vertices")
    return errs, info


def validate_prefab(path: Path) -> list[str]:
    errs: list[str] = []
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"]
    if not isinstance(d, dict):
        return ["root must be object"]
    check_all_finite(d, path.name, errs)
    if d.get("schema") != 1:
        errs.append(f"schema={d.get('schema')!r} != 1")
    for k in ("id", "name", "category"):
        if not isinstance(d.get(k), str) or not d[k].strip():
            errs.append(f"missing/empty {k}")
    props = d.get("props")
    plats = d.get("platforms")
    if not isinstance(props, list) or not isinstance(plats, list):
        errs.append("props and platforms must be lists")
        return errs
    if len(props) + len(plats) == 0:
        errs.append("prefab has 0 props and 0 platforms")
    for i, p in enumerate(props):
        if not isinstance(p, dict) or p.get("kind") not in VALID_PROP_KINDS:
            errs.append(f"props[{i}].kind invalid: {p.get('kind') if isinstance(p, dict) else p!r}")
        elif not is_finite_num(p.get("scale")) or float(p["scale"]) <= 0.0:
            errs.append(f"props[{i}].scale invalid")
    for i, pl in enumerate(plats):
        if not isinstance(pl, dict) or pl.get("kind") not in VALID_PLAT_KINDS:
            errs.append(f"platforms[{i}].kind invalid: {pl.get('kind') if isinstance(pl, dict) else pl!r}")
        elif not (is_finite_num(pl.get("hx")) and float(pl["hx"]) > 0.0 and
                  is_finite_num(pl.get("hz")) and float(pl["hz"]) > 0.0):
            errs.append(f"platforms[{i}] hx/hz must be > 0")
    return errs


def validate_lore(path: Path) -> tuple[list[str], set[int]]:
    errs: list[str] = []
    ids: set[int] = set()
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"], ids
    if not isinstance(d, dict) or d.get("schema") != 1:
        return ["invalid root or schema != 1"], ids
    req = ("title", "chapters", "shrines", "monoliths", "secrets", "bosses", "prompts", "dawn", "endings")
    for k in req:
        sec = d.get(k)
        if not isinstance(sec, dict) or len(sec) == 0:
            errs.append(f"missing/empty section {k!r}")
            continue
        if k in ("chapters", "shrines", "monoliths", "secrets", "bosses", "prompts", "dawn"):
            for sk in sec.keys():
                if str(sk).isdigit():
                    ids.add(int(sk))
    return errs, ids


def validate_level(path: Path, lore_ids: set[int]) -> list[str]:
    errs: list[str] = []
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"]
    if not isinstance(d, dict) or d.get("schema") != 1:
        return ["invalid root or schema != 1"]
    check_all_finite(d, path.name, errs)
    for k in ("id", "name", "seed", "bounds", "spawn", "anchors", "zones", "shrines", "shrine_nodes", "relics", "spawn_zones"):
        if k not in d:
            errs.append(f"missing key {k!r}")
    if "mood" in d:
        m = d["mood"]
        if isinstance(m, bool) or not isinstance(m, int) or not (0 <= m < BOW_MOOD_COUNT):
            errs.append(f"invalid mood={m!r}")

    shrines = d.get("shrines", [])
    if not isinstance(shrines, list) or len(shrines) != BOW_MAX_SHRINES:
        errs.append(f"expected {BOW_MAX_SHRINES} shrines, got {len(shrines) if isinstance(shrines, list) else 'bad'}")
    shrine_ids = {s.get("id") for s in shrines if isinstance(s, dict)}
    for s in shrines if isinstance(shrines, list) else []:
        if isinstance(s, dict) and lore_ids and s.get("lore_id") not in lore_ids:
            errs.append(f"shrine {s.get('id')} unknown lore_id={s.get('lore_id')!r}")

    for i, nd in enumerate(d.get("shrine_nodes", [])):
        if not isinstance(nd, dict) or nd.get("shrine_id") not in shrine_ids:
            errs.append(f"shrine_nodes[{i}] invalid shrine_id")

    relics = d.get("relics", [])
    if not isinstance(relics, list) or len(relics) != BOW_MAX_RELICS:
        errs.append(f"expected {BOW_MAX_RELICS} relics, got {len(relics) if isinstance(relics, list) else 'bad'}")
    for r in relics if isinstance(relics, list) else []:
        if isinstance(r, dict) and lore_ids and r.get("lore_id") not in lore_ids:
            errs.append(f"relic {r.get('id')} unknown lore_id={r.get('lore_id')!r}")

    if "platforms" in d:
        plats = d["platforms"]
        if not isinstance(plats, list) or len(plats) > BOW_MAX_PLATFORMS:
            errs.append(f"platforms count invalid (max {BOW_MAX_PLATFORMS})")
        else:
            for i, pl in enumerate(plats):
                if not isinstance(pl, dict) or pl.get("kind") not in (0, 1, 2, 3):
                    errs.append(f"platforms[{i}].kind invalid")

    for i, sz in enumerate(d.get("spawn_zones", [])):
        if not isinstance(sz, dict):
            errs.append(f"spawn_zones[{i}] not object")
            continue
        if sz.get("faction") not in (0, 1):
            errs.append(f"spawn_zones[{i}].faction invalid: {sz.get('faction')!r}")
        for a in sz.get("archetypes", []):
            if isinstance(a, bool) or not isinstance(a, int) or not (0 <= a < BCR_ARCH_COUNT):
                errs.append(f"spawn_zones[{i}] invalid archetype {a!r}")
    return errs


def validate_waves(path: Path) -> list[str]:
    errs: list[str] = []
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"]
    if not isinstance(d, dict) or d.get("schema") != 1:
        return ["invalid root or schema != 1"]
    check_all_finite(d, path.name, errs)
    presets = d.get("presets")
    if not isinstance(presets, list) or not (1 <= len(presets) <= 16):
        return ["presets must be list of 1..16 items"]
    for i, p in enumerate(presets):
        if not isinstance(p, dict):
            errs.append(f"presets[{i}] not object")
            continue
        if not isinstance(p.get("name"), str) or not p["name"].strip():
            errs.append(f"presets[{i}].name empty")
        rc, dc = p.get("rift_count"), p.get("dawn_count")
        if not (isinstance(rc, int) and 0 <= rc <= HORDE_MAX_CAP and
                isinstance(dc, int) and 0 <= dc <= HORDE_MAX_CAP):
            errs.append(f"presets[{i}] invalid rift/dawn count ({rc}, {dc})")
        if p.get("formation") not in VALID_FORMATIONS:
            errs.append(f"presets[{i}].formation invalid: {p.get('formation')!r}")
        if not (isinstance(p.get("mood"), int) and 0 <= p["mood"] < BOW_MOOD_COUNT):
            errs.append(f"presets[{i}].mood invalid: {p.get('mood')!r}")
        cx, cz = p.get("center_x", 0), p.get("center_z", 0)
        if abs(float(cx)) > HORDE_WORLD_HALF or abs(float(cz)) > HORDE_WORLD_HALF:
            errs.append(f"presets[{i}] center ({cx}, {cz}) outside [-128, 128]")
        ap = p.get("arch_pct")
        if not isinstance(ap, list) or len(ap) != BCR_ARCH_COUNT:
            errs.append(f"presets[{i}].arch_pct must have 8 entries")
        else:
            rift_sum = ap[0] + ap[1] + ap[2] + ap[3] + ap[4] + ap[7]
            dawn_sum = ap[5] + ap[6]
            if rc and abs(rift_sum - 100.0) > 0.5:
                errs.append(f"presets[{i}] rift arch_pct sum={rift_sum:.2f} != 100")
            if dc and abs(dawn_sum - 100.0) > 0.5:
                errs.append(f"presets[{i}] dawn arch_pct sum={dawn_sum:.2f} != 100")
    return errs


def validate_trailer(path: Path) -> list[str]:
    errs: list[str] = []
    try:
        d = load_json_strict(path)
    except Exception as exc:
        return [f"json parse: {exc}"]
    if not isinstance(d, dict) or d.get("schema") != 1:
        return ["invalid root or schema != 1"]
    check_all_finite(d, path.name, errs)
    tot = d.get("total_duration")
    if not is_finite_num(tot) or float(tot) <= 0.0:
        errs.append(f"invalid total_duration={tot!r}")
        return errs
    acts = d.get("acts")
    shots = d.get("shots")
    if not isinstance(acts, list) or not acts:
        errs.append("acts must be non-empty list")
        return errs
    if not isinstance(shots, list) or not shots:
        errs.append("shots must be non-empty list")
        return errs
    act_ids = {a.get("id") for a in acts if isinstance(a, dict)}
    for i, sh in enumerate(shots):
        if not isinstance(sh, dict):
            errs.append(f"shots[{i}] not object")
            continue
        if sh.get("act") not in act_ids:
            errs.append(f"shots[{i}].act={sh.get('act')!r} unknown")
        st, dur = sh.get("start"), sh.get("duration")
        if not (is_finite_num(st) and is_finite_num(dur) and float(st) >= 0.0 and float(dur) > 0.0):
            errs.append(f"shots[{i}] invalid start/duration ({st}, {dur})")
        elif float(st) + float(dur) > float(tot) + 0.05:
            errs.append(f"shots[{i}] exceeds total_duration ({st}+{dur} > {tot})")
        if not isinstance(sh.get("keys"), list) or len(sh["keys"]) == 0:
            errs.append(f"shots[{i}].keys empty")
    outro = d.get("outro")
    if not isinstance(outro, dict) or not is_finite_num(outro.get("duration")):
        errs.append("missing/invalid outro")
    return errs


def validate_blend(path: Path) -> list[str]:
    with path.open("rb") as fh:
        head = fh.read(12)
    if len(head) < 7:
        return ["file too small"]
    if head.startswith(b"BLENDER") or head.startswith(b"\x1f\x8b") or head.startswith(b"\x28\xb5\x2f\xfd"):
        return []
    return [f"unexpected header {head[:7]!r}"]


def run_import_glb_smoke(import_py: Path, assets_dir: Path) -> tuple[list[str], list[str]]:
    errs: list[str] = []
    notes: list[str] = []
    if not import_py.is_file():
        return [f"missing {import_py}"], notes

    prop_glbs = sorted((assets_dir / "props").glob("*.glb")) + sorted((assets_dir / "props_ruins").glob("*.glb"))
    creature_glbs = sorted((assets_dir / "creatures").glob("*/*.glb"))
    if len(prop_glbs) < 2 or len(creature_glbs) < 1:
        return ["insufficient .glb files for smoke test"], notes

    picks: list[tuple[Path, str, int | None]] = [
        (prop_glbs[0], "prop", None),
        (prop_glbs[-1], "prop", None),
        (creature_glbs[0], "creature", 0),
    ]
    base_tmp = "/tmp/opencode" if os.path.isdir("/tmp/opencode") else "/tmp"
    tmp_dir = Path(tempfile.mkdtemp(prefix="bow_glb_smoke_", dir=base_tmp))
    try:
        for src, mode, arch in picks:
            ext = ".pjson" if mode == "prop" else ".cjson"
            out = tmp_dir / f"{src.stem}{ext}"
            cmd = [sys.executable, str(import_py), str(src), "--mode", mode, "-o", str(out), "--quiet"]
            if arch is not None:
                cmd += ["--arch", str(arch)]
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
            if proc.returncode != 0:
                errs.append(f"import_glb {src.name} ({mode}) rc={proc.returncode}: {proc.stderr.strip()}")
                continue
            if not out.is_file() or out.stat().st_size == 0:
                errs.append(f"import_glb {src.name} produced empty output")
                continue
            try:
                parsed = load_json_strict(out)
                if mode == "prop":
                    nv = len(parsed.get("positions", [])) // 3
                    nt = len(parsed.get("indices", [])) // 3
                    if nv <= 0 or nt <= 0:
                        errs.append(f"import_glb {src.name}: empty mesh")
                    else:
                        notes.append(f"{src.name}->{out.name}({nv}v/{nt}t)")
                else:
                    lods = parsed.get("lods", [])
                    if len(lods) != BCR_LOD_COUNT or len(lods[0].get("positions", [])) == 0:
                        errs.append(f"import_glb {src.name}: invalid creature lods")
                    else:
                        nv = len(lods[0]["positions"]) // 3
                        notes.append(f"{src.name}->{out.name}(L0:{nv}v,{parsed.get('bone_count')}b)")
            except Exception as exc:
                errs.append(f"import_glb {src.name} invalid JSON output: {exc}")
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)
    return errs, notes


def main(argv: list[str] | None = None) -> int:
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser(description="Validate every asset under bow/assets/.")
    ap.add_argument("--assets-dir", default=str(root / "assets"), help="Path to bow/assets")
    ap.add_argument("--skip-smoke", action="store_true", help="Skip import_glb.py smoke test")
    ap.add_argument("--json", action="store_true", help="Emit machine-readable JSON summary")
    args = ap.parse_args(argv)

    assets = Path(args.assets_dir).resolve()
    if not assets.is_dir():
        print(f"error: assets dir not found: {assets}", file=sys.stderr)
        return 2

    failures: dict[str, list[str]] = {}
    checked: set[Path] = set()

    def record(p: Path, errs: list[str]) -> None:
        checked.add(p.resolve())
        if errs:
            failures[str(p.relative_to(assets))] = errs

    # 1. .cjson
    cjson_files = sorted(assets.rglob("*.cjson"))
    seen_arches: dict[int, str] = {}
    c_tot = {"verts": 0, "tris": 0, "degen": 0, "blue": 0, "bad_w": 0}
    for p in cjson_files:
        errs, st = validate_cjson(p, seen_arches)
        for k in c_tot:
            c_tot[k] += st[k]
        record(p, errs)
    if len(cjson_files) != BCR_ARCH_COUNT:
        failures["<cjson_count>"] = [f"expected {BCR_ARCH_COUNT} .cjson files, found {len(cjson_files)}"]

    # 2. .pjson
    pjson_files = sorted(assets.rglob("*.pjson"))
    p_tot = {"verts": 0, "tris": 0, "degen": 0, "blue": 0, "cw": 0}
    for p in pjson_files:
        errs, st = validate_pjson(p)
        for k in p_tot:
            p_tot[k] += int(st[k])
        record(p, errs)
    if len(pjson_files) < 11:
        failures["<pjson_count>"] = [f"expected >= 11 .pjson files, found {len(pjson_files)}"]

    # 3. .glb
    glb_files = sorted(assets.rglob("*.glb"))
    for p in glb_files:
        record(p, validate_glb(p))
    if len(glb_files) < 19:
        failures["<glb_count>"] = [f"expected >= 19 .glb files, found {len(glb_files)}"]

    smoke_notes: list[str] = []
    if not args.skip_smoke:
        s_errs, smoke_notes = run_import_glb_smoke(root / "tools" / "import_glb.py", assets)
        if s_errs:
            failures["<import_glb_smoke>"] = s_errs

    # 4. creatures.bcr
    bcr_path = assets / "creatures.bcr"
    bcr_errs, bcr_info = validate_bcr(bcr_path)
    if bcr_path.exists():
        record(bcr_path, bcr_errs)
    else:
        failures["creatures.bcr"] = bcr_errs

    # 5. .prefab.json
    prefab_files = sorted(assets.rglob("*.prefab.json"))
    for p in prefab_files:
        record(p, validate_prefab(p))

    # 6. lore.json, levels, waves.json, sunstring_trailer.json
    lore_path = assets / "levels" / "lore.json"
    lore_errs, lore_ids = validate_lore(lore_path) if lore_path.is_file() else (["missing"], set())
    if lore_path.exists():
        record(lore_path, lore_errs)
    else:
        failures["levels/lore.json"] = lore_errs

    level_ok = 0
    for lname in REQUIRED_LEVELS:
        lp = assets / "levels" / lname
        if lp.is_file():
            le = validate_level(lp, lore_ids)
            record(lp, le)
            if not le:
                level_ok += 1
        else:
            failures[f"levels/{lname}"] = ["missing"]

    data_ok = 1 if (lore_path.is_file() and not lore_errs) else 0
    waves_path = assets / "levels" / "waves.json"
    if waves_path.is_file():
        we = validate_waves(waves_path)
        record(waves_path, we)
        if not we:
            data_ok += 1
    else:
        failures["levels/waves.json"] = ["missing"]

    trailer_path = assets / "trailer" / "sunstring_trailer.json"
    if trailer_path.is_file():
        te = validate_trailer(trailer_path)
        record(trailer_path, te)
        if not te:
            data_ok += 1
    else:
        failures["trailer/sunstring_trailer.json"] = ["missing"]

    # 7. .blend headers
    blend_files = sorted(assets.rglob("*.blend"))
    for p in blend_files:
        record(p, validate_blend(p))

    # 8. Ensure every file in bow/assets/ is accounted for
    all_files = sorted(p.resolve() for p in assets.rglob("*") if p.is_file() and p.name != ".DS_Store")
    unknown = [str(p.relative_to(assets)) for p in all_files if p not in checked]
    if unknown:
        failures["<unaccounted>"] = unknown

    summary = {
        "ok": len(failures) == 0,
        "total_files": len(all_files),
        "cjson": {"count": len(cjson_files), **c_tot},
        "pjson": {"count": len(pjson_files), **p_tot},
        "glb": {"count": len(glb_files), "smoke": smoke_notes},
        "bcr": bcr_info,
        "prefabs": len(prefab_files),
        "levels": f"{level_ok}/{len(REQUIRED_LEVELS)}",
        "data_json": ["lore.json", "waves.json", "sunstring_trailer.json"],
        "blend": len(blend_files),
        "failures": failures,
    }

    if args.json:
        print(json.dumps(summary, indent=2))
    else:
        status = "PASS" if summary["ok"] else "FAIL"
        print(f"[{status}] bow/assets: {len(all_files)} files validated, {len(failures)} failure group(s)")
        print(f"  cjson   : {len(cjson_files)}/8 (verts={c_tot['verts']}, tris={c_tot['tris']}, "
              f"degen={c_tot['degen']}, bad_w={c_tot['bad_w']}, blue={c_tot['blue']})")
        print(f"  pjson   : {len(pjson_files)} (verts={p_tot['verts']}, tris={p_tot['tris']}, "
              f"degen={p_tot['degen']}, cw={p_tot['cw']}, blue={p_tot['blue']})")
        print(f"  glb     : {len(glb_files)} (smoke: {', '.join(smoke_notes) if smoke_notes else 'skipped'})")
        print(f"  bcr     : BCR1 {bcr_info['present']}/{bcr_info['arch_count']} present "
              f"(verts={bcr_info['verts']}, idx={bcr_info['indices']}, mats={bcr_info['bone_mats']}, blue={bcr_info['blue']})")
        print(f"  prefabs : {len(prefab_files)} | levels: {level_ok}/{len(REQUIRED_LEVELS)} | "
              f"lore/waves/trailer: {data_ok}/3 | blend: {len(blend_files)}")
        for k, errs in failures.items():
            for e in errs:
                print(f"  ERROR {k}: {e}")

    return 0 if summary["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())