#!/usr/bin/env python3
"""
bow — Zero-Dependency glTF 2.0 Binary (.glb) -> .pjson / .cjson Importer

Pure Python 3 stdlib (no numpy, no pygltflib). Converts glTF 2.0 `.glb` files
into `bow`'s native JSON asset formats:
  - `--mode prop`     -> `.pjson` (consumed by `bow/bow_mac/mac/prop_loader.m`)
  - `--mode creature` -> `.cjson` (consumed by `bow/tools/pack_creatures.py`)

Coordinate space: glTF 2.0 is right-handed +Y up, +Z forward, matching `bow`'s
Metal coordinate convention directly. Skinning matrices are emitted as 3x4
row-major `M_metal` (12 floats per bone per frame, translation in cols 3/7/11).

Usage:
    python3 tools/import_glb.py assets/props/lore_monolith.glb --mode prop -o out.pjson
    python3 tools/import_glb.py assets/creatures/ash_wolf/ash_wolf.glb --mode creature --arch 0 -o out.cjson
"""

from __future__ import annotations

import argparse
import bisect
import json
import math
import os
import re
import struct
import sys
from pathlib import Path
from typing import Any

GLB_MAGIC = 0x46546C67       # "glTF"
GLB_VERSION = 2
GLB_CHUNK_JSON = 0x4E4F534A  # "JSON"
GLB_CHUNK_BIN = 0x004E4942   # "BIN\0"

BCR_ARCH_COUNT = 8
BCR_MAX_BONES = 28
BCR_MAX_VERTS_PER_LOD = 65535
PROP_MAX_VERTS = 262144
PROP_MAX_INDICES = 1048576

CLIP_SPECS: tuple[tuple[str, bool, int], ...] = (
    ("idle", True, 24),
    ("run", True, 24),
    ("attack", False, 24),
    ("hit", False, 16),
)

CLIP_ALIASES: dict[str, tuple[str, ...]] = {
    "idle": ("idle", "stand", "breath", "breathe", "rest", "wait", "pose"),
    "run": ("run", "sprint", "gallop", "walk", "move", "trot", "loco", "chase", "fly"),
    "attack": ("attack", "atk", "bite", "slash", "strike", "swing", "claw", "lunge", "slam", "shoot"),
    "hit": ("hit", "hurt", "damage", "dmg", "flinch", "react", "stagger", "pain", "recoil"),
}

# glTF 2.0 componentType -> (struct_char, byte_size, is_signed, is_float)
COMP_INFO: dict[int, tuple[str, int, bool, bool]] = {
    5120: ("b", 1, True, False),   # BYTE
    5121: ("B", 1, False, False),  # UNSIGNED_BYTE
    5122: ("h", 2, True, False),   # SHORT
    5123: ("H", 2, False, False),  # UNSIGNED_SHORT
    5125: ("I", 4, False, False),  # UNSIGNED_INT
    5126: ("f", 4, True, True),    # FLOAT
}

TYPE_COUNT: dict[str, int] = {
    "SCALAR": 1,
    "VEC2": 2,
    "VEC3": 3,
    "VEC4": 4,
    "MAT2": 4,
    "MAT3": 9,
    "MAT4": 16,
}

Mat4 = tuple[
    float, float, float, float,
    float, float, float, float,
    float, float, float, float,
    float, float, float, float,
]

MAT4_IDENT: Mat4 = (
    1.0, 0.0, 0.0, 0.0,
    0.0, 1.0, 0.0, 0.0,
    0.0, 0.0, 1.0, 0.0,
    0.0, 0.0, 0.0, 1.0,
)


class GlbError(ValueError):
    """Raised when a .glb file is malformed or cannot be converted."""


# ---------------------------------------------------------------------------
# 1. Row-Major 4x4 Matrix, Vector & Quaternion Math
# ---------------------------------------------------------------------------

def _clamp(v: float, lo: float, hi: float) -> float:
    return lo if v < lo else (hi if v > hi else v)


def _to_u8(v: float) -> int:
    return int(round(_clamp(v, 0.0, 1.0) * 255.0))


def _linear_to_srgb(c: float) -> float:
    c = _clamp(c, 0.0, 1.0)
    if c <= 0.0031308:
        return c * 12.92
    return 1.055 * (c ** (1.0 / 2.4)) - 0.055


def _round_f(v: float, digits: int = 5) -> float:
    if not math.isfinite(v):
        raise GlbError(f"non-finite float encountered: {v!r}")
    r = round(v, digits)
    return 0.0 if r == 0.0 else r


def mat4_from_col_major(c: tuple[float, ...] | list[float]) -> Mat4:
    """Converts a glTF 16-float column-major matrix to row-major."""
    return (
        float(c[0]), float(c[4]), float(c[8]),  float(c[12]),
        float(c[1]), float(c[5]), float(c[9]),  float(c[13]),
        float(c[2]), float(c[6]), float(c[10]), float(c[14]),
        float(c[3]), float(c[7]), float(c[11]), float(c[15]),
    )


def mat4_mul(a: Mat4, b: Mat4) -> Mat4:
    a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15 = a
    b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15 = b
    return (
        a0 * b0 + a1 * b4 + a2 * b8 + a3 * b12,
        a0 * b1 + a1 * b5 + a2 * b9 + a3 * b13,
        a0 * b2 + a1 * b6 + a2 * b10 + a3 * b14,
        a0 * b3 + a1 * b7 + a2 * b11 + a3 * b15,

        a4 * b0 + a5 * b4 + a6 * b8 + a7 * b12,
        a4 * b1 + a5 * b5 + a6 * b9 + a7 * b13,
        a4 * b2 + a5 * b6 + a6 * b10 + a7 * b14,
        a4 * b3 + a5 * b7 + a6 * b11 + a7 * b15,

        a8 * b0 + a9 * b4 + a10 * b8 + a11 * b12,
        a8 * b1 + a9 * b5 + a10 * b9 + a11 * b13,
        a8 * b2 + a9 * b6 + a10 * b10 + a11 * b14,
        a8 * b3 + a9 * b7 + a10 * b11 + a11 * b15,

        a12 * b0 + a13 * b4 + a14 * b8 + a15 * b12,
        a12 * b1 + a13 * b5 + a14 * b9 + a15 * b13,
        a12 * b2 + a13 * b6 + a14 * b10 + a15 * b14,
        a12 * b3 + a13 * b7 + a14 * b11 + a15 * b15,
    )


def mat4_from_trs(
    t: tuple[float, float, float],
    q: tuple[float, float, float, float],
    s: tuple[float, float, float],
) -> Mat4:
    qx, qy, qz, qw = quat_norm(q)
    xx, yy, zz = qx * qx, qy * qy, qz * qz
    xy, xz, yz = qx * qy, qx * qz, qy * qz
    wx, wy, wz = qw * qx, qw * qy, qw * qz
    sx, sy, sz = s
    return (
        (1.0 - 2.0 * (yy + zz)) * sx, 2.0 * (xy - wz) * sy,         2.0 * (xz + wy) * sz,         t[0],
        2.0 * (xy + wz) * sx,         (1.0 - 2.0 * (xx + zz)) * sy, 2.0 * (yz - wx) * sz,         t[1],
        2.0 * (xz - wy) * sx,         2.0 * (yz + wx) * sy,         (1.0 - 2.0 * (xx + yy)) * sz, t[2],
        0.0,                          0.0,                          0.0,                          1.0,
    )


def mat4_rot_y_scale(rot_y_deg: float, scale: float) -> Mat4:
    rad = math.radians(rot_y_deg)
    c = math.cos(rad) * scale
    s = math.sin(rad) * scale
    return (
        c,   0.0,   s,   0.0,
        0.0, scale, 0.0, 0.0,
        -s,  0.0,   c,   0.0,
        0.0, 0.0,   0.0, 1.0,
    )


def mat4_translate(tx: float, ty: float, tz: float) -> Mat4:
    return (
        1.0, 0.0, 0.0, tx,
        0.0, 1.0, 0.0, ty,
        0.0, 0.0, 1.0, tz,
        0.0, 0.0, 0.0, 1.0,
    )


