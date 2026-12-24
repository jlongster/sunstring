#!/usr/bin/env python3
"""
bow / SUNSTRING — Zero-Dependency .cjson / .pjson -> glTF 2.0 Binary (.glb) Exporter

Pure Python 3 stdlib (no numpy, no pygltflib). Exact bidirectional counterpart to
`bow/tools/import_glb.py`:
  - `.cjson` -> skinned, animated `.glb` (POSITION, NORMAL, COLOR_0, JOINTS_0,
    WEIGHTS_0, indices, skin + inverseBindMatrices, bone node hierarchy, all
    animation clips with LINEAR translation/rotation/scale samplers, custom
    per-vertex metadata attributes, and `extras.sunstring`).
  - `.pjson` -> static `.glb` (POSITION, NORMAL, TEXCOORD_0, COLOR_0, indices,
    PBR material with metallicFactor/roughnessFactor, custom per-vertex metadata
    attributes, and `extras.sunstring`).

Coordinate space:
  - Default (`gltf_yup`): right-handed +Y up, +Z forward — matches glTF 2.0,
    `bow`'s Metal space, and `import_glb.py` directly (exact inverse).
  - `--blender-coords` (`blender_zup`): right-handed +Z up, -Y forward
    (`(x, y, z) -> (x, -z, y)`), for importers with "+Y Up" disabled.

Usage:
    python3 bow/tools/export_glb.py bow/assets/creatures/ash_wolf/ash_wolf.cjson -o ash_wolf.glb --validate
    python3 bow/tools/export_glb.py bow/assets/creatures/ash_wolf/ash_wolf.cjson --lod all -o ash_wolf.glb
    python3 bow/tools/export_glb.py bow/assets/props_ruins/watcher_statue.pjson -o watcher_statue.glb --validate
    python3 bow/tools/export_glb.py --batch bow/assets --out-dir /tmp/opencode/glb_out --validate
"""

from __future__ import annotations

import argparse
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

GL_BYTE = 5120
GL_UNSIGNED_BYTE = 5121
GL_SHORT = 5122
GL_UNSIGNED_SHORT = 5123
GL_UNSIGNED_INT = 5125
GL_FLOAT = 5126

GL_ARRAY_BUFFER = 34962
GL_ELEMENT_ARRAY_BUFFER = 34963

