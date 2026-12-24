#!/usr/bin/env python3
"""
bow v3 — Creature Pack Compiler (.cjson -> creatures.bcr, BCR1)

Pure Python 3 stdlib (no numpy required). Packs up to 8 Blender-exported
.cjson skeletal creatures (arch 0..7) into a single 16 B-aligned little-endian
`creatures.bcr` binary consumed by `bow/bow_mac/mac/creature_pack.{h,m}` and
the Metal 3.2 GPU BAT (Bone Animation Texture/Buffer) skinning shaders.

Usage:
    python3 tools/pack_creatures.py --in assets/creatures --out assets/creatures.bcr
    python3 tools/pack_creatures.py --self-test
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import struct
import sys
import tempfile
from pathlib import Path
from typing import Any

BCR_MAGIC = 0x31524342  # "BCR1" little-endian
BCR_VERSION = 1
BCR_ARCH_COUNT = 8
BCR_MAX_BONES = 28
BCR_LOD_COUNT = 3
BCR_CLIP_COUNT = 4
BCR_MAX_VERTS_PER_LOD = 65535
BCR_FLAG_HAS_QUAD = 1 << 0

BCR_HEADER_FMT = "<16I"
BCR_HEADER_SIZE = struct.calcsize(BCR_HEADER_FMT)  # 64 B

# BcrArchMeta (192 B = 12 * 16 B):
#   4I  present, bone_count, head_bone, pad0          (16 B,   0..15)
#   4f  head_local[4] (x, y, z, head_r)               (16 B,  16..31)
#   4f  bounds_min[4] (x, y, z, 0)                    (16 B,  32..47)
#   4f  bounds_max[4] (x, y, z, 0)                    (16 B,  48..63)
#   4f  radius, height, pad1, pad2                    (16 B,  64..79)
#   12I lods[3] (indexOffset, indexCount, baseV, vCnt)(48 B,  80..127)
#   4*(3I f) clips[4] (first_mat, frame_cnt, loop,fps)(64 B, 128..191)
BCR_ARCH_META_FMT = "<4I 4f 4f 4f 4f 12I 3If 3If 3If 3If"
BCR_ARCH_META_SIZE = struct.calcsize(BCR_ARCH_META_FMT)  # 192 B

# SkinnedVert32 (32 B):
#   4e pos_ao (8 B), 2h nrm_oct (4 B), 4B color_rgba (4 B),
#   4B joints (4 B), 4B weights (4 B), 4B meta (4 B), I pad (4 B)
BCR_VERT_FMT = "<4e2h4B4B4B4BI"
BCR_VERT_SIZE = struct.calcsize(BCR_VERT_FMT)  # 32 B

BCR_BONE_MAT_FMT = "<12e"
BCR_BONE_MAT_SIZE = struct.calcsize(BCR_BONE_MAT_FMT)  # 24 B (3 * half4)

assert BCR_HEADER_SIZE == 64
assert BCR_ARCH_META_SIZE == 192
assert BCR_VERT_SIZE == 32
assert BCR_BONE_MAT_SIZE == 24

CANONICAL_NAMES = (
    "ash_wolf",
    "wendigo",
    "wyvern",
    "blight_beetle",
    "behemoth",
    "dawn_sentinel",
    "dawn_stag",
    "rift_archon",
)

EXPECTED_CLIP_NAMES = ("idle", "run", "attack", "hit")
FP16_MAX = 65504.0


class PackError(ValueError):
    """Raised when a .cjson creature fails validation."""


def align16(n: int) -> int:
    return (n + 15) & ~15


def require_finite(val: Any, ctx: str) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        raise PackError(f"{ctx}: expected number, got {type(val).__name__}")
    f = float(val)
    if not math.isfinite(f):
        raise PackError(f"{ctx}: non-finite float {val!r}")
    return f


def clamp_f16(f: float) -> float:
    if f > FP16_MAX:
        return FP16_MAX
    if f < -FP16_MAX:
        return -FP16_MAX
    return f


def clamp_u8(val: Any, ctx: str) -> int:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        raise PackError(f"{ctx}: expected int 0..255, got {type(val).__name__}")
    if not math.isfinite(float(val)):
        raise PackError(f"{ctx}: non-finite value {val!r}")
    iv = int(round(float(val)))
    if iv < 0 or iv > 255:
        raise PackError(f"{ctx}: value {val!r} out of [0, 255]")
    return iv


def pack_oct_snorm16(nx: float, ny: float, nz: float) -> tuple[int, int]:
    """Matches horde_pack_oct_snorm16() in bow/shaders/horde_common.h."""
    l2 = nx * nx + ny * ny + nz * nz
    if l2 <= 1e-20:
        nx, ny, nz = 0.0, 1.0, 0.0
    else:
        inv_l = 1.0 / math.sqrt(l2)
        nx *= inv_l
        ny *= inv_l
        nz *= inv_l

    inv_l1 = 1.0 / max(abs(nx) + abs(ny) + abs(nz), 1e-8)
    px = nx * inv_l1
    py = ny * inv_l1
    if nz < 0.0:
        sx = 1.0 if px >= 0.0 else -1.0
        sy = 1.0 if py >= 0.0 else -1.0
        px, py = (1.0 - abs(py)) * sx, (1.0 - abs(px)) * sy

    px = max(-1.0, min(1.0, px))
    py = max(-1.0, min(1.0, py))
    return int(round(px * 32767.0)), int(round(py * 32767.0))


def unpack_oct_snorm16(ex: int, ey: int) -> tuple[float, float, float]:
    """Matches horde_unpack_oct_snorm16() in bow/shaders/horde_common.h."""
    fx = max(-1.0, min(1.0, ex / 32767.0))
    fy = max(-1.0, min(1.0, ey / 32767.0))
    nz = 1.0 - abs(fx) - abs(fy)
    t = max(-nz, 0.0)
    nx = fx + (-t if fx >= 0.0 else t)
    ny = fy + (-t if fy >= 0.0 else t)
    inv_l = 1.0 / max(math.sqrt(nx * nx + ny * ny + nz * nz), 1e-12)
    return nx * inv_l, ny * inv_l, nz * inv_l


def quantize_skin_weights(
    joints: tuple[int, int, int, int],
    weights: tuple[float, float, float, float],
    bone_count: int,
    ctx: str,
) -> tuple[tuple[int, int, int, int], tuple[int, int, int, int]]:
    """Validates, sorts descending, and quantizes 4 weights to u8 summing to 255."""
    pairs: list[tuple[float, int, int]] = []
    for k in range(4):
        j = joints[k]
        w = weights[k]
        if isinstance(j, bool) or not isinstance(j, int) or j < 0 or j >= bone_count:
            raise PackError(f"{ctx}.joints[{k}]: {j!r} out of [0, {bone_count - 1}]")
        wf = require_finite(w, f"{ctx}.weights[{k}]")
        if wf < -1e-6:
            raise PackError(f"{ctx}.weights[{k}]: negative weight {wf}")
        if wf < 0.0:
            wf = 0.0
        pairs.append((wf, k, j))

    pairs.sort(key=lambda item: (-item[0], item[1]))
    wsum = sum(p[0] for p in pairs)
    if wsum <= 1e-12:
        return (pairs[0][2], 0, 0, 0), (255, 0, 0, 0)

    inv_s = 255.0 / wsum
    q = [max(0, min(255, int(round(p[0] * inv_s)))) for p in pairs]
    js = [p[2] for p in pairs]

    rem = 255 - sum(q)
    if rem != 0:
        # Put rounding remainder on the largest weight, spilling only if saturated.
        for i in range(4):
            if rem == 0:
                break
            if rem > 0:
                add = min(rem, 255 - q[i])
                q[i] += add
                rem -= add
            else:
                sub = min(-rem, q[i])
                q[i] -= sub
                rem += sub

    # Re-sort descending in case remainder adjustment changed a tie.
    qpairs = sorted(zip(q, range(4), js), key=lambda item: (-item[0], item[1]))
    out_w = (qpairs[0][0], qpairs[1][0], qpairs[2][0], qpairs[3][0])
    out_j = (qpairs[0][2], qpairs[1][2], qpairs[2][2], qpairs[3][2])
    assert sum(out_w) == 255
    return out_j, out_w


def discover_cjson_files(in_dirs: Path | list[Path]) -> dict[int, tuple[Path, dict[str, Any]]]:
    """Finds canonical <name>/<name>.cjson files, plus any *.cjson by `arch` 0..7."""
    dirs = [in_dirs] if isinstance(in_dirs, Path) else list(in_dirs)
    if not dirs:
        raise PackError("no input directories provided")

    candidates: list[Path] = []
    seen_paths: set[Path] = set()
    seen_dirs: set[Path] = set()

    for in_dir in dirs:
        if not in_dir.is_dir():
            raise PackError(f"input directory does not exist: {in_dir}")
        rd = in_dir.resolve()
        if rd in seen_dirs:
            continue
        seen_dirs.add(rd)

        for name in CANONICAL_NAMES:
            p = in_dir / name / f"{name}.cjson"
            if p.is_file():
                rp = p.resolve()
                if rp not in seen_paths:
                    candidates.append(p)
                    seen_paths.add(rp)

        for p in sorted(in_dir.rglob("*.cjson")):
            if p.is_file():
                rp = p.resolve()
                if rp not in seen_paths:
                    candidates.append(p)
                    seen_paths.add(rp)

    by_arch: dict[int, tuple[Path, dict[str, Any]]] = {}
    for p in candidates:
        try:
            with p.open("r", encoding="utf-8") as fh:
                data = json.load(fh)
        except Exception as exc:
            raise PackError(f"{p}: failed to parse JSON: {exc}") from exc
        if not isinstance(data, dict):
            raise PackError(f"{p}: top-level JSON must be an object")
        arch = data.get("arch")
        if isinstance(arch, bool) or not isinstance(arch, int) or not (0 <= arch < BCR_ARCH_COUNT):
            raise PackError(f"{p}: invalid `arch` {arch!r} (expected int 0..{BCR_ARCH_COUNT - 1})")
        if arch in by_arch:
            prev_p, _ = by_arch[arch]
            print(
                f"warning: skipping duplicate arch {arch} in {p} (already loaded {prev_p})",
                file=sys.stderr,
            )
            continue
        by_arch[arch] = (p, data)

    return by_arch


def pack_creature_into(
    arch: int,
    path: Path,
    data: dict[str, Any],
    vert_buf: bytearray,
    idx_buf: bytearray,
    bone_buf: bytearray,
    counts: list[int],  # [total_verts, total_indices, total_bone_mats]
) -> tuple[bytes, dict[str, Any]]:
    """Validates one .cjson dict, appends its GPU data, returns (192B meta, stats)."""
    name = str(data.get("name", path.stem))
    ctx = f"{name} (arch {arch})"

    ver = data.get("version")
    if ver != 1:
        raise PackError(f"{ctx}: unsupported version {ver!r} (expected 1)")

    bone_count = data.get("bone_count")
    if isinstance(bone_count, bool) or not isinstance(bone_count, int) or not (1 <= bone_count <= BCR_MAX_BONES):
        raise PackError(f"{ctx}: bone_count {bone_count!r} must be in 1..{BCR_MAX_BONES}")

    head_bone = data.get("head_bone", 0)
    if isinstance(head_bone, bool) or not isinstance(head_bone, int) or not (0 <= head_bone < bone_count):
        raise PackError(f"{ctx}: head_bone {head_bone!r} out of [0, {bone_count - 1}]")

    hl_raw = data.get("head_local")
    if not isinstance(hl_raw, list) or len(hl_raw) != 3:
        raise PackError(f"{ctx}: head_local must be 3 floats")
    head_x = require_finite(hl_raw[0], f"{ctx}.head_local[0]")
    head_y = require_finite(hl_raw[1], f"{ctx}.head_local[1]")
    head_z = require_finite(hl_raw[2], f"{ctx}.head_local[2]")
    head_r = require_finite(data.get("head_radius"), f"{ctx}.head_radius")
    if head_r <= 0.0:
        raise PackError(f"{ctx}: head_radius must be > 0, got {head_r}")

    bmin_raw = data.get("bounds_min")
    bmax_raw = data.get("bounds_max")
    if not isinstance(bmin_raw, list) or len(bmin_raw) != 3:
        raise PackError(f"{ctx}: bounds_min must be 3 floats")
    if not isinstance(bmax_raw, list) or len(bmax_raw) != 3:
        raise PackError(f"{ctx}: bounds_max must be 3 floats")
    bmin = [require_finite(bmin_raw[i], f"{ctx}.bounds_min[{i}]") for i in range(3)]
    bmax = [require_finite(bmax_raw[i], f"{ctx}.bounds_max[{i}]") for i in range(3)]
    for i in range(3):
        if bmax[i] < bmin[i]:
            raise PackError(f"{ctx}: bounds_max[{i}] ({bmax[i]}) < bounds_min[{i}] ({bmin[i]})")

    radius = require_finite(data.get("radius"), f"{ctx}.radius")
    height = require_finite(data.get("height"), f"{ctx}.height")
    if radius <= 0.0 or height <= 0.0:
        raise PackError(f"{ctx}: radius ({radius}) and height ({height}) must be > 0")

    # ---- Clips (exact 4: idle, run, attack, hit) ----
    clips_raw = data.get("clips")
    if not isinstance(clips_raw, list) or len(clips_raw) != BCR_CLIP_COUNT:
        raise PackError(f"{ctx}: expected {BCR_CLIP_COUNT} clips, got {len(clips_raw) if isinstance(clips_raw, list) else type(clips_raw).__name__}")

    clip_fields: list[Any] = []
    clip_frames_total = 0
    for ci, cl in enumerate(clips_raw):
        cctx = f"{ctx}.clips[{ci}]"
        if not isinstance(cl, dict):
            raise PackError(f"{cctx}: expected object")
        cname = str(cl.get("name", ""))
        if cname and cname != EXPECTED_CLIP_NAMES[ci]:
            print(
                f"warning: {cctx} named {cname!r}, expected {EXPECTED_CLIP_NAMES[ci]!r} (using slot order)",
                file=sys.stderr,
            )
        frames = cl.get("frames")
        if isinstance(frames, bool) or not isinstance(frames, int) or frames < 1 or frames > 1024:
            raise PackError(f"{cctx}: invalid frames {frames!r}")
        fps = require_finite(cl.get("fps", 24.0), f"{cctx}.fps")
        if fps <= 0.0:
            raise PackError(f"{cctx}: fps must be > 0, got {fps}")
        loop_u32 = 1 if bool(cl.get("loop", ci < 2)) else 0

        bones = cl.get("bones")
        expected_floats = frames * bone_count * 12
        if not isinstance(bones, list) or len(bones) != expected_floats:
            got = len(bones) if isinstance(bones, list) else type(bones).__name__
            raise PackError(f"{cctx}.bones: expected {expected_floats} floats ({frames}*{bone_count}*12), got {got}")

        first_mat = counts[2]
        n_mats = frames * bone_count
        pack_mat = struct.Struct(BCR_BONE_MAT_FMT).pack
        for mi in range(n_mats):
            base = mi * 12
            vals = [clamp_f16(require_finite(bones[base + k], f"{cctx}.bones[{base + k}]")) for k in range(12)]
            bone_buf.extend(pack_mat(*vals))
        counts[2] += n_mats
        clip_frames_total += frames
        clip_fields.extend((first_mat, frames, loop_u32, fps))

    # ---- LODs (exact 3: LOD0, LOD1, LOD2) ----
    lods_raw = data.get("lods")
    if not isinstance(lods_raw, list) or len(lods_raw) != BCR_LOD_COUNT:
        raise PackError(f"{ctx}: expected {BCR_LOD_COUNT} lods, got {len(lods_raw) if isinstance(lods_raw, list) else type(lods_raw).__name__}")

    lod_fields: list[int] = []
    lod_stats: list[tuple[int, int]] = []
    dropped_degen_total = 0
    pack_vert = struct.Struct(BCR_VERT_FMT).pack
    pack_tri = struct.Struct("<3H").pack

    for li, ld in enumerate(lods_raw):
        lctx = f"{ctx}.lods[{li}]"
        if not isinstance(ld, dict):
            raise PackError(f"{lctx}: expected object")
        positions = ld.get("positions")
        normals = ld.get("normals")
        ao_arr = ld.get("ao")
        colors = ld.get("colors")
        joints = ld.get("joints")
        weights = ld.get("weights")
        meta = ld.get("meta")
        indices = ld.get("indices")

        if not isinstance(positions, list) or len(positions) % 3 != 0:
            raise PackError(f"{lctx}.positions: length must be a multiple of 3")
        vcount = len(positions) // 3
        if vcount < 3 or vcount > BCR_MAX_VERTS_PER_LOD:
            raise PackError(f"{lctx}: vertex count {vcount} out of [3, {BCR_MAX_VERTS_PER_LOD}]")

        def check_len(arr: Any, expected: int, field: str) -> list[Any]:
            if not isinstance(arr, list) or len(arr) != expected:
                got = len(arr) if isinstance(arr, list) else type(arr).__name__
                raise PackError(f"{lctx}.{field}: expected {expected} items, got {got}")
            return arr

        normals = check_len(normals, 3 * vcount, "normals")
        ao_arr = check_len(ao_arr, vcount, "ao")
        colors = check_len(colors, 4 * vcount, "colors")
        joints = check_len(joints, 4 * vcount, "joints")
        weights = check_len(weights, 4 * vcount, "weights")
        meta = check_len(meta, 4 * vcount, "meta")
        if not isinstance(indices, list) or len(indices) % 3 != 0 or len(indices) == 0:
            raise PackError(f"{lctx}.indices: must be a non-empty multiple of 3")

        base_vertex = counts[0]
        index_offset = counts[1]
        pos_tuples: list[tuple[float, float, float]] = []

        for vi in range(vcount):
            p3 = vi * 3
            p4 = vi * 4
            px = require_finite(positions[p3], f"{lctx}.positions[{p3}]")
            py = require_finite(positions[p3 + 1], f"{lctx}.positions[{p3 + 1}]")
            pz = require_finite(positions[p3 + 2], f"{lctx}.positions[{p3 + 2}]")
            pos_tuples.append((px, py, pz))

            nx = require_finite(normals[p3], f"{lctx}.normals[{p3}]")
            ny = require_finite(normals[p3 + 1], f"{lctx}.normals[{p3 + 1}]")
            nz = require_finite(normals[p3 + 2], f"{lctx}.normals[{p3 + 2}]")
            ox, oy = pack_oct_snorm16(nx, ny, nz)

            ao = require_finite(ao_arr[vi], f"{lctx}.ao[{vi}]")
            ao = max(0.0, min(1.0, ao))

            cr = clamp_u8(colors[p4], f"{lctx}.colors[{p4}]")
            cg = clamp_u8(colors[p4 + 1], f"{lctx}.colors[{p4 + 1}]")
            cb = clamp_u8(colors[p4 + 2], f"{lctx}.colors[{p4 + 2}]")
            ca = clamp_u8(colors[p4 + 3], f"{lctx}.colors[{p4 + 3}]")

            qj, qw = quantize_skin_weights(
                (joints[p4], joints[p4 + 1], joints[p4 + 2], joints[p4 + 3]),
                (weights[p4], weights[p4 + 1], weights[p4 + 2], weights[p4 + 3]),
                bone_count,
                f"{lctx}.v[{vi}]",
            )

            m0 = clamp_u8(meta[p4], f"{lctx}.meta[{p4}]")
            m1 = clamp_u8(meta[p4 + 1], f"{lctx}.meta[{p4 + 1}]")
            m2 = clamp_u8(meta[p4 + 2], f"{lctx}.meta[{p4 + 2}]")
            m3 = clamp_u8(meta[p4 + 3], f"{lctx}.meta[{p4 + 3}]")

            vert_buf.extend(
                pack_vert(
                    clamp_f16(px), clamp_f16(py), clamp_f16(pz), clamp_f16(ao),
                    ox, oy,
                    cr, cg, cb, ca,
                    qj[0], qj[1], qj[2], qj[3],
                    qw[0], qw[1], qw[2], qw[3],
                    m0, m1, m2, m3,
                    0,
                )
            )

        tcount_in = len(indices) // 3
        kept_tris = 0
        dropped = 0
        for ti in range(tcount_in):
            t3 = ti * 3
            i0, i1, i2 = indices[t3], indices[t3 + 1], indices[t3 + 2]
            for k, iv in enumerate((i0, i1, i2)):
                if isinstance(iv, bool) or not isinstance(iv, int) or iv < 0 or iv >= vcount:
                    raise PackError(f"{lctx}.indices[{t3 + k}]: {iv!r} out of [0, {vcount - 1}]")
            if i0 == i1 or i1 == i2 or i0 == i2:
                dropped += 1
                continue
            ax, ay, az = pos_tuples[i0]
            bx, by, bz = pos_tuples[i1]
            cx, cy, cz = pos_tuples[i2]
            ux, uy, uz = bx - ax, by - ay, bz - az
            vx, vy, vz = cx - ax, cy - ay, cz - az
            kx = uy * vz - uz * vy
            ky = uz * vx - ux * vz
            kz = ux * vy - uy * vx
            if (kx * kx + ky * ky + kz * kz) < 4e-20:
                dropped += 1
                continue
            idx_buf.extend(pack_tri(i0, i1, i2))
            kept_tris += 1

        if dropped > 0:
            dropped_degen_total += dropped
            print(f"warning: {lctx}: dropped {dropped} degenerate triangle(s)", file=sys.stderr)
        if kept_tris == 0:
            raise PackError(f"{lctx}: zero non-degenerate triangles remain")

        index_count = kept_tris * 3
        counts[0] += vcount
        counts[1] += index_count
        lod_fields.extend((index_offset, index_count, base_vertex, vcount))
        lod_stats.append((vcount, kept_tris))

    meta_bytes = struct.pack(
        BCR_ARCH_META_FMT,
        1, bone_count, head_bone, 0,
        head_x, head_y, head_z, head_r,
        bmin[0], bmin[1], bmin[2], 0.0,
        bmax[0], bmax[1], bmax[2], 0.0,
        radius, height, 0.0, 0.0,
        *lod_fields,
        *clip_fields,
    )
    assert len(meta_bytes) == BCR_ARCH_META_SIZE

    stats = {
        "arch": arch,
        "name": name,
        "bones": bone_count,
        "frames": clip_frames_total,
        "lods": lod_stats,
        "dropped": dropped_degen_total,
        "radius": radius,
        "height": height,
        "bmin": bmin,
        "bmax": bmax,
    }
    return meta_bytes, stats


def append_billboard_quad(
    vert_buf: bytearray,
    idx_buf: bytearray,
    counts: list[int],
) -> tuple[int, int, int, int]:
    """Appends a 2-tri CCW unit billboard quad for LOD3 impostors & S-LOD2 shadows."""
    base_vtx = counts[0]
    idx_off = counts[1]
    ox, oy = pack_oct_snorm16(0.0, 0.0, 1.0)
    corners = (
        (-0.5, -0.5, 0.0),
        ( 0.5, -0.5, 0.0),
        ( 0.5,  0.5, 0.0),
        (-0.5,  0.5, 0.0),
    )
    pack_vert = struct.Struct(BCR_VERT_FMT).pack
    for cx, cy, cz in corners:
        vert_buf.extend(
            pack_vert(
                cx, cy, cz, 1.0,
                ox, oy,
                255, 255, 255, 128,
                0, 0, 0, 0,
                255, 0, 0, 0,
                0, 0, 0, 0,
                0,
            )
        )
    idx_buf.extend(struct.pack("<6H", 0, 1, 2, 0, 2, 3))
    counts[0] += 4
    counts[1] += 6
    return (idx_off, 6, base_vtx, 4)


def pack_directory(in_dir: Path | list[Path], out_path: Path, quiet: bool = False) -> dict[str, Any]:
    by_arch = discover_cjson_files(in_dir)
    if not by_arch:
        raise PackError(f"no .cjson files found under {in_dir}")

    vert_buf = bytearray()
    idx_buf = bytearray()
    bone_buf = bytearray()
    counts = [0, 0, 0]  # total_verts, total_indices, total_bone_mats

    arch_metas: list[bytes] = []
    stats_list: list[dict[str, Any]] = []
    empty_meta = bytes(BCR_ARCH_META_SIZE)

    for arch in range(BCR_ARCH_COUNT):
        if arch in by_arch:
            p, data = by_arch[arch]
            mb, st = pack_creature_into(arch, p, data, vert_buf, idx_buf, bone_buf, counts)
            arch_metas.append(mb)
            stats_list.append(st)
        else:
            arch_metas.append(empty_meta)

    quad_slice = append_billboard_quad(vert_buf, idx_buf, counts)
    total_verts, total_indices, total_bone_mats = counts

    assert len(vert_buf) == total_verts * BCR_VERT_SIZE
    assert len(idx_buf) == total_indices * 2
    assert len(bone_buf) == total_bone_mats * BCR_BONE_MAT_SIZE

    meta_end = BCR_HEADER_SIZE + BCR_ARCH_COUNT * BCR_ARCH_META_SIZE
    verts_offset = align16(meta_end)
    indices_offset = align16(verts_offset + len(vert_buf))
    bones_offset = align16(indices_offset + len(idx_buf))
    file_size = align16(bones_offset + len(bone_buf))

    header = struct.pack(
        BCR_HEADER_FMT,
        BCR_MAGIC,
        BCR_VERSION,
        BCR_ARCH_COUNT,
        total_verts,
        total_indices,
        total_bone_mats,
        verts_offset,
        indices_offset,
        bones_offset,
        BCR_FLAG_HAS_QUAD,
        quad_slice[0],  # pad[0]: quad indexOffset
        quad_slice[1],  # pad[1]: quad indexCount (6)
        quad_slice[2],  # pad[2]: quad baseVertex
        quad_slice[3],  # pad[3]: quad vertexCount (4)
        0,              # pad[4]
        0,              # pad[5]
    )

    out_bytes = bytearray(file_size)
    out_bytes[0:BCR_HEADER_SIZE] = header
    for arch in range(BCR_ARCH_COUNT):
        off = BCR_HEADER_SIZE + arch * BCR_ARCH_META_SIZE
        out_bytes[off:off + BCR_ARCH_META_SIZE] = arch_metas[arch]
    out_bytes[verts_offset:verts_offset + len(vert_buf)] = vert_buf
    out_bytes[indices_offset:indices_offset + len(idx_buf)] = idx_buf
    out_bytes[bones_offset:bones_offset + len(bone_buf)] = bone_buf

    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = out_path.with_suffix(out_path.suffix + f".tmp.{os.getpid()}")
    try:
        with tmp_path.open("wb") as fh:
            fh.write(out_bytes)
        os.replace(tmp_path, out_path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink()

    if not quiet:
        print(f"Packed {len(stats_list)}/{BCR_ARCH_COUNT} creatures -> {out_path} ({file_size / 1024.0:.1f} KiB)")
        print(f"{'Arch':<4} {'Name':<14} {'Bones':>5} {'LOD0 (v/t)':>13} {'LOD1 (v/t)':>13} {'LOD2 (v/t)':>13} {'R/H (m)':>11} {'Bounds Y':>13}")
        print("-" * 92)
        for st in stats_list:
            l0, l1, l2 = st["lods"]
            s0 = f"{l0[0]}/{l0[1]}"
            s1 = f"{l1[0]}/{l1[1]}"
            s2 = f"{l2[0]}/{l2[1]}"
            rh = f"{st['radius']:.2f}/{st['height']:.2f}"
            by = f"[{st['bmin'][1]:.2f},{st['bmax'][1]:.2f}]"
            print(
                f"{st['arch']:<4} {st['name']:<14} {st['bones']:>5} "
                f"{s0:>13} {s1:>13} {s2:>13} {rh:>11} {by:>13}"
            )
        print(
            f"Totals: verts={total_verts} ({len(vert_buf)/1024.0:.1f} KiB), "
            f"indices={total_indices} ({len(idx_buf)/1024.0:.1f} KiB), "
            f"bone_mats={total_bone_mats} ({len(bone_buf)/1024.0:.1f} KiB), "
            f"quad=({quad_slice[2]}+{quad_slice[3]}v, {quad_slice[0]}+{quad_slice[1]}i)"
        )

    return {
        "file_size": file_size,
        "present_count": len(stats_list),
        "total_verts": total_verts,
        "total_indices": total_indices,
        "total_bone_mats": total_bone_mats,
        "quad_slice": quad_slice,
        "stats": stats_list,
    }


def _make_synthetic_cjson(arch: int = 0, bone_count: int = 2) -> dict[str, Any]:
    def make_clip(name: str, frames: int, loop: bool, shift: float) -> dict[str, Any]:
        bones: list[float] = []
        for f in range(frames):
            ang = 0.25 * math.sin(2.0 * math.pi * f / max(frames, 1)) + shift
            ca, sa = math.cos(ang), math.sin(ang)
            for b in range(bone_count):
                ty = 0.1 * b + 0.05 * f / max(frames, 1)
                bones.extend([
                    ca, 0.0, sa, 0.0,
                    0.0, 1.0, 0.0, ty,
                    -sa, 0.0, ca, 0.02 * b,
                ])
        return {"name": name, "fps": 24.0, "frames": frames, "loop": loop, "bones": bones}

    def make_lod(lod_idx: int, include_degen: bool) -> dict[str, Any]:
        # Simple 4-vertex tetrahedron in Metal space (+Y up, +Z forward).
        positions = [
            0.0, 0.0, 0.5,
            -0.4, 0.0, -0.4,
            0.4, 0.0, -0.4,
            0.0, 0.9, 0.0,
        ]
        # Intentionally include a negative-Z and non-unit normal to test oct encoding.
        normals = [
            0.0, 0.5, 0.8660254,
            -2.0, 0.5, -1.5,
            0.6, 0.2, -0.7745967,
            0.0, 1.0, 0.0,
        ]
        ao = [0.4, 0.5, 0.6, 1.0]
        colors = [
            120, 90, 70, 200,
            80, 75, 72, 220,
            210, 195, 165, 90,
            40, 220, 255, 30,
        ]
        # Unsorted & un-normalized weights on vertex 1 to verify sort + sum==255.
        joints = [
            0, 1, 0, 0,
            0, 1, 0, 0,
            1, 0, 0, 0,
            1, 0, 0, 0,
        ]
        weights = [
            1.0, 0.0, 0.0, 0.0,
            0.2, 0.6, 0.0, 0.0,
            0.3333, 0.3333, 0.3334, 0.0,
            0.75, 0.25, 0.0, 0.0,
        ]
        meta = [
            0, 0, 0, 0,
            0, 0, 0, 0,
            1, 5, 0, 0,
            3, 1, 240, 0,
        ]
        indices = [
            0, 2, 1,
            0, 3, 2,
            2, 3, 1,
            1, 3, 0,
        ]
        if include_degen:
            indices.extend([0, 0, 1])  # duplicate index degenerate tri
        return {
            "lod": lod_idx,
            "positions": positions,
            "normals": normals,
            "ao": ao,
            "colors": colors,
            "joints": joints,
            "weights": weights,
            "meta": meta,
            "indices": indices,
        }

    return {
        "version": 1,
        "name": "ash_wolf",
        "arch": arch,
        "bone_count": bone_count,
        "bone_names": [f"bone_{i}" for i in range(bone_count)],
        "head_bone": min(1, bone_count - 1),
        "head_local": [0.0, 0.72, 0.35],
        "head_radius": 0.22,
        "bounds_min": [-0.4, 0.0, -0.4],
        "bounds_max": [0.4, 0.9, 0.5],
        "radius": 0.45,
        "height": 0.9,
        "clips": [
            make_clip("idle", 24, True, 0.0),
            make_clip("run", 24, True, 0.3),
            make_clip("attack", 24, False, 0.6),
            make_clip("hit", 16, False, -0.4),
        ],
        "lods": [
            make_lod(0, True),
            make_lod(1, False),
            make_lod(2, False),
        ],
    }


def run_self_test() -> int:
    base_tmp = "/tmp/opencode" if os.path.isdir("/tmp/opencode") else tempfile.gettempdir()
    tdir = Path(tempfile.mkdtemp(prefix="bcr_selftest_", dir=base_tmp))
    try:
        in_dir = tdir / "creatures"
        wolf_dir = in_dir / "ash_wolf"
        wolf_dir.mkdir(parents=True)
        src = _make_synthetic_cjson(arch=0, bone_count=2)
        with (wolf_dir / "ash_wolf.cjson").open("w", encoding="utf-8") as fh:
            json.dump(src, fh)

        out_bcr = tdir / "creatures.bcr"
        pack_directory(in_dir, out_bcr, quiet=False)

        raw = out_bcr.read_bytes()
        assert len(raw) % 16 == 0, "file size not 16 B-aligned"

        hdr = struct.unpack_from(BCR_HEADER_FMT, raw, 0)
        (
            magic, ver, arch_cnt, tot_v, tot_i, tot_bm,
            v_off, i_off, b_off, flags,
            q_ioff, q_icnt, q_bvtx, q_vcnt, pad4, pad5,
        ) = hdr
        assert magic == BCR_MAGIC, f"bad magic {magic:#x}"
        assert ver == BCR_VERSION
        assert arch_cnt == BCR_ARCH_COUNT
        assert (v_off % 16) == 0 and (i_off % 16) == 0 and (b_off % 16) == 0
        assert v_off == 64 + 8 * 192 == 1600
        assert tot_v == 3 * 4 + 4 == 16  # 3 LODs * 4 verts + 4 quad verts
        assert tot_i == 3 * 12 + 6 == 42  # degen tri dropped! + 6 quad indices
        assert tot_bm == (24 + 24 + 24 + 16) * 2 == 176
        assert flags == BCR_FLAG_HAS_QUAD
        assert (q_ioff, q_icnt, q_bvtx, q_vcnt) == (36, 6, 12, 4)
        assert pad4 == 0 and pad5 == 0
        assert b_off + tot_bm * BCR_BONE_MAT_SIZE <= len(raw)

        # Verify arch 0 present and arch 1..4 absent.
        m0 = struct.unpack_from(BCR_ARCH_META_FMT, raw, BCR_HEADER_SIZE)
        assert m0[0] == 1 and m0[1] == 2 and m0[2] == 1
        assert abs(m0[5] - 0.72) < 1e-6 and abs(m0[7] - 0.22) < 1e-6
        assert abs(m0[16] - 0.45) < 1e-6 and abs(m0[17] - 0.9) < 1e-6
        # Clips: first_mat, frame_count, loop, fps
        assert m0[32:35] == (0, 24, 1) and abs(m0[35] - 24.0) < 1e-6
        assert m0[36:39] == (48, 24, 1)
        assert m0[40:43] == (96, 24, 0)
        assert m0[44:47] == (144, 16, 0)
        for a in range(1, BCR_ARCH_COUNT):
            ma = struct.unpack_from(BCR_ARCH_META_FMT, raw, BCR_HEADER_SIZE + a * BCR_ARCH_META_SIZE)
            assert ma[0] == 0

        # Verify SkinnedVert32 round-trip (weights sorted & sum==255, oct normal accuracy).
        for vi in range(4):
            v = struct.unpack_from(BCR_VERT_FMT, raw, v_off + vi * BCR_VERT_SIZE)
            px, py, pz, ao, ox, oy = v[0:6]
            js = v[10:14]
            ws = v[14:18]
            assert sum(ws) == 255, f"v{vi} weights sum {sum(ws)}"
            assert list(ws) == sorted(ws, reverse=True), f"v{vi} weights not sorted: {ws}"
            if vi == 1:
                # (j0=0,w=0.2), (j1=1,w=0.6) -> sorted (j=1, w~191), (j=0, w~64)
                assert js[0] == 1 and js[1] == 0 and ws[0] == 191 and ws[1] == 64
            sx, sy, sz = src["lods"][0]["positions"][vi * 3:vi * 3 + 3]
            assert abs(px - sx) < 1e-3 and abs(py - sy) < 1e-3 and abs(pz - sz) < 1e-3
            assert abs(ao - src["lods"][0]["ao"][vi]) < 1e-3
            nx, ny, nz = src["lods"][0]["normals"][vi * 3:vi * 3 + 3]
            nl = math.sqrt(nx * nx + ny * ny + nz * nz)
            ux, uy, uz = unpack_oct_snorm16(ox, oy)
            dot = (nx * ux + ny * uy + nz * uz) / nl
            assert dot > 0.99999, f"v{vi} oct normal dot={dot}"

        # Verify billboard quad indices.
        q_idx = struct.unpack_from("<6H", raw, i_off + q_ioff * 2)
        assert q_idx == (0, 1, 2, 0, 2, 3)

        # Verify bone matrix FP16 round-trip on run clip frame 8, bone 1.
        mat_idx = 48 + 8 * 2 + 1
        got_m = struct.unpack_from(BCR_BONE_MAT_FMT, raw, b_off + mat_idx * BCR_BONE_MAT_SIZE)
        exp_m = src["clips"][1]["bones"][(8 * 2 + 1) * 12:(8 * 2 + 2) * 12]
        max_m_err = max(abs(a - b) for a, b in zip(got_m, exp_m))
        assert max_m_err < 1e-3, f"bone mat FP16 max_err={max_m_err}"

        # Negative test: bone_count > 28 must fail.
        bad = _make_synthetic_cjson(arch=0, bone_count=29)
        with (wolf_dir / "ash_wolf.cjson").open("w", encoding="utf-8") as fh:
            json.dump(bad, fh)
        try:
            pack_directory(in_dir, out_bcr, quiet=True)
            raise AssertionError("expected PackError for bone_count=29")
        except PackError:
            pass

        # Negative test: NaN float must fail.
        bad_nan = _make_synthetic_cjson(arch=0, bone_count=2)
        bad_nan["lods"][0]["positions"][0] = float("nan")
        with (wolf_dir / "ash_wolf.cjson").open("w", encoding="utf-8") as fh:
            json.dump(bad_nan, fh)
        try:
            pack_directory(in_dir, out_bcr, quiet=True)
            raise AssertionError("expected PackError for NaN position")
        except PackError:
            pass

        print(f"SELF-TEST PASSED (max_bone_fp16_err={max_m_err:.6f}, bytes={len(raw)})")
        return 0
    finally:
        shutil.rmtree(tdir, ignore_errors=True)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Pack Blender .cjson creatures into creatures.bcr (BCR1).")
    ap.add_argument(
        "--in", dest="in_dirs", action="append", default=None,
        help="Input directory containing .cjson files (repeatable; defaults to assets/creatures + assets/creatures_extra if present)",
    )
    ap.add_argument("--out", dest="out_path", default="assets/creatures.bcr", help="Output .bcr file path")
    ap.add_argument("--self-test", action="store_true", help="Run synthetic pack/round-trip self-test and exit")
    args = ap.parse_args(argv)

    if args.self_test:
        return run_self_test()

    raw_dirs = [Path(d) for d in (args.in_dirs or ["assets/creatures"])]
    resolved = {d.resolve() for d in raw_dirs if d.exists()}
    in_dirs = list(raw_dirs)
    for d in raw_dirs:
        if d.name == "creatures":
            extra = d.parent / "creatures_extra"
            if extra.is_dir() and extra.resolve() not in resolved:
                in_dirs.append(extra)
                resolved.add(extra.resolve())

    try:
        pack_directory(in_dirs, Path(args.out_path), quiet=False)
    except PackError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())