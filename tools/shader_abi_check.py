#!/usr/bin/env python3
"""Static ABI, binding-slot, and HSR hygiene checker for bow Metal shaders.

Pure Python 3 stdlib (3.9+ compatible). Scans:
  - bow_mac/mac/*_abi.h
  - bow_mac/mac/host_mac.h (and <root>/host_mac.h if present)
  - shaders/**/*.h   (symbolic slot constants, function constants, struct defs)
  - shaders/**/*.metal

Checks:
  (a) Zero 3-lane vector / padded matrix types (float3, uint3, int3, half3,
      short3, ushort3, bfloat3, simd_*3, float3x3, float4x3, packed_*3) inside
      shared ABI structs (and shader structs transitively bound to [[buffer(N)]]).
  (b) Zero duplicate [[buffer(N)]] / [[texture(N)]] / [[sampler(N)]] indices
      within any kernel / vertex / fragment entry point.
  (c) Range limits: buffer < 31 (warn 25..30; error with --strict-buf24),
      texture < 128, sampler < 16; unresolvable symbolic slots are errors.
  (d) Flags discard_fragment() inside functions named *opaque* (error) or *_fs
      (informational/warning; allowlisted for dying / foliage / impostor).
  (e) Function-constant index collision check (and kBowDebugView == 10), plus
      optional isfinite/isnan/isinf lint on math="fast" TUs from shaders.json.
"""

from __future__ import annotations

import argparse
import ast
import json
import os
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Set, Tuple

MAX_BUFFERS = 31   # valid: 0..30
WARN_BUF_GT = 24   # 25..30 reserved for MTLVertexDescriptor
MAX_TEXTURES = 128 # valid: 0..127
MAX_SAMPLERS = 16  # valid: 0..15

FORBIDDEN_3LANE = frozenset({
    "float3", "half3", "int3", "uint3", "short3", "ushort3", "bfloat3",
    "char3", "uchar3", "bool3",
    "simd_float3", "simd_half3", "simd_int3", "simd_uint3",
    "simd_short3", "simd_ushort3", "simd_char3", "simd_uchar3",
    "vector_float3", "vector_int3", "vector_uint3",
    "float3x3", "float4x3", "half3x3", "half4x3",
    "simd_float3x3", "simd_float4x3", "simd_half3x3", "simd_half4x3",
})
FORBIDDEN_PACKED_3LANE = frozenset({
    "packed_float3", "packed_half3", "packed_int3", "packed_uint3",
    "packed_short3", "packed_ushort3", "packed_char3", "packed_uchar3",
    "simd_packed_float3",
})

DISCARD_ALLOWLIST = ("dying", "foliage", "impostor")

_COMMENT_OR_STR_RE = re.compile(
    r"//[^\n]*"
    r"|/\*.*?\*/"
    r'|"(?:\\.|[^"\\])*"'
    r"|'(?:\\.|[^'\\])*'",
    re.DOTALL,
)

_INT_SUFFIX_RE = re.compile(
    r"\b(0[xX][0-9a-fA-F]+|0[bB][01]+|[0-9]+)(?:[uU](?:[lL]{0,2})|[lL]{1,2}[uU]?)\b"
)

_DEFINE_RE = re.compile(r"^[ \t]*#[ \t]*define[ \t]+([A-Za-z_]\w*)(?!\()[ \t]+(.+?)[ \t]*$", re.M)
_CONST_INT_RE = re.compile(
    r"\b(?:static\s+)?(?:(?:constant|constexpr|const)\s+)+"
    r"(?:unsigned\s+)?(?:uint|int|uint32_t|int32_t|uint16_t|int16_t|uint8_t|int8_t|ushort|short|uchar|char|size_t|ulong|long)\s+"
    r"([A-Za-z_]\w*)\s*=\s*([^;]+);"
)
_ENUM_HEAD_RE = re.compile(
    r"\benum\s+(?:class\s+|struct\s+)?([A-Za-z_]\w*)?\s*(?::\s*[A-Za-z_]\w*)?\s*\{"
)
_STRUCT_HEAD_RE = re.compile(
    r"\b(typedef\s+)?struct\b(?:\s+__attribute__\s*\(\([^)]*\)\)|\s+\[\[[^\]]*\]\]|\s+alignas\s*\([^)]*\))*"
    r"(?:\s+([A-Za-z_]\w*))?\s*\{"
)
_ATTR_BLOCK_RE = re.compile(r"\[\[(.*?)\]\]", re.DOTALL)
_SLOT_ATTR_RE = re.compile(r"\b(buffer|texture|sampler)\s*\(([^()]+)\)")
_FC_DECL_RE = re.compile(
    r"(?:\[\[\s*function_constant\s*\(([^()]+)\)\s*\]\]\s*)?"
    r"\bconstant\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)\s*"
    r"(?:\[\[\s*function_constant\s*\(([^()]+)\)\s*\]\])?\s*;"
)
_INCLUDE_RE = re.compile(r'^[ \t]*#[ \t]*include[ \t]+"([^"]+)"', re.M)
_DISCARD_RE = re.compile(r"\bdiscard_fragment\s*\(")
_NONFINITE_RE = re.compile(r"\b(isfinite|isnan|isinf)\s*\(")
_TYPE_TOKEN_RE = re.compile(r"\b([A-Za-z_]\w*)\b")

_FIELD_QUALIFIERS = frozenset({
    "const", "volatile", "mutable", "struct", "union", "enum",
    "device", "constant", "thread", "threadgroup", "metal", "simd",
    "signed", "unsigned", "alignas", "restrict", "__restrict",
})

_STAGE_KEYWORDS = frozenset({"kernel", "vertex", "fragment"})


@dataclass
class Issue:
    severity: str  # "error", "warn", "info"
    code: str
    file: str
    line: int
    message: str


