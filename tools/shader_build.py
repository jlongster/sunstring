#!/usr/bin/env python3
"""ShaderForge — declarative, content-addressed Metal shader build DAG for bow.

Pure Python 3.9+ standard library. Zero third-party dependencies.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import itertools
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
import time
from typing import Any, Dict, Iterable, List, Optional, Sequence, Set, Tuple

CACHE_VERSION = "v1"
MANIFEST_SCHEMA = 1
XCODE_DEFAULT_DEV_DIR = "/Applications/Xcode.app/Contents/Developer"
MAX_META_ENTRIES = 8

MATH_FLAGS: Dict[str, List[str]] = {
    "fast": ["-fmetal-math-mode=fast", "-fmetal-math-fp32-functions=fast"],
    "relaxed": ["-fmetal-math-mode=relaxed", "-fmetal-math-fp32-functions=fast"],
    "safe": ["-fmetal-math-mode=safe", "-fmetal-math-fp32-functions=precise"],
}

TOP_KEYS = {"schema", "defaults", "abi_headers", "budgets", "constants", "libraries", "pipelines"}
DEFAULT_KEYS = {
    "std",
    "min_os",
    "opt",
    "math",
    "preserve_invariance",
    "werror",
    "warnings",
    "includes",
    "defines",
}
BUDGET_KEYS = {
    "max_air_tus",
    "max_axes_per_pipeline",
    "max_raw_product_per_pipeline",
    "max_variants_per_pipeline",
    "max_psos_per_library",
    "max_total_psos",
    "air_cache_max_mb",
}
CONST_KEYS = {"index", "type", "values", "default", "dev_only", "msl_name", "labels", "description"}
LIB_KEYS = {"units", "required_entries", "optional"}
UNIT_KEYS = {
    "src",
    "frontend",
    "math",
    "fp_contract",
    "optional",
    "defines",
    "warnings",
    "required_entries",
}
PIPELINE_KEYS = {"lib", "vs", "fs", "cs", "axes", "exclude", "variants", "status"}

DIAG_RE = re.compile(
    r"^(?P<file>.+?):(?P<line>\d+):(?P<col>\d+):\s*"
    r"(?P<sev>fatal error|error|warning|note):\s*(?P<msg>.*)$"
)
NM_RE = re.compile(r"^(?:[0-9a-fA-F]+\s+)?([Tt])\s+(\S+)$")
FINITE_RE = re.compile(r"\b(isfinite|isnan|isinf)\s*\(")
COMMENT_OR_STR_RE = re.compile(
    r"//[^\n]*|/\*.*?\*/|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'",
    re.DOTALL,
)
INCLUDE_RE = re.compile(r'^\s*#\s*include\s*"([^"]+)"', re.MULTILINE)


class ShaderBuildError(Exception):
    """Raised on configuration, toolchain, validation, or build failure."""


def _is_int(val: Any) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _sha256_parts(parts: Iterable[str]) -> str:
    h = hashlib.sha256()
    for p in parts:
        b = p.encode("utf-8")
        h.update(str(len(b)).encode("ascii"))
        h.update(b":")
        h.update(b)
        h.update(b"|")
    return h.hexdigest()


class HashCache:
    """Thread-safe per-run file SHA-256 cache."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cache: Dict[str, Tuple[int, int, int, str]] = {}

    def sha256(self, path: Path) -> str:
        key = str(path)
        st = path.stat()
        sig = (st.st_mtime_ns, st.st_size, st.st_ino)
        with self._lock:
            hit = self._cache.get(key)
            if hit is not None and hit[:3] == sig:
                return hit[3]
        h = hashlib.sha256()
        with path.open("rb") as fh:
            while True:
                chunk = fh.read(65536)
                if not chunk:
                    break
                h.update(chunk)
        digest = h.hexdigest()
        with self._lock:
            self._cache[key] = (sig[0], sig[1], sig[2], digest)
        return digest


def _to_rel_posix(path: Path, root: Path) -> str:
    try:
        return path.resolve().relative_to(root).as_posix()
    except ValueError:
        return path.resolve().as_posix()


def _from_manifest_path(rel_or_abs: str, root: Path) -> Path:
    p = Path(rel_or_abs)
    return p if p.is_absolute() else (root / p)


def _atomic_write_text(dest: Path, text: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.parent / f"{dest.name}.new.{os.getpid()}.{threading.get_ident()}"
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, dest)
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


def _atomic_write_json(dest: Path, obj: Any) -> None:
    _atomic_write_text(dest, json.dumps(obj, indent=2, sort_keys=False) + "\n")


def _use_color(stream: Any) -> bool:
    if os.environ.get("NO_COLOR"):
        return False
    return bool(getattr(stream, "isatty", lambda: False)())


def _color(text: str, code: str, enabled: bool) -> str:
    return f"\033[{code}m{text}\033[0m" if enabled else text


# ---------------------------------------------------------------------------
# Schema & permutation budget validation
# ---------------------------------------------------------------------------

def _reject_unknown(obj: Dict[str, Any], allowed: Set[str], ctx: str) -> None:
    unknown = sorted(set(obj.keys()) - allowed)
    if unknown:
        raise ShaderBuildError(f"{ctx}: unknown key(s): {', '.join(unknown)}")


def _check_const_value(val: Any, ctype: str, ctx: str) -> None:
    if ctype == "bool":
        if not isinstance(val, bool):
            raise ShaderBuildError(f"{ctx}: expected bool, got {val!r}")
    elif ctype == "uint":
        if not _is_int(val) or val < 0:
            raise ShaderBuildError(f"{ctx}: expected non-negative int (uint), got {val!r}")
    elif ctype == "int":
        if not _is_int(val):
            raise ShaderBuildError(f"{ctx}: expected int, got {val!r}")
    elif ctype == "float":
        if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
            raise ShaderBuildError(f"{ctx}: expected finite float, got {val!r}")