def mat4_inv(m: Mat4) -> Mat4:
    """General 4x4 inverse via cofactors; returns identity if near-singular."""
    m0, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15 = m
    s0 = m0 * m5 - m4 * m1
    s1 = m0 * m6 - m4 * m2
    s2 = m0 * m7 - m4 * m3
    s3 = m1 * m6 - m5 * m2
    s4 = m1 * m7 - m5 * m3
    s5 = m2 * m7 - m6 * m3

    c5 = m10 * m15 - m14 * m11
    c4 = m9 * m15 - m13 * m11
    c3 = m9 * m14 - m13 * m10
    c2 = m8 * m15 - m12 * m11
    c1 = m8 * m14 - m12 * m10
    c0 = m8 * m13 - m12 * m9

    det = s0 * c5 - s1 * c4 + s2 * c3 + s3 * c2 - s4 * c1 + s5 * c0
    if abs(det) < 1e-18 or not math.isfinite(det):
        return MAT4_IDENT
    inv = 1.0 / det
    return (
        ( m5 * c5 - m6 * c4 + m7 * c3) * inv,
        (-m1 * c5 + m2 * c4 - m3 * c3) * inv,
        ( m13 * s5 - m14 * s4 + m15 * s3) * inv,
        (-m9 * s5 + m10 * s4 - m11 * s3) * inv,

        (-m4 * c5 + m6 * c2 - m7 * c1) * inv,
        ( m0 * c5 - m2 * c2 + m3 * c1) * inv,
        (-m12 * s5 + m14 * s2 - m15 * s1) * inv,
        ( m8 * s5 - m10 * s2 + m11 * s1) * inv,

        ( m4 * c4 - m5 * c2 + m7 * c0) * inv,
        (-m0 * c4 + m1 * c2 - m3 * c0) * inv,
        ( m12 * s4 - m13 * s2 + m15 * s0) * inv,
        (-m8 * s4 + m9 * s2 - m11 * s0) * inv,

        (-m4 * c3 + m5 * c1 - m6 * c0) * inv,
        ( m0 * c3 - m1 * c1 + m2 * c0) * inv,
        (-m12 * s3 + m13 * s1 - m14 * s0) * inv,
        ( m8 * s3 - m9 * s1 + m10 * s0) * inv,
    )


def mat3_normal_matrix(m: Mat4) -> tuple[float, float, float, float, float, float, float, float, float]:
    """Inverse-transpose of upper-left 3x3 (row-major) for transforming normals."""
    a, b, c = m[0], m[1], m[2]
    d, e, f = m[4], m[5], m[6]
    g, h, i = m[8], m[9], m[10]
    c00 = e * i - f * h
    c01 = -(d * i - f * g)
    c02 = d * h - e * g
    c10 = -(b * i - c * h)
    c11 = a * i - c * g
    c12 = -(a * h - b * g)
    c20 = b * f - c * e
    c21 = -(a * f - c * d)
    c22 = a * e - b * d
    det = a * c00 + b * c01 + c * c02
    if abs(det) < 1e-18 or not math.isfinite(det):
        return (1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0)
    inv = 1.0 / det
    return (
        c00 * inv, c01 * inv, c02 * inv,
        c10 * inv, c11 * inv, c12 * inv,
        c20 * inv, c21 * inv, c22 * inv,
    )


def mat4_det3(m: Mat4) -> float:
    return (
        m[0] * (m[5] * m[10] - m[6] * m[9])
        - m[1] * (m[4] * m[10] - m[6] * m[8])
        + m[2] * (m[4] * m[9] - m[5] * m[8])
    )


def mat4_xform_pt(m: Mat4, x: float, y: float, z: float) -> tuple[float, float, float]:
    return (
        m[0] * x + m[1] * y + m[2] * z + m[3],
        m[4] * x + m[5] * y + m[6] * z + m[7],
        m[8] * x + m[9] * y + m[10] * z + m[11],
    )


def mat3_xform_nrm(
    nm: tuple[float, float, float, float, float, float, float, float, float],
    x: float, y: float, z: float,
) -> tuple[float, float, float]:
    nx = nm[0] * x + nm[1] * y + nm[2] * z
    ny = nm[3] * x + nm[4] * y + nm[5] * z
    nz = nm[6] * x + nm[7] * y + nm[8] * z
    l2 = nx * nx + ny * ny + nz * nz
    if l2 <= 1e-20 or not math.isfinite(l2):
        return (0.0, 1.0, 0.0)
    inv = 1.0 / math.sqrt(l2)
    return (nx * inv, ny * inv, nz * inv)


def quat_norm(q: tuple[float, float, float, float]) -> tuple[float, float, float, float]:
    x, y, z, w = q
    l2 = x * x + y * y + z * z + w * w
    if l2 <= 1e-20 or not math.isfinite(l2):
        return (0.0, 0.0, 0.0, 1.0)
    inv = 1.0 / math.sqrt(l2)
    return (x * inv, y * inv, z * inv, w * inv)


def quat_slerp(
    a: tuple[float, float, float, float],
    b: tuple[float, float, float, float],
    t: float,
) -> tuple[float, float, float, float]:
    ax, ay, az, aw = quat_norm(a)
    bx, by, bz, bw = quat_norm(b)
    dot = ax * bx + ay * by + az * bz + aw * bw
    if dot < 0.0:
        bx, by, bz, bw = -bx, -by, -bz, -bw
        dot = -dot
    if dot > 0.9995:
        return quat_norm((
            ax + (bx - ax) * t,
            ay + (by - ay) * t,
            az + (bz - az) * t,
            aw + (bw - aw) * t,
        ))
    dot = _clamp(dot, -1.0, 1.0)
    theta0 = math.acos(dot)
    sin_t0 = math.sin(theta0)
    if abs(sin_t0) < 1e-8:
        return (ax, ay, az, aw)
    theta = theta0 * t
    s0 = math.sin(theta0 - theta) / sin_t0
    s1 = math.sin(theta) / sin_t0
    return (
        ax * s0 + bx * s1,
        ay * s0 + by * s1,
        az * s0 + bz * s1,
        aw * s0 + bw * s1,
    )


def mat4_decompose_trs(
    m: Mat4,
) -> tuple[tuple[float, float, float], tuple[float, float, float, float], tuple[float, float, float]]:
    t = (m[3], m[7], m[11])
    sx = math.sqrt(m[0] * m[0] + m[4] * m[4] + m[8] * m[8])
    sy = math.sqrt(m[1] * m[1] + m[5] * m[5] + m[9] * m[9])
    sz = math.sqrt(m[2] * m[2] + m[6] * m[6] + m[10] * m[10])
    if mat4_det3(m) < 0.0:
        sx = -sx
    isx = 1.0 / sx if abs(sx) > 1e-12 else 0.0
    isy = 1.0 / sy if abs(sy) > 1e-12 else 0.0
    isz = 1.0 / sz if abs(sz) > 1e-12 else 0.0
    r00, r01, r02 = m[0] * isx, m[1] * isy, m[2] * isz
    r10, r11, r12 = m[4] * isx, m[5] * isy, m[6] * isz
    r20, r21, r22 = m[8] * isx, m[9] * isy, m[10] * isz
    tr = r00 + r11 + r22
    if tr > 0.0:
        s = math.sqrt(tr + 1.0) * 2.0
        q = ((r21 - r12) / s, (r02 - r20) / s, (r10 - r01) / s, 0.25 * s)
    elif r00 > r11 and r00 > r22:
        s = math.sqrt(max(1e-12, 1.0 + r00 - r11 - r22)) * 2.0
        q = (0.25 * s, (r01 + r10) / s, (r02 + r20) / s, (r21 - r12) / s)
    elif r11 > r22:
        s = math.sqrt(max(1e-12, 1.0 + r11 - r00 - r22)) * 2.0
        q = ((r01 + r10) / s, 0.25 * s, (r12 + r21) / s, (r02 - r20) / s)
    else:
        s = math.sqrt(max(1e-12, 1.0 + r22 - r00 - r11)) * 2.0
        q = ((r02 + r20) / s, (r12 + r21) / s, 0.25 * s, (r10 - r01) / s)
    return t, quat_norm(q), (sx, sy, sz)