@dataclass
class StructDef:
    name: str
    file: str
    line: int
    body: str
    body_start_line: int
    allow_packed_lines: Set[int] = field(default_factory=set)


@dataclass
class EntryPoint:
    stage: str
    name: str
    file: str
    line: int
    params: str
    body: str
    body_start_line: int


@dataclass
class TuStats:
    rel: str
    kernels: int = 0
    vertices: int = 0
    fragments: int = 0
    max_buf: int = -1
    max_tex: int = -1
    max_smp: int = -1
    discards_err: int = 0
    discards_warn: int = 0
    discards_allow: int = 0
    errors: int = 0
    warnings: int = 0


def strip_comments_and_strings(src: str) -> Tuple[str, Set[int]]:
    """Strip C/C++ comments and string/char literals while preserving newlines."""
    allow_packed: Set[int] = set()
    for idx, line in enumerate(src.splitlines(), 1):
        if "abi-check: allow-packed" in line:
            allow_packed.add(idx)

    def _repl(m: re.Match[str]) -> str:
        text = m.group(0)
        if text.startswith('"') or text.startswith("'"):
            return '""' + ("\n" * text.count("\n"))
        return " " + ("\n" * text.count("\n"))

    return _COMMENT_OR_STR_RE.sub(_repl, src), allow_packed


def join_line_continuations(src: str) -> str:
    """Join backslash-newline continuations for macro scanning only."""
    return re.sub(r"\\\r?\n", " ", src)


def line_of(src: str, pos: int) -> int:
    return src.count("\n", 0, pos) + 1


def find_matching(src: str, open_pos: int, open_ch: str, close_ch: str) -> int:
    depth = 0
    n = len(src)
    i = open_pos
    while i < n:
        ch = src[i]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def eval_int_expr(expr: str, env: Dict[str, int]) -> Optional[int]:
    """Safely evaluate a simple C integer constant expression via AST."""
    cleaned = expr.strip()
    if not cleaned:
        return None
    # Reject obvious floats / casts / ternary / function calls
    if "." in cleaned or "?" in cleaned:
        return None
    # Strip simple C-style integer casts like (uint32_t) or (uint)
    cleaned = re.sub(
        r"\(\s*(?:unsigned\s+)?(?:uint|int|uint32_t|int32_t|uint16_t|uint8_t|ushort|uchar|size_t)\s*\)",
        "",
        cleaned,
    )
    cleaned = _INT_SUFFIX_RE.sub(r"\1", cleaned)
    # Normalize C octal literals like 010 -> 0o10 (leave 0 alone)
    cleaned = re.sub(r"\b0([0-7]+)\b", r"0o\1", cleaned)
    # Use integer division semantics for '/'
    cleaned = cleaned.replace("/", "//")
    try:
        node = ast.parse(cleaned, mode="eval").body
    except SyntaxError:
        return None

    def _ev(n: ast.AST) -> Optional[int]:
        if isinstance(n, ast.Constant) and isinstance(n.value, int) and not isinstance(n.value, bool):
            return int(n.value)
        if isinstance(n, ast.Name):
            return env.get(n.id)
        if isinstance(n, ast.UnaryOp):
            v = _ev(n.operand)
            if v is None:
                return None
            if isinstance(n.op, ast.UAdd):
                return +v
            if isinstance(n.op, ast.USub):
                return -v
            if isinstance(n.op, ast.Invert):
                return ~v
            return None
        if isinstance(n, ast.BinOp):
            l = _ev(n.left)
            r = _ev(n.right)
            if l is None or r is None:
                return None
            if isinstance(n.op, ast.Add):
                return l + r
            if isinstance(n.op, ast.Sub):
                return l - r
            if isinstance(n.op, ast.Mult):
                return l * r
            if isinstance(n.op, ast.FloorDiv):
                return None if r == 0 else int(l / r)
            if isinstance(n.op, ast.Mod):
                return None if r == 0 else l % r
            if isinstance(n.op, ast.LShift):
                return None if r < 0 or r > 64 else l << r
            if isinstance(n.op, ast.RShift):
                return None if r < 0 or r > 64 else l >> r
            if isinstance(n.op, ast.BitAnd):
                return l & r
            if isinstance(n.op, ast.BitOr):
                return l | r
            if isinstance(n.op, ast.BitXor):
                return l ^ r
            return None
        return None

    return _ev(node)


def collect_raw_constants(stripped: str) -> Tuple[List[Tuple[str, str]], List[List[Tuple[str, Optional[str]]]]]:
    """Return ([(name, expr), ...], [enum_items, ...]) from stripped source."""
    assigns: List[Tuple[str, str]] = []
    joined = join_line_continuations(stripped)
    for m in _DEFINE_RE.finditer(joined):
        name, val = m.group(1), m.group(2).strip()
        if val and not val.startswith("{"):
            assigns.append((name, val))
    for m in _CONST_INT_RE.finditer(stripped):
        assigns.append((m.group(1), m.group(2).strip()))

    enums: List[List[Tuple[str, Optional[str]]]] = []
    for m in _ENUM_HEAD_RE.finditer(stripped):
        brace_open = m.end() - 1
        brace_close = find_matching(stripped, brace_open, "{", "}")
        if brace_close < 0:
            continue
        body = stripped[brace_open + 1 : brace_close]
        # Remove preprocessor lines inside enum bodies
        body = re.sub(r"^[ \t]*#[^\n]*$", "", body, flags=re.M)
        items: List[Tuple[str, Optional[str]]] = []
        for part in split_top_level(body, ","):
            p = part.strip()
            if not p:
                continue
            if "=" in p:
                k, v = p.split("=", 1)
                k = k.strip()
                if re.fullmatch(r"[A-Za-z_]\w*", k):
                    items.append((k, v.strip()))
            elif re.fullmatch(r"[A-Za-z_]\w*", p):
                items.append((p, None))
        if items:
            enums.append(items)
    return assigns, enums