def load_and_validate_spec(manifest_path: Path) -> Dict[str, Any]:
    if not manifest_path.is_file():
        raise ShaderBuildError(f"manifest not found: {manifest_path}")
    try:
        spec = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ShaderBuildError(f"invalid JSON in {manifest_path}: {exc}") from exc
    if not isinstance(spec, dict):
        raise ShaderBuildError(f"{manifest_path}: top-level must be a JSON object")

    _reject_unknown(spec, TOP_KEYS, "shaders.json")
    if spec.get("schema") != MANIFEST_SCHEMA:
        raise ShaderBuildError(f"shaders.json: expected schema={MANIFEST_SCHEMA}, got {spec.get('schema')!r}")

    defaults = spec.get("defaults")
    if not isinstance(defaults, dict):
        raise ShaderBuildError("shaders.json: 'defaults' must be an object")
    _reject_unknown(defaults, DEFAULT_KEYS, "defaults")
    if defaults.get("math", "fast") not in MATH_FLAGS:
        raise ShaderBuildError(f"defaults.math: invalid {defaults.get('math')!r}")
    for key in ("std", "min_os", "opt"):
        if not isinstance(defaults.get(key), str) or not defaults[key]:
            raise ShaderBuildError(f"defaults.{key}: must be a non-empty string")
    for key in ("preserve_invariance", "werror"):
        if key in defaults and not isinstance(defaults[key], bool):
            raise ShaderBuildError(f"defaults.{key}: must be a bool")
    for key in ("warnings", "includes"):
        val = defaults.get(key, [])
        if not isinstance(val, list) or not all(isinstance(x, str) for x in val):
            raise ShaderBuildError(f"defaults.{key}: must be a list of strings")
    if not isinstance(defaults.get("defines", {}), dict):
        raise ShaderBuildError("defaults.defines: must be an object")

    abi_headers = spec.get("abi_headers", [])
    if not isinstance(abi_headers, list) or not all(isinstance(x, str) for x in abi_headers):
        raise ShaderBuildError("abi_headers: must be a list of strings")

    budgets = spec.get("budgets")
    if not isinstance(budgets, dict):
        raise ShaderBuildError("budgets: must be an object")
    _reject_unknown(budgets, BUDGET_KEYS, "budgets")
    for key in BUDGET_KEYS:
        val = budgets.get(key)
        if not _is_int(val) or val <= 0:
            raise ShaderBuildError(f"budgets.{key}: must be a positive integer, got {val!r}")

    constants = spec.get("constants", {})
    if not isinstance(constants, dict):
        raise ShaderBuildError("constants: must be an object")
    seen_indices: Dict[int, str] = {}
    for cname, cdef in constants.items():
        ctx = f"constants.{cname}"
        if not isinstance(cdef, dict):
            raise ShaderBuildError(f"{ctx}: must be an object")
        _reject_unknown(cdef, CONST_KEYS, ctx)
        idx = cdef.get("index")
        if not _is_int(idx) or idx < 0 or idx > 65535:
            raise ShaderBuildError(f"{ctx}.index: must be int in 0..65535")
        if idx in seen_indices:
            raise ShaderBuildError(f"{ctx}.index={idx} collides with constants.{seen_indices[idx]}")
        seen_indices[idx] = cname
        ctype = cdef.get("type")
        if ctype not in ("bool", "uint", "int", "float"):
            raise ShaderBuildError(f"{ctx}.type: invalid {ctype!r}")
        vals = cdef.get("values")
        if not isinstance(vals, list) or not vals:
            raise ShaderBuildError(f"{ctx}.values: must be a non-empty list")
        for v in vals:
            _check_const_value(v, ctype, f"{ctx}.values")
        if "default" not in cdef:
            raise ShaderBuildError(f"{ctx}: missing 'default'")
        _check_const_value(cdef["default"], ctype, f"{ctx}.default")
        if cdef["default"] not in vals:
            raise ShaderBuildError(f"{ctx}.default ({cdef['default']!r}) must be in values")
        if "dev_only" in cdef and not isinstance(cdef["dev_only"], bool):
            raise ShaderBuildError(f"{ctx}.dev_only: must be a bool")
        if "msl_name" in cdef and not isinstance(cdef["msl_name"], str):
            raise ShaderBuildError(f"{ctx}.msl_name: must be a string")
        if "labels" in cdef and not isinstance(cdef["labels"], dict):
            raise ShaderBuildError(f"{ctx}.labels: must be an object")
        if "description" in cdef and not isinstance(cdef["description"], str):
            raise ShaderBuildError(f"{ctx}.description: must be a string")

    libs = spec.get("libraries")
    if not isinstance(libs, dict) or not libs:
        raise ShaderBuildError("libraries: must be a non-empty object")
    for lname, ldef in libs.items():
        ctx = f"libraries.{lname}"
        if not isinstance(ldef, dict):
            raise ShaderBuildError(f"{ctx}: must be an object")
        _reject_unknown(ldef, LIB_KEYS, ctx)
        if "optional" in ldef and not isinstance(ldef["optional"], bool):
            raise ShaderBuildError(f"{ctx}.optional: must be a bool")
        req = ldef.get("required_entries", [])
        if not isinstance(req, list) or not all(isinstance(x, str) for x in req):
            raise ShaderBuildError(f"{ctx}.required_entries: must be a list of strings")
        units = ldef.get("units")
        if not isinstance(units, list) or not units:
            raise ShaderBuildError(f"{ctx}.units: must be a non-empty list")
        seen_src: Set[str] = set()
        for i, u in enumerate(units):
            uctx = f"{ctx}.units[{i}]"
            if not isinstance(u, dict):
                raise ShaderBuildError(f"{uctx}: must be an object")
            _reject_unknown(u, UNIT_KEYS, uctx)
            src = u.get("src")
            if not isinstance(src, str) or not src or "\\" in src or src.startswith("/"):
                raise ShaderBuildError(f"{uctx}.src: must be a repo-relative POSIX path")
            if src in seen_src:
                raise ShaderBuildError(f"{uctx}.src: duplicate unit {src!r} in library {lname!r}")
            seen_src.add(src)
            fe = u.get("frontend", "msl")
            if fe != "msl":
                raise ShaderBuildError(f"{uctx}.frontend: unsupported frontend {fe!r} (only 'msl')")
            m = u.get("math", defaults.get("math", "fast"))
            if m not in MATH_FLAGS:
                raise ShaderBuildError(f"{uctx}.math: invalid {m!r}")
            if "fp_contract" in u and u["fp_contract"] not in ("off", "on", "fast"):
                raise ShaderBuildError(f"{uctx}.fp_contract: invalid {u['fp_contract']!r}")
            if "optional" in u and not isinstance(u["optional"], bool):
                raise ShaderBuildError(f"{uctx}.optional: must be a bool")
            if "defines" in u and not isinstance(u["defines"], dict):
                raise ShaderBuildError(f"{uctx}.defines: must be an object")
            if "warnings" in u and (
                not isinstance(u["warnings"], list) or not all(isinstance(x, str) for x in u["warnings"])
            ):
                raise ShaderBuildError(f"{uctx}.warnings: must be a list of strings")
            if "required_entries" in u and (
                not isinstance(u["required_entries"], list)
                or not all(isinstance(x, str) for x in u["required_entries"])
            ):
                raise ShaderBuildError(f"{uctx}.required_entries: must be a list of strings")

    pipelines = spec.get("pipelines", {})
    if not isinstance(pipelines, dict):
        raise ShaderBuildError("pipelines: must be an object")
    for pname, pdef in pipelines.items():
        ctx = f"pipelines.{pname}"
        if not isinstance(pdef, dict):
            raise ShaderBuildError(f"{ctx}: must be an object")
        _reject_unknown(pdef, PIPELINE_KEYS, ctx)
        if pdef.get("lib") not in libs:
            raise ShaderBuildError(f"{ctx}.lib: unknown library {pdef.get('lib')!r}")
        has_cs = "cs" in pdef
        has_vs = "vs" in pdef
        if has_cs == has_vs:
            raise ShaderBuildError(f"{ctx}: specify exactly one of 'cs' or 'vs'")
        if has_cs and "fs" in pdef:
            raise ShaderBuildError(f"{ctx}: compute pipeline cannot specify 'fs'")
        if pdef.get("status", "active") not in ("active", "staged"):
            raise ShaderBuildError(f"{ctx}.status: must be 'active' or 'staged'")
        axes = pdef.get("axes", [])
        if not isinstance(axes, list) or not all(isinstance(a, str) for a in axes):
            raise ShaderBuildError(f"{ctx}.axes: must be a list of constant names")
        for a in axes:
            if a not in constants:
                raise ShaderBuildError(f"{ctx}.axes: unknown constant {a!r}")
        if len(set(axes)) != len(axes):
            raise ShaderBuildError(f"{ctx}.axes: duplicate axis")
        if "exclude" in pdef and (
            not isinstance(pdef["exclude"], list) or not all(isinstance(e, dict) for e in pdef["exclude"])
        ):
            raise ShaderBuildError(f"{ctx}.exclude: must be a list of objects")
        if "variants" in pdef and (
            not isinstance(pdef["variants"], list) or not all(isinstance(v, dict) for v in pdef["variants"])
        ):
            raise ShaderBuildError(f"{ctx}.variants: must be a list of objects")

    return spec


def _matches_rule(combo: Dict[str, Any], rule: Dict[str, Any]) -> bool:
    return all(k in combo and combo[k] == v for k, v in rule.items())


def check_permutation_budgets(spec: Dict[str, Any], active_tu_count: Optional[int] = None) -> Dict[str, Any]:
    budgets = spec["budgets"]
    constants = spec.get("constants", {})
    pipelines = spec.get("pipelines", {})
    libs = spec["libraries"]

    declared_tus = sum(len(ld["units"]) for ld in libs.values())
    tu_count = declared_tus if active_tu_count is None else active_tu_count
    errors: List[str] = []
    if tu_count > budgets["max_air_tus"]:
        errors.append(f"AIR TU count {tu_count} exceeds budgets.max_air_tus ({budgets['max_air_tus']})")

    per_pipeline: Dict[str, Dict[str, int]] = {}
    per_lib_shipping: Dict[str, int] = {k: 0 for k in libs}
    total_shipping = 0
    total_with_dev = 0

    for pname, pdef in pipelines.items():
        axes: List[str] = pdef.get("axes", [])
        if len(axes) > budgets["max_axes_per_pipeline"]:
            errors.append(
                f"pipeline {pname!r}: {len(axes)} axes exceeds max_axes_per_pipeline "
                f"({budgets['max_axes_per_pipeline']})"
            )
        raw = math.prod(len(constants[a]["values"]) for a in axes) if axes else 1
        if raw > budgets["max_raw_product_per_pipeline"]:
            errors.append(
                f"pipeline {pname!r}: raw product {raw} exceeds max_raw_product_per_pipeline "
                f"({budgets['max_raw_product_per_pipeline']})"
            )
            per_pipeline[pname] = {"raw": raw, "shipping": raw, "total": raw}
            continue

        excludes = pdef.get("exclude", [])
        if "variants" in pdef:
            combos = [dict(v) for v in pdef["variants"]]
        else:
            value_lists = [constants[a]["values"] for a in axes]
            combos = [dict(zip(axes, tup)) for tup in itertools.product(*value_lists)]
        combos = [c for c in combos if not any(_matches_rule(c, r) for r in excludes)]

        shipping = 0
        for c in combos:
            is_dev = any(
                constants[k].get("dev_only", False) and v != constants[k]["default"]
                for k, v in c.items()
                if k in constants
            )
            if not is_dev:
                shipping += 1

        if shipping > budgets["max_variants_per_pipeline"]:
            errors.append(
                f"pipeline {pname!r}: {shipping} shipping variants exceeds max_variants_per_pipeline "
                f"({budgets['max_variants_per_pipeline']})"
            )
        per_pipeline[pname] = {"raw": raw, "shipping": shipping, "total": len(combos)}
        per_lib_shipping[pdef["lib"]] += shipping
        total_shipping += shipping
        total_with_dev += len(combos)

    for lname, cnt in per_lib_shipping.items():
        if cnt > budgets["max_psos_per_library"]:
            errors.append(
                f"library {lname!r}: {cnt} shipping PSOs exceeds max_psos_per_library "
                f"({budgets['max_psos_per_library']})"
            )
    if total_shipping > budgets["max_total_psos"]:
        errors.append(
            f"total shipping PSOs {total_shipping} exceeds max_total_psos ({budgets['max_total_psos']})"
        )

    if errors:
        top5 = sorted(per_pipeline.items(), key=lambda kv: kv[1]["shipping"], reverse=True)[:5]
        extra = ""
        if top5:
            extra = "\n  top contributors: " + ", ".join(
                f"{k}={v['shipping']} (raw {v['raw']})" for k, v in top5
            )
        raise ShaderBuildError("permutation budget exceeded:\n  - " + "\n  - ".join(errors) + extra)

    return {
        "air_tus": tu_count,
        "max_air_tus": budgets["max_air_tus"],
        "shipping_psos": total_shipping,
        "total_psos_with_dev": total_with_dev,
        "max_total_psos": budgets["max_total_psos"],
        "per_library_psos": per_lib_shipping,
    }