# ---------------------------------------------------------------------------
# 2. GLB Container & Accessor Reader
# ---------------------------------------------------------------------------

class GlbDoc:
    def __init__(self, gltf: dict[str, Any], bin_chunk: bytes) -> None:
        self.gltf = gltf
        self.bin = bin_chunk
        self.nodes: list[dict[str, Any]] = gltf.get("nodes") or []
        self.meshes: list[dict[str, Any]] = gltf.get("meshes") or []
        self.materials: list[dict[str, Any]] = gltf.get("materials") or []
        self.accessors: list[dict[str, Any]] = gltf.get("accessors") or []
        self.buffer_views: list[dict[str, Any]] = gltf.get("bufferViews") or []
        self.skins: list[dict[str, Any]] = gltf.get("skins") or []
        self.animations: list[dict[str, Any]] = gltf.get("animations") or []
        self._acc_cache: dict[tuple[int, bool], list[tuple[Any, ...]]] = {}

        n = len(self.nodes)
        self.parent: list[int] = [-1] * n
        for i, nd in enumerate(self.nodes):
            for ch in nd.get("children") or []:
                if not isinstance(ch, int) or ch < 0 or ch >= n:
                    raise GlbError(f"node[{i}].children has invalid index {ch!r}")
                self.parent[ch] = i

        # Topological order (parents before children) for fast hierarchy eval.
        self.topo: list[int] = []
        visited = [False] * n

        def visit(idx: int, stack: set[int]) -> None:
            if visited[idx]:
                return
            if idx in stack:
                raise GlbError(f"cycle detected in node hierarchy at node {idx}")
            stack.add(idx)
            p = self.parent[idx]
            if p >= 0:
                visit(p, stack)
            stack.remove(idx)
            visited[idx] = True
            self.topo.append(idx)

        for i in range(n):
            visit(i, set())

        self.rest_t: list[tuple[float, float, float]] = []
        self.rest_r: list[tuple[float, float, float, float]] = []
        self.rest_s: list[tuple[float, float, float]] = []
        self.rest_local: list[Mat4] = []
        for nd in self.nodes:
            if "matrix" in nd:
                raw_m = nd["matrix"]
                if not isinstance(raw_m, list) or len(raw_m) != 16:
                    raise GlbError("node.matrix must have 16 floats")
                lm = mat4_from_col_major(raw_m)
                t, r, s = mat4_decompose_trs(lm)
            else:
                rt = nd.get("translation", (0.0, 0.0, 0.0))
                rr = nd.get("rotation", (0.0, 0.0, 0.0, 1.0))
                rs = nd.get("scale", (1.0, 1.0, 1.0))
                t = (float(rt[0]), float(rt[1]), float(rt[2]))
                r = quat_norm((float(rr[0]), float(rr[1]), float(rr[2]), float(rr[3])))
                s = (float(rs[0]), float(rs[1]), float(rs[2]))
                lm = mat4_from_trs(t, r, s)
            self.rest_t.append(t)
            self.rest_r.append(r)
            self.rest_s.append(s)
            self.rest_local.append(lm)

        self.rest_world = self.eval_world(self.rest_local)

    @classmethod
    def load(cls, path: Path) -> GlbDoc:
        raw = path.read_bytes()
        if len(raw) < 12:
            raise GlbError(f"{path}: file too small ({len(raw)} B) for GLB header")
        magic, version, total_len = struct.unpack_from("<III", raw, 0)
        if magic != GLB_MAGIC:
            raise GlbError(f"{path}: bad GLB magic {magic:#010x} (expected 0x46546c67)")
        if version != GLB_VERSION:
            raise GlbError(f"{path}: unsupported GLB version {version} (expected 2)")
        if total_len > len(raw):
            raise GlbError(f"{path}: truncated GLB (header says {total_len} B, got {len(raw)} B)")

        off = 12
        json_bytes: bytes | None = None
        bin_bytes = b""
        while off + 8 <= total_len:
            clen, ctype = struct.unpack_from("<II", raw, off)
            off += 8
            if off + clen > total_len:
                raise GlbError(f"{path}: chunk at offset {off - 8} exceeds GLB length")
            payload = raw[off:off + clen]
            off += clen
            if ctype == GLB_CHUNK_JSON and json_bytes is None:
                json_bytes = payload
            elif ctype == GLB_CHUNK_BIN and not bin_bytes:
                bin_bytes = payload

        if json_bytes is None:
            raise GlbError(f"{path}: missing JSON chunk")
        try:
            gltf = json.loads(json_bytes.decode("utf-8"))
        except Exception as exc:
            raise GlbError(f"{path}: invalid JSON chunk: {exc}") from exc
        if not isinstance(gltf, dict):
            raise GlbError(f"{path}: JSON chunk root must be an object")

        buffers = gltf.get("buffers") or []
        if len(buffers) > 1 or (len(buffers) == 1 and "uri" in buffers[0]):
            raise GlbError(f"{path}: external/multi-buffer glTF URIs are not supported; pass a self-contained .glb")
        return cls(gltf, bin_bytes)

    def eval_world(self, locals_m: list[Mat4]) -> list[Mat4]:
        world: list[Mat4] = [MAT4_IDENT] * len(self.nodes)
        for idx in self.topo:
            p = self.parent[idx]
            world[idx] = locals_m[idx] if p < 0 else mat4_mul(world[p], locals_m[idx])
        return world

    def active_scene_nodes(self) -> list[int]:
        scenes = self.gltf.get("scenes") or []
        if not scenes:
            return list(range(len(self.nodes)))
        sidx = int(self.gltf.get("scene", 0))
        if sidx < 0 or sidx >= len(scenes):
            sidx = 0
        roots = scenes[sidx].get("nodes") or []
        out: list[int] = []
        seen: set[int] = set()
        stack = list(reversed(roots))
        while stack:
            ni = stack.pop()
            if ni in seen or ni < 0 or ni >= len(self.nodes):
                continue
            seen.add(ni)
            out.append(ni)
            for ch in reversed(self.nodes[ni].get("children") or []):
                stack.append(ch)
        return out

    def read_accessor(self, idx: int, as_int: bool = False) -> list[tuple[Any, ...]]:
        key = (idx, as_int)
        cached = self._acc_cache.get(key)
        if cached is not None:
            return cached
        if idx < 0 or idx >= len(self.accessors):
            raise GlbError(f"accessor index {idx} out of range")
        acc = self.accessors[idx]
        if "sparse" in acc:
            raise GlbError(f"accessor[{idx}]: sparse accessors are not supported")

        ctype = acc.get("componentType")
        if ctype not in COMP_INFO:
            raise GlbError(f"accessor[{idx}]: unsupported componentType {ctype!r}")
        atype = acc.get("type")
        if atype not in TYPE_COUNT:
            raise GlbError(f"accessor[{idx}]: unsupported type {atype!r}")

        fmt_ch, csize, is_signed, is_float = COMP_INFO[ctype]
        ncomp = TYPE_COUNT[atype]
        count = int(acc.get("count", 0))
        normalized = bool(acc.get("normalized", False)) and not as_int and not is_float

        if count == 0:
            self._acc_cache[key] = []
            return []

        if "bufferView" not in acc:
            zero = (0,) * ncomp if as_int else (0.0,) * ncomp
            res = [zero] * count
            self._acc_cache[key] = res
            return res

        bv_idx = int(acc["bufferView"])
        if bv_idx < 0 or bv_idx >= len(self.buffer_views):
            raise GlbError(f"accessor[{idx}]: bufferView {bv_idx} out of range")
        bv = self.buffer_views[bv_idx]
        if int(bv.get("buffer", 0)) != 0:
            raise GlbError(f"bufferView[{bv_idx}]: only embedded BIN buffer 0 is supported")

        bv_off = int(bv.get("byteOffset", 0))
        bv_len = int(bv.get("byteLength", 0))
        acc_off = int(acc.get("byteOffset", 0))
        elem_size = ncomp * csize
        stride = int(bv.get("byteStride") or elem_size)
        if stride < elem_size:
            raise GlbError(f"bufferView[{bv_idx}]: byteStride {stride} < element size {elem_size}")

        start = bv_off + acc_off
        end = start + (count - 1) * stride + elem_size
        if bv_off < 0 or acc_off < 0 or end > bv_off + bv_len or end > len(self.bin):
            raise GlbError(f"accessor[{idx}]: data range [{start}, {end}) exceeds BIN chunk ({len(self.bin)} B)")

        st = struct.Struct(f"<{ncomp}{fmt_ch}")
        buf = self.bin
        if stride == elem_size:
            raw_items = list(st.iter_unpack(memoryview(buf)[start:start + count * elem_size]))
        else:
            unpack_from = st.unpack_from
            raw_items = [unpack_from(buf, start + i * stride) for i in range(count)]

        if as_int:
            res = [tuple(int(v) for v in tup) for tup in raw_items]
        elif normalized:
            if is_signed:
                denom = float((1 << (csize * 8 - 1)) - 1)
                res = [tuple(max(-1.0, v / denom) for v in tup) for tup in raw_items]
            else:
                denom = float((1 << (csize * 8)) - 1)
                res = [tuple(v / denom for v in tup) for tup in raw_items]
        elif is_float:
            for tup in raw_items:
                for v in tup:
                    if not math.isfinite(v):
                        raise GlbError(f"accessor[{idx}]: non-finite float {v!r}")
            res = raw_items
        else:
            res = [tuple(float(v) for v in tup) for tup in raw_items]

        self._acc_cache[key] = res
        return res