COMP_INFO: dict[int, tuple[str, int, bool, bool]] = {
    GL_BYTE: ("b", 1, True, False),
    GL_UNSIGNED_BYTE: ("B", 1, False, False),
    GL_SHORT: ("h", 2, True, False),
    GL_UNSIGNED_SHORT: ("H", 2, False, False),
    GL_UNSIGNED_INT: ("I", 4, False, False),
    GL_FLOAT: ("f", 4, True, True),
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

# +90 deg around +X: (x, y, z)_yup -> (x, -z, y)_zup (det = +1, right-handed).
MAT4_YUP_TO_ZUP: Mat4 = (
    1.0, 0.0,  0.0, 0.0,
    0.0, 0.0, -1.0, 0.0,
    0.0, 1.0,  0.0, 0.0,
    0.0, 0.0,  0.0, 1.0,
)
MAT4_ZUP_TO_YUP: Mat4 = (
    1.0,  0.0, 0.0, 0.0,
    0.0,  0.0, 1.0, 0.0,
    0.0, -1.0, 0.0, 0.0,
    0.0,  0.0, 0.0, 1.0,
)

_F32 = struct.Struct("<f")


class ExportError(ValueError):
    """Raised when an input asset or produced .glb is invalid."""


# ---------------------------------------------------------------------------
# 1. Scalar, Color, Vector, Quaternion & Row-Major 4x4 Matrix Math
# ---------------------------------------------------------------------------

def _clamp(v: float, lo: float, hi: float) -> float:
    return lo if v < lo else (hi if v > hi else v)


def _req_finite(v: Any, ctx: str) -> float:
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        raise ExportError(f"{ctx}: expected number, got {type(v).__name__}")
    f = float(v)
    if not math.isfinite(f):
        raise ExportError(f"{ctx}: non-finite float {v!r}")
    return f


def _req_u8(v: Any, ctx: str) -> int:
    f = _req_finite(v, ctx)
    iv = int(round(f))
    if iv < 0 or iv > 255:
        raise ExportError(f"{ctx}: value {v!r} out of [0, 255]")
    return iv


def _f32(v: float) -> float:
    """Rounds a Python float64 to its exact IEEE-754 binary32 value."""
    return _F32.unpack(_F32.pack(v))[0]


def _srgb_to_linear(c: float) -> float:
    """Exact inverse of import_glb.py's _linear_to_srgb."""
    c = _clamp(c, 0.0, 1.0)
    if c <= 0.04045:
        return c / 12.92
    return ((c + 0.055) / 1.055) ** 2.4


# Precomputed LUT for u8 sRGB -> linear float.
_SRGB_U8_TO_LIN: tuple[float, ...] = tuple(_srgb_to_linear(i / 255.0) for i in range(256))


def _norm3(x: float, y: float, z: float) -> tuple[float, float, float]:
    l2 = x * x + y * y + z * z
    if l2 <= 1e-20 or not math.isfinite(l2):
        return (0.0, 1.0, 0.0)
    inv = 1.0 / math.sqrt(l2)
    return (x * inv, y * inv, z * inv)


def _quat_norm(q: tuple[float, float, float, float]) -> tuple[float, float, float, float]:
    x, y, z, w = q
    l2 = x * x + y * y + z * z + w * w
    if l2 <= 1e-20 or not math.isfinite(l2):
        return (0.0, 0.0, 0.0, 1.0)
    inv = 1.0 / math.sqrt(l2)
    return (x * inv, y * inv, z * inv, w * inv)


def _mat4_translate(tx: float, ty: float, tz: float) -> Mat4:
    return (
        1.0, 0.0, 0.0, tx,
        0.0, 1.0, 0.0, ty,
        0.0, 0.0, 1.0, tz,
        0.0, 0.0, 0.0, 1.0,
    )


def _mat4_from_3x4(vals: list[Any], base: int, ctx: str) -> Mat4:
    return (
        _req_finite(vals[base + 0], ctx), _req_finite(vals[base + 1], ctx),
        _req_finite(vals[base + 2], ctx), _req_finite(vals[base + 3], ctx),
        _req_finite(vals[base + 4], ctx), _req_finite(vals[base + 5], ctx),
        _req_finite(vals[base + 6], ctx), _req_finite(vals[base + 7], ctx),
        _req_finite(vals[base + 8], ctx), _req_finite(vals[base + 9], ctx),
        _req_finite(vals[base + 10], ctx), _req_finite(vals[base + 11], ctx),
        0.0, 0.0, 0.0, 1.0,
    )


def _mat4_to_col_major(m: Mat4) -> tuple[float, ...]:
    return (
        m[0], m[4], m[8],  m[12],
        m[1], m[5], m[9],  m[13],
        m[2], m[6], m[10], m[14],
        m[3], m[7], m[11], m[15],
    )


def _mat4_mul(a: Mat4, b: Mat4) -> Mat4:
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


def _mat4_det3(m: Mat4) -> float:
    return (
        m[0] * (m[5] * m[10] - m[6] * m[9])
        - m[1] * (m[4] * m[10] - m[6] * m[8])
        + m[2] * (m[4] * m[9] - m[5] * m[8])
    )


def _mat4_inv_affine(m: Mat4) -> Mat4:
    """Fast inverse for affine row-major 4x4 matrix; identity if near-singular."""
    a, b, c, tx = m[0], m[1], m[2], m[3]
    d, e, f, ty = m[4], m[5], m[6], m[7]
    g, h, i, tz = m[8], m[9], m[10], m[11]
    c00 = e * i - f * h
    c01 = c * h - b * i
    c02 = b * f - c * e
    c10 = f * g - d * i
    c11 = a * i - c * g
    c12 = c * d - a * f
    c20 = d * h - e * g
    c21 = b * g - a * h
    c22 = a * e - b * d
    det = a * c00 + b * c10 + c * c20
    if abs(det) < 1e-18 or not math.isfinite(det):
        return MAT4_IDENT
    inv = 1.0 / det
    r00, r01, r02 = c00 * inv, c01 * inv, c02 * inv
    r10, r11, r12 = c10 * inv, c11 * inv, c12 * inv
    r20, r21, r22 = c20 * inv, c21 * inv, c22 * inv
    return (
        r00, r01, r02, -(r00 * tx + r01 * ty + r02 * tz),
        r10, r11, r12, -(r10 * tx + r11 * ty + r12 * tz),
        r20, r21, r22, -(r20 * tx + r21 * ty + r22 * tz),
        0.0, 0.0, 0.0, 1.0,
    )


def _mat4_decompose_trs(
    m: Mat4,
) -> tuple[tuple[float, float, float], tuple[float, float, float, float], tuple[float, float, float]]:
    t = (m[3], m[7], m[11])
    sx = math.sqrt(m[0] * m[0] + m[4] * m[4] + m[8] * m[8])
    sy = math.sqrt(m[1] * m[1] + m[5] * m[5] + m[9] * m[9])
    sz = math.sqrt(m[2] * m[2] + m[6] * m[6] + m[10] * m[10])
    if _mat4_det3(m) < 0.0:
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
    return t, _quat_norm(q), (sx, sy, sz)


def _xform_vec3(x: float, y: float, z: float, blender_coords: bool) -> tuple[float, float, float]:
    return (x, -z, y) if blender_coords else (x, y, z)


def _xform_mat4(m: Mat4, blender_coords: bool) -> Mat4:
    if not blender_coords:
        return m
    return _mat4_mul(_mat4_mul(MAT4_YUP_TO_ZUP, m), MAT4_ZUP_TO_YUP)


# ---------------------------------------------------------------------------
# 2. GLB Binary Buffer Builder
# ---------------------------------------------------------------------------

class _GlbBuilder:
    def __init__(self) -> None:
        self.bin = bytearray()
        self.buffer_views: list[dict[str, Any]] = []
        self.accessors: list[dict[str, Any]] = []

    def _align4(self) -> None:
        rem = len(self.bin) & 3
        if rem:
            self.bin.extend(b"\x00" * (4 - rem))

    def add_accessor_bytes(
        self,
        raw: bytes,
        component_type: int,
        acc_type: str,
        count: int,
        *,
        target: int | None = None,
        normalized: bool = False,
        with_minmax: bool = False,
        name: str | None = None,
    ) -> int:
        fmt_ch, csize, _, is_float = COMP_INFO[component_type]
        ncomp = TYPE_COUNT[acc_type]
        expected = count * ncomp * csize
        if len(raw) != expected:
            raise ExportError(f"accessor {name or acc_type}: expected {expected} B, got {len(raw)} B")

        self._align4()
        offset = len(self.bin)
        self.bin.extend(raw)
        bv: dict[str, Any] = {
            "buffer": 0,
            "byteOffset": offset,
            "byteLength": len(raw),
        }
        if target is not None:
            bv["target"] = target
        bv_idx = len(self.buffer_views)
        self.buffer_views.append(bv)

        acc: dict[str, Any] = {
            "bufferView": bv_idx,
            "componentType": component_type,
            "count": count,
            "type": acc_type,
        }
        if normalized:
            acc["normalized"] = True
        if name:
            acc["name"] = name

        if with_minmax and count > 0:
            # Compute min/max from the exact packed binary representation.
            st = struct.Struct(f"<{ncomp}{fmt_ch}")
            it = st.iter_unpack(raw)
            first = next(it)
            mins = list(first)
            maxs = list(first)
            for tup in it:
                for k in range(ncomp):
                    v = tup[k]
                    if v < mins[k]:
                        mins[k] = v
                    if v > maxs[k]:
                        maxs[k] = v
            if is_float:
                for k in range(ncomp):
                    if not (math.isfinite(mins[k]) and math.isfinite(maxs[k])):
                        raise ExportError(f"accessor {name or acc_type}: non-finite min/max")
                    if mins[k] == 0.0:
                        mins[k] = 0.0
                    if maxs[k] == 0.0:
                        maxs[k] = 0.0
            acc["min"] = mins
            acc["max"] = maxs

        acc_idx = len(self.accessors)
        self.accessors.append(acc)
        return acc_idx

    def add_floats(
        self,
        flat: list[float],
        acc_type: str,
        *,
        target: int | None = None,
        with_minmax: bool = False,
        name: str | None = None,
    ) -> int:
        ncomp = TYPE_COUNT[acc_type]
        if len(flat) % ncomp != 0:
            raise ExportError(f"accessor {name or acc_type}: length {len(flat)} not divisible by {ncomp}")
        count = len(flat) // ncomp
        raw = struct.pack(f"<{len(flat)}f", *flat) if flat else b""
        return self.add_accessor_bytes(
            raw, GL_FLOAT, acc_type, count,
            target=target, with_minmax=with_minmax, name=name,
        )

    def add_indices(self, indices: list[int], vcount: int, name: str | None = None) -> int:
        if vcount < 65535:
            ctype, ch = GL_UNSIGNED_SHORT, "H"
        else:
            ctype, ch = GL_UNSIGNED_INT, "I"
        raw = struct.pack(f"<{len(indices)}{ch}", *indices) if indices else b""
        return self.add_accessor_bytes(
            raw, ctype, "SCALAR", len(indices),
            target=GL_ELEMENT_ARRAY_BUFFER, with_minmax=True, name=name,
        )

    def finish(self, gltf: dict[str, Any]) -> bytes:
        self._align4()
        bin_bytes = bytes(self.bin)
        if bin_bytes:
            gltf["buffers"] = [{"byteLength": len(bin_bytes)}]
        if self.buffer_views:
            gltf["bufferViews"] = self.buffer_views
        if self.accessors:
            gltf["accessors"] = self.accessors

        json_bytes = json.dumps(gltf, separators=(",", ":"), allow_nan=False).encode("utf-8")
        jpad = (4 - (len(json_bytes) & 3)) & 3
        if jpad:
            json_bytes += b" " * jpad

        total_len = 12 + 8 + len(json_bytes) + (8 + len(bin_bytes) if bin_bytes else 0)
        out = bytearray(total_len)
        struct.pack_into("<III", out, 0, GLB_MAGIC, GLB_VERSION, total_len)
        off = 12
        struct.pack_into("<II", out, off, len(json_bytes), GLB_CHUNK_JSON)
        off += 8
        out[off:off + len(json_bytes)] = json_bytes
        off += len(json_bytes)
        if bin_bytes:
            struct.pack_into("<II", out, off, len(bin_bytes), GLB_CHUNK_BIN)
            off += 8
            out[off:off + len(bin_bytes)] = bin_bytes
        return bytes(out)


# ---------------------------------------------------------------------------
# 3. Shared Mesh Primitive Encoding (Positions, Normals, Colors, Metadata)
# ---------------------------------------------------------------------------

def _encode_mesh_primitive(
    b: _GlbBuilder,
    *,
    label: str,
    positions: list[Any],
    normals: list[Any] | None,
    uvs: list[Any] | None,
    ao: list[Any] | None,
    colors: list[Any] | None,
    meta: list[Any] | None,
    indices: list[Any],
    joints: list[Any] | None = None,
    weights: list[Any] | None = None,
    bone_count: int = 0,
    blender_coords: bool = False,
    color_format: str = "float",
    material_idx: int = 0,
    lod_idx: int | None = None,
) -> tuple[dict[str, Any], dict[str, Any]]:
    if not isinstance(positions, list) or len(positions) % 3 != 0 or len(positions) < 9:
        raise ExportError(f"{label}.positions: expected non-empty multiple of 3 (>= 9)")
    nv = len(positions) // 3

    if normals is not None and (not isinstance(normals, list) or len(normals) != nv * 3):
        raise ExportError(f"{label}.normals: expected {nv * 3} floats")
    if uvs is not None and (not isinstance(uvs, list) or len(uvs) != nv * 2):
        raise ExportError(f"{label}.uvs: expected {nv * 2} floats")
    if ao is not None and (not isinstance(ao, list) or len(ao) != nv):
        raise ExportError(f"{label}.ao: expected {nv} floats")
    if colors is not None and (not isinstance(colors, list) or len(colors) != nv * 4):
        raise ExportError(f"{label}.colors: expected {nv * 4} u8 values")
    if meta is not None and (not isinstance(meta, list) or len(meta) != nv * 4):
        raise ExportError(f"{label}.meta: expected {nv * 4} u8 values")
    if not isinstance(indices, list) or len(indices) % 3 != 0 or len(indices) == 0:
        raise ExportError(f"{label}.indices: expected non-empty multiple of 3")

    pos_flat: list[float] = []
    nrm_flat: list[float] = []
    for i in range(nv):
        p3 = i * 3
        px = _req_finite(positions[p3], f"{label}.positions[{p3}]")
        py = _req_finite(positions[p3 + 1], f"{label}.positions[{p3 + 1}]")
        pz = _req_finite(positions[p3 + 2], f"{label}.positions[{p3 + 2}]")
        pos_flat.extend(_xform_vec3(px, py, pz, blender_coords))
        if normals is not None:
            nx = _req_finite(normals[p3], f"{label}.normals[{p3}]")
            ny = _req_finite(normals[p3 + 1], f"{label}.normals[{p3 + 1}]")
            nz = _req_finite(normals[p3 + 2], f"{label}.normals[{p3 + 2}]")
            nx, ny, nz = _xform_vec3(nx, ny, nz, blender_coords)
            nrm_flat.extend(_norm3(nx, ny, nz))

    idx_list: list[int] = []
    for k, iv in enumerate(indices):
        if isinstance(iv, bool) or not isinstance(iv, int) or iv < 0 or iv >= nv:
            raise ExportError(f"{label}.indices[{k}]: {iv!r} out of [0, {nv - 1}]")
        idx_list.append(iv)

    if normals is None:
        acc_n = [[0.0, 0.0, 0.0] for _ in range(nv)]
        for t in range(0, len(idx_list), 3):
            i0, i1, i2 = idx_list[t], idx_list[t + 1], idx_list[t + 2]
            ax, ay, az = pos_flat[3 * i0], pos_flat[3 * i0 + 1], pos_flat[3 * i0 + 2]
            bx, by, bz = pos_flat[3 * i1], pos_flat[3 * i1 + 1], pos_flat[3 * i1 + 2]
            cx, cy, cz = pos_flat[3 * i2], pos_flat[3 * i2 + 1], pos_flat[3 * i2 + 2]
            ux, uy, uz = bx - ax, by - ay, bz - az
            vx, vy, vz = cx - ax, cy - ay, cz - az
            nx, ny, nz = uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx
            for iv in (i0, i1, i2):
                acc_n[iv][0] += nx
                acc_n[iv][1] += ny
                acc_n[iv][2] += nz
        for nx, ny, nz in acc_n:
            nrm_flat.extend(_norm3(nx, ny, nz))

    attrs: dict[str, int] = {
        "POSITION": b.add_floats(pos_flat, "VEC3", target=GL_ARRAY_BUFFER, with_minmax=True, name=f"{label}_pos"),
        "NORMAL": b.add_floats(nrm_flat, "VEC3", target=GL_ARRAY_BUFFER, name=f"{label}_nrm"),
    }

    if uvs is not None:
        uv_flat = [_req_finite(v, f"{label}.uvs[{k}]") for k, v in enumerate(uvs)]
        attrs["TEXCOORD_0"] = b.add_floats(uv_flat, "VEC2", target=GL_ARRAY_BUFFER, name=f"{label}_uv0")

    rough_flat: list[float] = []
    rough_sum = 0.0
    rough_min = 1.0
    rough_max = 0.0
    if colors is not None:
        if color_format == "u8":
            col_u8 = bytearray(nv * 4)
            for i in range(nv):
                p4 = i * 4
                sr = _req_u8(colors[p4], f"{label}.colors[{p4}]")
                sg = _req_u8(colors[p4 + 1], f"{label}.colors[{p4 + 1}]")
                sb = _req_u8(colors[p4 + 2], f"{label}.colors[{p4 + 2}]")
                ru = _req_u8(colors[p4 + 3], f"{label}.colors[{p4 + 3}]")
                col_u8[p4] = int(round(_SRGB_U8_TO_LIN[sr] * 255.0))
                col_u8[p4 + 1] = int(round(_SRGB_U8_TO_LIN[sg] * 255.0))
                col_u8[p4 + 2] = int(round(_SRGB_U8_TO_LIN[sb] * 255.0))
                col_u8[p4 + 3] = 255
                rf = ru / 255.0
                rough_flat.append(rf)
                rough_sum += rf
                if rf < rough_min:
                    rough_min = rf
                if rf > rough_max:
                    rough_max = rf
            attrs["COLOR_0"] = b.add_accessor_bytes(
                bytes(col_u8), GL_UNSIGNED_BYTE, "VEC4", nv,
                target=GL_ARRAY_BUFFER, normalized=True, name=f"{label}_col0",
            )
        else:
            col_flat: list[float] = []
            for i in range(nv):
                p4 = i * 4
                sr = _req_u8(colors[p4], f"{label}.colors[{p4}]")
                sg = _req_u8(colors[p4 + 1], f"{label}.colors[{p4 + 1}]")
                sb = _req_u8(colors[p4 + 2], f"{label}.colors[{p4 + 2}]")
                ru = _req_u8(colors[p4 + 3], f"{label}.colors[{p4 + 3}]")
                col_flat.extend((_SRGB_U8_TO_LIN[sr], _SRGB_U8_TO_LIN[sg], _SRGB_U8_TO_LIN[sb], 1.0))
                rf = ru / 255.0
                rough_flat.append(rf)
                rough_sum += rf
                if rf < rough_min:
                    rough_min = rf
                if rf > rough_max:
                    rough_max = rf
            attrs["COLOR_0"] = b.add_floats(col_flat, "VEC4", target=GL_ARRAY_BUFFER, name=f"{label}_col0")
        rough_mean = rough_sum / nv
    else:
        rough_mean = 0.75
        rough_min = 0.75
        rough_max = 0.75

    if joints is not None and weights is not None:
        if not isinstance(joints, list) or len(joints) != nv * 4:
            raise ExportError(f"{label}.joints: expected {nv * 4} ints")
        if not isinstance(weights, list) or len(weights) != nv * 4:
            raise ExportError(f"{label}.weights: expected {nv * 4} floats")
        use_u16 = bone_count > 256
        j_flat: list[int] = []
        w_flat: list[float] = []
        for i in range(nv):
            p4 = i * 4
            accum: dict[int, float] = {}
            for k in range(4):
                ji = joints[p4 + k]
                if isinstance(ji, bool) or not isinstance(ji, int) or ji < 0 or ji >= bone_count:
                    raise ExportError(f"{label}.joints[{p4 + k}]: {ji!r} out of [0, {bone_count - 1}]")
                wf = _req_finite(weights[p4 + k], f"{label}.weights[{p4 + k}]")
                if wf < -1e-6:
                    raise ExportError(f"{label}.weights[{p4 + k}]: negative weight {wf}")
                if wf > 0.0:
                    accum[ji] = accum.get(ji, 0.0) + wf
            if not accum:
                j_flat.extend((0, 0, 0, 0))
                w_flat.extend((1.0, 0.0, 0.0, 0.0))
                continue
            pairs = sorted(accum.items(), key=lambda kv: (-kv[1], kv[0]))[:4]
            wsum = sum(w for _, w in pairs)
            if wsum <= 1e-12:
                j_flat.extend((pairs[0][0], 0, 0, 0))
                w_flat.extend((1.0, 0.0, 0.0, 0.0))
                continue
            inv_w = 1.0 / wsum
            js = [0, 0, 0, 0]
            ws = [0.0, 0.0, 0.0, 0.0]
            for k, (ji, wf) in enumerate(pairs):
                wn = _f32(wf * inv_w)
                if wn > 0.0:
                    js[k] = ji
                    ws[k] = wn
            # Put any float32 rounding residual onto the largest weight so sum == 1.0.
            rem = 1.0 - (ws[0] + ws[1] + ws[2] + ws[3])
            ws[0] = _f32(max(0.0, ws[0] + rem))
            if ws[0] == 0.0 and ws[1] == 0.0 and ws[2] == 0.0 and ws[3] == 0.0:
                js[0] = pairs[0][0]
                ws[0] = 1.0
            j_flat.extend(js)
            w_flat.extend(ws)

        if use_u16:
            j_raw = struct.pack(f"<{len(j_flat)}H", *j_flat)
            j_ctype = GL_UNSIGNED_SHORT
        else:
            j_raw = bytes(j_flat)
            j_ctype = GL_UNSIGNED_BYTE
        attrs["JOINTS_0"] = b.add_accessor_bytes(
            j_raw, j_ctype, "VEC4", nv, target=GL_ARRAY_BUFFER, name=f"{label}_joints0",
        )
        attrs["WEIGHTS_0"] = b.add_floats(w_flat, "VEC4", target=GL_ARRAY_BUFFER, name=f"{label}_weights0")

    # Custom 4-byte-aligned SCALAR FLOAT attributes preserve all SUNSTRING vertex metadata.
    custom_attrs: dict[str, str] = {}
    if rough_flat:
        attrs["_ROUGHNESS"] = b.add_floats(rough_flat, "SCALAR", target=GL_ARRAY_BUFFER, name=f"{label}_rough")
        custom_attrs["_ROUGHNESS"] = "colors.a / 255.0 (per-vertex roughness)"

    if ao is not None:
        ao_flat = [_clamp(_req_finite(v, f"{label}.ao[{k}]"), 0.0, 1.0) for k, v in enumerate(ao)]
        attrs["_AO"] = b.add_floats(ao_flat, "SCALAR", target=GL_ARRAY_BUFFER, name=f"{label}_ao")
        custom_attrs["_AO"] = "per-vertex ambient occlusion [0, 1]"

    mat_ids_set: set[int] = set()
    part_ids_set: set[int] = set()
    em_sum = 0.0
    em_max = 0.0
    if meta is not None:
        mat_flat: list[float] = []
        part_flat: list[float] = []
        em_flat: list[float] = []
        flags_flat: list[float] = []
        has_flags = False
        for i in range(nv):
            p4 = i * 4
            m0 = _req_u8(meta[p4], f"{label}.meta[{p4}]")
            m1 = _req_u8(meta[p4 + 1], f"{label}.meta[{p4 + 1}]")
            m2 = _req_u8(meta[p4 + 2], f"{label}.meta[{p4 + 2}]")
            m3 = _req_u8(meta[p4 + 3], f"{label}.meta[{p4 + 3}]")
            mat_ids_set.add(m0)
            part_ids_set.add(m1)
            ef = m2 / 255.0
            em_sum += ef
            if ef > em_max:
                em_max = ef
            if m3 != 0:
                has_flags = True
            mat_flat.append(float(m0))
            part_flat.append(float(m1))
            em_flat.append(ef)
            flags_flat.append(float(m3))
        attrs["_MAT_ID"] = b.add_floats(mat_flat, "SCALAR", target=GL_ARRAY_BUFFER, name=f"{label}_mat_id")
        attrs["_PART_ID"] = b.add_floats(part_flat, "SCALAR", target=GL_ARRAY_BUFFER, name=f"{label}_part_id")
        attrs["_EMISSIVE"] = b.add_floats(em_flat, "SCALAR", target=GL_ARRAY_BUFFER, name=f"{label}_emissive")
        custom_attrs["_MAT_ID"] = "meta.x (u8 material id as exact float)"
        custom_attrs["_PART_ID"] = "meta.y (u8 part id as exact float)"
        custom_attrs["_EMISSIVE"] = "meta.z / 255.0 (per-vertex emissive)"
        if has_flags:
            attrs["_META_FLAGS"] = b.add_floats(flags_flat, "SCALAR", target=GL_ARRAY_BUFFER, name=f"{label}_flags")
            custom_attrs["_META_FLAGS"] = "meta.w (u8 flags as exact float)"

    idx_acc = b.add_indices(idx_list, nv, name=f"{label}_idx")

    em_mean = em_sum / nv if meta is not None else 0.0
    prim_extras: dict[str, Any] = {
        "mat_ids": sorted(mat_ids_set) if mat_ids_set else [0],
        "part_ids": sorted(part_ids_set) if part_ids_set else [0],
        "roughness": round(rough_mean, 5),
        "roughness_range": [round(rough_min, 5), round(rough_max, 5)],
        "emissive": round(em_mean, 5),
        "emissive_max": round(em_max, 5),
        "attributes": custom_attrs,
    }
    if lod_idx is not None:
        prim_extras["lod"] = lod_idx

    prim: dict[str, Any] = {
        "attributes": attrs,
        "indices": idx_acc,
        "material": material_idx,
        "mode": 4,
        "extras": {"sunstring": prim_extras},
    }
    stats = {
        "roughness_mean": rough_mean,
        "emissive_mean": em_mean,
        "emissive_max": em_max,
        "verts": nv,
        "tris": len(idx_list) // 3,
    }
    return prim, stats


# ---------------------------------------------------------------------------
# 4. Bone Hierarchy & Rest-Pose Pivot Reconstruction
# ---------------------------------------------------------------------------

def _is_acyclic(parents: list[int]) -> bool:
    n = len(parents)
    state = [0] * n  # 0=unvisited, 1=visiting, 2=done
    for i in range(n):
        cur = i
        path: list[int] = []
        while cur >= 0:
            if cur >= n or state[cur] == 1:
                return False
            if state[cur] == 2:
                break
            state[cur] = 1
            path.append(cur)
            cur = parents[cur]
        for p in path:
            state[p] = 2
    return True


def _infer_bone_parents(names: list[str]) -> list[int]:
    """Infers a clean anatomical parent array from SUNSTRING bone names."""
    n = len(names)
    if n == 0:
        return []
    low = [nm.strip().lower() for nm in names]
    by_name: dict[str, int] = {}
    for i, nm in enumerate(low):
        by_name.setdefault(nm, i)

    def find(*cands: str) -> int:
        for c in cands:
            if c in by_name:
                return by_name[c]
        return -1

    root = find("root")
    if root < 0:
        root = 0
    pelvis = find("pelvis", "hips", "thorax")
    spine = find("spine2", "spine1", "spine")
    chest = find("chest", "thorax", "spine2", "spine1", "spine")
    neck_top = find("neck2", "neck1", "neck")
    head = find("head", "skull")
    abdomen = find("abdomen")

    parents = [root] * n
    parents[root] = -1

    for i, nm in enumerate(low):
        if i == root:
            continue
        p = -1
        # Split optional side suffix (.l/.r or _l/_r)
        side = ""
        stem = nm
        for sfx in (".l", ".r", "_l", "_r"):
            if nm.endswith(sfx):
                side = sfx
                stem = nm[:-len(sfx)]
                break

        def find_side(*bases: str) -> int:
            for base in bases:
                if side:
                    idx = find(base + side)
                    if idx >= 0:
                        return idx
                idx = find(base)
                if idx >= 0:
                    return idx
            return -1

        if nm in ("pelvis", "hips", "thorax"):
            p = root
        elif nm == "abdomen":
            p = find("thorax", "pelvis")
        elif nm in ("spine", "spine1"):
            p = pelvis
        elif nm == "spine2":
            p = find("spine1", "spine", "pelvis")
        elif nm == "chest":
            p = spine if spine >= 0 else pelvis
        elif nm in ("neck", "neck1"):
            p = chest
        elif nm == "neck2":
            p = find("neck1", "neck", "chest")
        elif nm in ("head", "skull"):
            p = neck_top if neck_top >= 0 else chest
        elif stem in ("jaw", "ear", "mand", "horn", "antler", "eye"):
            p = head
        elif stem in ("sac_core", "elytra"):
            p = abdomen if abdomen >= 0 else chest
        elif stem in ("clav", "clavicle", "shoulder", "f_upper", "wing_inner"):
            p = chest
        elif stem in ("upper_arm", "uarm"):
            p = find_side("clavicle", "clav", "shoulder")
            if p < 0:
                p = chest
        elif stem in ("forearm", "farm"):
            p = find_side("upper_arm", "uarm")
        elif stem in ("hand", "fist"):
            p = find_side("forearm", "farm")
        elif stem == "talon":
            p = find_side("hand", "fist")
        elif stem == "f_lower":
            p = find_side("f_upper")
        elif stem in ("f_paw", "f_hoof"):
            p = find_side("f_lower")
        elif stem == "wing_mid":
            p = find_side("wing_inner")
        elif stem in ("wing_outer", "wing_finger_rear"):
            p = find_side("wing_mid")
        elif stem in ("thigh", "h_thigh", "leg_upper"):
            p = pelvis
        elif stem in ("shin", "h_shin", "leg_lower"):
            p = find_side("thigh", "h_thigh", "leg_upper")
        elif stem == "hock":
            p = find_side("shin", "h_shin")
        elif stem in ("foot", "hoof", "h_paw", "h_hoof"):
            p = find_side("hock", "shin", "h_shin", "leg_lower")
        elif nm.startswith("leg_") and nm.endswith("_femur"):
            p = find("thorax", "pelvis")
        elif nm.startswith("leg_") and nm.endswith("_tibia"):
            p = find(nm[:-6] + "_femur")
        elif nm == "spear":
            p = find("hand.r", "hand_r", "chest")
        elif nm == "shield":
            p = find("hand.l", "hand_l", "chest")
        elif stem in ("crystal", "crystal_back", "mane", "mane_back", "halo_ring", "orb"):
            p = chest
        elif nm in ("tail", "tail1"):
            p = pelvis
        elif nm in ("cloak", "cloak1"):
            p = chest
        elif stem == "robe":
            p = pelvis
        else:
            # Numbered chains: tail2->tail1, cloak2->cloak1, robe_f2->robe_f1, blade_l2->blade_l1
            m = re.match(r"^(.+?)(\d+)$", nm)
            if m:
                prefix, num = m.group(1), int(m.group(2))
                if num > 1:
                    p = find(f"{prefix}{num - 1}")
                elif prefix.startswith("robe_"):
                    p = pelvis
                elif prefix.startswith("blade_"):
                    p = chest
                elif prefix == "tail":
                    p = pelvis
                elif prefix == "cloak":
                    p = chest

        if p < 0 or p == i:
            p = root
        parents[i] = p

    if not _is_acyclic(parents):
        parents = [root if i != root else -1 for i in range(n)]
    return parents


def _load_rig_sidecar(src_path: Path | None, bone_count: int) -> tuple[list[int] | None, list[tuple[float, float, float]] | None]:
    """Reads optional Animate Studio `<name>.rig.json` sidecar for parents & pivots."""
    if src_path is None:
        return None, None
    sidecar = src_path.with_suffix(".rig.json")
    if not sidecar.is_file():
        return None, None
    try:
        data = json.loads(sidecar.read_text(encoding="utf-8"))
    except Exception:
        return None, None
    bones = data.get("bones") if isinstance(data, dict) else None
    if not isinstance(bones, list) or len(bones) != bone_count:
        return None, None

    parents: list[int] = []
    pivots: list[tuple[float, float, float]] = []
    pivots_ok = True
    for eb in bones:
        if not isinstance(eb, dict):
            return None, None
        pv = eb.get("parent", -1)
        if isinstance(pv, bool) or not isinstance(pv, int) or pv < -1 or pv >= bone_count:
            return None, None
        parents.append(pv)
        hd = eb.get("head")
        if isinstance(hd, list) and len(hd) >= 3 and all(
            isinstance(hd[k], (int, float)) and not isinstance(hd[k], bool) and math.isfinite(float(hd[k]))
            for k in range(3)
        ):
            pivots.append((float(hd[0]), float(hd[1]), float(hd[2])))
        else:
            pivots_ok = False
    if not _is_acyclic(parents):
        return None, None
    return parents, (pivots if pivots_ok else None)


def _compute_bone_pivots(
    lod0: dict[str, Any],
    bone_count: int,
    bone_names: list[str],
    parents: list[int],
    head_bone: int,
    head_local: list[float] | None,
) -> list[tuple[float, float, float]]:
    """Computes rest-pose bone pivots from skin-weighted LOD0 vertex centroids."""
    sx = [0.0] * bone_count
    sy = [0.0] * bone_count
    sz = [0.0] * bone_count
    sw = [0.0] * bone_count

    pos = lod0.get("positions") or []
    joints = lod0.get("joints") or []
    weights = lod0.get("weights") or []
    nv = min(len(pos) // 3, len(joints) // 4, len(weights) // 4)
    for i in range(nv):
        p3 = i * 3
        p4 = i * 4
        px, py, pz = float(pos[p3]), float(pos[p3 + 1]), float(pos[p3 + 2])
        for k in range(4):
            ji = joints[p4 + k]
            wf = float(weights[p4 + k])
            if isinstance(ji, int) and 0 <= ji < bone_count and wf > 0.0 and math.isfinite(wf):
                sx[ji] += px * wf
                sy[ji] += py * wf
                sz[ji] += pz * wf
                sw[ji] += wf

    pivots: list[tuple[float, float, float]] = [(0.0, 0.0, 0.0)] * bone_count
    for bi in range(bone_count):
        if bone_names[bi].strip().lower() == "root":
            pivots[bi] = (0.0, 0.0, 0.0)
        elif sw[bi] > 1e-8:
            inv = 1.0 / sw[bi]
            pivots[bi] = (sx[bi] * inv, sy[bi] * inv, sz[bi] * inv)

    if (
        head_local is not None
        and 0 <= head_bone < bone_count
        and "head" in bone_names[head_bone].lower()
    ):
        pivots[head_bone] = (head_local[0], head_local[1], head_local[2])

    # Unweighted non-root bones inherit their nearest weighted ancestor's pivot.
    for bi in range(bone_count):
        if bone_names[bi].strip().lower() != "root" and sw[bi] <= 1e-8:
            cur = parents[bi]
            while cur >= 0:
                if sw[cur] > 1e-8 or bone_names[cur].strip().lower() == "root":
                    pivots[bi] = pivots[cur]
                    break
                cur = parents[cur]
    return pivots


# ---------------------------------------------------------------------------
# 5. Creature (.cjson) & Prop (.pjson) Exporters
# ---------------------------------------------------------------------------

def export_creature_bytes(
    data: dict[str, Any],
    *,
    src_path: Path | None = None,
    lod_mode: str = "0",
    blender_coords: bool = False,
    color_format: str = "float",
) -> bytes:
    if not isinstance(data, dict):
        raise ExportError("creature JSON root must be an object")
    name = str(data.get("name") or (src_path.stem if src_path else "creature"))
    bone_count = data.get("bone_count")
    if isinstance(bone_count, bool) or not isinstance(bone_count, int) or bone_count < 1:
        raise ExportError(f"{name}: invalid bone_count {bone_count!r}")

    raw_bnames = data.get("bone_names")
    if isinstance(raw_bnames, list) and len(raw_bnames) == bone_count:
        bone_names = [str(bn or f"bone_{i}") for i, bn in enumerate(raw_bnames)]
    else:
        bone_names = [f"bone_{i}" for i in range(bone_count)]

    lods_raw = data.get("lods")
    if not isinstance(lods_raw, list) or not lods_raw:
        raise ExportError(f"{name}: missing or empty `lods` array")

    lods_by_slot: dict[int, dict[str, Any]] = {}
    for idx, ld in enumerate(lods_raw):
        if not isinstance(ld, dict):
            raise ExportError(f"{name}.lods[{idx}]: expected object")
        slot = int(ld.get("lod", idx))
        lods_by_slot[slot] = ld

    if lod_mode == "all":
        selected_slots = sorted(lods_by_slot.keys())
    else:
        want = int(lod_mode)
        if want not in lods_by_slot:
            raise ExportError(f"{name}: requested --lod {want}, available: {sorted(lods_by_slot.keys())}")
        selected_slots = [want]

    head_bone = int(data.get("head_bone", 0))
    hl_raw = data.get("head_local")
    head_local: list[float] | None = None
    if isinstance(hl_raw, list) and len(hl_raw) == 3:
        head_local = [_req_finite(hl_raw[k], f"{name}.head_local[{k}]") for k in range(3)]

    # Bone hierarchy & rest pivots (from .cjson, optional .rig.json, or inferred).
    parents: list[int] | None = None
    raw_parents = data.get("bone_parents")
    if isinstance(raw_parents, list) and len(raw_parents) == bone_count:
        cand = [int(p) for p in raw_parents]
        if all(-1 <= p < bone_count for p in cand) and _is_acyclic(cand):
            parents = cand

    sc_parents, sc_pivots = _load_rig_sidecar(src_path, bone_count)
    if parents is None:
        parents = sc_parents if sc_parents is not None else _infer_bone_parents(bone_names)

    ref_lod = lods_by_slot.get(0, lods_by_slot[selected_slots[0]])
    if sc_pivots is not None:
        pivots_yup = sc_pivots
    else:
        pivots_yup = _compute_bone_pivots(ref_lod, bone_count, bone_names, parents, head_bone, head_local)

    # Parse all animation clips up front so we can guard against non-uniformly
    # scaled parent bones introducing shear into child TRS decomposition.
    clips_raw = data.get("clips") or []
    if not isinstance(clips_raw, list):
        raise ExportError(f"{name}.clips: expected list")

    parsed_clips: list[tuple[str, float, int, bool, list[list[Mat4]]]] = []
    non_uniform_bones: set[int] = set()
    for ci, cl in enumerate(clips_raw):
        if not isinstance(cl, dict):
            raise ExportError(f"{name}.clips[{ci}]: expected object")
        cname = str(cl.get("name") or f"clip_{ci}")
        fps = _req_finite(cl.get("fps", 24.0), f"{name}.clips[{ci}].fps")
        if fps <= 0.0:
            raise ExportError(f"{name}.clips[{ci}].fps must be > 0")
        frames = cl.get("frames")
        if isinstance(frames, bool) or not isinstance(frames, int) or frames < 1:
            raise ExportError(f"{name}.clips[{ci}].frames invalid: {frames!r}")
        loop = bool(cl.get("loop", ci < 2))
        bones_arr = cl.get("bones")
        expected = frames * bone_count * 12
        if not isinstance(bones_arr, list) or len(bones_arr) != expected:
            got = len(bones_arr) if isinstance(bones_arr, list) else type(bones_arr).__name__
            raise ExportError(f"{name}.clips[{ci}].bones: expected {expected} floats, got {got}")

        clip_mats: list[list[Mat4]] = []
        for f in range(frames):
            f_mats: list[Mat4] = []
            f_base = f * bone_count * 12
            for bi in range(bone_count):
                m = _mat4_from_3x4(bones_arr, f_base + bi * 12, f"{name}.{cname}[{f}][{bi}]")
                m = _xform_mat4(m, blender_coords)
                if bi not in non_uniform_bones:
                    s0 = math.sqrt(m[0] * m[0] + m[4] * m[4] + m[8] * m[8])
                    s1 = math.sqrt(m[1] * m[1] + m[5] * m[5] + m[9] * m[9])
                    s2 = math.sqrt(m[2] * m[2] + m[6] * m[6] + m[10] * m[10])
                    if max(s0, s1, s2) - min(s0, s1, s2) > 1e-3:
                        non_uniform_bones.add(bi)
                f_mats.append(m)
            clip_mats.append(f_mats)
        parsed_clips.append((cname, fps, frames, loop, clip_mats))

    if non_uniform_bones:
        parents = list(parents)
        for bi in range(bone_count):
            if parents[bi] in non_uniform_bones:
                # Re-parent to nearest uniformly-scaled ancestor (or armature root).
                cur = parents[parents[bi]]
                while cur >= 0 and cur in non_uniform_bones:
                    cur = parents[cur]
                parents[bi] = cur

    pivots = [_xform_vec3(px, py, pz, blender_coords) for (px, py, pz) in pivots_yup]
    rest_world: list[Mat4] = [_mat4_translate(px, py, pz) for (px, py, pz) in pivots]
    ibms: list[Mat4] = [_mat4_translate(-px, -py, -pz) for (px, py, pz) in pivots]

    b = _GlbBuilder()

    # Nodes: 0 = Armature, 1..bone_count = joints, then one node per exported LOD mesh.
    nodes: list[dict[str, Any]] = [{"name": f"{name}_Armature"}]
    joint_node_ids = [1 + bi for bi in range(bone_count)]
    children_map: dict[int, list[int]] = {}
    for bi in range(bone_count):
        p = parents[bi]
        px, py, pz = pivots[bi]
        if p >= 0:
            ppx, ppy, ppz = pivots[p]
            lt = (px - ppx, py - ppy, pz - ppz)
            parent_nid = joint_node_ids[p]
        else:
            lt = (px, py, pz)
            parent_nid = 0
        children_map.setdefault(parent_nid, []).append(joint_node_ids[bi])
        nd: dict[str, Any] = {"name": bone_names[bi]}
        if abs(lt[0]) > 1e-12 or abs(lt[1]) > 1e-12 or abs(lt[2]) > 1e-12:
            nd["translation"] = [lt[0], lt[1], lt[2]]
        nodes.append(nd)

    for pnid, chs in children_map.items():
        nodes[pnid]["children"] = chs

    # Encode inverseBindMatrices (column-major MAT4, no bufferView target).
    ibm_flat: list[float] = []
    for ibm in ibms:
        ibm_flat.extend(_mat4_to_col_major(ibm))
    ibm_acc = b.add_floats(ibm_flat, "MAT4", name=f"{name}_ibm")

    skin = {
        "name": f"{name}_Skin",
        "skeleton": 0,
        "joints": joint_node_ids,
        "inverseBindMatrices": ibm_acc,
    }

    # Encode meshes (one per selected LOD).
    meshes: list[dict[str, Any]] = []
    scene_roots = [0]
    primary_stats: dict[str, Any] | None = None
    for slot in selected_slots:
        ld = lods_by_slot[slot]
        mname = f"{name}_LOD{slot}"
        prim, stats = _encode_mesh_primitive(
            b,
            label=mname,
            positions=ld.get("positions"),
            normals=ld.get("normals"),
            uvs=ld.get("uvs"),
            ao=ld.get("ao"),
            colors=ld.get("colors"),
            meta=ld.get("meta"),
            indices=ld.get("indices"),
            joints=ld.get("joints"),
            weights=ld.get("weights"),
            bone_count=bone_count,
            blender_coords=blender_coords,
            color_format=color_format,
            material_idx=0,
            lod_idx=slot,
        )
        if primary_stats is None:
            primary_stats = stats
        mi = len(meshes)
        meshes.append({"name": mname, "primitives": [prim]})
        mnid = len(nodes)
        nodes.append({"name": mname, "mesh": mi, "skin": 0})
        scene_roots.append(mnid)

    assert primary_stats is not None
    em_m = round(_clamp(primary_stats["emissive_mean"], 0.0, 1.0), 5)
    material: dict[str, Any] = {
        "name": f"{name}_Mat",
        "pbrMetallicRoughness": {
            "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
            "metallicFactor": 0.0,
            "roughnessFactor": round(_clamp(primary_stats["roughness_mean"], 0.0, 1.0), 5),
        },
        "doubleSided": False,
    }
    if em_m > 0.0:
        material["emissiveFactor"] = [em_m, em_m, em_m]

    # Encode all animation clips (LINEAR translation / rotation / scale).
    animations: list[dict[str, Any]] = []
    clips_meta: list[dict[str, Any]] = []
    for cname, fps, frames, loop, clip_mats in parsed_clips:
        # For looping clips with >1 frame, append a wrap keyframe at t = frames/fps
        # duplicating frame 0 so duration == frames/fps (exact inverse of import_glb.py
        # and seamless looping in Blender).
        wrap = loop and frames > 1
        key_count = frames + 1 if wrap else frames
        times = [float(k) / fps for k in range(key_count)]
        t_acc = b.add_floats(times, "SCALAR", with_minmax=True, name=f"{name}_{cname}_t")

        # Per-bone TRS arrays across frames.
        tr_bufs: list[list[float]] = [[] for _ in range(bone_count)]
        rot_bufs: list[list[float]] = [[] for _ in range(bone_count)]
        sc_bufs: list[list[float]] = [[] for _ in range(bone_count)]
        prev_q: list[tuple[float, float, float, float] | None] = [None] * bone_count

        for kf in range(key_count):
            f = 0 if (wrap and kf == frames) else kf
            f_skin = clip_mats[f]
            world = [_mat4_mul(f_skin[bi], rest_world[bi]) for bi in range(bone_count)]
            inv_world: list[Mat4 | None] = [None] * bone_count
            for bi in range(bone_count):
                p = parents[bi]
                if p >= 0:
                    iw = inv_world[p]
                    if iw is None:
                        iw = _mat4_inv_affine(world[p])
                        inv_world[p] = iw
                    lm = _mat4_mul(iw, world[bi])
                else:
                    lm = world[bi]
                tv, qv, sv = _mat4_decompose_trs(lm)
                pq = prev_q[bi]
                if pq is not None and (pq[0] * qv[0] + pq[1] * qv[1] + pq[2] * qv[2] + pq[3] * qv[3]) < 0.0:
                    qv = (-qv[0], -qv[1], -qv[2], -qv[3])
                prev_q[bi] = qv
                tr_bufs[bi].extend(tv)
                rot_bufs[bi].extend(qv)
                sc_bufs[bi].extend(sv)

        samplers: list[dict[str, Any]] = []
        channels: list[dict[str, Any]] = []
        for bi in range(bone_count):
            jnid = joint_node_ids[bi]
            for path_name, atype, buf in (
                ("translation", "VEC3", tr_bufs[bi]),
                ("rotation", "VEC4", rot_bufs[bi]),
                ("scale", "VEC3", sc_bufs[bi]),
            ):
                out_acc = b.add_floats(buf, atype, name=f"{name}_{cname}_b{bi}_{path_name[0]}")
                sidx = len(samplers)
                samplers.append({"input": t_acc, "interpolation": "LINEAR", "output": out_acc})
                channels.append({"sampler": sidx, "target": {"node": jnid, "path": path_name}})

        animations.append({
            "name": cname,
            "samplers": samplers,
            "channels": channels,
            "extras": {"sunstring": {"fps": fps, "frames": frames, "loop": loop}},
        })
        clips_meta.append({"name": cname, "fps": fps, "frames": frames, "loop": loop})

    sun_extras: dict[str, Any] = {
        "schema_version": int(data.get("version", 1)),
        "asset_type": "creature",
        "name": name,
        "coord_space": "blender_zup" if blender_coords else "gltf_yup",
        "arch": int(data.get("arch", 0)),
        "bone_count": bone_count,
        "bone_names": bone_names,
        "bone_parents": parents,
        "head_bone": head_bone,
        "lod_mode": lod_mode,
        "exported_lods": selected_slots,
        "clips": clips_meta,
    }
    for key in ("head_local", "head_radius", "bounds_min", "bounds_max", "radius", "height"):
        if key in data and data[key] is not None:
            sun_extras[key] = data[key]

    gltf: dict[str, Any] = {
        "asset": {
            "version": "2.0",
            "generator": "SUNSTRING bow/tools/export_glb.py",
        },
        "scene": 0,
        "scenes": [{"name": name, "nodes": scene_roots}],
        "nodes": nodes,
        "meshes": meshes,
        "materials": [material],
        "skins": [skin],
        "extras": {"sunstring": sun_extras},
    }
    if animations:
        gltf["animations"] = animations

    return b.finish(gltf)


def export_prop_bytes(
    data: dict[str, Any],
    *,
    src_path: Path | None = None,
    blender_coords: bool = False,
    color_format: str = "float",
) -> bytes:
    if not isinstance(data, dict):
        raise ExportError("prop JSON root must be an object")
    name = str(data.get("name") or (src_path.stem if src_path else "prop"))

    b = _GlbBuilder()
    prim, stats = _encode_mesh_primitive(
        b,
        label=name,
        positions=data.get("positions"),
        normals=data.get("normals"),
        uvs=data.get("uvs"),
        ao=data.get("ao"),
        colors=data.get("colors"),
        meta=data.get("meta"),
        indices=data.get("indices"),
        blender_coords=blender_coords,
        color_format=color_format,
        material_idx=0,
    )

    em_m = round(_clamp(stats["emissive_mean"], 0.0, 1.0), 5)
    material: dict[str, Any] = {
        "name": f"{name}_Mat",
        "pbrMetallicRoughness": {
            "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
            "metallicFactor": 0.0,
            "roughnessFactor": round(_clamp(stats["roughness_mean"], 0.0, 1.0), 5),
        },
        "doubleSided": False,
    }
    if em_m > 0.0:
        material["emissiveFactor"] = [em_m, em_m, em_m]

    sun_extras: dict[str, Any] = {
        "schema_version": int(data.get("version", 1)),
        "asset_type": "prop",
        "name": name,
        "coord_space": "blender_zup" if blender_coords else "gltf_yup",
    }
    for key in ("bounds_min", "bounds_max"):
        if key in data and data[key] is not None:
            sun_extras[key] = data[key]

    gltf: dict[str, Any] = {
        "asset": {
            "version": "2.0",
            "generator": "SUNSTRING bow/tools/export_glb.py",
        },
        "scene": 0,
        "scenes": [{"name": name, "nodes": [0]}],
        "nodes": [{"name": name, "mesh": 0}],
        "meshes": [{"name": name, "primitives": [prim]}],
        "materials": [material],
        "extras": {"sunstring": sun_extras},
    }
    return b.finish(gltf)


# ---------------------------------------------------------------------------
# 6. Strict Self-Validator (--validate)
# ---------------------------------------------------------------------------

def validate_glb(raw: bytes, label: str = "<glb>") -> dict[str, Any]:
    """Validates a binary glTF 2.0 .glb buffer; raises ExportError on failure."""
    if len(raw) < 20:
        raise ExportError(f"{label}: too small ({len(raw)} B)")
    if len(raw) % 4 != 0:
        raise ExportError(f"{label}: total file length {len(raw)} not 4-byte aligned")

    magic, version, total_len = struct.unpack_from("<III", raw, 0)
    if magic != GLB_MAGIC:
        raise ExportError(f"{label}: bad magic {magic:#010x}")
    if version != GLB_VERSION:
        raise ExportError(f"{label}: bad version {version}")
    if total_len != len(raw):
        raise ExportError(f"{label}: header length {total_len} != actual {len(raw)}")

    off = 12
    chunks: list[tuple[int, bytes]] = []
    while off < total_len:
        if off + 8 > total_len:
            raise ExportError(f"{label}: truncated chunk header at {off}")
        clen, ctype = struct.unpack_from("<II", raw, off)
        off += 8
        if clen % 4 != 0:
            raise ExportError(f"{label}: chunk {ctype:#010x} length {clen} not 4-byte aligned")
        if off + clen > total_len:
            raise ExportError(f"{label}: chunk {ctype:#010x} exceeds file length")
        chunks.append((ctype, raw[off:off + clen]))
        off += clen

    if not chunks or chunks[0][0] != GLB_CHUNK_JSON:
        raise ExportError(f"{label}: first chunk must be JSON")
    json_raw = chunks[0][1]
    stripped = json_raw.rstrip(b" ")
    if len(json_raw) - len(stripped) > 3:
        raise ExportError(f"{label}: JSON chunk has excessive padding")
    if not stripped.endswith(b"}"):
        raise ExportError(f"{label}: JSON chunk not padded with 0x20 spaces")
    try:
        gltf = json.loads(json_raw.decode("utf-8"))
    except Exception as exc:
        raise ExportError(f"{label}: invalid JSON chunk: {exc}") from exc
    if not isinstance(gltf, dict) or (gltf.get("asset") or {}).get("version") != "2.0":
        raise ExportError(f"{label}: asset.version must be '2.0'")

    bin_raw = b""
    if len(chunks) > 1:
        if chunks[1][0] != GLB_CHUNK_BIN:
            raise ExportError(f"{label}: second chunk must be BIN")
        bin_raw = chunks[1][1]
    if len(chunks) > 2:
        raise ExportError(f"{label}: unexpected extra chunks ({len(chunks)})")

    buffers = gltf.get("buffers") or []
    if len(buffers) > 1:
        raise ExportError(f"{label}: expected at most 1 buffer")
    if buffers:
        blen = int(buffers[0].get("byteLength", -1))
        if blen < 0 or blen > len(bin_raw):
            raise ExportError(f"{label}: buffer[0].byteLength {blen} > BIN chunk {len(bin_raw)}")
        # Check trailing BIN padding bytes beyond buffer.byteLength are 0x00.
        if any(b != 0 for b in bin_raw[blen:]):
            raise ExportError(f"{label}: non-zero BIN chunk trailing padding")

    bvs = gltf.get("bufferViews") or []
    for i, bv in enumerate(bvs):
        bo = int(bv.get("byteOffset", 0))
        bl = int(bv.get("byteLength", 0))
        if bo < 0 or bl < 0 or bo + bl > len(bin_raw):
            raise ExportError(f"{label}: bufferView[{i}] out of BIN bounds")
        if bo % 4 != 0:
            raise ExportError(f"{label}: bufferView[{i}].byteOffset {bo} not 4-byte aligned")

    accessors = gltf.get("accessors") or []
    acc_cache: dict[int, list[tuple[Any, ...]]] = {}

    def read_acc(ai: int) -> list[tuple[Any, ...]]:
        if ai in acc_cache:
            return acc_cache[ai]
        if ai < 0 or ai >= len(accessors):
            raise ExportError(f"{label}: accessor index {ai} out of range")
        acc = accessors[ai]
        ctype = acc["componentType"]
        atype = acc["type"]
        count = int(acc["count"])
        if ctype not in COMP_INFO or atype not in TYPE_COUNT:
            raise ExportError(f"{label}: accessor[{ai}] invalid type {ctype}/{atype}")
        fmt_ch, csize, _, is_float = COMP_INFO[ctype]
        ncomp = TYPE_COUNT[atype]
        bvi = int(acc["bufferView"])
        bv = bvs[bvi]
        start = int(bv.get("byteOffset", 0)) + int(acc.get("byteOffset", 0))
        if start % csize != 0:
            raise ExportError(f"{label}: accessor[{ai}] offset {start} not aligned to {csize}")
        end = start + count * ncomp * csize
        if end > int(bv.get("byteOffset", 0)) + int(bv["byteLength"]):
            raise ExportError(f"{label}: accessor[{ai}] exceeds bufferView[{bvi}]")
        st = struct.Struct(f"<{ncomp}{fmt_ch}")
        vals = list(st.iter_unpack(memoryview(bin_raw)[start:end]))
        if is_float:
            for tup in vals:
                for v in tup:
                    if not math.isfinite(v):
                        raise ExportError(f"{label}: accessor[{ai}] contains non-finite float {v!r}")
        if ("min" in acc or "max" in acc) and count > 0:
            if "min" not in acc or "max" not in acc:
                raise ExportError(f"{label}: accessor[{ai}] must specify both min and max")
            amin, amax = acc["min"], acc["max"]
            if len(amin) != ncomp or len(amax) != ncomp:
                raise ExportError(f"{label}: accessor[{ai}] min/max length mismatch")
            for k in range(ncomp):
                rmin = min(t[k] for t in vals)
                rmax = max(t[k] for t in vals)
                if is_float:
                    if abs(amin[k] - rmin) > 1e-6 or abs(amax[k] - rmax) > 1e-6:
                        raise ExportError(
                            f"{label}: accessor[{ai}] min/max[{k}] mismatch: "
                            f"declared [{amin[k]}, {amax[k]}], actual [{rmin}, {rmax}]"
                        )
                else:
                    if amin[k] != rmin or amax[k] != rmax:
                        raise ExportError(f"{label}: accessor[{ai}] int min/max[{k}] mismatch")
        acc_cache[ai] = vals
        return vals

    # Validate all accessors for bounds, finiteness, and declared min/max.
    for ai in range(len(accessors)):
        read_acc(ai)

    # Nodes & hierarchy.
    nodes = gltf.get("nodes") or []
    parents = [-1] * len(nodes)
    for ni, nd in enumerate(nodes):
        for ch in nd.get("children") or []:
            if not isinstance(ch, int) or ch < 0 or ch >= len(nodes):
                raise ExportError(f"{label}: node[{ni}] invalid child {ch!r}")
            if parents[ch] != -1:
                raise ExportError(f"{label}: node[{ch}] has multiple parents")
            parents[ch] = ni
        if "rotation" in nd:
            q = nd["rotation"]
            ql = math.sqrt(sum(float(x) * float(x) for x in q))
            if not math.isfinite(ql) or abs(ql - 1.0) > 1e-4:
                raise ExportError(f"{label}: node[{ni}].rotation not unit-length ({ql})")
        for key in ("translation", "scale", "matrix"):
            if key in nd:
                if not all(math.isfinite(float(x)) for x in nd[key]):
                    raise ExportError(f"{label}: node[{ni}].{key} has non-finite float")
    if not _is_acyclic(parents):
        raise ExportError(f"{label}: cycle in node hierarchy")

    # Skins.
    skins = gltf.get("skins") or []
    for si, sk in enumerate(skins):
        jts = sk.get("joints") or []
        if not jts:
            raise ExportError(f"{label}: skin[{si}] has no joints")
        for jn in jts:
            if jn < 0 or jn >= len(nodes):
                raise ExportError(f"{label}: skin[{si}] joint {jn} out of range")
        if "inverseBindMatrices" in sk:
            ibms = read_acc(int(sk["inverseBindMatrices"]))
            if len(ibms) != len(jts):
                raise ExportError(f"{label}: skin[{si}] IBM count {len(ibms)} != joints {len(jts)}")

    # Map mesh -> skin joint count (if skinned).
    mesh_joint_count: dict[int, int] = {}
    for nd in nodes:
        if "mesh" in nd and "skin" in nd:
            mesh_joint_count[int(nd["mesh"])] = len(skins[int(nd["skin"])]["joints"])

    # Meshes & primitives.
    meshes = gltf.get("meshes") or []
    total_verts = 0
    total_tris = 0
    for mi, mesh in enumerate(meshes):
        for pi, prim in enumerate(mesh.get("primitives") or []):
            attrs = prim.get("attributes") or {}
            if "POSITION" not in attrs:
                raise ExportError(f"{label}: mesh[{mi}].prim[{pi}] missing POSITION")
            pai = int(attrs["POSITION"])
            if "min" not in accessors[pai] or "max" not in accessors[pai]:
                raise ExportError(f"{label}: POSITION accessor[{pai}] missing required min/max")
            pos = read_acc(pai)
            nv = len(pos)
            total_verts += nv

            for sem, ai in attrs.items():
                if len(read_acc(int(ai))) != nv:
                    raise ExportError(f"{label}: mesh[{mi}].prim[{pi}].{sem} count != {nv}")

            if "NORMAL" in attrs:
                for vi, (nx, ny, nz) in enumerate(read_acc(int(attrs["NORMAL"]))):
                    nl = math.sqrt(nx * nx + ny * ny + nz * nz)
                    if abs(nl - 1.0) > 1e-3:
                        raise ExportError(f"{label}: mesh[{mi}].NORMAL[{vi}] length {nl}")

            if "COLOR_0" in attrs:
                cai = int(attrs["COLOR_0"])
                if accessors[cai]["componentType"] == GL_FLOAT:
                    for vi, col in enumerate(read_acc(cai)):
                        if any(c < -1e-6 or c > 1.0 + 1e-6 for c in col):
                            raise ExportError(f"{label}: mesh[{mi}].COLOR_0[{vi}] out of [0,1]: {col}")

            if "JOINTS_0" in attrs and mi in mesh_joint_count:
                jc = mesh_joint_count[mi]
                for vi, jt in enumerate(read_acc(int(attrs["JOINTS_0"]))):
                    if any(j < 0 or j >= jc for j in jt):
                        raise ExportError(f"{label}: mesh[{mi}].JOINTS_0[{vi}] out of [0, {jc - 1}]")

            if "WEIGHTS_0" in attrs:
                for vi, wt in enumerate(read_acc(int(attrs["WEIGHTS_0"]))):
                    if any(w < -1e-6 for w in wt):
                        raise ExportError(f"{label}: mesh[{mi}].WEIGHTS_0[{vi}] negative: {wt}")
                    ws = wt[0] + wt[1] + wt[2] + wt[3]
                    if abs(ws - 1.0) > 1e-4:
                        raise ExportError(f"{label}: mesh[{mi}].WEIGHTS_0[{vi}] sum {ws} != 1.0")

            if "indices" in prim:
                idxs = read_acc(int(prim["indices"]))
                if int(prim.get("mode", 4)) == 4 and len(idxs) % 3 != 0:
                    raise ExportError(f"{label}: mesh[{mi}].indices length {len(idxs)} not multiple of 3")
                for k, (iv,) in enumerate(idxs):
                    if iv < 0 or iv >= nv:
                        raise ExportError(f"{label}: mesh[{mi}].indices[{k}]={iv} out of [0, {nv - 1}]")
                total_tris += len(idxs) // 3

    # Animations.
    anims = gltf.get("animations") or []
    for ai, anim in enumerate(anims):
        samplers = anim.get("samplers") or []
        for si, smp in enumerate(samplers):
            inp_i = int(smp["input"])
            out_i = int(smp["output"])
            if "min" not in accessors[inp_i] or "max" not in accessors[inp_i]:
                raise ExportError(f"{label}: anim[{ai}].sampler[{si}] input missing min/max")
            ts = read_acc(inp_i)
            vs = read_acc(out_i)
            if len(ts) != len(vs):
                raise ExportError(f"{label}: anim[{ai}].sampler[{si}] input/output count mismatch")
            for k in range(1, len(ts)):
                if ts[k][0] <= ts[k - 1][0]:
                    raise ExportError(f"{label}: anim[{ai}].sampler[{si}] timestamps not strictly increasing")
        for ci, ch in enumerate(anim.get("channels") or []):
            si = int(ch["sampler"])
            tgt = ch["target"]
            ni = int(tgt["node"])
            if si < 0 or si >= len(samplers) or ni < 0 or ni >= len(nodes):
                raise ExportError(f"{label}: anim[{ai}].channel[{ci}] invalid sampler/node")
            if tgt.get("path") == "rotation":
                for k, q in enumerate(read_acc(int(samplers[si]["output"]))):
                    ql = math.sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3])
                    if abs(ql - 1.0) > 1e-4:
                        raise ExportError(f"{label}: anim[{ai}].ch[{ci}].rot[{k}] length {ql} != 1.0")

    return {
        "bytes": len(raw),
        "meshes": len(meshes),
        "verts": total_verts,
        "tris": total_tris,
        "skins": len(skins),
        "animations": len(anims),
    }