def resolve_constants(
    assigns: List[Tuple[str, str]],
    enums: List[List[Tuple[str, Optional[str]]]],
    base: Optional[Dict[str, int]] = None,
) -> Dict[str, int]:
    env: Dict[str, int] = dict(base) if base else {}
    for _ in range(8):
        changed = False
        for name, expr in assigns:
            if name in env:
                continue
            val = eval_int_expr(expr, env)
            if val is not None:
                env[name] = val
                changed = True
        for items in enums:
            cur: Optional[int] = -1
            for name, expr in items:
                if expr is not None:
                    val = eval_int_expr(expr, env)
                    if val is None:
                        cur = None
                        continue
                    cur = val
                else:
                    if cur is None:
                        continue
                    cur += 1
                if name not in env or env[name] != cur:
                    if name not in env:
                        env[name] = cur
                        changed = True
        if not changed:
            break
    return env


def split_top_level(text: str, sep: str) -> List[str]:
    parts: List[str] = []
    dp = db = da = dc = 0
    start = 0
    for i, ch in enumerate(text):
        if ch == "(":
            dp += 1
        elif ch == ")":
            dp = max(0, dp - 1)
        elif ch == "[":
            db += 1
        elif ch == "]":
            db = max(0, db - 1)
        elif ch == "{":
            dc += 1
        elif ch == "}":
            dc = max(0, dc - 1)
        elif ch == "<":
            # Avoid treating '<<' or '<=' as template angle bracket
            prev = text[i - 1] if i > 0 else ""
            nxt = text[i + 1] if i + 1 < len(text) else ""
            if prev != "<" and nxt not in ("<", "="):
                da += 1
        elif ch == ">":
            prev = text[i - 1] if i > 0 else ""
            nxt = text[i + 1] if i + 1 < len(text) else ""
            if da > 0 and prev not in (">", "-") and nxt not in (">", "="):
                da -= 1
        elif ch == sep and dp == 0 and db == 0 and da == 0 and dc == 0:
            parts.append(text[start:i])
            start = i + 1
    parts.append(text[start:])
    return parts


def parse_structs(stripped: str, rel: str, allow_packed: Set[int]) -> List[StructDef]:
    out: List[StructDef] = []
    for m in _STRUCT_HEAD_RE.finditer(stripped):
        is_typedef = bool(m.group(1))
        tag = m.group(2)
        brace_open = m.end() - 1
        brace_close = find_matching(stripped, brace_open, "{", "}")
        if brace_close < 0:
            continue
        name = tag or ""
        if is_typedef:
            tail_end = stripped.find(";", brace_close + 1)
            if tail_end > brace_close:
                tail = stripped[brace_close + 1 : tail_end]
                tail = re.sub(r"__attribute__\s*\(\([^)]*\)\)", "", tail)
                tail = re.sub(r"\[\[[^\]]*\]\]", "", tail).strip()
                tm = re.match(r"([A-Za-z_]\w*)", tail)
                if tm and not name:
                    name = tm.group(1)
                elif tm and tm.group(1) != name:
                    # Also record typedef alias pointing to same body
                    out.append(StructDef(
                        name=tm.group(1),
                        file=rel,
                        line=line_of(stripped, m.start()),
                        body=stripped[brace_open + 1 : brace_close],
                        body_start_line=line_of(stripped, brace_open + 1),
                        allow_packed_lines=allow_packed,
                    ))
        if not name:
            name = f"<anon@{line_of(stripped, m.start())}>"
        out.append(StructDef(
            name=name,
            file=rel,
            line=line_of(stripped, m.start()),
            body=stripped[brace_open + 1 : brace_close],
            body_start_line=line_of(stripped, brace_open + 1),
            allow_packed_lines=allow_packed,
        ))
    return out