# ---------------------------------------------------------------------------
# 3. Mesh Extraction & Simple Vertex-Clustering LOD Generator
# ---------------------------------------------------------------------------

class MeshBuf:
    def __init__(self) -> None:
        self.pos: list[tuple[float, float, float]] = []
        self.nrm: list[tuple[float, float, float]] = []
        self.uv: list[tuple[float, float]] = []
        self.col: list[tuple[int, int, int, int]] = []   # sRGB R, G, B, roughness_u8
        self.meta: list[tuple[int, int, int, int]] = []  # mat_id, part_id, emissive_u8, 0
        self.joints: list[tuple[int, int, int, int]] = []
        self.weights: list[tuple[float, float, float, float]] = []
        self.idx: list[int] = []

    def bounds(self) -> tuple[list[float], list[float]]:
        if not self.pos:
            raise GlbError("mesh has zero vertices")
        xs = [p[0] for p in self.pos]
        ys = [p[1] for p in self.pos]
        zs = [p[2] for p in self.pos]
        return [min(xs), min(ys), min(zs)], [max(xs), max(ys), max(zs)]

    def compute_ao(self) -> list[float]:
        bmin, bmax = self.bounds()
        span_y = max(bmax[1] - bmin[1], 1e-4)
        out: list[float] = []
        for (px, py, pz), (nx, ny, nz) in zip(self.pos, self.nrm):
            h = _clamp((py - bmin[1]) / span_y, 0.0, 1.0)
            ao = _clamp(0.58 + 0.27 * _clamp(ny, -1.0, 1.0) + 0.15 * h, 0.25, 1.0)
            out.append(round(ao, 3))
        return out

    def copy(self) -> MeshBuf:
        m = MeshBuf()
        m.pos = list(self.pos)
        m.nrm = list(self.nrm)
        m.uv = list(self.uv)
        m.col = list(self.col)
        m.meta = list(self.meta)
        m.joints = list(self.joints)
        m.weights = list(self.weights)
        m.idx = list(self.idx)
        return m


def _material_props(doc: GlbDoc, mat_idx: int | None) -> tuple[tuple[float, float, float], float, int, int]:
    """Returns (base_rgb_linear, roughness, emissive_u8, mat_id_u8)."""
    if mat_idx is None or mat_idx < 0 or mat_idx >= len(doc.materials):
        return (0.8, 0.8, 0.8), 0.75, 0, 0
    mat = doc.materials[mat_idx]
    pbr = mat.get("pbrMetallicRoughness") or {}
    bcf = pbr.get("baseColorFactor") or [1.0, 1.0, 1.0, 1.0]
    base_rgb = (float(bcf[0]), float(bcf[1]), float(bcf[2]))
    rough = _clamp(float(pbr.get("roughnessFactor", 1.0)), 0.0, 1.0)
    em = mat.get("emissiveFactor") or [0.0, 0.0, 0.0]
    em_peak = max(float(em[0]), float(em[1]), float(em[2])) if len(em) >= 3 else 0.0
    em_u8 = _to_u8(em_peak)
    return base_rgb, rough, em_u8, min(255, max(0, int(mat_idx)))


