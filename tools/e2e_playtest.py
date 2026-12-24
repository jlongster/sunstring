#!/usr/bin/env python3
"""Automated end-to-end QA & playtest runner for bow_mac (Wave 9).

Pure Python 3 stdlib (3.9+ compatible). Intended to run after building
`build/bow_mac` (v6/v7+) via `tools/build-mac.sh`.

Checks:
  1. `tools/shader_abi_check.py`
  2. `blood test --release` on all 3 library packages (vfx_core, ecs_core, bow_core)
  3. `MTL_DEBUG_LAYER=1` headless smoke across:
       title, story, sandbox, clash, shrine_0..3, finale_1..4, no-vfx, no-horde
  4. `--dump-wav` audio `volumedetect` (peak <= -1.0 dBFS, non-silent)
  5. `--record` 2 s MP4 `ffprobe` (H.264 video + AAC audio)
  6. `--editor-shot` + `ed_audit` gate (when `--with-editor` is passed)

Outputs a crisp PASS/FAIL/SKIP summary table and writes a JSON report.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import time
import wave
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

BLOOD_PACKAGES: Tuple[str, ...] = ("vfx_core", "ecs_core", "bow_core")

SMOKE_CASES: Tuple[Tuple[str, Tuple[str, ...]], ...] = (
    ("title", ("--demo-title",)),
    ("story", ("--story", "--no-title")),
    ("sandbox", ("--sandbox", "--no-title")),
    ("clash", ("--demo-clash", "--no-title")),
    ("shrine_0", ("--demo-shrine", "0", "--no-title")),
    ("shrine_1", ("--demo-shrine", "1", "--no-title")),
    ("shrine_2", ("--demo-shrine", "2", "--no-title")),
    ("shrine_3", ("--demo-shrine", "3", "--no-title")),
    ("finale_1", ("--demo-finale", "1", "--no-title")),
    ("finale_2", ("--demo-finale", "2", "--no-title")),
    ("finale_3", ("--demo-finale", "3", "--no-title")),
    ("finale_4", ("--demo-finale", "4", "--no-title")),
    ("no-vfx", ("--sandbox", "--no-title", "--no-vfx")),
    ("no-horde", ("--sandbox", "--no-title", "--no-horde")),
)

EDITOR_TARGETS_DEFAULT: Tuple[str, ...] = (
    "world",
    "ecs",
    "playground",
    "anim_pose",
    "vfx",
    "story",
)

EDITOR_TARGETS_ALL: Tuple[str, ...] = (
    "world",
    "world_brush",
    "ecs",
    "playground",
    "anim_pose",
    "anim_curves",
    "anim_weight",
    "vfx",
    "story",
    "palette",
    "help",
)

MTL_ERROR_PATTERNS: Tuple[re.Pattern[str], ...] = (
    re.compile(r"-\[MTLDebug[^\n]*failed assertion", re.IGNORECASE),
    re.compile(r"Metal API Validation Enabled.*(?:error|abort)", re.IGNORECASE),
    re.compile(r"validate[A-Za-z0-9_]*:\d+: failed assertion"),
    re.compile(r"MTLCommandBufferError", re.IGNORECASE),
    re.compile(r"Execution of the command buffer was aborted", re.IGNORECASE),
    re.compile(r"IOGPUMetalCommandBuffer", re.IGNORECASE),
)

ED_AUDIT_RE = re.compile(
    r"ed_audit\s+ws=(?P<ws>\S+)\s+"
    r"ui_overlaps=(?P<ui_overlaps>\d+)\s+"
    r"clipped_labels=(?P<clipped_labels>\d+)\s+"
    r"scissor_oob=(?P<scissor_oob>\d+)\s+"
    r"missing_glyphs=(?P<missing_glyphs>\d+)\s+"
    r"nan_verts=(?P<nan_verts>\d+)\s+"
    r"mean=(?P<mean>-?\d+(?:\.\d+)?)\s+"
    r"dark_lt10=(?P<dark_lt10>-?\d+(?:\.\d+)?)"
)

VOL_MEAN_RE = re.compile(r"mean_volume:\s*(-?\d+(?:\.\d+)?)\s*dB")
VOL_MAX_RE = re.compile(r"max_volume:\s*(-?\d+(?:\.\d+)?)\s*dB")


@dataclass
class CheckResult:
    name: str
    group: str
    status: str  # "PASS" | "FAIL" | "SKIP"
    duration_s: float
    detail: str
    exit_code: Optional[int] = None
    cmd: List[str] = field(default_factory=list)
    metrics: Dict[str, Any] = field(default_factory=dict)


def make_env(extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    env = os.environ.copy()
    home = env.get("HOME", "")
    prepend = [p for p in (f"{home}/.local/bin", f"{home}/.cargo/bin", "/opt/homebrew/bin") if p]
    env["PATH"] = ":".join(prepend + [env.get("PATH", "")])
    if extra:
        env.update(extra)
    return env


def run_cmd(
    cmd: Sequence[str],
    cwd: Path,
    timeout_s: float,
    env: Optional[Dict[str, str]] = None,
) -> Tuple[int, str, float, bool]:
    t0 = time.monotonic()
    try:
        proc = subprocess.run(
            list(cmd),
            cwd=str(cwd),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
            timeout=timeout_s,
        )
        return proc.returncode, proc.stdout, time.monotonic() - t0, False
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout if isinstance(exc.stdout, str) else ""
        return -1, out + f"\n[TIMEOUT after {timeout_s:.0f}s]", time.monotonic() - t0, True
    except FileNotFoundError as exc:
        return -2, f"[NOT FOUND] {exc}", time.monotonic() - t0, False


def first_interesting_line(output: str) -> str:
    lines = [ln.strip() for ln in output.splitlines() if ln.strip()]
    for ln in reversed(lines):
        low = ln.lower()
        if any(k in low for k in ("error", "failed", "assert", "panic", "timeout", "abort")):
            return ln[:140]
    return lines[-1][:140] if lines else "no output"


def find_mtl_error(output: str) -> Optional[str]:
    for pat in MTL_ERROR_PATTERNS:
        m = pat.search(output)
        if m:
            line = output[m.start() :].splitlines()[0].strip()
            return line[:140]
    return None


def analyze_wav_stdlib(wav_path: Path) -> Tuple[float, float, float]:
    """Return (mean_dbfs, max_dbfs, duration_s) for PCM 16/24/32-bit WAV."""
    with wave.open(str(wav_path), "rb") as wf:
        nch = wf.getnchannels()
        sw = wf.getsampwidth()
        sr = wf.getframerate()
        nframes = wf.getnframes()
        raw = wf.readframes(nframes)
    if nframes == 0 or sr == 0 or nch == 0:
        return -120.0, -120.0, 0.0
    if sw == 2:
        samples = struct.unpack(f"<{len(raw) // 2}h", raw)
        scale = 32768.0
    elif sw == 4:
        samples = struct.unpack(f"<{len(raw) // 4}i", raw)
        scale = 2147483648.0
    else:
        raise ValueError(f"unsupported WAV sample width: {sw} bytes")
    peak = 0.0
    sq_sum = 0.0
    for s in samples:
        v = abs(s) / scale
        if v > peak:
            peak = v
        sq_sum += v * v
    rms = math.sqrt(sq_sum / max(1, len(samples)))
    mean_db = 20.0 * math.log10(rms) if rms > 1e-6 else -120.0
    max_db = 20.0 * math.log10(peak) if peak > 1e-6 else -120.0
    return mean_db, max_db, nframes / float(sr)


def check_shader_abi(root: Path, timeout_s: float) -> CheckResult:
    script = root / "tools" / "shader_abi_check.py"
    cmd = [sys.executable, str(script)]
    rc, out, dt, _ = run_cmd(cmd, root, timeout_s, make_env())
    if rc == 0:
        return CheckResult("shader_abi_check", "static", "PASS", dt, "ABI & bindings clean", rc, cmd)
    return CheckResult("shader_abi_check", "static", "FAIL", dt, first_interesting_line(out), rc, cmd)


def check_blood_pkg(root: Path, pkg: str, timeout_s: float) -> CheckResult:
    cmd = ["blood", "test", "--release", pkg]
    env = make_env()
    if not shutil.which("blood", path=env["PATH"]):
        return CheckResult(f"blood_test:{pkg}", "unit", "FAIL", 0.0, "blood CLI not on PATH", -2, cmd)
    rc, out, dt, _ = run_cmd(cmd, root, timeout_s, env)
    if rc == 0:
        return CheckResult(f"blood_test:{pkg}", "unit", "PASS", dt, first_interesting_line(out), rc, cmd)
    return CheckResult(f"blood_test:{pkg}", "unit", "FAIL", dt, first_interesting_line(out), rc, cmd)


def check_smoke(
    root: Path,
    binary: Path,
    out_dir: Path,
    name: str,
    extra_args: Sequence[str],
    frames: int,
    width: int,
    height: int,
    shader_val: bool,
    timeout_s: float,
) -> CheckResult:
    shot = out_dir / f"smoke_{name}.png"
    if shot.exists():
        shot.unlink()
    cmd = [
        str(binary),
        *extra_args,
        "--shot", str(shot),
        "--frames", str(frames),
        "--width", str(width),
        "--height", str(height),
        "--no-audio",
        "--no-hot-reload",
    ]
    env = make_env({
        "MTL_DEBUG_LAYER": "1",
        "MTL_SHADER_VALIDATION": "1" if shader_val else "0",
    })
    rc, out, dt, timed_out = run_cmd(cmd, root, timeout_s, env)
    mtl_err = find_mtl_error(out)
    if timed_out or rc != 0:
        return CheckResult(f"smoke:{name}", "smoke", "FAIL", dt, first_interesting_line(out), rc, cmd)
    if mtl_err:
        return CheckResult(f"smoke:{name}", "smoke", "FAIL", dt, f"MTL: {mtl_err}", rc, cmd)
    if not shot.is_file() or shot.stat().st_size == 0:
        return CheckResult(f"smoke:{name}", "smoke", "FAIL", dt, "missing/empty screenshot", rc, cmd)
    size_kb = shot.stat().st_size / 1024.0
    return CheckResult(
        f"smoke:{name}", "smoke", "PASS", dt,
        f"ok ({size_kb:.0f} KiB, {frames}f)", rc, cmd,
        {"shot": str(shot), "bytes": shot.stat().st_size},
    )


def check_audio_wav(
    root: Path,
    binary: Path,
    out_dir: Path,
    max_peak_dbfs: float,
    min_mean_dbfs: float,
    timeout_s: float,
) -> CheckResult:
    wav_path = out_dir / "audio_demo.wav"
    if wav_path.exists():
        wav_path.unlink()
    cmd = [str(binary), "--dump-wav", str(wav_path), "--no-hot-reload"]
    env = make_env()
    rc, out, dt, _ = run_cmd(cmd, root, timeout_s, env)
    if rc != 0 or not wav_path.is_file() or wav_path.stat().st_size <= 44:
        return CheckResult("audio:dump_wav", "media", "FAIL", dt, first_interesting_line(out), rc, cmd)

    ffmpeg = shutil.which("ffmpeg", path=env["PATH"])
    mean_db: Optional[float] = None
    max_db: Optional[float] = None
    method = "ffmpeg"
    if ffmpeg:
        vcmd = [ffmpeg, "-hide_banner", "-i", str(wav_path), "-af", "volumedetect", "-f", "null", "-"]
        vrc, vout, vdt, _ = run_cmd(vcmd, root, timeout_s, env)
        dt += vdt
        if vrc == 0:
            mm = VOL_MEAN_RE.search(vout)
            mx = VOL_MAX_RE.search(vout)
            if mm and mx:
                mean_db = float(mm.group(1))
                max_db = float(mx.group(1))
    if mean_db is None or max_db is None:
        try:
            mean_db, max_db, _ = analyze_wav_stdlib(wav_path)
            method = "stdlib"
        except Exception as exc:  # noqa: BLE001
            return CheckResult("audio:dump_wav", "media", "FAIL", dt, f"volumedetect failed: {exc}", rc, cmd)

    metrics = {"mean_dbfs": round(mean_db, 2), "max_dbfs": round(max_db, 2), "method": method}
    detail = f"peak={max_db:.1f} dBFS mean={mean_db:.1f} dBFS ({method})"
    if max_db > max_peak_dbfs:
        return CheckResult("audio:dump_wav", "media", "FAIL", dt,
                           f"{detail} > limit {max_peak_dbfs:.1f}", rc, cmd, metrics)
    if mean_db <= min_mean_dbfs or max_db <= -40.0:
        return CheckResult("audio:dump_wav", "media", "FAIL", dt,
                           f"silent/too quiet: {detail}", rc, cmd, metrics)
    return CheckResult("audio:dump_wav", "media", "PASS", dt, detail, rc, cmd, metrics)


def check_record_mp4(
    root: Path,
    binary: Path,
    out_dir: Path,
    fps: int,
    seconds: float,
    timeout_s: float,
) -> CheckResult:
    mp4_path = out_dir / "record_2s.mp4"
    if mp4_path.exists():
        mp4_path.unlink()
    frames = max(1, int(round(fps * seconds)))
    cmd = [
        str(binary),
        "--sandbox", "--no-title",
        "--record", str(mp4_path),
        "--record-fps", str(fps),
        "--frames", str(frames),
        "--width", "1280", "--height", "720",
        "--no-hot-reload",
    ]
    env = make_env()
    ffprobe = shutil.which("ffprobe", path=env["PATH"])
    if not ffprobe:
        return CheckResult("video:record_mp4", "media", "FAIL", 0.0, "ffprobe not on PATH", -2, cmd)

    rc, out, dt, _ = run_cmd(cmd, root, timeout_s, env)
    if rc != 0 or not mp4_path.is_file() or mp4_path.stat().st_size == 0:
        return CheckResult("video:record_mp4", "media", "FAIL", dt, first_interesting_line(out), rc, cmd)

    pcmd = [ffprobe, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", str(mp4_path)]
    prc, pout, pdt, _ = run_cmd(pcmd, root, 30.0, env)
    dt += pdt
    if prc != 0:
        return CheckResult("video:record_mp4", "media", "FAIL", dt, f"ffprobe: {first_interesting_line(pout)}", prc, cmd)

    try:
        info = json.loads(pout)
    except json.JSONDecodeError as exc:
        return CheckResult("video:record_mp4", "media", "FAIL", dt, f"ffprobe json: {exc}", prc, cmd)

    streams = info.get("streams", [])
    v_codecs = [s.get("codec_name") for s in streams if s.get("codec_type") == "video"]
    a_codecs = [s.get("codec_name") for s in streams if s.get("codec_type") == "audio"]
    dur = float(info.get("format", {}).get("duration", 0.0) or 0.0)
    metrics = {
        "video_codecs": v_codecs,
        "audio_codecs": a_codecs,
        "duration_s": round(dur, 3),
        "bytes": mp4_path.stat().st_size,
    }
    detail = f"v={v_codecs} a={a_codecs} dur={dur:.2f}s"
    if "h264" not in v_codecs:
        return CheckResult("video:record_mp4", "media", "FAIL", dt, f"missing h264 ({detail})", rc, cmd, metrics)
    if "aac" not in a_codecs:
        return CheckResult("video:record_mp4", "media", "FAIL", dt, f"missing aac ({detail})", rc, cmd, metrics)
    if dur < seconds * 0.75:
        return CheckResult("video:record_mp4", "media", "FAIL", dt, f"too short ({detail})", rc, cmd, metrics)
    return CheckResult("video:record_mp4", "media", "PASS", dt, detail, rc, cmd, metrics)


def check_editor_shot(
    root: Path,
    binary: Path,
    out_dir: Path,
    target: str,
    frames: int,
    strict_clipped: bool,
    timeout_s: float,
) -> CheckResult:
    shot = out_dir / f"ed_{target}.png"
    if shot.exists():
        shot.unlink()
    cmd = [
        str(binary),
        "--editor-shot", target,
        "--shot", str(shot),
        "--frames", str(frames),
        "--width", "1440", "--height", "900",
        "--no-audio", "--no-hot-reload",
    ]
    env = make_env({"MTL_DEBUG_LAYER": "1"})
    rc, out, dt, _ = run_cmd(cmd, root, timeout_s, env)
    if rc != 0:
        return CheckResult(f"editor:{target}", "editor", "FAIL", dt, first_interesting_line(out), rc, cmd)
    mtl_err = find_mtl_error(out)
    if mtl_err:
        return CheckResult(f"editor:{target}", "editor", "FAIL", dt, f"MTL: {mtl_err}", rc, cmd)
    if not shot.is_file() or shot.stat().st_size == 0:
        return CheckResult(f"editor:{target}", "editor", "FAIL", dt, "missing/empty editor shot", rc, cmd)

    matches = list(ED_AUDIT_RE.finditer(out))
    if not matches:
        return CheckResult(f"editor:{target}", "editor", "FAIL", dt, "no ed_audit line emitted", rc, cmd)
    g = matches[-1].groupdict()
    metrics = {
        "ws": g["ws"],
        "ui_overlaps": int(g["ui_overlaps"]),
        "clipped_labels": int(g["clipped_labels"]),
        "scissor_oob": int(g["scissor_oob"]),
        "missing_glyphs": int(g["missing_glyphs"]),
        "nan_verts": int(g["nan_verts"]),
        "mean_luma": float(g["mean"]),
        "dark_lt10_pct": float(g["dark_lt10"]),
    }
    ok = (
        metrics["ui_overlaps"] == 0
        and metrics["scissor_oob"] == 0
        and metrics["missing_glyphs"] == 0
        and metrics["nan_verts"] == 0
        and metrics["mean_luma"] >= 2.0
        and metrics["dark_lt10_pct"] <= 99.0
        and (not strict_clipped or metrics["clipped_labels"] == 0)
    )
    detail = (
        f"ov={metrics['ui_overlaps']} clip={metrics['clipped_labels']} "
        f"oob={metrics['scissor_oob']} glyph={metrics['missing_glyphs']} "
        f"nan={metrics['nan_verts']} luma={metrics['mean_luma']:.1f}"
    )
    return CheckResult(f"editor:{target}", "editor", "PASS" if ok else "FAIL", dt, detail, rc, cmd, metrics)


def should_run(name: str, group: str, only: Sequence[str], skip: Sequence[str]) -> bool:
    if only and not any(tok in (name, group) or name.startswith(tok) for tok in only):
        return False
    if skip and any(tok in (name, group) or name.startswith(tok) for tok in skip):
        return False
    return True


def print_table(results: Sequence[CheckResult]) -> None:
    w_name = max([len("CHECK")] + [len(r.name) for r in results])
    w_grp = max([len("GROUP")] + [len(r.group) for r in results])
    header = f"{'STATUS':<6}  {'GROUP':<{w_grp}}  {'CHECK':<{w_name}}  {'TIME':>6}  DETAIL"
    sep = "-" * min(120, len(header) + 32)
    print(sep)
    print(header)
    print(sep)
    for r in results:
        print(f"{r.status:<6}  {r.group:<{w_grp}}  {r.name:<{w_name}}  {r.duration_s:>5.1f}s  {r.detail}")
    print(sep)
    n_pass = sum(1 for r in results if r.status == "PASS")
    n_fail = sum(1 for r in results if r.status == "FAIL")
    n_skip = sum(1 for r in results if r.status == "SKIP")
    total_s = sum(r.duration_s for r in results)
    print(f"TOTAL: {n_pass} PASS, {n_fail} FAIL, {n_skip} SKIP  ({total_s:.1f}s)")


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    root_default = Path(__file__).resolve().parent.parent
    p = argparse.ArgumentParser(description="Automated E2E QA runner for bow_mac")
    p.add_argument("--root", type=Path, default=root_default, help="bow/ repository root")
    p.add_argument("--bin", type=Path, default=None, help="Path to bow_mac binary (default: <root>/build/bow_mac)")
    p.add_argument("--out-dir", type=Path, default=None, help="Artifact directory (default: <root>/build/e2e)")
    p.add_argument("--json", type=Path, default=None, help="JSON report path (default: <out-dir>/e2e_report.json)")
    p.add_argument("--frames", type=int, default=12, help="Frames per smoke/editor shot (default: 12)")
    p.add_argument("--width", type=int, default=960, help="Smoke render width (default: 960)")
    p.add_argument("--height", type=int, default=540, help="Smoke render height (default: 540)")
    p.add_argument("--record-fps", type=int, choices=(30, 60), default=30, help="MP4 test fps (default: 30)")
    p.add_argument("--record-seconds", type=float, default=2.0, help="MP4 test duration in seconds (default: 2.0)")
    p.add_argument("--max-peak-dbfs", type=float, default=-1.0, help="Max allowed WAV peak dBFS (default: -1.0)")
    p.add_argument("--min-mean-dbfs", type=float, default=-60.0, help="Min allowed WAV mean dBFS (default: -60.0)")
    p.add_argument("--shader-validation", action="store_true", help="Also enable MTL_SHADER_VALIDATION=1")
    p.add_argument("--with-editor", action="store_true", help="Run --editor-shot + ed_audit checks")
    p.add_argument("--editor-targets", default="default",
                   help="Comma-separated editor shot targets, 'default', or 'all'")
    p.add_argument("--strict-clipped", action="store_true", help="Fail ed_audit if clipped_labels > 0")
    p.add_argument("--only", action="append", default=[], help="Run only matching check/group/prefix")
    p.add_argument("--skip", action="append", default=[], help="Skip matching check/group/prefix")
    p.add_argument("--timeout", type=float, default=120.0, help="Per-check timeout in seconds (default: 120)")
    p.add_argument("--fail-fast", action="store_true", help="Stop after first failure")
    return p.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    root = args.root.resolve()
    binary = (args.bin if args.bin else (root / "build" / "bow_mac")).resolve()
    out_dir = (args.out_dir if args.out_dir else (root / "build" / "e2e")).resolve()
    json_path = (args.json if args.json else (out_dir / "e2e_report.json")).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    results: List[CheckResult] = []
    started = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())

    def record(res: CheckResult) -> bool:
        results.append(res)
        return not (args.fail_fast and res.status == "FAIL")

    plan: List[Tuple[str, str, Any]] = [
        ("shader_abi_check", "static", lambda: check_shader_abi(root, args.timeout)),
    ]
    for pkg in BLOOD_PACKAGES:
        plan.append((f"blood_test:{pkg}", "unit", lambda p=pkg: check_blood_pkg(root, p, args.timeout)))

    has_bin = binary.is_file() and os.access(binary, os.X_OK)
    for name, extra in SMOKE_CASES:
        plan.append((
            f"smoke:{name}", "smoke",
            (lambda n=name, e=extra: check_smoke(
                root, binary, out_dir, n, e,
                args.frames, args.width, args.height,
                args.shader_validation, args.timeout,
            )) if has_bin else (lambda n=name: CheckResult(
                f"smoke:{n}", "smoke", "FAIL", 0.0, f"missing binary: {binary}"
            )),
        ))

    plan.append((
        "audio:dump_wav", "media",
        (lambda: check_audio_wav(
            root, binary, out_dir, args.max_peak_dbfs, args.min_mean_dbfs, args.timeout
        )) if has_bin else (lambda: CheckResult(
            "audio:dump_wav", "media", "FAIL", 0.0, f"missing binary: {binary}"
        )),
    ))
    plan.append((
        "video:record_mp4", "media",
        (lambda: check_record_mp4(
            root, binary, out_dir, args.record_fps, args.record_seconds, args.timeout
        )) if has_bin else (lambda: CheckResult(
            "video:record_mp4", "media", "FAIL", 0.0, f"missing binary: {binary}"
        )),
    ))

    if args.with_editor:
        if args.editor_targets == "all":
            targets: Sequence[str] = EDITOR_TARGETS_ALL
        elif args.editor_targets == "default":
            targets = EDITOR_TARGETS_DEFAULT
        else:
            targets = [t.strip() for t in args.editor_targets.split(",") if t.strip()]
        for tgt in targets:
            plan.append((
                f"editor:{tgt}", "editor",
                (lambda t=tgt: check_editor_shot(
                    root, binary, out_dir, t, args.frames, args.strict_clipped, args.timeout
                )) if has_bin else (lambda t=tgt: CheckResult(
                    f"editor:{t}", "editor", "FAIL", 0.0, f"missing binary: {binary}"
                )),
            ))

    for name, group, fn in plan:
        if not should_run(name, group, args.only, args.skip):
            continue
        if not record(fn()):
            break

    print_table(results)

    n_fail = sum(1 for r in results if r.status == "FAIL")
    report = {
        "started_utc": started,
        "root": str(root),
        "binary": str(binary),
        "with_editor": bool(args.with_editor),
        "summary": {
            "pass": sum(1 for r in results if r.status == "PASS"),
            "fail": n_fail,
            "skip": sum(1 for r in results if r.status == "SKIP"),
            "total": len(results),
            "duration_s": round(sum(r.duration_s for r in results), 3),
        },
        "checks": [asdict(r) for r in results],
    }
    json_path.parent.mkdir(parents=True, exist_ok=True)
    json_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"JSON report: {json_path}")
    return 0 if n_fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