def check_struct_fields(sdef: StructDef) -> Tuple[List[Issue], Set[str]]:
    """Check direct fields of a struct for forbidden 3-lane types; return (issues, referenced_types)."""
    issues: List[Issue] = []
    ref_types: Set[str] = set()
    body = sdef.body
    # Walk statements at brace depth 0 (nested structs are scanned separately by parse_structs,
    # except anonymous unions whose inner fields we also want to inspect).
    i = 0
    n = len(body)
    stmt_start = 0
    while i <= n:
        ch = body[i] if i < n else ";"
        if ch == "{":
            close = find_matching(body, i, "{", "}")
            if close < 0:
                break
            # Check if it's a union; if so recurse on its body
            prefix = body[stmt_start:i].strip()
            if re.search(r"\bunion\b", prefix):
                sub = StructDef(
                    name=sdef.name,
                    file=sdef.file,
                    line=sdef.line,
                    body=body[i + 1 : close],
                    body_start_line=sdef.body_start_line + body.count("\n", 0, i + 1),
                    allow_packed_lines=sdef.allow_packed_lines,
                )
                sub_issues, sub_refs = check_struct_fields(sub)
                issues.extend(sub_issues)
                ref_types.update(sub_refs)
            i = close + 1
            # Skip to trailing ';' if struct/union/enum, or reset if method body
            while i < n and body[i] in " \t\r\n":
                i += 1
            if i < n and body[i] == ";":
                i += 1
            stmt_start = i
            continue
        if ch == ";":
            raw_stmt = body[stmt_start:i]
            stmt_line = sdef.body_start_line + body.count("\n", 0, stmt_start)
            # Advance stmt_line to first non-empty, non-preprocessor line
            lines = raw_stmt.splitlines()
            cleaned_lines: List[str] = []
            first_code_offset: Optional[int] = None
            for off, ln in enumerate(lines):
                st = ln.strip()
                if not st or st.startswith("#"):
                    continue
                if first_code_offset is None:
                    first_code_offset = off
                cleaned_lines.append(st)
            stmt = " ".join(cleaned_lines).strip()
            if stmt and first_code_offset is not None:
                fline = stmt_line + first_code_offset
                if not (
                    stmt.startswith(("static_assert", "_Static_assert", "static ", "typedef ", "using "))
                    or "(" in stmt.split("=")[0] and not stmt.startswith("alignas")
                ):
                    # Strip attributes and alignas(...)
                    decl = re.sub(r"\[\[[^\]]*\]\]", " ", stmt)
                    decl = re.sub(r"__attribute__\s*\(\([^)]*\)\)", " ", decl)
                    decl = re.sub(r"\balignas\s*\([^)]*\)", " ", decl)
                    # Strip default initializer and array brackets
                    decl = decl.split("=", 1)[0]
                    # Extract leading type tokens (before the declarator name(s))
                    first_decl = decl.split(",", 1)[0]
                    first_decl = re.sub(r"\[[^\]]*\]", " ", first_decl)
                    first_decl = first_decl.split(":", 1)[0]  # bitfield
                    # Strip template args when locating base type, but still check inside <...>
                    toks = [t for t in _TYPE_TOKEN_RE.findall(first_decl) if t not in _FIELD_QUALIFIERS]
                    # If there are >= 2 tokens, the last is the field name; preceding are type tokens
                    type_toks = toks[:-1] if len(toks) >= 2 else []
                    for tt in type_toks:
                        if tt in FORBIDDEN_3LANE:
                            issues.append(Issue(
                                "error", "ABI_VEC3", sdef.file, fline,
                                f"struct {sdef.name}: forbidden 3-lane/padded type '{tt}' in '{stmt}'",
                            ))
                        elif tt in FORBIDDEN_PACKED_3LANE:
                            if fline not in sdef.allow_packed_lines:
                                issues.append(Issue(
                                    "error", "ABI_PACKED_VEC3", sdef.file, fline,
                                    f"struct {sdef.name}: forbidden packed 3-lane type '{tt}' "
                                    f"(add '// abi-check: allow-packed' only if intentional)",
                                ))
                        else:
                            ref_types.add(tt)
            stmt_start = i + 1
        i += 1
    return issues, ref_types


def parse_functions(stripped: str, rel: str) -> Tuple[List[EntryPoint], List[Tuple[str, int, str, int]]]:
    """Parse top-level MSL entry points (kernel/vertex/fragment) and all top-level functions.

    Returns:
      (entry_points, all_funcs[(name, line, body, body_start_line)])
    """
    entries: List[EntryPoint] = []
    all_funcs: List[Tuple[str, int, str, int]] = []
    n = len(stripped)
    i = 0
    while i < n:
        # Skip whitespace
        while i < n and stripped[i] in " \t\r\n":
            i += 1
        if i >= n:
            break
        # Skip preprocessor directives
        if stripped[i] == "#":
            nl = stripped.find("\n", i)
            i = n if nl < 0 else nl + 1
            continue
        # Scan a top-level declaration/definition header up to '{' or ';'
        hdr_start = i
        dp = db = 0
        while i < n:
            ch = stripped[i]
            if ch == "(":
                dp += 1
            elif ch == ")":
                dp = max(0, dp - 1)
            elif ch == "[":
                db += 1
            elif ch == "]":
                db = max(0, db - 1)
            elif dp == 0 and db == 0 and ch in "{;":
                break
            i += 1
        if i >= n:
            break
        if stripped[i] == ";":
            i += 1
            continue

        # Found '{' at top level
        brace_open = i
        brace_close = find_matching(stripped, brace_open, "{", "}")
        if brace_close < 0:
            break
        hdr = stripped[hdr_start:brace_open]
        # Skip namespace blocks by stepping inside them
        hdr_clean = re.sub(r"^[ \t]*#[^\n]*$", "", hdr, flags=re.M).strip()
        if re.match(r"^(?:inline\s+)?namespace\b", hdr_clean) or re.match(r'^extern\s+""', hdr_clean):
            i = brace_open + 1
            continue
        # Skip struct/class/union/enum/variable initializers
        if (
            re.match(r"^(?:template\s*<.*>\s*)?(?:typedef\s+)?(?:struct|class|union|enum)\b", hdr_clean, re.S)
            or "=" in re.sub(r"\(.*\)", "", hdr_clean, flags=re.S)
        ):
            i = brace_close + 1
            continue

        # Locate the last balanced '(...)' in hdr (the function parameter list)
        # Ignore trailing [[...]] attributes / const / noexcept after ')'
        hdr_no_trail = re.sub(r"(?:\s*\[\[.*?\]\]|\s+const|\s+noexcept)*\s*$", "", hdr, flags=re.S)
        if hdr_no_trail.endswith(")"):
            close_p = len(hdr_no_trail) - 1
            depth = 0
            open_p = -1
            for k in range(close_p, -1, -1):
                if hdr_no_trail[k] == ")":
                    depth += 1
                elif hdr_no_trail[k] == "(":
                    depth -= 1
                    if depth == 0:
                        open_p = k
                        break
            if open_p > 0:
                before = hdr_no_trail[:open_p]
                params = hdr_no_trail[open_p + 1 : close_p]
                # Detect stage attribute ([[kernel]] / [[vertex]] / [[fragment]]) or keyword
                stage: Optional[str] = None
                for am in _ATTR_BLOCK_RE.finditer(before):
                    for tok in re.split(r"[,\s]+", am.group(1).strip()):
                        if tok in _STAGE_KEYWORDS:
                            stage = tok
                before_no_attr = _ATTR_BLOCK_RE.sub(" ", before)
                before_no_attr = re.sub(r"^[ \t]*#[^\n]*$", " ", before_no_attr, flags=re.M).strip()
                # Check for function template (not an exported entry point)
                is_template = bool(re.match(r"^template\s*<", before_no_attr))
                nm = re.search(r"([A-Za-z_]\w*)\s*$", before_no_attr)
                if nm:
                    fn_name = nm.group(1)
                    prefix_before_name = before_no_attr[: nm.start()].strip()
                    if stage is None and not is_template:
                        sm = re.match(r"^(kernel|vertex|fragment)\b", prefix_before_name)
                        if sm:
                            stage = sm.group(1)
                    fn_line = line_of(stripped, hdr_start + before.rfind(fn_name))
                    body = stripped[brace_open + 1 : brace_close]
                    body_line = line_of(stripped, brace_open + 1)
                    all_funcs.append((fn_name, fn_line, body, body_line))
                    if stage is not None and not is_template:
                        entries.append(EntryPoint(
                            stage=stage,
                            name=fn_name,
                            file=rel,
                            line=fn_line,
                            params=params,
                            body=body,
                            body_start_line=body_line,
                        ))
        i = brace_close + 1
    return entries, all_funcs