def _triangulate_indices(raw_idx: list[int], mode: int) -> list[int]:
    if mode == 4:  # TRIANGLES
        n = (len(raw_idx) // 3) * 3
        return raw_idx[:n]
    if mode == 5:  # TRIANGLE_STRIP
        out: list[int] = []
        for i in range(len(raw_idx) - 2):
            if i & 1:
                out.extend((raw_idx[i], raw_idx[i + 2], raw_idx[i + 1]))
            else:
                out.extend((raw_idx[i], raw_idx[i + 1], raw_idx[i + 2]))
        return out
    if mode == 6:  # TRIANGLE_FAN
        out = []
        for i in range(1, len(raw_idx) - 1):
            out.extend((raw_idx[0], raw_idx[i], raw_idx[i + 1]))
        return out
    return []


def _compute_smooth_normals(
    pts: list[tuple[float, float, float]],
    tris: list[int],
) -> list[tuple[float, float, float]]:
    acc = [[0.0, 0.0, 0.0] for _ in range(len(pts))]
    for t in range(0, len(tris), 3):
        i0, i1, i2 = tris[t], tris[t + 1], tris[t + 2]
        ax, ay, az = pts[i0]
        bx, by, bz = pts[i1]
        cx, cy, cz = pts[i2]
        ux, uy, uz = bx - ax, by - ay, bz - az
        vx, vy, vz = cx - ax, cy - ay, cz - az
        nx = uy * vz - uz * vy
        ny = uz * vx - ux * vz
        nz = ux * vy - uy * vx
        for iv in (i0, i1, i2):
            acc[iv][0] += nx
            acc[iv][1] += ny
            acc[iv][2] += nz
    out: list[tuple[float, float, float]] = []
    for nx, ny, nz in acc:
        l2 = nx * nx + ny * ny + nz * nz
        if l2 <= 1e-20:
            out.append((0.0, 1.0, 0.0))
        else:
            inv = 1.0 / math.sqrt(l2)
            out.append((nx * inv, ny * inv, nz * inv))
    return out


def _append_mesh_node(
    doc: GlbDoc,
    node_idx: int,
    xform: Mat4,
    dst: MeshBuf,
    part_id: int,
    joint_remap: list[int] | None,
) -> None:
    nd = doc.nodes[node_idx]
    mesh_idx = nd.get("mesh")
    if mesh_idx is None or mesh_idx < 0 or mesh_idx >= len(doc.meshes):
        return
    mesh = doc.meshes[mesh_idx]
    nm = mat3_normal_matrix(xform)
    flip_winding = mat4_det3(xform) < 0.0

    for prim in mesh.get("primitives") or []:
        mode = int(prim.get("mode", 4))
        if mode not in (4, 5, 6):
            continue
        attrs = prim.get("attributes") or {}
        if "POSITION" not in attrs:
            continue

        pos_raw = doc.read_accessor(int(attrs["POSITION"]))
        nv = len(pos_raw)
        if nv == 0:
            continue

        if "indices" in prim and prim["indices"] is not None:
            idx_raw = [t[0] for t in doc.read_accessor(int(prim["indices"]), as_int=True)]
        else:
            idx_raw = list(range(nv))
        tris = _triangulate_indices(idx_raw, mode)
        if not tris:
            continue

        pts = [mat4_xform_pt(xform, p[0], p[1], p[2]) for p in pos_raw]

        if "NORMAL" in attrs:
            nrm_raw = doc.read_accessor(int(attrs["NORMAL"]))
            if len(nrm_raw) != nv:
                raise GlbError("NORMAL accessor length mismatch")
            nrms = [mat3_xform_nrm(nm, n[0], n[1], n[2]) for n in nrm_raw]
        else:
            nrms = _compute_smooth_normals(pts, tris)

        uv_raw = doc.read_accessor(int(attrs["TEXCOORD_0"])) if "TEXCOORD_0" in attrs else None
        col_raw = doc.read_accessor(int(attrs["COLOR_0"])) if "COLOR_0" in attrs else None
        j_raw = doc.read_accessor(int(attrs["JOINTS_0"]), as_int=True) if "JOINTS_0" in attrs else None
        w_raw = doc.read_accessor(int(attrs["WEIGHTS_0"])) if "WEIGHTS_0" in attrs else None

        base_rgb, rough, em_u8, mat_id = _material_props(doc, prim.get("material"))
        rough_u8 = _to_u8(rough)
        part_u8 = min(255, max(0, part_id))
        base_v = len(dst.pos)

        for i in range(nv):
            px, py, pz = pts[i]
            dst.pos.append((px, py, pz))
            dst.nrm.append(nrms[i])
            if uv_raw is not None and i < len(uv_raw):
                dst.uv.append((float(uv_raw[i][0]), float(uv_raw[i][1])))
            else:
                dst.uv.append((px * 0.5, py * 0.5))

            if col_raw is not None and i < len(col_raw):
                cr = float(col_raw[i][0]) * base_rgb[0]
                cg = float(col_raw[i][1]) * base_rgb[1]
                cb = float(col_raw[i][2]) * base_rgb[2]
            else:
                cr, cg, cb = base_rgb
            dst.col.append((
                _to_u8(_linear_to_srgb(cr)),
                _to_u8(_linear_to_srgb(cg)),
                _to_u8(_linear_to_srgb(cb)),
                rough_u8,
            ))
            dst.meta.append((mat_id, part_u8, em_u8, 0))

            if j_raw is not None and w_raw is not None and joint_remap is not None:
                jr = j_raw[i]
                wr = w_raw[i]
                n_map = len(joint_remap)
                accum: dict[int, float] = {}
                for k in range(4):
                    ji = jr[k]
                    wi = max(0.0, float(wr[k]))
                    if wi <= 0.0:
                        continue
                    mj = joint_remap[ji] if 0 <= ji < n_map else 0
                    accum[mj] = accum.get(mj, 0.0) + wi
                if not accum:
                    dst.joints.append((0, 0, 0, 0))
                    dst.weights.append((1.0, 0.0, 0.0, 0.0))
                else:
                    pairs = sorted(accum.items(), key=lambda kv: -kv[1])[:4]
                    wsum = sum(w for _, w in pairs)
                    inv_w = 1.0 / wsum if wsum > 1e-12 else 0.0
                    js = [0, 0, 0, 0]
                    ws = [0.0, 0.0, 0.0, 0.0]
                    for k, (mj, wi) in enumerate(pairs):
                        js[k] = mj
                        ws[k] = wi * inv_w
                    if wsum <= 1e-12:
                        ws[0] = 1.0
                    dst.joints.append((js[0], js[1], js[2], js[3]))
                    dst.weights.append((ws[0], ws[1], ws[2], ws[3]))
            else:
                dst.joints.append((0, 0, 0, 0))
                dst.weights.append((1.0, 0.0, 0.0, 0.0))

        for t in range(0, len(tris), 3):
            i0, i1, i2 = tris[t], tris[t + 1], tris[t + 2]
            if i0 < 0 or i1 < 0 or i2 < 0 or i0 >= nv or i1 >= nv or i2 >= nv:
                raise GlbError(f"triangle index out of range [0, {nv - 1}]")
            if i0 == i1 or i1 == i2 or i0 == i2:
                continue
            if flip_winding:
                i1, i2 = i2, i1
            ax, ay, az = pts[i0]
            bx, by, bz = pts[i1]
            cx, cy, cz = pts[i2]
            ux, uy, uz = bx - ax, by - ay, bz - az
            vx, vy, vz = cx - ax, cy - ay, cz - az
            kx = uy * vz - uz * vy
            ky = uz * vx - ux * vz
            kz = ux * vy - uy * vx
            if (kx * kx + ky * ky + kz * kz) < 4e-20:
                continue
            dst.idx.extend((base_v + i0, base_v + i1, base_v + i2))


def _cluster_lod(src: MeshBuf, grid_res: int) -> MeshBuf:
    """Simple spatial vertex-clustering decimation with safe copy fallback."""
    if len(src.pos) < 12 or len(src.idx) < 36 or grid_res < 2:
        return src.copy()
    bmin, bmax = src.bounds()
    ext = max(bmax[0] - bmin[0], bmax[1] - bmin[1], bmax[2] - bmin[2], 1e-5)
    inv_cell = float(grid_res) / ext

    cell_to_new: dict[tuple[int, int, int], int] = {}
    old_to_new: list[int] = [0] * len(src.pos)
    sums_p: list[list[float]] = []
    sums_n: list[list[float]] = []
    sums_c: list[list[float]] = []
    counts: list[int] = []
    rep_v: list[int] = []

    for vi, (px, py, pz) in enumerate(src.pos):
        key = (
            int(math.floor((px - bmin[0]) * inv_cell)),
            int(math.floor((py - bmin[1]) * inv_cell)),
            int(math.floor((pz - bmin[2]) * inv_cell)),
        )
        ci = cell_to_new.get(key)
        nx, ny, nz = src.nrm[vi]
        cr, cg, cb, ca = src.col[vi]
        if ci is None:
            ci = len(rep_v)
            cell_to_new[key] = ci
            sums_p.append([px, py, pz])
            sums_n.append([nx, ny, nz])
            sums_c.append([float(cr), float(cg), float(cb), float(ca)])
            counts.append(1)
            rep_v.append(vi)
        else:
            sums_p[ci][0] += px; sums_p[ci][1] += py; sums_p[ci][2] += pz
            sums_n[ci][0] += nx; sums_n[ci][1] += ny; sums_n[ci][2] += nz
            sums_c[ci][0] += cr; sums_c[ci][1] += cg; sums_c[ci][2] += cb; sums_c[ci][3] += ca
            counts[ci] += 1
        old_to_new[vi] = ci

    out = MeshBuf()
    for ci, rv in enumerate(rep_v):
        inv_c = 1.0 / counts[ci]
        out.pos.append((sums_p[ci][0] * inv_c, sums_p[ci][1] * inv_c, sums_p[ci][2] * inv_c))
        nx, ny, nz = sums_n[ci]
        l2 = nx * nx + ny * ny + nz * nz
        if l2 > 1e-20:
            il = 1.0 / math.sqrt(l2)
            out.nrm.append((nx * il, ny * il, nz * il))
        else:
            out.nrm.append(src.nrm[rv])
        out.uv.append(src.uv[rv])
        out.col.append((
            int(round(sums_c[ci][0] * inv_c)),
            int(round(sums_c[ci][1] * inv_c)),
            int(round(sums_c[ci][2] * inv_c)),
            int(round(sums_c[ci][3] * inv_c)),
        ))
        out.meta.append(src.meta[rv])
        out.joints.append(src.joints[rv])
        out.weights.append(src.weights[rv])

    for t in range(0, len(src.idx), 3):
        i0 = old_to_new[src.idx[t]]
        i1 = old_to_new[src.idx[t + 1]]
        i2 = old_to_new[src.idx[t + 2]]
        if i0 == i1 or i1 == i2 or i0 == i2:
            continue
        ax, ay, az = out.pos[i0]
        bx, by, bz = out.pos[i1]
        cx, cy, cz = out.pos[i2]
        ux, uy, uz = bx - ax, by - ay, bz - az
        vx, vy, vz = cx - ax, cy - ay, cz - az
        kx = uy * vz - uz * vy
        ky = uz * vx - ux * vz
        kz = ux * vy - uy * vx
        if (kx * kx + ky * ky + kz * kz) < 4e-20:
            continue
        out.idx.extend((i0, i1, i2))

    if len(out.pos) < 3 or len(out.idx) < 12:
        return src.copy()
    return out


# ---------------------------------------------------------------------------
# 4. Animation Sampling (LINEAR / STEP + slerp -> 3x4 row-major M_metal)
# ---------------------------------------------------------------------------

class _Track:
    def __init__(
        self,
        node: int,
        path: str,
        interp: str,
        times: list[float],
        vals: list[tuple[float, ...]],
    ) -> None:
        self.node = node
        self.path = path
        self.interp = interp
        self.times = times
        self.vals = vals

    def sample(self, t: float) -> tuple[float, ...]:
        ts = self.times
        vs = self.vals
        n = len(ts)
        if n == 1 or t <= ts[0]:
            return vs[0]
        if t >= ts[-1]:
            return vs[-1]
        hi = bisect.bisect_right(ts, t)
        lo = hi - 1
        if self.interp == "STEP":
            return vs[lo]
        dt = ts[hi] - ts[lo]
        u = (t - ts[lo]) / dt if dt > 1e-12 else 0.0
        u = _clamp(u, 0.0, 1.0)
        a = vs[lo]
        b = vs[hi]
        if self.path == "rotation":
            return quat_slerp((a[0], a[1], a[2], a[3]), (b[0], b[1], b[2], b[3]), u)
        return (
            a[0] + (b[0] - a[0]) * u,
            a[1] + (b[1] - a[1]) * u,
            a[2] + (b[2] - a[2]) * u,
        )


def _parse_animation(doc: GlbDoc, anim: dict[str, Any]) -> tuple[list[_Track], float, float]:
    samplers = anim.get("samplers") or []
    tracks: list[_Track] = []
    t_min = math.inf
    t_max = -math.inf
    for ch in anim.get("channels") or []:
        tgt = ch.get("target") or {}
        node = tgt.get("node")
        path = tgt.get("path")
        if node is None or path not in ("translation", "rotation", "scale"):
            continue
        if node < 0 or node >= len(doc.nodes):
            continue
        sidx = int(ch["sampler"])
        if sidx < 0 or sidx >= len(samplers):
            continue
        smp = samplers[sidx]
        interp = str(smp.get("interpolation", "LINEAR")).upper()
        times = [float(x[0]) for x in doc.read_accessor(int(smp["input"]))]
        vals = doc.read_accessor(int(smp["output"]))
        if not times or not vals:
            continue
        if interp == "CUBICSPLINE" and len(vals) == len(times) * 3:
            # Extract keyframe center values (in-tangent, value, out-tangent).
            vals = [vals[i * 3 + 1] for i in range(len(times))]
            interp = "LINEAR"
        if len(vals) < len(times):
            times = times[:len(vals)]
        t_min = min(t_min, times[0])
        t_max = max(t_max, times[-1])
        tracks.append(_Track(int(node), path, interp, times, vals))
    if not tracks or not math.isfinite(t_min) or not math.isfinite(t_max):
        return [], 0.0, 0.0
    return tracks, t_min, max(t_min, t_max)


def _sample_clip(
    doc: GlbDoc,
    anim: dict[str, Any] | None,
    clip_name: str,
    loop: bool,
    default_frames: int,
    fps: float,
    kept_joints: list[int],
    kept_ibms: list[Mat4],
    inv_mesh_world: Mat4,
    user_xform: Mat4,
    inv_user_xform: Mat4,
) -> dict[str, Any]:
    bone_count = max(1, len(kept_joints))
    if anim is None or not kept_joints:
        ident_3x4 = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0]
        return {
            "name": clip_name,
            "fps": _round_f(fps, 3),
            "frames": default_frames,
            "loop": loop,
            "bones": ident_3x4 * (default_frames * bone_count),
        }

    tracks, t_min, t_max = _parse_animation(doc, anim)
    dur = max(0.0, t_max - t_min)
    if dur <= 1e-6:
        frames = 1
    elif loop:
        frames = max(1, min(1024, int(round(dur * fps))))
    else:
        frames = max(1, min(1024, int(round(dur * fps)) + 1))

    # Pre-multiply left side: U * inv(meshWorld) and right side: IBM * inv(U).
    left_m = mat4_mul(user_xform, inv_mesh_world)
    right_ms = [mat4_mul(ibm, inv_user_xform) for ibm in kept_ibms]

    bones_out: list[float] = []
    n_nodes = len(doc.nodes)
    cur_t = list(doc.rest_t)
    cur_r = list(doc.rest_r)
    cur_s = list(doc.rest_s)
    locals_m = list(doc.rest_local)
    dirty_nodes = sorted({tr.node for tr in tracks})

    for f in range(frames):
        t = t_min + (float(f) / fps)
        if t > t_max:
            t = t_max
        for ni in dirty_nodes:
            cur_t[ni] = doc.rest_t[ni]
            cur_r[ni] = doc.rest_r[ni]
            cur_s[ni] = doc.rest_s[ni]
        for tr in tracks:
            v = tr.sample(t)
            if tr.path == "translation":
                cur_t[tr.node] = (v[0], v[1], v[2])
            elif tr.path == "rotation":
                cur_r[tr.node] = (v[0], v[1], v[2], v[3])
            else:
                cur_s[tr.node] = (v[0], v[1], v[2])
        for ni in dirty_nodes:
            locals_m[ni] = mat4_from_trs(cur_t[ni], cur_r[ni], cur_s[ni])

        world = doc.eval_world(locals_m) if n_nodes > 0 else []
        for bi, jnode in enumerate(kept_joints):
            m = mat4_mul(mat4_mul(left_m, world[jnode]), right_ms[bi])
            for k in range(12):
                bones_out.append(_round_f(m[k], 5))

    return {
        "name": clip_name,
        "fps": _round_f(fps, 3),
        "frames": frames,
        "loop": loop,
        "bones": bones_out,
    }