# ---------------------------------------------------------------------------
# Toolchain auto-detection (subprocess-scoped DEVELOPER_DIR)
# ---------------------------------------------------------------------------

class Toolchain:
    def __init__(self, metal: str, metallib: str, metal_nm: str, version: str, dev_dir: Optional[str]) -> None:
        self.metal = metal
        self.metallib = metallib
        self.metal_nm = metal_nm
        self.version = version
        self.version_line = version.splitlines()[0].strip() if version else "unknown"
        self.dev_dir = dev_dir

    def env(self) -> Dict[str, str]:
        env = os.environ.copy()
        if self.dev_dir is not None:
            env["DEVELOPER_DIR"] = self.dev_dir
        return env


def _xcrun_find(tool: str, dev_dir: Optional[str]) -> Optional[str]:
    env = os.environ.copy()
    if dev_dir is None:
        env.pop("DEVELOPER_DIR", None)
    else:
        env["DEVELOPER_DIR"] = dev_dir
    try:
        res = subprocess.run(
            ["xcrun", "-sdk", "macosx", "--find", tool],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
    except FileNotFoundError:
        return None
    if res.returncode == 0:
        path = res.stdout.strip()
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def _query_metal_version(metal: str, dev_dir: Optional[str]) -> Optional[str]:
    env = os.environ.copy()
    if dev_dir is not None:
        env["DEVELOPER_DIR"] = dev_dir
    else:
        env.pop("DEVELOPER_DIR", None)
    try:
        vres = subprocess.run(
            [metal, "--version"],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
    except OSError:
        return None
    if vres.returncode != 0:
        return None
    return (vres.stdout or vres.stderr).strip()


def _toolchain_cache_key() -> str:
    env_dev = os.environ.get("DEVELOPER_DIR", "")
    try:
        sel = os.path.realpath("/var/db/xcode_select_link")
    except OSError:
        sel = ""
    return f"{env_dev}|{sel}"


def detect_toolchain(cache_dir: Optional[Path] = None) -> Toolchain:
    tc_cache = (cache_dir / "toolchain.json") if cache_dir is not None else None
    tc_key = _toolchain_cache_key()
    if tc_cache is not None and tc_cache.is_file():
        try:
            cached = json.loads(tc_cache.read_text(encoding="utf-8"))
            if isinstance(cached, dict) and cached.get("key") == tc_key:
                metal = cached.get("metal", "")
                metallib = cached.get("metallib", "")
                metal_nm = cached.get("metal_nm", "")
                dev_dir = cached.get("dev_dir")
                if all(p and os.path.isfile(p) and os.access(p, os.X_OK) for p in (metal, metallib, metal_nm)):
                    version = _query_metal_version(metal, dev_dir)
                    if version is not None:
                        return Toolchain(metal, metallib, metal_nm, version, dev_dir)
        except (OSError, json.JSONDecodeError):
            pass

    candidates: List[Optional[str]] = []
    env_dev = os.environ.get("DEVELOPER_DIR")
    if env_dev:
        candidates.append(env_dev)
    candidates.append(None)
    if os.path.isdir(XCODE_DEFAULT_DEV_DIR) and XCODE_DEFAULT_DEV_DIR not in candidates:
        candidates.append(XCODE_DEFAULT_DEV_DIR)

    for dev_dir in candidates:
        metal = _xcrun_find("metal", dev_dir)
        if not metal:
            continue
        bin_dir = Path(metal).parent
        metallib_p = bin_dir / "metallib"
        nm_p = bin_dir / "metal-nm"
        metallib = str(metallib_p) if (metallib_p.is_file() and os.access(metallib_p, os.X_OK)) else _xcrun_find("metallib", dev_dir)
        metal_nm = str(nm_p) if (nm_p.is_file() and os.access(nm_p, os.X_OK)) else _xcrun_find("metal-nm", dev_dir)
        if not metallib or not metal_nm:
            continue
        version = _query_metal_version(metal, dev_dir)
        if version is None:
            continue
        if tc_cache is not None:
            try:
                _atomic_write_json(tc_cache, {
                    "key": tc_key,
                    "dev_dir": dev_dir,
                    "metal": metal,
                    "metallib": metallib,
                    "metal_nm": metal_nm,
                })
            except OSError:
                pass
        return Toolchain(metal, metallib, metal_nm, version, dev_dir)

    raise ShaderBuildError(
        "Metal toolchain (metal, metallib, metal-nm) not found.\n"
        f"  Install Xcode ({XCODE_DEFAULT_DEV_DIR}) and run:\n"
        "    xcodebuild -downloadComponent MetalToolchain\n"
        "  (or set DEVELOPER_DIR to a valid Xcode Developer directory)."
    )


# ---------------------------------------------------------------------------
# Depfile parsing & static hygiene checks
# ---------------------------------------------------------------------------

def parse_depfile(dep_path: Path, root: Path, src_rel: str) -> List[str]:
    text = dep_path.read_text(encoding="utf-8", errors="replace")
    # Join backslash-newline continuations.
    text = re.sub(r"\\\r?\n", " ", text)
    src_abs = (root / src_rel).resolve()
    deps: Set[str] = set()

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        # Find first unescaped colon.
        colon_idx = -1
        i = 0
        n = len(line)
        while i < n:
            ch = line[i]
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == ":":
                colon_idx = i
                break
            i += 1
        if colon_idx < 0:
            continue
        rhs = line[colon_idx + 1 :].strip()
        if not rhs:
            # Phony target emitted by -MP.
            continue
        # Tokenize RHS respecting backslash escapes.
        tok: List[str] = []
        i = 0
        m = len(rhs)
        while i < m:
            ch = rhs[i]
            if ch == "\\" and i + 1 < m:
                nxt = rhs[i + 1]
                if nxt in (" ", "\t", "\\", ":", "#"):
                    tok.append(nxt)
                    i += 2
                    continue
            if ch.isspace():
                if tok:
                    _add_dep_token("".join(tok), root, src_abs, deps)
                    tok = []
            else:
                tok.append(ch)
            i += 1
        if tok:
            _add_dep_token("".join(tok), root, src_abs, deps)

    return sorted(deps)


_SYSTEM_DEP_PREFIXES = (
    "/Applications/Xcode.app/",
    "/Library/Developer/CommandLineTools/",
    "/var/run/com.apple.security.cryptexd/",
    "/private/var/run/com.apple.security.cryptexd/",
)


def _add_dep_token(token: str, root: Path, src_abs: Path, out: Set[str]) -> None:
    p = Path(token)
    if not p.is_absolute():
        p = root / p
    resolved = p.resolve()
    if resolved == src_abs:
        return
    posix = resolved.as_posix()
    # -fmodules=stdlib causes -MMD to emit the toolchain's module.modulemap;
    # toolchain identity is already captured by `metal --version` in the cache key.
    if posix.startswith(_SYSTEM_DEP_PREFIXES) or ".xctoolchain/" in posix:
        return
    out.add(_to_rel_posix(resolved, root))


def _strip_comments_and_strings(src: str) -> str:
    def _repl(match: re.Match[str]) -> str:
        # Preserve newlines so reported line numbers stay exact.
        return "\n" * match.group(0).count("\n")

    return COMMENT_OR_STR_RE.sub(_repl, src)


def scan_finite_calls(path: Path) -> List[Tuple[int, str]]:
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    cleaned = _strip_comments_and_strings(raw)
    hits: List[Tuple[int, str]] = []
    for lineno, line in enumerate(cleaned.splitlines(), start=1):
        for m in FINITE_RE.finditer(line):
            hits.append((lineno, m.group(1)))
    return hits


def _quick_includes(src_path: Path, root: Path, inc_dirs: Sequence[Path], seen: Optional[Set[str]] = None) -> List[str]:
    if seen is None:
        seen = set()
    try:
        raw = src_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    cleaned = _strip_comments_and_strings(raw)
    for m in INCLUDE_RE.finditer(cleaned):
        inc = m.group(1)
        for base in (src_path.parent, *inc_dirs):
            cand = (base / inc).resolve()
            if cand.is_file():
                rel = _to_rel_posix(cand, root)
                if rel not in seen:
                    seen.add(rel)
                    _quick_includes(cand, root, inc_dirs, seen)
                break
    return sorted(seen)


def lint_fast_math_finite(
    root: Path,
    units_with_deps: Sequence[Tuple[str, str, Sequence[str]]],
) -> List[str]:
    """Return error strings for any math='fast' TU (or transitive header) calling isfinite/isnan/isinf."""
    file_hits: Dict[str, List[Tuple[int, str]]] = {}
    errors: List[str] = []
    for src_rel, math_mode, deps in units_with_deps:
        if math_mode != "fast":
            continue
        for rel in (src_rel, *deps):
            if rel not in file_hits:
                file_hits[rel] = scan_finite_calls(_from_manifest_path(rel, root))
            for lineno, fn in file_hits[rel]:
                via = "" if rel == src_rel else f" (included by {src_rel})"
                errors.append(
                    f"{rel}:{lineno}: {fn}() used under math='fast'{via}; "
                    "switch TU to math='relaxed' or 'safe' so NaN/Inf guards are not folded away"
                )
    return errors


def run_optional_abi_check(root: Path, manifest_path: Path) -> Tuple[bool, str]:
    checker = root / "tools" / "shader_abi_check.py"
    if not checker.is_file():
        return True, ""
    res = subprocess.run(
        [sys.executable, str(checker), "--root", str(root), "--manifest", str(manifest_path), "--quiet"],
        cwd=str(root),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    out = (res.stdout + ("\n" + res.stderr if res.stderr else "")).strip()
    return res.returncode == 0, out


# ---------------------------------------------------------------------------
# Pretty diagnostic formatting & deduplication
# ---------------------------------------------------------------------------

def format_diagnostics(tu_stderrs: Sequence[Tuple[str, str]], color: bool) -> Tuple[str, List[Dict[str, Any]]]:
    """Deduplicate identical (file, line, col, sev, msg) diagnostics across TUs."""
    records: Dict[Tuple[str, str, str, str, str], Dict[str, Any]] = {}
    order: List[Tuple[str, str, str, str, str]] = []
    unparsed: List[Tuple[str, str]] = []

    for tu, stderr in tu_stderrs:
        if not stderr.strip():
            continue
        cur_key: Optional[Tuple[str, str, str, str, str]] = None
        cur_is_new = False
        for line in stderr.splitlines():
            m = DIAG_RE.match(line)
            if m and m.group("sev") != "note":
                key = (m.group("file"), m.group("line"), m.group("col"), m.group("sev"), m.group("msg"))
                cur_key = key
                if key not in records:
                    records[key] = {
                        "file": key[0],
                        "line": int(key[1]),
                        "col": int(key[2]),
                        "severity": key[3],
                        "message": key[4],
                        "tus": [tu],
                        "context": [],
                    }
                    order.append(key)
                    cur_is_new = True
                else:
                    if tu not in records[key]["tus"]:
                        records[key]["tus"].append(tu)
                    cur_is_new = False
            elif cur_key is not None:
                if cur_is_new and len(records[cur_key]["context"]) < 12:
                    records[cur_key]["context"].append(line)
            else:
                if line.strip():
                    unparsed.append((tu, line))

    lines: List[str] = []
    structured: List[Dict[str, Any]] = []
    for key in order:
        rec = records[key]
        structured.append(rec)
        sev = rec["severity"]
        sev_code = "1;31" if "error" in sev else "1;33"
        loc = _color(f"{rec['file']}:{rec['line']}:{rec['col']}:", "1", color)
        sev_s = _color(f"{sev}:", sev_code, color)
        lines.append(f"{loc} {sev_s} {rec['message']}")
        for ctx_line in rec["context"]:
            if "^" in ctx_line and ctx_line.strip().startswith(("^", "~")):
                lines.append("  " + _color(ctx_line, "1;32", color))
            else:
                lines.append("  " + ctx_line)
        if len(rec["tus"]) > 1:
            also = ", ".join(rec["tus"][1:])
            lines.append(_color(f"  (in {rec['tus'][0]}; also included by: {also})", "2", color))
        elif rec["file"] != rec["tus"][0] and not rec["file"].endswith(rec["tus"][0]):
            lines.append(_color(f"  (while compiling {rec['tus'][0]})", "2", color))

    for tu, line in unparsed:
        lines.append(f"[{tu}] {line}")
        structured.append({"file": tu, "line": 0, "col": 0, "severity": "info", "message": line, "tus": [tu]})

    return "\n".join(lines), structured


# ---------------------------------------------------------------------------
# Flag construction, optional PCH & CAS .air cache
# ---------------------------------------------------------------------------

def _define_flags(defines: Dict[str, Any]) -> List[str]:
    out: List[str] = []
    for k in sorted(defines.keys()):
        v = defines[k]
        if v is None or v is True:
            out.append(f"-D{k}")
        elif v is False:
            continue
        else:
            out.append(f"-D{k}={v}")
    return out


def build_unit_flags(
    spec: Dict[str, Any],
    unit: Dict[str, Any],
    root: Path,
    debug_sources: bool,
    no_werror: bool,
) -> Tuple[List[str], List[str], str]:
    """Return (core_flags_for_key, pch_profile_flags, math_mode)."""
    d = spec["defaults"]
    math_mode = unit.get("math", d.get("math", "fast"))
    opt = d["opt"].lstrip("-")
    flags: List[str] = [
        f"-std={d['std']}",
        f"-mmacosx-version-min={d['min_os']}",
        f"-{opt}",
    ]
    if d.get("preserve_invariance", True):
        flags.append("-fpreserve-invariance")
    flags.extend(MATH_FLAGS[math_mode])
    if "fp_contract" in unit:
        flags.append(f"-ffp-contract={unit['fp_contract']}")

    warnings = list(d.get("warnings", [])) + list(unit.get("warnings", []))
    flags.extend(warnings)
    if d.get("werror", True) and not no_werror:
        flags.append("-Werror")

    for inc in d.get("includes", []):
        flags.extend(["-I", inc])

    merged_defs = dict(d.get("defines", {}))
    merged_defs.update(unit.get("defines", {}))
    flags.extend(_define_flags(merged_defs))

    if debug_sources:
        flags.extend([
            "-gline-tables-only",
            "-frecord-sources",
            f"-ffile-prefix-map={root}=bow",
            "-fdebug-compilation-dir=.",
        ])

    # Diagnostic formatting flags don't alter codegen, keep deterministic.
    diag_flags = [
        "-fno-color-diagnostics",
        "-fdiagnostics-show-option",
        "-fdiagnostics-show-note-include-stack",
        "-ferror-limit=12",
    ]
    pch_profile = list(flags)
    return flags + diag_flags, pch_profile, math_mode


def prepare_pchs(
    tc: Toolchain,
    root: Path,
    cache_dir: Path,
    profiles: Dict[str, List[str]],
    hasher: HashCache,
) -> Tuple[Dict[str, Tuple[Path, str]], List[str]]:
    """Build one <metal_stdlib> PCH per normalized flag profile, with graceful fallback."""
    pch_dir = cache_dir / "pch"
    pch_dir.mkdir(parents=True, exist_ok=True)
    hdr = pch_dir / "stdlib.h"
    hdr_content = "#include <metal_stdlib>\n"
    if not hdr.is_file() or hdr.read_text(encoding="utf-8") != hdr_content:
        _atomic_write_text(hdr, hdr_content)

    results: Dict[str, Tuple[Path, str]] = {}
    warnings: List[str] = []
    env = tc.env()

    for prof_key, prof_flags in sorted(profiles.items()):
        pch_path = pch_dir / f"stdlib_{prof_key[:16]}.pch"
        if pch_path.is_file():
            results[prof_key] = (pch_path, hasher.sha256(pch_path))
            continue
        tmp_pch = pch_dir / f"stdlib_{prof_key[:16]}.pch.tmp.{os.getpid()}"
        # Try -x metal-header (invokes -emit-pch in the Metal clang driver), then explicit -emit-pch.
        attempts = [
            [tc.metal, *prof_flags, "-x", "metal-header", "-fpch-validate-input-files-content", str(hdr), "-o", str(tmp_pch)],
            [tc.metal, *prof_flags, "-x", "metal-header", "-Xclang", "-emit-pch", str(hdr), "-o", str(tmp_pch)],
        ]
        ok = False
        last_err = ""
        for cmd in attempts:
            res = subprocess.run(
                cmd,
                cwd=str(root),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
            )
            if res.returncode == 0 and tmp_pch.is_file():
                os.replace(tmp_pch, pch_path)
                results[prof_key] = (pch_path, hasher.sha256(pch_path))
                ok = True
                break
            last_err = (res.stderr or res.stdout).strip().splitlines()[0] if (res.stderr or res.stdout).strip() else f"exit {res.returncode}"
            try:
                tmp_pch.unlink()
            except OSError:
                pass
        if not ok:
            warnings.append(f"PCH unavailable for profile {prof_key[:8]} ({last_err}); falling back to standard compile")
    return results, warnings


def _load_meta_entries(meta_path: Path) -> List[Dict[str, Any]]:
    if not meta_path.is_file():
        return []
    try:
        data = json.loads(meta_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return []
    if isinstance(data, dict) and isinstance(data.get("entries"), list):
        return data["entries"]
    return []


def _compute_air_key(base_key: str, deps: Sequence[str], root: Path, hasher: HashCache) -> Optional[str]:
    parts = [base_key]
    for rel_h in sorted(deps):
        hp = _from_manifest_path(rel_h, root)
        if not hp.is_file():
            return None
        try:
            parts.append(f"{rel_h}={hasher.sha256(hp)}")
        except OSError:
            return None
    return _sha256_parts(parts)


def _obj_path(cache_dir: Path, air_key: str) -> Path:
    return cache_dir / "obj" / air_key[:2] / f"{air_key}.air"


def compile_unit(
    tc: Toolchain,
    root: Path,
    cache_dir: Path,
    pcm_dir: Path,
    lib_name: str,
    unit: Dict[str, Any],
    core_flags: List[str],
    math_mode: str,
    pch_info: Optional[Tuple[Path, str]],
    hasher: HashCache,
) -> Dict[str, Any]:
    t0 = time.perf_counter()
    src_rel = unit["src"]
    src_path = root / src_rel
    src_hash = hasher.sha256(src_path)
    pch_key = pch_info[1] if pch_info is not None else "none"
    # Exclude -o, -MF, -MT, -fmodules-cache-path, and -include-pch path from the key.
    norm_flags_str = json.dumps(core_flags, separators=(",", ":"))
    base_key = _sha256_parts([CACHE_VERSION, tc.version, norm_flags_str, pch_key, src_rel, src_hash])

    meta_path = cache_dir / "meta" / f"{base_key}.json"
    entries = _load_meta_entries(meta_path)
    for entry in entries:
        deps = entry.get("deps")
        expected_key = entry.get("air_key")
        if not isinstance(deps, list) or not isinstance(expected_key, str):
            continue
        air_key = _compute_air_key(base_key, deps, root, hasher)
        if air_key is not None and air_key == expected_key:
            cached = _obj_path(cache_dir, air_key)
            if cached.is_file():
                try:
                    os.utime(cached, None)
                except OSError:
                    pass
                elapsed_ms = (time.perf_counter() - t0) * 1000.0
                return {
                    "ok": True,
                    "lib": lib_name,
                    "src": src_rel,
                    "math": math_mode,
                    "air_key": air_key,
                    "air_path": cached,
                    "deps": sorted(deps),
                    "cache": "hit",
                    "compile_ms": round(elapsed_ms, 2),
                    "stderr": "",
                    "pch_used": pch_info is not None,
                }

    # Cache miss: compile to PID/thread-unique temp files, then atomically install.
    tmp_dir = cache_dir / "tmp"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    tag = f"{os.getpid()}.{threading.get_ident()}.{base_key[:12]}"
    tmp_air = tmp_dir / f"{tag}.air"
    tmp_dep = tmp_dir / f"{tag}.d"

    cmd = [tc.metal, *core_flags]
    if pch_info is not None:
        cmd.extend(["-include-pch", str(pch_info[0])])
    else:
        cmd.extend(["-fmodules=stdlib", f"-fmodules-cache-path={pcm_dir}"])
    cmd.extend(["-MMD", "-MP", "-MF", str(tmp_dep), "-MT", str(tmp_air), "-c", src_rel, "-o", str(tmp_air)])

    try:
        res = subprocess.run(
            cmd,
            cwd=str(root),
            env=tc.env(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        # Graceful fallback if -include-pch failed specifically due to PCH mismatch/incompatibility.
        used_pch = pch_info is not None
        if res.returncode != 0 and pch_info is not None and "PCH file" in (res.stderr or ""):
            used_pch = False
            fallback_cmd = [
                tc.metal,
                *core_flags,
                "-fmodules=stdlib",
                f"-fmodules-cache-path={pcm_dir}",
                "-MMD",
                "-MP",
                "-MF",
                str(tmp_dep),
                "-MT",
                str(tmp_air),
                "-c",
                src_rel,
                "-o",
                str(tmp_air),
            ]
            res = subprocess.run(
                fallback_cmd,
                cwd=str(root),
                env=tc.env(),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
            )

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        stderr = (res.stderr or "") + (("\n" + res.stdout) if res.stdout.strip() else "")
        if res.returncode != 0 or not tmp_air.is_file():
            return {
                "ok": False,
                "lib": lib_name,
                "src": src_rel,
                "math": math_mode,
                "cache": "miss",
                "compile_ms": round(elapsed_ms, 2),
                "stderr": stderr,
                "returncode": res.returncode,
                "pch_used": used_pch,
            }

        deps = parse_depfile(tmp_dep, root, src_rel) if tmp_dep.is_file() else []
        eff_base_key = (
            base_key
            if used_pch == (pch_info is not None)
            else _sha256_parts([CACHE_VERSION, tc.version, norm_flags_str, "none", src_rel, src_hash])
        )
        air_key = _compute_air_key(eff_base_key, deps, root, hasher)
        if air_key is None:
            raise ShaderBuildError(f"{src_rel}: a dependency vanished during compilation")

        dest_air = _obj_path(cache_dir, air_key)
        dest_air.parent.mkdir(parents=True, exist_ok=True)
        os.replace(tmp_air, dest_air)

        eff_meta = cache_dir / "meta" / f"{eff_base_key}.json"
        new_entries = [e for e in _load_meta_entries(eff_meta) if e.get("air_key") != air_key]
        new_entries.insert(0, {"air_key": air_key, "deps": deps})
        _atomic_write_json(eff_meta, {"src": src_rel, "entries": new_entries[:MAX_META_ENTRIES]})

        return {
            "ok": True,
            "lib": lib_name,
            "src": src_rel,
            "math": math_mode,
            "air_key": air_key,
            "air_path": dest_air,
            "deps": deps,
            "cache": "miss",
            "compile_ms": round(elapsed_ms, 2),
            "stderr": stderr,
            "pch_used": used_pch,
        }
    finally:
        for p in (tmp_air, tmp_dep):
            try:
                p.unlink()
            except OSError:
                pass


def evict_cache_lru(cache_dir: Path, max_mb: int) -> int:
    obj_dir = cache_dir / "obj"
    if not obj_dir.is_dir():
        return 0
    max_bytes = max_mb * 1024 * 1024
    files: List[Tuple[float, int, Path]] = []
    total = 0
    for p in obj_dir.rglob("*.air"):
        try:
            st = p.stat()
        except OSError:
            continue
        files.append((st.st_mtime, st.st_size, p))
        total += st.st_size
    if total <= max_bytes:
        return 0
    files.sort(key=lambda x: x[0])
    removed = 0
    for _, sz, p in files:
        if total <= max_bytes:
            break
        try:
            p.unlink()
            total -= sz
            removed += 1
        except OSError:
            pass
    return removed


def cache_usage(cache_dir: Path) -> Tuple[int, int]:
    obj_dir = cache_dir / "obj"
    if not obj_dir.is_dir():
        return 0, 0
    count = 0
    total = 0
    for p in obj_dir.rglob("*.air"):
        try:
            total += p.stat().st_size
            count += 1
        except OSError:
            pass
    return count, total


# ---------------------------------------------------------------------------
# metal-nm verification & linking
# ---------------------------------------------------------------------------

def inspect_metallib_symbols(tc: Toolchain, metallib_path: Path) -> Tuple[List[str], List[str]]:
    """Return (sorted_unique_entries, duplicate_entries) from metal-nm --defined-only."""
    res = subprocess.run(
        [tc.metal_nm, "--defined-only", str(metallib_path)],
        env=tc.env(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise ShaderBuildError(
            f"metal-nm failed on {metallib_path}: {(res.stderr or res.stdout).strip()}"
        )
    seen: Set[str] = set()
    dups: Set[str] = set()
    for line in res.stdout.splitlines():
        m = NM_RE.match(line.strip())
        if not m:
            continue
        sym = m.group(2)
        if sym in seen:
            dups.add(sym)
        else:
            seen.add(sym)
    return sorted(seen), sorted(dups)


def required_entries_for_lib(spec: Dict[str, Any], lib_name: str, active_units: Sequence[Dict[str, Any]]) -> List[str]:
    req: Set[str] = set(spec["libraries"][lib_name].get("required_entries", []))
    for u in active_units:
        req.update(u.get("required_entries", []))
    for pdef in spec.get("pipelines", {}).values():
        if pdef.get("lib") != lib_name or pdef.get("status", "active") != "active":
            continue
        for k in ("vs", "fs", "cs"):
            if k in pdef and pdef[k]:
                req.add(pdef[k])
    return sorted(req)


def resolve_active_libraries(
    spec: Dict[str, Any],
    root: Path,
    only_libs: Optional[Sequence[str]] = None,
) -> Tuple[Dict[str, List[Dict[str, Any]]], List[str], List[str]]:
    libs = spec["libraries"]
    if only_libs is not None:
        for lname in only_libs:
            if lname not in libs:
                raise ShaderBuildError(
                    f"unknown library {lname!r}; available: {', '.join(sorted(libs.keys()))}"
                )
        names = list(only_libs)
    else:
        names = list(libs.keys())

    active: Dict[str, List[Dict[str, Any]]] = {}
    skipped_libs: List[str] = []
    skipped_units: List[str] = []

    for lname in names:
        ldef = libs[lname]
        lib_opt = bool(ldef.get("optional", False))
        present: List[Dict[str, Any]] = []
        for u in ldef["units"]:
            src_path = root / u["src"]
            if src_path.is_file():
                present.append(u)
            elif u.get("optional", False) or lib_opt:
                skipped_units.append(u["src"])
            else:
                raise ShaderBuildError(f"library {lname!r}: missing required shader source {u['src']}")
        if not present:
            if lib_opt:
                skipped_libs.append(lname)
                continue
            raise ShaderBuildError(f"library {lname!r}: no shader units present")
        active[lname] = present

    return active, skipped_libs, skipped_units


def compute_abi_hash(root: Path, abi_headers: Sequence[str], hasher: HashCache) -> str:
    parts: List[str] = []
    for rel in sorted(abi_headers):
        p = root / rel
        if not p.is_file():
            raise ShaderBuildError(f"missing ABI header: {rel}")
        parts.append(f"{rel}={hasher.sha256(p)}")
    return _sha256_parts(parts)


def _load_prev_manifest(path: Path) -> Optional[Dict[str, Any]]:
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and data.get("schema") == MANIFEST_SCHEMA and isinstance(data.get("libraries"), dict):
            return data
    except (OSError, json.JSONDecodeError):
        return None
    return None


def _build_reverse_deps(libraries_manifest: Dict[str, Any]) -> Dict[str, List[str]]:
    rev: Dict[str, Set[str]] = {}
    for lname, linfo in libraries_manifest.items():
        for u in linfo.get("units", []):
            rev.setdefault(u, set()).add(lname)
        for d in linfo.get("deps", []):
            rev.setdefault(d, set()).add(lname)
    return {k: sorted(v) for k, v in sorted(rev.items())}


def _find_cross_lib_duplicates(libraries_manifest: Dict[str, Any]) -> Dict[str, List[str]]:
    owners: Dict[str, List[str]] = {}
    for lname, linfo in sorted(libraries_manifest.items()):
        for sym in linfo.get("entry_points", []):
            owners.setdefault(sym, []).append(lname)
    return {sym: ls for sym, ls in sorted(owners.items()) if len(ls) > 1}


# ---------------------------------------------------------------------------
# Core build / check / stats / clean / watch
# ---------------------------------------------------------------------------

def run_build(
    root: Path,
    manifest_path: Path,
    out_dir: Path,
    cache_dir: Path,
    only_libs: Optional[Sequence[str]] = None,
    debug_sources: bool = False,
    use_pch: bool = False,
    no_werror: bool = False,
    jobs: Optional[int] = None,
    skip_abi_check: bool = False,
    json_mode: bool = False,
) -> Dict[str, Any]:
    t_start = time.perf_counter()
    spec = load_and_validate_spec(manifest_path)
    all_active, all_skipped_libs, all_skipped_units = resolve_active_libraries(spec, root, None)
    budget_info = check_permutation_budgets(spec, sum(len(v) for v in all_active.values()))

    if only_libs is not None:
        active_libs, skipped_libs, skipped_units = resolve_active_libraries(spec, root, only_libs)
    else:
        active_libs, skipped_libs, skipped_units = all_active, all_skipped_libs, all_skipped_units

    warnings: List[str] = []
    if not skip_abi_check:
        abi_ok, abi_out = run_optional_abi_check(root, manifest_path)
        if not abi_ok:
            raise ShaderBuildError(f"shader_abi_check.py failed:\n{abi_out}")

    tc = detect_toolchain(cache_dir)
    hasher = HashCache()
    abi_headers = list(spec.get("abi_headers", []))
    abi_hash = compute_abi_hash(root, abi_headers, hasher)

    out_dir.mkdir(parents=True, exist_ok=True)
    cache_dir.mkdir(parents=True, exist_ok=True)
    pcm_dir = cache_dir / "pcm"
    pcm_dir.mkdir(parents=True, exist_ok=True)

    # Prepare per-unit flags and optional PCH profiles.
    tasks: List[Tuple[str, Dict[str, Any], List[str], str, str]] = []
    pch_profiles: Dict[str, List[str]] = {}
    for lname, units in active_libs.items():
        for u in units:
            core_flags, pch_prof, math_mode = build_unit_flags(spec, u, root, debug_sources, no_werror)
            prof_key = _sha256_parts([CACHE_VERSION, tc.version, json.dumps(pch_prof, separators=(",", ":"))])
            pch_profiles[prof_key] = pch_prof
            tasks.append((lname, u, core_flags, math_mode, prof_key))

    pch_map: Dict[str, Tuple[Path, str]] = {}
    if use_pch and pch_profiles:
        pch_map, pch_warns = prepare_pchs(tc, root, cache_dir, pch_profiles, hasher)
        warnings.extend(pch_warns)

    max_workers = jobs if (jobs is not None and jobs > 0) else min(8, os.cpu_count() or 4)
    results_by_lib: Dict[str, Dict[str, Dict[str, Any]]] = {lname: {} for lname in active_libs}
    tu_stderrs: List[Tuple[str, str]] = []
    failed_tus: List[str] = []

    if tasks:
        with ThreadPoolExecutor(max_workers=min(max_workers, len(tasks))) as pool:
            futs = [
                pool.submit(
                    compile_unit,
                    tc,
                    root,
                    cache_dir,
                    pcm_dir,
                    lname,
                    u,
                    core_flags,
                    math_mode,
                    pch_map.get(prof_key) if use_pch else None,
                    hasher,
                )
                for (lname, u, core_flags, math_mode, prof_key) in tasks
            ]
            for fut in as_completed(futs):
                r = fut.result()
                results_by_lib[r["lib"]][r["src"]] = r
                if r.get("stderr", "").strip():
                    tu_stderrs.append((r["src"], r["stderr"]))
                if not r["ok"]:
                    failed_tus.append(r["src"])

    tu_stderrs.sort(key=lambda kv: kv[0])
    pretty_diag, structured_diag = format_diagnostics(tu_stderrs, color=(not json_mode and _use_color(sys.stderr)))
    if failed_tus:
        if pretty_diag and not json_mode:
            print(pretty_diag, file=sys.stderr)
        raise ShaderBuildError(
            f"failed compiling {len(failed_tus)} TU(s): {', '.join(sorted(failed_tus))}"
            + (f"\n{pretty_diag}" if (pretty_diag and json_mode) else "")
        )
    if pretty_diag and not json_mode:
        print(pretty_diag, file=sys.stderr)

    # Static fast-math isfinite/isnan/isinf lint across compiled TUs + transitive headers.
    lint_inputs = [
        (r["src"], r["math"], r["deps"])
        for lname in active_libs
        for r in results_by_lib[lname].values()
    ]
    finite_errs = lint_fast_math_finite(root, lint_inputs)
    if finite_errs:
        raise ShaderBuildError("fast-math NaN/Inf guard lint failed:\n  - " + "\n  - ".join(finite_errs))

    out_manifest_path = out_dir / "shaders.manifest.json"
    prev_manifest = _load_prev_manifest(out_manifest_path)
    prev_libs = prev_manifest.get("libraries", {}) if prev_manifest else {}

    # Preserve untouched libraries when building a subset (--single / --watch).
    new_libs: Dict[str, Any] = dict(prev_libs) if only_libs is not None else {}

    link_flags = ["-frecord-sources"] if debug_sources else []
    link_tool_tag = "metal-link-debug" if debug_sources else "metallib"
    staged_renames: List[Tuple[Path, Path]] = []

    total_hits = 0
    total_misses = 0
    relinked_count = 0
    skipped_links = 0
    any_pch_used = False

    try:
        for lname, units in active_libs.items():
            ordered_results = [results_by_lib[lname][u["src"]] for u in units]
            hits = sum(1 for r in ordered_results if r["cache"] == "hit")
            misses = sum(1 for r in ordered_results if r["cache"] == "miss")
            total_hits += hits
            total_misses += misses
            if any(r.get("pch_used") for r in ordered_results):
                any_pch_used = True

            lib_deps = sorted({d for r in ordered_results for d in r["deps"]})
            air_set_hash = _sha256_parts(
                [CACHE_VERSION, tc.version, link_tool_tag, *link_flags]
                + [f"{r['src']}={r['air_key']}" for r in sorted(ordered_results, key=lambda x: x["src"])]
            )
            dest_lib = out_dir / f"{lname}.metallib"
            prev_entry = prev_libs.get(lname) if isinstance(prev_libs.get(lname), dict) else None
            req_entries = required_entries_for_lib(spec, lname, units)

            can_skip_link = (
                prev_entry is not None
                and prev_entry.get("air_set_hash") == air_set_hash
                and dest_lib.is_file()
                and isinstance(prev_entry.get("entry_points"), list)
                and prev_entry.get("sha256") == hasher.sha256(dest_lib)
            )

            link_ms = 0.0
            if can_skip_link:
                entry_points = list(prev_entry["entry_points"])
                lib_sha = prev_entry["sha256"]
                lib_bytes = dest_lib.stat().st_size
                relinked = False
                skipped_links += 1
            else:
                t_link = time.perf_counter()
                tmp_lib = out_dir / f"{lname}.metallib.new"
                air_args = [str(r["air_path"]) for r in ordered_results]
                if debug_sources:
                    lcmd = [tc.metal, "-frecord-sources", *air_args, "-o", str(tmp_lib)]
                else:
                    lcmd = [tc.metallib, *air_args, "-o", str(tmp_lib)]
                lres = subprocess.run(
                    lcmd,
                    cwd=str(root),
                    env=tc.env(),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    check=False,
                )
                if lres.returncode != 0 or not tmp_lib.is_file():
                    raise ShaderBuildError(
                        f"linking {lname}.metallib failed:\n{(lres.stderr or lres.stdout).strip()}"
                    )
                entry_points, dups = inspect_metallib_symbols(tc, tmp_lib)
                if dups:
                    try:
                        tmp_lib.unlink()
                    except OSError:
                        pass
                    raise ShaderBuildError(
                        f"library {lname!r}: duplicate exported symbol(s): {', '.join(dups)}"
                    )
                lib_sha = hasher.sha256(tmp_lib)
                lib_bytes = tmp_lib.stat().st_size
                link_ms = (time.perf_counter() - t_link) * 1000.0
                staged_renames.append((tmp_lib, dest_lib))
                relinked = True
                relinked_count += 1

            missing = sorted(set(req_entries) - set(entry_points))
            if missing:
                raise ShaderBuildError(
                    f"library {lname!r}: missing required entry point(s): {', '.join(missing)}"
                )

            compile_ms = round(sum(r["compile_ms"] for r in ordered_results), 2)
            new_libs[lname] = {
                "path": _to_rel_posix(dest_lib, root),
                "sha256": lib_sha,
                "air_set_hash": air_set_hash,
                "bytes": lib_bytes,
                "units": [r["src"] for r in ordered_results],
                "deps": lib_deps,
                "entry_points": entry_points,
                "compile_ms": compile_ms,
                "link_ms": round(link_ms, 2),
                "relinked": relinked,
                "cache_hits": hits,
                "cache_misses": misses,
                "unit_stats": {
                    r["src"]: {
                        "air_key": r["air_key"],
                        "math": r["math"],
                        "cache": r["cache"],
                        "compile_ms": r["compile_ms"],
                        "deps": r["deps"],
                    }
                    for r in ordered_results
                },
            }

        # Atomically move all newly linked .metallib.new -> .metallib before writing manifest.
        for tmp_lib, dest_lib in staged_renames:
            os.replace(tmp_lib, dest_lib)
        staged_renames.clear()
    finally:
        for tmp_lib, _ in staged_renames:
            try:
                tmp_lib.unlink()
            except OSError:
                pass

    cross_dups = _find_cross_lib_duplicates(new_libs)
    for sym, owners in cross_dups.items():
        warnings.append(f"cross-library duplicate symbol {sym!r} in: {', '.join(owners)}")

    evicted = evict_cache_lru(cache_dir, spec["budgets"]["air_cache_max_mb"])
    reverse_deps = _build_reverse_deps(new_libs)
    manifest_hash = _sha256_parts(
        [abi_hash] + [f"{k}={new_libs[k]['sha256']}" for k in sorted(new_libs.keys())]
    )
    total_ms = round((time.perf_counter() - t_start) * 1000.0, 2)

    out_manifest = {
        "schema": MANIFEST_SCHEMA,
        "manifest_hash": manifest_hash,
        "abi_hash": abi_hash,
        "compiler_version": tc.version_line,
        "built_at_unix": round(time.time(), 3),
        "debug_sources": bool(debug_sources),
        "abi_headers": abi_headers,
        "libraries": new_libs,
        "reverse_deps": reverse_deps,
        "build_stats": {
            "total_ms": total_ms,
            "cache_hits": total_hits,
            "cache_misses": total_misses,
            "relinked": relinked_count,
            "skipped_links": skipped_links,
            "evicted_air": evicted,
            "pch_enabled": bool(use_pch),
            "pch_used": any_pch_used,
            "skipped_optional_libraries": skipped_libs,
            "skipped_optional_units": skipped_units,
        },
    }
    _atomic_write_json(out_manifest_path, out_manifest)

    return {
        "ok": True,
        "mode": "build",
        "manifest_path": str(out_manifest_path),
        "manifest_hash": manifest_hash,
        "compiler_version": tc.version_line,
        "total_ms": total_ms,
        "cache_hits": total_hits,
        "cache_misses": total_misses,
        "relinked": relinked_count,
        "skipped_links": skipped_links,
        "evicted_air": evicted,
        "pch_enabled": bool(use_pch),
        "pch_used": any_pch_used,
        "built_libraries": list(active_libs.keys()),
        "skipped_optional_libraries": skipped_libs,
        "skipped_optional_units": skipped_units,
        "cross_lib_duplicates": cross_dups,
        "budgets": budget_info,
        "warnings": warnings,
        "diagnostics": structured_diag,
        "libraries": {
            k: {
                "path": v["path"],
                "sha256": v["sha256"],
                "bytes": v["bytes"],
                "units": len(v["units"]),
                "deps": len(v["deps"]),
                "entry_points": len(v["entry_points"]),
                "compile_ms": v["compile_ms"],
                "link_ms": v["link_ms"],
                "relinked": v["relinked"],
                "cache_hits": v["cache_hits"],
                "cache_misses": v["cache_misses"],
            }
            for k, v in new_libs.items()
        },
    }


def run_check(
    root: Path,
    manifest_path: Path,
    out_dir: Path,
    only_libs: Optional[Sequence[str]] = None,
) -> Dict[str, Any]:
    t0 = time.perf_counter()
    spec = load_and_validate_spec(manifest_path)
    all_active, _, _ = resolve_active_libraries(spec, root, None)
    budget_info = check_permutation_budgets(spec, sum(len(v) for v in all_active.values()))
    active_libs, skipped_libs, skipped_units = resolve_active_libraries(spec, root, only_libs)

    errors: List[str] = []
    warnings: List[str] = []

    abi_ok, abi_out = run_optional_abi_check(root, manifest_path)
    if not abi_ok:
        errors.append(f"shader_abi_check.py failed:\n{abi_out}")

    out_manifest_path = out_dir / "shaders.manifest.json"
    prev = _load_prev_manifest(out_manifest_path)
    prev_libs = prev.get("libraries", {}) if prev else {}

    inc_dirs = [root / inc for inc in spec["defaults"].get("includes", [])]
    lint_inputs: List[Tuple[str, str, List[str]]] = []
    for lname, units in active_libs.items():
        ustats = prev_libs.get(lname, {}).get("unit_stats", {}) if isinstance(prev_libs.get(lname), dict) else {}
        for u in units:
            m = u.get("math", spec["defaults"].get("math", "fast"))
            deps = ustats.get(u["src"], {}).get("deps")
            if not isinstance(deps, list):
                deps = _quick_includes(root / u["src"], root, inc_dirs)
            lint_inputs.append((u["src"], m, deps))
    errors.extend(lint_fast_math_finite(root, lint_inputs))

    hasher = HashCache()
    abi_hash = compute_abi_hash(root, spec.get("abi_headers", []), hasher)
    if prev is None:
        errors.append(f"missing or invalid manifest: {out_manifest_path}")
    else:
        if prev.get("abi_hash") != abi_hash:
            errors.append("manifest abi_hash is stale (ABI header changed since last build)")
        tc = detect_toolchain()
        checked_libs: Dict[str, Any] = {}
        for lname, units in active_libs.items():
            lib_path = out_dir / f"{lname}.metallib"
            entry = prev_libs.get(lname)
            if not isinstance(entry, dict):
                errors.append(f"library {lname!r} missing from {out_manifest_path}")
                continue
            if not lib_path.is_file():
                errors.append(f"missing compiled library: {lib_path}")
                continue
            actual_sha = hasher.sha256(lib_path)
            if actual_sha != entry.get("sha256"):
                errors.append(f"library {lname!r}: .metallib sha256 does not match manifest")
            syms, dups = inspect_metallib_symbols(tc, lib_path)
            if dups:
                errors.append(f"library {lname!r}: duplicate exported symbol(s): {', '.join(dups)}")
            req = required_entries_for_lib(spec, lname, units)
            missing = sorted(set(req) - set(syms))
            if missing:
                errors.append(f"library {lname!r}: missing required entry point(s): {', '.join(missing)}")
            # Freshness check via mtime vs manifest.
            m_mtime = out_manifest_path.stat().st_mtime_ns
            for rel in [*entry.get("units", []), *entry.get("deps", [])]:
                fp = _from_manifest_path(rel, root)
                if not fp.is_file():
                    errors.append(f"library {lname!r}: dependency missing: {rel}")
                elif fp.stat().st_mtime_ns > m_mtime:
                    errors.append(f"library {lname!r}: stale (newer source/header: {rel})")
            checked_libs[lname] = {"entry_points": syms}
        for sym, owners in _find_cross_lib_duplicates(checked_libs).items():
            warnings.append(f"cross-library duplicate symbol {sym!r} in: {', '.join(owners)}")

    return {
        "ok": len(errors) == 0,
        "mode": "check",
        "total_ms": round((time.perf_counter() - t0) * 1000.0, 2),
        "budgets": budget_info,
        "skipped_optional_libraries": skipped_libs,
        "skipped_optional_units": skipped_units,
        "errors": errors,
        "warnings": warnings,
    }


def collect_stats(out_dir: Path, cache_dir: Path) -> Dict[str, Any]:
    count, total_bytes = cache_usage(cache_dir)
    manifest = _load_prev_manifest(out_dir / "shaders.manifest.json")
    libs_summary: Dict[str, Any] = {}
    fanout: List[Tuple[str, int, List[str]]] = []
    if manifest:
        for lname, linfo in manifest.get("libraries", {}).items():
            libs_summary[lname] = {
                "units": len(linfo.get("units", [])),
                "deps": len(linfo.get("deps", [])),
                "entry_points": len(linfo.get("entry_points", [])),
                "bytes": linfo.get("bytes", 0),
                "cache_hits": linfo.get("cache_hits", 0),
                "cache_misses": linfo.get("cache_misses", 0),
                "compile_ms": linfo.get("compile_ms", 0.0),
                "link_ms": linfo.get("link_ms", 0.0),
            }
        # Count TU-level fan-out for headers.
        hdr_tus: Dict[str, Set[str]] = {}
        for linfo in manifest.get("libraries", {}).values():
            for src, us in linfo.get("unit_stats", {}).items():
                for d in us.get("deps", []):
                    hdr_tus.setdefault(d, set()).add(src)
        rev = manifest.get("reverse_deps", {})
        for h, tus in sorted(hdr_tus.items(), key=lambda kv: (-len(kv[1]), kv[0])):
            fanout.append((h, len(tus), rev.get(h, [])))
    return {
        "cache_dir": str(cache_dir),
        "cache_entries": count,
        "cache_bytes": total_bytes,
        "cache_mb": round(total_bytes / (1024.0 * 1024.0), 2),
        "libraries": libs_summary,
        "header_fanout": [
            {"header": h, "tu_count": n, "libraries": ls} for (h, n, ls) in fanout
        ],
    }


def run_clean(out_dir: Path, cache_dir: Path) -> Dict[str, Any]:
    removed: List[str] = []
    if cache_dir.exists():
        shutil.rmtree(cache_dir)
        removed.append(str(cache_dir))
    if out_dir.is_dir():
        for pattern in ("*.metallib", "*.metallib.new", "shaders.manifest.json", "shaders.manifest.json.new*"):
            for p in sorted(out_dir.glob(pattern)):
                if p.is_file():
                    p.unlink()
                    removed.append(str(p))
    return {"ok": True, "mode": "clean", "removed": removed}


def _file_sig(path: Path) -> Optional[Tuple[int, int, int]]:
    try:
        st = path.stat()
        return (st.st_mtime_ns, st.st_size, st.st_ino)
    except OSError:
        return None


def run_watch(
    root: Path,
    manifest_path: Path,
    out_dir: Path,
    cache_dir: Path,
    debug_sources: bool,
    use_pch: bool,
    no_werror: bool,
    jobs: Optional[int],
    skip_abi_check: bool,
) -> int:
    poll_s = 0.200
    debounce_s = 0.120

    def _snapshot() -> Tuple[Dict[str, Optional[Tuple[int, int, int]]], Dict[str, List[str]]]:
        rev: Dict[str, List[str]] = {}
        prev = _load_prev_manifest(out_dir / "shaders.manifest.json")
        if prev and isinstance(prev.get("reverse_deps"), dict):
            rev = {k: list(v) for k, v in prev["reverse_deps"].items()}
        try:
            spec = load_and_validate_spec(manifest_path)
            for lname, ldef in spec["libraries"].items():
                for u in ldef["units"]:
                    rev.setdefault(u["src"], [])
                    if lname not in rev[u["src"]]:
                        rev[u["src"]].append(lname)
        except ShaderBuildError:
            pass
        sigs: Dict[str, Optional[Tuple[int, int, int]]] = {
            "__manifest__": _file_sig(manifest_path),
        }
        for rel in rev:
            sigs[rel] = _file_sig(_from_manifest_path(rel, root))
        return sigs, rev

    def _do_build(only: Optional[List[str]]) -> None:
        try:
            res = run_build(
                root=root,
                manifest_path=manifest_path,
                out_dir=out_dir,
                cache_dir=cache_dir,
                only_libs=only,
                debug_sources=debug_sources,
                use_pch=use_pch,
                no_werror=no_werror,
                jobs=jobs,
                skip_abi_check=skip_abi_check,
                json_mode=False,
            )
            _print_build_summary(res)
        except ShaderBuildError as exc:
            print(f"[watch] error: {exc}", file=sys.stderr)

    print(f"[watch] watching {root} (poll 200ms, debounce 120ms); Ctrl-C to stop")
    _do_build(None)
    sigs, rev = _snapshot()
    pending_all = False
    pending_libs: Set[str] = set()
    last_change = 0.0

    try:
        while True:
            time.sleep(poll_s)
            now = time.monotonic()
            changed = False
            cur_manifest_sig = _file_sig(manifest_path)
            if cur_manifest_sig != sigs.get("__manifest__"):
                sigs["__manifest__"] = cur_manifest_sig
                pending_all = True
                changed = True
            for rel, libs in rev.items():
                cur = _file_sig(_from_manifest_path(rel, root))
                if cur != sigs.get(rel):
                    sigs[rel] = cur
                    pending_libs.update(libs)
                    changed = True
            if changed:
                last_change = now
            elif (pending_all or pending_libs) and (now - last_change) >= debounce_s:
                target = None if pending_all else sorted(pending_libs)
                label = "all" if target is None else ", ".join(target)
                print(f"[watch] rebuilding: {label}")
                _do_build(target)
                pending_all = False
                pending_libs.clear()
                sigs, rev = _snapshot()
    except KeyboardInterrupt:
        print("\n[watch] stopped")
        return 0


def _print_build_summary(res: Dict[str, Any]) -> None:
    libs_s = ", ".join(res["built_libraries"])
    total_tus = res["cache_hits"] + res["cache_misses"]
    print(
        f"ShaderForge: [{libs_s}] {res['cache_hits']}/{total_tus} .air cache hits, "
        f"{res['relinked']} linked ({res['skipped_links']} unchanged) in {res['total_ms']:.1f} ms"
    )
    for w in res.get("warnings", []):
        print(f"  warning: {w}", file=sys.stderr)


def _print_stats(stats: Dict[str, Any]) -> None:
    print(
        f"Cache: {stats['cache_entries']} .air entries, {stats['cache_mb']:.2f} MB ({stats['cache_dir']})"
    )
    for lname, info in stats["libraries"].items():
        print(
            f"  {lname:8s}  {info['units']:2d} TUs  {info['deps']:2d} hdrs  "
            f"{info['entry_points']:3d} entries  {info['bytes']:8d} B  "
            f"hit/miss={info['cache_hits']}/{info['cache_misses']}  "
            f"compile={info['compile_ms']:.1f}ms link={info['link_ms']:.1f}ms"
        )
    if stats["header_fanout"]:
        print("Header fan-out (top 10):")
        for item in stats["header_fanout"][:10]:
            print(f"  {item['tu_count']:2d} TUs  {item['header']}  -> [{', '.join(item['libraries'])}]")


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    default_root = Path(__file__).resolve().parent.parent
    p = argparse.ArgumentParser(
        prog="shader_build.py",
        description="ShaderForge: declarative, content-addressed Metal shader builder for bow.",
    )
    p.add_argument("--root", type=Path, default=default_root, help="bow/ project root (default: parent of tools/)")
    p.add_argument("--manifest", type=Path, default=None, help="Path to shaders.json (default: <root>/shaders/shaders.json)")
    p.add_argument("--out", type=Path, default=None, help="Output directory for .metallib & shaders.manifest.json (default: <root>/build)")
    p.add_argument("--cache-dir", type=Path, default=None, help="Content-addressed .air cache directory (default: <root>/build/.shader_cache)")
    p.add_argument("--single", metavar="LIB", default=None, help="Build/check only a single library and merge into manifest")
    p.add_argument("--check", action="store_true", help="Validate schema, budgets, lint, and existing .metallib/manifest without compiling")
    p.add_argument("--stats", action="store_true", help="Print cache, per-library, and header fan-out stats")
    p.add_argument("--debug-sources", "--debug", dest="debug_sources", action="store_true", help="Embed debug line tables & sources (-frecord-sources -gline-tables-only)")
    p.add_argument("--pch", "--emit-pch", dest="pch", action="store_true", help="Precompile <metal_stdlib> PCH per flag profile (graceful fallback)")
    p.add_argument("--no-werror", action="store_true", help="Strip -Werror (for live hot-reload)")
    p.add_argument("--jobs", "-j", type=int, default=None, help="Max parallel compile workers (default: min(8, cpu_count))")
    p.add_argument("--skip-abi-check", action="store_true", help="Skip optional tools/shader_abi_check.py during build")
    p.add_argument("--clean", action="store_true", help="Remove cache dir, .metallib outputs, and shaders.manifest.json")
    p.add_argument("--watch", action="store_true", help="Poll reverse_deps (200ms, 120ms debounce) and rebuild dirty libs")
    p.add_argument("--json", action="store_true", help="Emit structured JSON output to stdout")
    return p.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    root = args.root.resolve()
    manifest_path = args.manifest.resolve() if args.manifest else (root / "shaders" / "shaders.json")
    out_dir = args.out.resolve() if args.out else (root / "build")
    cache_dir = args.cache_dir.resolve() if args.cache_dir else (root / "build" / ".shader_cache")
    only_libs = [args.single] if args.single else None

    try:
        if args.clean:
            res = run_clean(out_dir, cache_dir)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                print(f"ShaderForge: cleaned {len(res['removed'])} path(s)")
            return 0

        if args.check:
            res = run_check(root, manifest_path, out_dir, only_libs=only_libs)
            if args.stats:
                res["stats"] = collect_stats(out_dir, cache_dir)
            if args.json:
                print(json.dumps(res, indent=2))
            else:
                for w in res["warnings"]:
                    print(f"warning: {w}", file=sys.stderr)
                if res["ok"]:
                    print(f"ShaderForge: check OK ({res['total_ms']:.1f} ms)")
                else:
                    for e in res["errors"]:
                        print(f"error: {e}", file=sys.stderr)
                if args.stats:
                    _print_stats(res["stats"])
            return 0 if res["ok"] else 1

        if args.watch:
            return run_watch(
                root=root,
                manifest_path=manifest_path,
                out_dir=out_dir,
                cache_dir=cache_dir,
                debug_sources=args.debug_sources,
                use_pch=args.pch,
                no_werror=args.no_werror,
                jobs=args.jobs,
                skip_abi_check=args.skip_abi_check,
            )

        res = run_build(
            root=root,
            manifest_path=manifest_path,
            out_dir=out_dir,
            cache_dir=cache_dir,
            only_libs=only_libs,
            debug_sources=args.debug_sources,
            use_pch=args.pch,
            no_werror=args.no_werror,
            jobs=args.jobs,
            skip_abi_check=args.skip_abi_check,
            json_mode=args.json,
        )
        if args.stats:
            res["stats"] = collect_stats(out_dir, cache_dir)
        if args.json:
            print(json.dumps(res, indent=2))
        else:
            _print_build_summary(res)
            if args.stats:
                _print_stats(res["stats"])
        return 0
    except ShaderBuildError as exc:
        if args.json:
            print(json.dumps({"ok": False, "error": str(exc)}, indent=2))
        else:
            print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