def extract_buffer_param_type(param: str) -> Optional[str]:
    """Extract the element struct/type name from a [[buffer(N)]] parameter."""
    p = _ATTR_BLOCK_RE.sub(" ", param)
    p = p.split("=", 1)[0].strip()
    # Remove pointer/reference and parameter name
    if "*" in p:
        lhs = p.split("*", 1)[0]
    elif "&" in p:
        lhs = p.split("&", 1)[0]
    else:
        return None
    lhs = re.sub(r"<.*>", "", lhs)
    toks = [t for t in _TYPE_TOKEN_RE.findall(lhs) if t not in _FIELD_QUALIFIERS]
    return toks[-1] if toks else None


def collect_function_constants(
    stripped: str, rel: str, env: Dict[str, int]
) -> List[Tuple[int, str, str, str, int]]:
    """Return [(index, type, name, file, line), ...]."""
    out: List[Tuple[int, str, str, str, int]] = []
    for m in _FC_DECL_RE.finditer(stripped):
        idx_expr = m.group(1) or m.group(4)
        if not idx_expr:
            continue
        idx = eval_int_expr(idx_expr, env)
        if idx is None:
            continue
        out.append((idx, m.group(2), m.group(3), rel, line_of(stripped, m.start())))
    return out


def resolve_local_includes(
    raw_src: str, file_path: Path, include_dirs: List[Path], seen: Optional[Set[Path]] = None
) -> Set[Path]:
    if seen is None:
        seen = set()
    for m in _INCLUDE_RE.finditer(raw_src):
        inc = m.group(1)
        candidates = [file_path.parent / inc] + [d / inc for d in include_dirs]
        for c in candidates:
            if c.is_file():
                rc = c.resolve()
                if rc not in seen:
                    seen.add(rc)
                    try:
                        sub = rc.read_text(encoding="utf-8", errors="replace")
                    except OSError:
                        continue
                    resolve_local_includes(sub, rc, include_dirs, seen)
                break
    return seen