def _match_clips(anims: list[dict[str, Any]]) -> list[int | None]:
    """Maps GLB animations to the 4 canonical slots: idle, run, attack, hit."""
    assigned: list[int | None] = [None, None, None, None]
    used: set[int] = set()
    names = [str(a.get("name", "")).strip().lower() for a in anims]

    # Pass 1: exact canonical match.
    for si, (cname, _, _) in enumerate(CLIP_SPECS):
        for ai, an in enumerate(names):
            if ai not in used and an == cname:
                assigned[si] = ai
                used.add(ai)
                break

    # Pass 2: alias substring match.
    for si, (cname, _, _) in enumerate(CLIP_SPECS):
        if assigned[si] is not None:
            continue
        for kw in CLIP_ALIASES[cname]:
            hit = next((ai for ai, an in enumerate(names) if ai not in used and kw in an), None)
            if hit is not None:
                assigned[si] = hit
                used.add(hit)
                break

    # Pass 3: fill remaining slots with any unused animations in file order.
    rem = [ai for ai in range(len(anims)) if ai not in used]
    for si in range(4):
        if assigned[si] is None and rem:
            assigned[si] = rem.pop(0)

    # Pass 4: pad still-empty slots with idle (or first available animation).
    fallback = assigned[0] if assigned[0] is not None else (0 if anims else None)
    for si in range(4):
        if assigned[si] is None:
            assigned[si] = fallback
    return assigned


# ---------------------------------------------------------------------------
# 5. Prop (.pjson) & Creature (.cjson) Converters
# ---------------------------------------------------------------------------