# ---------------------------------------------------------------------------
# 7. File I/O & CLI
# ---------------------------------------------------------------------------

def _write_bytes_atomic(path: Path, payload: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + f".tmp.{os.getpid()}")
    try:
        tmp.write_bytes(payload)
        os.replace(tmp, path)
    finally:
        if tmp.exists():
            tmp.unlink()


def export_file(
    in_path: Path,
    out_path: Path,
    *,
    lod_mode: str = "0",
    blender_coords: bool = False,
    color_format: str = "float",
    validate: bool = False,
) -> dict[str, Any]:
    try:
        data = json.loads(in_path.read_text(encoding="utf-8"))
    except Exception as exc:
        raise ExportError(f"{in_path}: failed to parse JSON: {exc}") from exc

    suf = in_path.suffix.lower()
    if suf == ".cjson" or (suf != ".pjson" and isinstance(data, dict) and "lods" in data):
        raw = export_creature_bytes(
            data, src_path=in_path, lod_mode=lod_mode,
            blender_coords=blender_coords, color_format=color_format,
        )
        kind = "creature"
    elif suf == ".pjson" or (isinstance(data, dict) and "positions" in data):
        raw = export_prop_bytes(
            data, src_path=in_path,
            blender_coords=blender_coords, color_format=color_format,
        )
        kind = "prop"
    else:
        raise ExportError(f"{in_path}: unrecognized asset format (expected .cjson or .pjson)")

    info: dict[str, Any] = {"kind": kind, "bytes": len(raw)}
    if validate:
        info.update(validate_glb(raw, label=str(out_path)))
    _write_bytes_atomic(out_path, raw)
    return info


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(
        description="Zero-dependency .cjson / .pjson -> glTF 2.0 .glb exporter for SUNSTRING (bow).",
    )
    ap.add_argument("input", nargs="?", help="Input .cjson or .pjson file path")
    ap.add_argument("--in", dest="in_flag", default=None, help="Input file path (alias)")
    ap.add_argument("-o", "--out", dest="out_path", default=None, help="Output .glb file path")
    ap.add_argument("--batch", dest="batch_dir", default=None, help="Recursively export all .cjson/.pjson in dir")
    ap.add_argument("--out-dir", dest="out_dir", default=None, help="Output directory for --batch")
    ap.add_argument("--lod", choices=("0", "1", "2", "all"), default="0", help="Creature LOD to export (default: 0)")
    ap.add_argument(
        "--blender-coords", action="store_true",
        help="Export in Blender +Z-up / -Y-forward coords (default: glTF +Y-up, exact inverse of import_glb.py)",
    )
    ap.add_argument(
        "--color-format", choices=("float", "u8"), default="float",
        help="COLOR_0 linear encoding: float (VEC4 FLOAT, lossless) or u8 (normalized VEC4 UNSIGNED_BYTE)",
    )
    ap.add_argument("--validate", action="store_true", help="Self-validate each exported .glb against glTF 2.0 rules")
    ap.add_argument("--quiet", action="store_true", help="Suppress per-file summary lines")
    args = ap.parse_args(argv)

    if args.batch_dir:
        bdir = Path(args.batch_dir)
        if not bdir.is_dir():
            print(f"error: --batch directory not found: {bdir}", file=sys.stderr)
            return 1
        odir = Path(args.out_dir) if args.out_dir else bdir
        files = sorted(list(bdir.rglob("*.cjson")) + list(bdir.rglob("*.pjson")))
        if not files:
            print(f"error: no .cjson or .pjson files found under {bdir}", file=sys.stderr)
            return 1
        stem_counts: dict[str, int] = {}
        for fp in files:
            stem_counts[fp.stem] = stem_counts.get(fp.stem, 0) + 1
        ok = 0
        for fp in files:
            if stem_counts[fp.stem] > 1:
                out_p = odir / fp.relative_to(bdir).with_suffix(".glb")
            else:
                out_p = odir / f"{fp.stem}.glb"
            try:
                info = export_file(
                    fp, out_p, lod_mode=args.lod, blender_coords=args.blender_coords,
                    color_format=args.color_format, validate=args.validate,
                )
            except ExportError as exc:
                print(f"error: {exc}", file=sys.stderr)
                return 1
            ok += 1
            if not args.quiet:
                vtag = " [VALID]" if args.validate else ""
                print(f"exported {info['kind']} {fp.name} -> {out_p} ({info['bytes']} B){vtag}")
        if not args.quiet:
            print(f"batch complete: {ok} .glb files written to {odir}")
        return 0

    src_str = args.input or args.in_flag
    if not src_str:
        ap.error("an input .cjson/.pjson path (or --batch <dir>) is required")
    in_path = Path(src_str)
    if not in_path.is_file():
        print(f"error: input file not found: {in_path}", file=sys.stderr)
        return 1
    out_path = Path(args.out_path) if args.out_path else in_path.with_suffix(".glb")

    try:
        info = export_file(
            in_path, out_path, lod_mode=args.lod, blender_coords=args.blender_coords,
            color_format=args.color_format, validate=args.validate,
        )
    except ExportError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if not args.quiet:
        vtag = " [VALID]" if args.validate else ""
        print(f"exported {info['kind']} {in_path.name} -> {out_path} ({info['bytes']} B){vtag}")
    return 0


if __name__ == "__main__":
    sys.exit(main())