def run_wpadded(root: Path, abi_headers: List[Path]) -> List[Issue]:
    issues: List[Issue] = []
    clang = shutil.which("clang")
    if clang:
        for h in abi_headers:
            rel = h.relative_to(root).as_posix()
            cmd = [
                clang, "-std=c23", "-Wall", "-Wextra", "-Werror", "-Wpadded",
                "-fsyntax-only", "-I", str(root / "bow_mac" / "mac"), str(h),
            ]
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                msg = (res.stderr or res.stdout).strip().splitlines()
                first = msg[0] if msg else f"exit {res.returncode}"
                issues.append(Issue("error", "WPADDED_C", rel, 1, first))
    else:
        issues.append(Issue("warn", "WPADDED_SKIP", "-", 0, "clang not found; skipped C -Wpadded"))

    sc = root / "shaders" / "lib" / "surface_contract.h"
    if sc.is_file() and sys.platform == "darwin":
        env = dict(os.environ)
        xcode_dev = "/Applications/Xcode.app/Contents/Developer"
        if "DEVELOPER_DIR" not in env and os.path.isdir(xcode_dev):
            env["DEVELOPER_DIR"] = xcode_dev
        cmd = [
            "xcrun", "-sdk", "macosx", "metal",
            "-std=metal3.2", "-mmacosx-version-min=15.0",
            "-Wall", "-Wextra", "-Werror", "-fsyntax-only",
            "-x", "metal", str(sc),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, env=env)
        if res.returncode != 0:
            msg = (res.stderr or res.stdout).strip().splitlines()
            first = msg[0] if msg else f"exit {res.returncode}"
            issues.append(Issue("error", "METAL_SYNTAX", sc.relative_to(root).as_posix(), 1, first))
    return issues


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="bow Metal shader ABI, binding-slot & HSR checker")
    ap.add_argument("root_pos", nargs="?", help="Optional bow/ root directory")
    ap.add_argument("--root", help="bow/ root directory (default: parent of tools/)")
    ap.add_argument("--manifest", help="Optional path to shaders/shaders.json")
    ap.add_argument("--json", action="store_true", help="Emit machine-readable JSON report")
    ap.add_argument("--wpadded", action="store_true", help="Run clang -Wpadded (and metal syntax check on macOS)")
    ap.add_argument("--strict-buf24", action="store_true", help="Treat [[buffer(25..30)]] as errors instead of warnings")
    ap.add_argument("--quiet", action="store_true", help="Suppress summary table when passing")
    args = ap.parse_args(argv)

    if args.root:
        root = Path(args.root).resolve()
    elif args.root_pos:
        root = Path(args.root_pos).resolve()
    else:
        root = Path(__file__).resolve().parent.parent

    if not root.is_dir():
        print(f"error: root directory not found: {root}", file=sys.stderr)
        return 1

    issues: List[Issue] = []

    # Optional manifest (shaders.json)
    manifest_data: Optional[dict] = None
    if args.manifest:
        mp = Path(args.manifest)
        if not mp.is_file():
            mp_alt = root / args.manifest
            mp = mp_alt if mp_alt.is_file() else mp
        if not mp.is_file():
            print(f"error: manifest not found: {args.manifest}", file=sys.stderr)
            return 1
        manifest_data = json.loads(mp.read_text(encoding="utf-8"))
    else:
        default_mp = root / "shaders" / "shaders.json"
        if default_mp.is_file():
            try:
                manifest_data = json.loads(default_mp.read_text(encoding="utf-8"))
            except json.JSONDecodeError as exc:
                issues.append(Issue("error", "MANIFEST_JSON", "shaders/shaders.json", 1, str(exc)))

    fast_math_tus: Set[str] = set()
    if manifest_data:
        default_math = manifest_data.get("defaults", {}).get("math", "fast")
        for lib in manifest_data.get("libraries", {}).values():
            for unit in lib.get("units", []):
                src = unit.get("src", "")
                if unit.get("math", default_math) == "fast":
                    fast_math_tus.add(src)

    # Discover files
    abi_headers: List[Path] = sorted((root / "bow_mac" / "mac").glob("*_abi.h"))
    for hm in (root / "bow_mac" / "mac" / "host_mac.h", root / "host_mac.h"):
        if hm.is_file() and hm not in abi_headers:
            abi_headers.append(hm)
    shader_dir = root / "shaders"
    shader_headers: List[Path] = sorted(shader_dir.rglob("*.h")) if shader_dir.is_dir() else []
    metal_files: List[Path] = sorted(shader_dir.rglob("*.metal")) if shader_dir.is_dir() else []

    include_dirs = [
        root / "bow_mac" / "mac",
        root / "shaders",
        root / "shaders" / "lib",
    ]

    # Read & strip headers, collect global constants and struct definitions
    raw_cache: Dict[Path, str] = {}
    stripped_cache: Dict[Path, Tuple[str, Set[int]]] = {}

    def load(p: Path) -> Tuple[str, str, Set[int]]:
        rp = p.resolve()
        if rp not in raw_cache:
            raw = rp.read_text(encoding="utf-8", errors="replace")
            raw_cache[rp] = raw
            stripped_cache[rp] = strip_comments_and_strings(raw)
        st, ap_lines = stripped_cache[rp]
        return raw_cache[rp], st, ap_lines

    global_assigns: List[Tuple[str, str]] = []
    global_enums: List[List[Tuple[str, Optional[str]]]] = []
    abi_structs: List[StructDef] = []
    shader_structs_by_name: Dict[str, List[StructDef]] = {}

    for h in abi_headers:
        _, st, ap_lines = load(h)
        rel = h.relative_to(root).as_posix()
        a, e = collect_raw_constants(st)
        global_assigns.extend(a)
        global_enums.extend(e)
        abi_structs.extend(parse_structs(st, rel, ap_lines))

    for h in shader_headers:
        _, st, ap_lines = load(h)
        rel = h.relative_to(root).as_posix()
        a, e = collect_raw_constants(st)
        global_assigns.extend(a)
        global_enums.extend(e)
        for sd in parse_structs(st, rel, ap_lines):
            shader_structs_by_name.setdefault(sd.name, []).append(sd)

    global_env = resolve_constants(global_assigns, global_enums)

    # Collect function constants from shader headers
    header_fcs: Dict[Path, List[Tuple[int, str, str, str, int]]] = {}
    all_fcs: Dict[Tuple[int, str, str], Tuple[str, int]] = {}
    for h in shader_headers:
        _, st, _ = load(h)
        rel = h.relative_to(root).as_posix()
        fcs = collect_function_constants(st, rel, global_env)
        header_fcs[h.resolve()] = fcs
        for idx, typ, name, f, ln in fcs:
            all_fcs.setdefault((idx, typ, name), (f, ln))
            if name in ("kBowDebugView", "kDebugView") and idx != 10:
                issues.append(Issue(
                    "error", "FC_DEBUG_INDEX", f, ln,
                    f"{name} must use [[function_constant(10)]], found {idx}",
                ))

    # (a) Check shared ABI header structs (dedup typedef alias pointing to same file:line)
    seen_abi_loc: Set[Tuple[str, int]] = set()
    abi_struct_count = 0
    abi_vec3_errors = 0
    for sd in abi_structs:
        loc = (sd.file, sd.line)
        if loc in seen_abi_loc:
            continue
        seen_abi_loc.add(loc)
        abi_struct_count += 1
        s_issues, _ = check_struct_fields(sd)
        abi_vec3_errors += len(s_issues)
        issues.extend(s_issues)

    # Scan each .metal TU
    tu_stats: List[TuStats] = []
    checked_buf_structs: Set[Tuple[str, int]] = set()
    buf_struct_count = 0

    for mf in metal_files:
        raw, st, ap_lines = load(mf)
        rel = mf.relative_to(root).as_posix()
        ts = TuStats(rel=rel)

        # TU-local constants (overlay global_env)
        la, le = collect_raw_constants(st)
        tu_env = resolve_constants(la, le, base=global_env)

        # TU-local structs
        tu_structs: Dict[str, List[StructDef]] = {}
        for sd in parse_structs(st, rel, ap_lines):
            tu_structs.setdefault(sd.name, []).append(sd)

        # Function constants in this TU + included headers
        incs = resolve_local_includes(raw, mf.resolve(), include_dirs)
        tu_fc_map: Dict[int, Tuple[str, str, str, int]] = {}
        tu_fcs = list(collect_function_constants(st, rel, tu_env))
        for inc_p in sorted(incs):
            tu_fcs.extend(header_fcs.get(inc_p, ()))
        for idx, typ, name, f, ln in tu_fcs:
            all_fcs.setdefault((idx, typ, name), (f, ln))
            if name in ("kBowDebugView", "kDebugView") and idx != 10:
                issues.append(Issue(
                    "error", "FC_DEBUG_INDEX", f, ln,
                    f"{name} must use [[function_constant(10)]], found {idx}",
                ))
                ts.errors += 1
            prev = tu_fc_map.get(idx)
            if prev is not None and (prev[0] != typ or prev[1] != name):
                issues.append(Issue(
                    "error", "FC_COLLISION", rel, ln,
                    f"[[function_constant({idx})]] conflict: {typ} {name} ({f}:{ln}) "
                    f"vs {prev[0]} {prev[1]} ({prev[2]}:{prev[3]})",
                ))
                ts.errors += 1
            else:
                tu_fc_map[idx] = (typ, name, f, ln)

        # Optional fast-math NaN-guard lint
        if rel in fast_math_tus:
            for m in _NONFINITE_RE.finditer(st):
                ln = line_of(st, m.start())
                issues.append(Issue(
                    "warn", "FAST_MATH_NONFINITE", rel, ln,
                    f"{m.group(1)}() in math='fast' TU may be folded away; use math='relaxed' or 'safe'",
                ))
                ts.warnings += 1

        # (b) & (c) Entry points & bindings
        entries, all_funcs = parse_functions(st, rel)
        bound_types: List[str] = []

        for ep in entries:
            if ep.stage == "kernel":
                ts.kernels += 1
            elif ep.stage == "vertex":
                ts.vertices += 1
            elif ep.stage == "fragment":
                ts.fragments += 1

            seen_slots: Dict[str, Dict[int, str]] = {"buffer": {}, "texture": {}, "sampler": {}}
            for param in split_top_level(ep.params, ","):
                p = param.strip()
                if not p:
                    continue
                for am in _ATTR_BLOCK_RE.finditer(p):
                    for sm in _SLOT_ATTR_RE.finditer(am.group(1)):
                        kind = sm.group(1)
                        expr = sm.group(2).strip()
                        val = eval_int_expr(expr, tu_env)
                        if val is None:
                            issues.append(Issue(
                                "error", "SLOT_UNRESOLVED", rel, ep.line,
                                f"{ep.stage} {ep.name}: cannot resolve [[{kind}({expr})]]",
                            ))
                            ts.errors += 1
                            continue
                        if val in seen_slots[kind]:
                            issues.append(Issue(
                                "error", "SLOT_DUP", rel, ep.line,
                                f"{ep.stage} {ep.name}: duplicate [[{kind}({val})]] "
                                f"('{expr}' conflicts with '{seen_slots[kind][val]}')",
                            ))
                            ts.errors += 1
                        else:
                            seen_slots[kind][val] = expr

                        if kind == "buffer":
                            ts.max_buf = max(ts.max_buf, val)
                            if val < 0 or val >= MAX_BUFFERS:
                                issues.append(Issue(
                                    "error", "BUF_RANGE", rel, ep.line,
                                    f"{ep.stage} {ep.name}: [[buffer({val})]] out of range (must be 0..{MAX_BUFFERS - 1})",
                                ))
                                ts.errors += 1
                            elif val > WARN_BUF_GT:
                                sev = "error" if args.strict_buf24 else "warn"
                                issues.append(Issue(
                                    sev, "BUF_RESERVED", rel, ep.line,
                                    f"{ep.stage} {ep.name}: [[buffer({val})]] in 25..30 (reserved for MTLVertexDescriptor)",
                                ))
                                if sev == "error":
                                    ts.errors += 1
                                else:
                                    ts.warnings += 1
                            bt = extract_buffer_param_type(p)
                            if bt:
                                bound_types.append(bt)
                        elif kind == "texture":
                            ts.max_tex = max(ts.max_tex, val)
                            if val < 0 or val >= MAX_TEXTURES:
                                issues.append(Issue(
                                    "error", "TEX_RANGE", rel, ep.line,
                                    f"{ep.stage} {ep.name}: [[texture({val})]] out of range (must be 0..{MAX_TEXTURES - 1})",
                                ))
                                ts.errors += 1
                        elif kind == "sampler":
                            ts.max_smp = max(ts.max_smp, val)
                            if val < 0 or val >= MAX_SAMPLERS:
                                issues.append(Issue(
                                    "error", "SMP_RANGE", rel, ep.line,
                                    f"{ep.stage} {ep.name}: [[sampler({val})]] out of range (must be 0..{MAX_SAMPLERS - 1})",
                                ))
                                ts.errors += 1

        # Transitively check shader-defined structs bound via [[buffer(N)]]
        work = list(bound_types)
        visited_names: Set[str] = set()
        while work:
            tname = work.pop()
            if tname in visited_names:
                continue
            visited_names.add(tname)
            cands = tu_structs.get(tname) or shader_structs_by_name.get(tname) or []
            for sd in cands:
                loc = (sd.file, sd.line)
                if loc in checked_buf_structs:
                    continue
                checked_buf_structs.add(loc)
                buf_struct_count += 1
                s_issues, refs = check_struct_fields(sd)
                for iss in s_issues:
                    issues.append(iss)
                    abi_vec3_errors += 1
                    ts.errors += 1
                work.extend(refs)

        # (d) discard_fragment() audit on *opaque* and *_fs functions
        for fn_name, _fn_line, body, body_line in all_funcs:
            low = fn_name.lower()
            is_opaque = "opaque" in low
            is_fs = low.endswith("_fs")
            if not (is_opaque or is_fs):
                continue
            hits = list(_DISCARD_RE.finditer(body))
            if not hits:
                continue
            allow = any(tok in low for tok in DISCARD_ALLOWLIST)
            for hm in hits:
                dline = body_line + body.count("\n", 0, hm.start())
                if is_opaque and not allow:
                    issues.append(Issue(
                        "error", "DISCARD_OPAQUE", rel, dline,
                        f"{fn_name}(): discard_fragment() breaks Apple7 HSR in *opaque* function",
                    ))
                    ts.discards_err += 1
                    ts.errors += 1
                elif allow:
                    issues.append(Issue(
                        "info", "DISCARD_ALLOWED", rel, dline,
                        f"{fn_name}(): discard_fragment() (allowlisted masked pass)",
                    ))
                    ts.discards_allow += 1
                else:
                    issues.append(Issue(
                        "warn", "DISCARD_FS", rel, dline,
                        f"{fn_name}(): discard_fragment() in *_fs (verify masked/non-opaque; prefer premul 0 for blended)",
                    ))
                    ts.discards_warn += 1
                    ts.warnings += 1

        tu_stats.append(ts)

    if args.wpadded:
        issues.extend(run_wpadded(root, abi_headers))

    errors = [i for i in issues if i.severity == "error"]
    warns = [i for i in issues if i.severity == "warn"]
    infos = [i for i in issues if i.severity == "info"]

    if args.json:
        payload = {
            "ok": len(errors) == 0,
            "root": str(root),
            "abi_headers": [h.relative_to(root).as_posix() for h in abi_headers],
            "abi_structs_scanned": abi_struct_count,
            "buffer_structs_scanned": buf_struct_count,
            "vec3_errors": abi_vec3_errors,
            "function_constants": [
                {"index": idx, "type": typ, "name": name, "file": f, "line": ln}
                for (idx, typ, name), (f, ln) in sorted(all_fcs.items())
            ],
            "units": [ts.__dict__ for ts in tu_stats],
            "counts": {"errors": len(errors), "warnings": len(warns), "info": len(infos)},
            "issues": [i.__dict__ for i in issues],
        }
        print(json.dumps(payload, indent=2))
        return 0 if not errors else 1

    if not (args.quiet and not errors):
        print(
            f"ABI headers: {len(abi_headers)} | "
            f"ABI structs: {abi_struct_count} | "
            f"Shader [[buffer]] structs: {buf_struct_count} | "
            f"3-lane violations: {abi_vec3_errors}"
        )
        print()
        w_tu = max([len("Translation Unit")] + [len(t.rel) for t in tu_stats])
        hdr = (
            f"{'Translation Unit':<{w_tu}}  {'K/V/F':>9}  {'MaxBuf':>6}  "
            f"{'MaxTex':>6}  {'MaxSmp':>6}  {'Discard(E/W/A)':>14}  {'Status':<6}"
        )
        print(hdr)
        print("-" * len(hdr))
        tot_k = tot_v = tot_f = 0
        g_buf = g_tex = g_smp = -1
        for t in tu_stats:
            tot_k += t.kernels
            tot_v += t.vertices
            tot_f += t.fragments
            g_buf = max(g_buf, t.max_buf)
            g_tex = max(g_tex, t.max_tex)
            g_smp = max(g_smp, t.max_smp)
            kvf = f"{t.kernels}/{t.vertices}/{t.fragments}"
            mb = str(t.max_buf) if t.max_buf >= 0 else "-"
            mt = str(t.max_tex) if t.max_tex >= 0 else "-"
            ms = str(t.max_smp) if t.max_smp >= 0 else "-"
            dc = f"{t.discards_err}/{t.discards_warn}/{t.discards_allow}"
            status = "FAIL" if t.errors else ("WARN" if t.warnings else "OK")
            print(f"{t.rel:<{w_tu}}  {kvf:>9}  {mb:>6}  {mt:>6}  {ms:>6}  {dc:>14}  {status:<6}")
        print("-" * len(hdr))
        tot_kvf = f"{tot_k}/{tot_v}/{tot_f}"
        print(
            f"{'TOTAL (' + str(len(tu_stats)) + ' TUs, ' + str(tot_k + tot_v + tot_f) + ' entries)':<{w_tu}}  "
            f"{tot_kvf:>9}  {(str(g_buf) if g_buf >= 0 else '-'):>6}  "
            f"{(str(g_tex) if g_tex >= 0 else '-'):>6}  "
            f"{(str(g_smp) if g_smp >= 0 else '-'):>6}  "
            f"{(str(sum(t.discards_err for t in tu_stats)) + '/' + str(sum(t.discards_warn for t in tu_stats)) + '/' + str(sum(t.discards_allow for t in tu_stats))):>14}  "
            f"{'FAIL' if errors else 'PASS'}"
        )

        if all_fcs:
            print("\nFunction constants:")
            for (idx, typ, name), (f, ln) in sorted(all_fcs.items()):
                print(f"  [{idx:>2}] {typ} {name}  ({f}:{ln})")

        if errors or warns:
            print("\nDiagnostics:")
            for iss in errors + warns:
                tag = "ERROR" if iss.severity == "error" else "WARN "
                print(f"  {tag} [{iss.code}] {iss.file}:{iss.line}: {iss.message}")

        print(
            f"\nResult: {'FAIL' if errors else 'PASS'} "
            f"({len(errors)} error(s), {len(warns)} warning(s), {len(infos)} allowlisted discard(s))"
        )

    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main())