def convert_prop(
    doc: GlbDoc,
    name: str,
    scale: float = 1.0,
    rotate_y: float = 0.0,
    auto_ground: bool = True,
) -> dict[str, Any]:
    if not math.isfinite(scale) or scale <= 0.0:
        raise GlbError(f"--scale must be > 0, got {scale!r}")
    user_m = mat4_rot_y_scale(rotate_y, scale)
    mb = MeshBuf()
    part_id = 0
    for ni in doc.active_scene_nodes():
        if "mesh" in doc.nodes[ni]:
            xf = mat4_mul(user_m, doc.rest_world[ni])
            _append_mesh_node(doc, ni, xf, mb, part_id, None)
            part_id += 1

    if len(mb.pos) < 3 or len(mb.idx) < 3:
        raise GlbError("GLB contains no valid triangle geometry for prop export")
    if len(mb.pos) > PROP_MAX_VERTS:
        raise GlbError(f"prop vertex count {len(mb.pos)} exceeds limit {PROP_MAX_VERTS}")
    if len(mb.idx) > PROP_MAX_INDICES:
        raise GlbError(f"prop index count {len(mb.idx)} exceeds limit {PROP_MAX_INDICES}")

    bmin, bmax = mb.bounds()
    if auto_ground and abs(bmin[1]) > 1e-6:
        dy = -bmin[1]
        mb.pos = [(x, y + dy, z) for (x, y, z) in mb.pos]
        bmin[1] = 0.0
        bmax[1] += dy

    ao = mb.compute_ao()
    positions: list[float] = []
    normals: list[float] = []
    uvs: list[float] = []
    colors: list[int] = []
    meta: list[int] = []
    for i in range(len(mb.pos)):
        px, py, pz = mb.pos[i]
        nx, ny, nz = mb.nrm[i]
        u, v = mb.uv[i]
        positions.extend((_round_f(px), _round_f(py), _round_f(pz)))
        normals.extend((_round_f(nx), _round_f(ny), _round_f(nz)))
        uvs.extend((_round_f(u, 4), _round_f(v, 4)))
        colors.extend(mb.col[i])
        meta.extend(mb.meta[i])

    return {
        "version": 1,
        "name": name,
        "bounds_min": [_round_f(v) for v in bmin],
        "bounds_max": [_round_f(v) for v in bmax],
        "positions": positions,
        "normals": normals,
        "uvs": uvs,
        "ao": ao,
        "colors": colors,
        "meta": meta,
        "indices": mb.idx,
    }


_LOD_RE = re.compile(r"(?:^|[_\-\s.])lod\s*([012])(?:$|[_\-\s.])", re.IGNORECASE)


def _detect_lod_slot(doc: GlbDoc, node_idx: int) -> int | None:
    nd = doc.nodes[node_idx]
    for cand in (nd.get("name"), doc.meshes[nd["mesh"]].get("name")):
        if isinstance(cand, str):
            m = _LOD_RE.search(cand)
            if m:
                return int(m.group(1))
    return None


def _build_skin_tables(
    doc: GlbDoc,
    skin_idx: int | None,
) -> tuple[list[int], list[Mat4], list[int], list[str]]:
    if skin_idx is None or skin_idx < 0 or skin_idx >= len(doc.skins):
        return [], [], [], ["root"]
    skin = doc.skins[skin_idx]
    joints = [int(j) for j in (skin.get("joints") or [])]
    if not joints:
        return [], [], [], ["root"]

    if "inverseBindMatrices" in skin and skin["inverseBindMatrices"] is not None:
        raw_ibms = doc.read_accessor(int(skin["inverseBindMatrices"]))
        if len(raw_ibms) < len(joints):
            raise GlbError("skin.inverseBindMatrices shorter than skin.joints")
        ibms = [mat4_from_col_major(raw_ibms[i]) for i in range(len(joints))]
    else:
        ibms = [MAT4_IDENT] * len(joints)

    if len(joints) <= BCR_MAX_BONES:
        kept_joints = joints
        kept_ibms = ibms
        remap = list(range(len(joints)))
    else:
        print(
            f"warning: skin has {len(joints)} joints (> {BCR_MAX_BONES}); "
            f"collapsing extras onto nearest kept ancestor",
            file=sys.stderr,
        )
        kept_joints = joints[:BCR_MAX_BONES]
        kept_ibms = ibms[:BCR_MAX_BONES]
        node_to_kept = {jn: ki for ki, jn in enumerate(kept_joints)}
        remap = []
        for jn in joints:
            cur = jn
            target = 0
            while cur >= 0:
                if cur in node_to_kept:
                    target = node_to_kept[cur]
                    break
                cur = doc.parent[cur]
            remap.append(target)

    names = [str(doc.nodes[jn].get("name") or f"bone_{i}") for i, jn in enumerate(kept_joints)]
    return kept_joints, kept_ibms, remap, names


def _meshbuf_to_cjson_lod(mb: MeshBuf, lod_idx: int) -> dict[str, Any]:
    if len(mb.pos) > BCR_MAX_VERTS_PER_LOD:
        raise GlbError(f"LOD{lod_idx} has {len(mb.pos)} verts (max {BCR_MAX_VERTS_PER_LOD})")
    ao = mb.compute_ao()
    positions: list[float] = []
    normals: list[float] = []
    colors: list[int] = []
    joints: list[int] = []
    weights: list[float] = []
    meta: list[int] = []
    for i in range(len(mb.pos)):
        px, py, pz = mb.pos[i]
        nx, ny, nz = mb.nrm[i]
        positions.extend((_round_f(px), _round_f(py), _round_f(pz)))
        normals.extend((_round_f(nx), _round_f(ny), _round_f(nz)))
        colors.extend(mb.col[i])
        joints.extend(mb.joints[i])
        w = mb.weights[i]
        weights.extend((_round_f(w[0], 4), _round_f(w[1], 4), _round_f(w[2], 4), _round_f(w[3], 4)))
        meta.extend(mb.meta[i])
    return {
        "lod": lod_idx,
        "positions": positions,
        "normals": normals,
        "ao": ao,
        "colors": colors,
        "joints": joints,
        "weights": weights,
        "meta": meta,
        "indices": mb.idx,
    }


def convert_creature(
    doc: GlbDoc,
    name: str,
    arch: int,
    scale: float = 1.0,
    rotate_y: float = 0.0,
    fps: float = 24.0,
    auto_ground: bool = True,
) -> dict[str, Any]:
    if not (0 <= arch < BCR_ARCH_COUNT):
        raise GlbError(f"--arch must be in 0..{BCR_ARCH_COUNT - 1}, got {arch}")
    if not math.isfinite(scale) or scale <= 0.0:
        raise GlbError(f"--scale must be > 0, got {scale!r}")
    if not math.isfinite(fps) or fps <= 0.0:
        raise GlbError(f"--fps must be > 0, got {fps!r}")

    mesh_nodes = [ni for ni in doc.active_scene_nodes() if "mesh" in doc.nodes[ni]]
    if not mesh_nodes:
        raise GlbError("GLB contains no mesh nodes")

    # Prefer the first skinned mesh node's skin.
    skin_idx: int | None = None
    ref_mesh_node = mesh_nodes[0]
    for ni in mesh_nodes:
        if "skin" in doc.nodes[ni]:
            skin_idx = int(doc.nodes[ni]["skin"])
            ref_mesh_node = ni
            break

    kept_joints, kept_ibms, joint_remap, bone_names = _build_skin_tables(doc, skin_idx)
    bone_count = max(1, len(kept_joints))
    ref_mesh_world = doc.rest_world[ref_mesh_node] if skin_idx is not None else MAT4_IDENT
    inv_mesh_world = mat4_inv(ref_mesh_world)

    lod_groups: list[list[int]] = [[], [], []]
    untagged: list[int] = []
    for ni in mesh_nodes:
        slot = _detect_lod_slot(doc, ni)
        if slot is not None:
            lod_groups[slot].append(ni)
        else:
            untagged.append(ni)
    if not lod_groups[0]:
        lod_groups[0] = untagged if untagged else (lod_groups[1] or lod_groups[2])
    elif untagged:
        lod_groups[0].extend(untagged)

    base_user = mat4_rot_y_scale(rotate_y, scale)
    lods: list[MeshBuf | None] = [None, None, None]
    for li in range(3):
        if not lod_groups[li]:
            continue
        mb = MeshBuf()
        for pi, ni in enumerate(lod_groups[li]):
            # Skinned vertices are already in mesh-local bind space; bring into ref_mesh_node space.
            if "skin" in doc.nodes[ni] and int(doc.nodes[ni]["skin"]) == skin_idx:
                rel = mat4_mul(inv_mesh_world, doc.rest_world[ni])
                xf = mat4_mul(base_user, rel)
                rmap = joint_remap
            else:
                xf = mat4_mul(base_user, doc.rest_world[ni])
                rmap = None
            _append_mesh_node(doc, ni, xf, mb, pi, rmap)
        if len(mb.pos) >= 3 and len(mb.idx) >= 3:
            lods[li] = mb

    if lods[0] is None:
        raise GlbError("GLB contains no valid triangle geometry for creature LOD0")

    bmin, bmax = lods[0].bounds()
    ground_dy = 0.0
    if auto_ground and abs(bmin[1]) > 1e-6:
        ground_dy = -bmin[1]
        for mb in lods:
            if mb is not None:
                mb.pos = [(x, y + ground_dy, z) for (x, y, z) in mb.pos]
        bmin[1] = 0.0
        bmax[1] += ground_dy

    user_xform = mat4_mul(mat4_translate(0.0, ground_dy, 0.0), base_user)
    inv_user_xform = mat4_inv(user_xform)

    # Synthesize missing LOD1 / LOD2 via vertex clustering (with copy fallback).
    if lods[1] is None:
        lods[1] = _cluster_lod(lods[0], 20)
    if lods[2] is None:
        lods[2] = _cluster_lod(lods[1], 11)

    assert lods[0] is not None and lods[1] is not None and lods[2] is not None

    # Bounds, capsule radius/height, and head bone heuristic.
    height = max(0.05, bmax[1] - bmin[1])
    rx = 0.5 * (bmax[0] - bmin[0])
    rz = 0.5 * (bmax[2] - bmin[2])
    radius = max(0.05, min(max(rx, rz), 0.5 * (rx + rz) * 1.15))

    head_bone = 0
    if kept_joints:
        low_names = [bn.lower() for bn in bone_names]
        found = next((i for i, bn in enumerate(low_names) if bn == "head"), None)
        if found is None:
            for kw in ("head", "skull", "cranium"):
                found = next((i for i, bn in enumerate(low_names) if kw in bn), None)
                if found is not None:
                    break
        if found is None:
            # Fallback: highest joint in rest pose.
            best_y = -math.inf
            for i, jn in enumerate(kept_joints):
                jy = doc.rest_world[jn][7]
                if jy > best_y:
                    best_y = jy
                    found = i
        head_bone = int(found or 0)
        jm = mat4_mul(user_xform, mat4_mul(inv_mesh_world, doc.rest_world[kept_joints[head_bone]]))
        head_local = [_round_f(jm[3]), _round_f(jm[7]), _round_f(jm[11])]
    else:
        head_local = [0.0, _round_f(bmin[1] + 0.8 * height), _round_f(0.25 * bmax[2])]
    head_radius = _round_f(max(0.08, min(0.8, 0.24 * height)), 4)

    # Map & sample the 4 canonical clips (idle, run, attack, hit).
    slot_anims = _match_clips(doc.animations)
    clips: list[dict[str, Any]] = []
    for si, (cname, loop, def_frames) in enumerate(CLIP_SPECS):
        ai = slot_anims[si]
        anim_obj = doc.animations[ai] if ai is not None else None
        clips.append(_sample_clip(
            doc, anim_obj, cname, loop, def_frames, fps,
            kept_joints, kept_ibms, inv_mesh_world, user_xform, inv_user_xform,
        ))

    return {
        "version": 1,
        "name": name,
        "arch": arch,
        "bone_count": bone_count,
        "bone_names": bone_names,
        "head_bone": head_bone,
        "head_local": head_local,
        "head_radius": head_radius,
        "bounds_min": [_round_f(v) for v in bmin],
        "bounds_max": [_round_f(v) for v in bmax],
        "radius": _round_f(radius, 4),
        "height": _round_f(height, 4),
        "clips": clips,
        "lods": [
            _meshbuf_to_cjson_lod(lods[0], 0),
            _meshbuf_to_cjson_lod(lods[1], 1),
            _meshbuf_to_cjson_lod(lods[2], 2),
        ],
    }


def _write_json_atomic(path: Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    try:
        with tmp.open("w", encoding="utf-8") as fh:
            json.dump(data, fh, separators=(",", ":"), allow_nan=False)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Zero-dependency glTF 2.0 .glb -> .pjson / .cjson importer for bow.",
    )
    ap.add_argument("input", nargs="?", help="Input .glb file path")
    ap.add_argument("--in", dest="in_flag", default=None, help="Input .glb file path (alias)")
    ap.add_argument("-o", "--out", dest="out_path", default=None, help="Output .pjson or .cjson path")
    ap.add_argument("--mode", choices=("prop", "creature"), required=True, help="Target asset mode")
    ap.add_argument("--arch", type=int, default=0, help="Creature archetype slot 0..7 (--mode creature)")
    ap.add_argument("--name", default=None, help="Asset name (defaults to input stem)")
    ap.add_argument("--scale", type=float, default=1.0, help="Uniform scale multiplier (default 1.0)")
    ap.add_argument("--rotate-y", type=float, default=0.0, help="Yaw rotation in degrees around +Y")
    ap.add_argument("--fps", type=float, default=24.0, help="Animation sample rate in Hz (default 24)")
    ap.add_argument("--no-ground", action="store_true", help="Disable auto-grounding bounds_min.y to 0")
    ap.add_argument("--quiet", action="store_true", help="Suppress summary line on stdout")
    args = ap.parse_args(argv)

    src_str = args.input or args.in_flag
    if not src_str:
        ap.error("an input .glb path is required")
    in_path = Path(src_str)
    if not in_path.is_file():
        print(f"error: input file not found: {in_path}", file=sys.stderr)
        return 1

    ext = ".pjson" if args.mode == "prop" else ".cjson"
    out_path = Path(args.out_path) if args.out_path else in_path.with_suffix(ext)
    name = args.name or in_path.stem

    try:
        doc = GlbDoc.load(in_path)
        if args.mode == "prop":
            data = convert_prop(
                doc, name=name, scale=args.scale,
                rotate_y=args.rotate_y, auto_ground=not args.no_ground,
            )
            _write_json_atomic(out_path, data)
            if not args.quiet:
                nv = len(data["positions"]) // 3
                nt = len(data["indices"]) // 3
                print(
                    f"imported prop {name}: {nv} verts, {nt} tris, "
                    f"bounds={data['bounds_min']}..{data['bounds_max']} -> {out_path}"
                )
        else:
            data = convert_creature(
                doc, name=name, arch=args.arch, scale=args.scale,
                rotate_y=args.rotate_y, fps=args.fps, auto_ground=not args.no_ground,
            )
            _write_json_atomic(out_path, data)
            if not args.quiet:
                lstr = ", ".join(
                    f"L{ld['lod']}:{len(ld['positions'])//3}v/{len(ld['indices'])//3}t"
                    for ld in data["lods"]
                )
                cstr = ", ".join(f"{c['name']}:{c['frames']}f" for c in data["clips"])
                print(
                    f"imported creature {name} (arch {args.arch}): {data['bone_count']} bones, "
                    f"[{lstr}], clips=[{cstr}], "
                    f"bounds={data['bounds_min']}..{data['bounds_max']} -> {out_path}"
                )
    except GlbError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
