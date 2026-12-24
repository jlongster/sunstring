#!/usr/bin/env python3
"""
make_trailer.py — Orchestrator for the SUNSTRING 1080p60 real-footage trailer.

1. Reads bow/assets/trailer/sunstring_trailer.json and validates shot continuity.
2. Captures each shot with ./build/bow_mac --record <clip.mp4> --script <script.json>
   (supports --only, --resume, --dry-run, --draft, --include-editor, --skip-render).
3. Overlays subtle serif story cards (Georgia/Palatino with clean fallback),
   applies Shot 16's 0.8 s hard smash-cut to black, Shot 17's 0.15 s Dawn flash,
   and a 0.25 s crossfade into the 5 s SUNSTRING outro card.
4. Mixes REAL synced bow_mac procedural audio (~0.85) with trailer_score.py's
   beat-synced escalating 48 kHz stereo stem (~0.75) using a dynamic-preserving
   limiter (alimiter=limit=0.82:level=false — NO loudnorm squashing!).
5. Encodes Slack-friendly H.264 MP4 (-crf 20 -maxrate 8M -bufsize 16M -pix_fmt yuv420p
   -movflags +faststart), writes a 6x4 (24-frame) contact sheet PNG, prints the
   per-10-second RMS escalation curve + volumedetect + ffprobe summary, and removes
   raw intermediate clips unless --keep-clips (or --only) is passed.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import shlex
import shutil
import struct
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
BOW_DIR = SCRIPT_DIR.parent
DEFAULT_MANIFEST = BOW_DIR / "assets" / "trailer" / "sunstring_trailer.json"
SCORE_SCRIPT = SCRIPT_DIR / "trailer_score.py"

FONT_CANDIDATES = [
    "/System/Library/Fonts/Supplemental/Georgia.ttf",
    "/System/Library/Fonts/Palatino.ttc",
    "/System/Library/Fonts/Supplemental/Baskerville.ttc",
    "/System/Library/Fonts/Supplemental/Times New Roman.ttf",
    "/Library/Fonts/Georgia.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
    "/usr/share/fonts/TTF/DejaVuSerif.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf",
    "/usr/share/fonts/liberation/LiberationSerif-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSerif-Regular.ttf",
]


def fmt_cmd(cmd: list[str]) -> str:
    return " ".join(shlex.quote(str(c)) for c in cmd)


def run_cmd(cmd: list[str], dry_run: bool, cwd: Path | None = None, capture: bool = False) -> subprocess.CompletedProcess | None:
    print(f"  $ {fmt_cmd(cmd)}")
    if dry_run:
        return None
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd else None,
        check=True,
        capture_output=capture,
        text=True if capture else False,
    )


def find_serif_font() -> str | None:
    for p in FONT_CANDIDATES:
        if Path(p).is_file():
            return p
    return None


def ffmpeg_has_filter(name: str) -> bool:
    if not shutil.which("ffmpeg"):
        return False
    try:
        p = subprocess.run(
            ["ffmpeg", "-hide_banner", "-filters"],
            capture_output=True,
            text=True,
            check=False,
        )
        return bool(re.search(rf"\s{re.escape(name)}\s", p.stdout))
    except OSError:
        return False


def escape_drawtext(text: str) -> str:
    return (
        text.replace("\\", "\\\\")
        .replace(":", "\\:")
        .replace("'", "\\'")
        .replace("%", "\\%")
    )


def escape_fontfile(path: str) -> str:
    return path.replace("\\", "\\\\").replace(":", "\\:")


def font_spec(font_path: str | None) -> str:
    if font_path:
        return f"fontfile='{escape_fontfile(font_path)}'"
    return "font='serif'"


def build_card_filter(card: dict, font_path: str | None, scale_y: float) -> str:
    txt = escape_drawtext(card["text"])
    st = float(card.get("start", 0.5))
    en = float(card.get("end", 3.5))
    fi = max(0.05, float(card.get("fade_in", 0.5)))
    fo = max(0.05, float(card.get("fade_out", 0.5)))
    size = max(16, int(round(float(card.get("size", 44)) * scale_y)))
    color = card.get("color", "0xF6ECD9")
    pos = card.get("position", "lower_third")
    y_expr = "(h-text_h)/2" if pos == "center" else "h*0.80-text_h/2"
    alpha = (
        f"if(lt(t,{st:.3f}),0,"
        f"if(lt(t,{st + fi:.3f}),(t-{st:.3f})/{fi:.3f},"
        f"if(lt(t,{en - fo:.3f}),1,"
        f"if(lt(t,{en:.3f}),({en:.3f}-t)/{fo:.3f},0))))"
    )
    sh_y = max(1, int(round(3 * scale_y)))
    return (
        f"drawtext={font_spec(font_path)}:text='{txt}':fontsize={size}:"
        f"fontcolor={color}:alpha='{alpha}':"
        f"x=(w-text_w)/2:y={y_expr}:"
        f"shadowcolor=black@0.75:shadowx=0:shadowy={sh_y}"
    )


CORETEXT_C = r"""
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreText/CoreText.h>
#include <ImageIO/ImageIO.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static unsigned int parse_hex(const char *s) {
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    else if (s[0] == '#') s += 1;
    return (unsigned int)strtoul(s, NULL, 16);
}

static CTFontRef make_font(const char *font_path, CGFloat size) {
    if (font_path && font_path[0] && strcmp(font_path, "-") != 0) {
        CGDataProviderRef dp = CGDataProviderCreateWithFilename(font_path);
        if (dp) {
            CGFontRef cgf = CGFontCreateWithDataProvider(dp);
            CGDataProviderRelease(dp);
            if (cgf) {
                CTFontRef f = CTFontCreateWithGraphicsFont(cgf, size, NULL, NULL);
                CGFontRelease(cgf);
                if (f) return f;
            }
        }
    }
    return CTFontCreateWithName(CFSTR("Georgia"), size, NULL);
}

int main(int argc, char **argv) {
    if (argc < 11 || ((argc - 5) % 6) != 0) {
        fprintf(stderr, "usage: ct_text out.png w h font_path (text size hex y_frac sh_y sh_a)...\n");
        return 2;
    }
    const char *out_path = argv[1];
    int w = atoi(argv[2]);
    int h = atoi(argv[3]);
    const char *font_path = argv[4];
    if (w <= 0 || h <= 0) return 2;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        NULL, (size_t)w, (size_t)h, 8, (size_t)w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
    );
    if (!ctx) { CGColorSpaceRelease(cs); return 3; }
    CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, true);
    CGContextSetShouldSmoothFonts(ctx, false);

    for (int i = 5; i + 5 < argc; i += 6) {
        const char *text = argv[i];
        CGFloat size = (CGFloat)atof(argv[i + 1]);
        unsigned int rgb = parse_hex(argv[i + 2]);
        CGFloat y_frac = (CGFloat)atof(argv[i + 3]);
        CGFloat sh_y = (CGFloat)atof(argv[i + 4]);
        CGFloat sh_a = (CGFloat)atof(argv[i + 5]);

        CGFloat r = ((rgb >> 16) & 0xFF) / 255.0;
        CGFloat g = ((rgb >> 8) & 0xFF) / 255.0;
        CGFloat b = (rgb & 0xFF) / 255.0;
        CGFloat comps[4] = { r, g, b, 1.0 };
        CGColorRef fg = CGColorCreate(cs, comps);
        CTFontRef font = make_font(font_path, size);
        CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, text, kCFStringEncodingUTF8);
        if (!str) str = CFSTR("");

        CFStringRef keys[2] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
        CFTypeRef vals[2] = { font, fg };
        CFDictionaryRef attrs = CFDictionaryCreate(
            kCFAllocatorDefault, (const void **)keys, (const void **)vals, 2,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
        CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
        CTLineRef line = CTLineCreateWithAttributedString(astr);

        CGFloat ascent = 0, descent = 0, leading = 0;
        double tw = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        CGFloat x = ((CGFloat)w - (CGFloat)tw) * 0.5;
        CGFloat cy = (CGFloat)h * (1.0 - y_frac);
        CGFloat y = cy - (ascent - descent) * 0.5;

        if (sh_a > 0.0 && y_frac >= 0.72) {
            /* Subtle soft elliptical dark scrim behind lower-third story cards for bright VFX frames. */
            CGContextSaveGState(ctx);
            CGFloat rx = (CGFloat)tw * 0.68 + size * 1.8;
            CGFloat ry = size * 1.45;
            CGContextTranslateCTM(ctx, (CGFloat)w * 0.5, cy);
            CGContextScaleCTM(ctx, rx, ry);
            CGFloat gcols[8] = { 0.0, 0.0, 0.0, 0.48,  0.0, 0.0, 0.0, 0.0 };
            CGFloat glocs[2] = { 0.0, 1.0 };
            CGGradientRef grad = CGGradientCreateWithColorComponents(cs, gcols, glocs, 2);
            if (grad) {
                CGContextDrawRadialGradient(ctx, grad, CGPointMake(0, 0), 0.0, CGPointMake(0, 0), 1.0, 0);
                CGGradientRelease(grad);
            }
            CGContextRestoreGState(ctx);
        }
        CGContextSaveGState(ctx);
        if (sh_a > 0.0) {
            /* Pass 1: wide soft ambient halo. */
            CGFloat hc[4] = { 0.0, 0.0, 0.0, sh_a * 0.85 };
            CGColorRef hcol = CGColorCreate(cs, hc);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, 0.0), size * 0.32, hcol);
            CGColorRelease(hcol);
            CGContextSetTextPosition(ctx, x, y);
            CTLineDraw(line, ctx);
            /* Pass 2: crisp tight downward drop shadow. */
            CGFloat sc[4] = { 0.0, 0.0, 0.0, sh_a > 0.92 ? 1.0 : sh_a + 0.08 };
            CGColorRef shc = CGColorCreate(cs, sc);
            CGFloat blur = sh_y > 0.0 ? sh_y * 2.0 : 4.0;
            CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, -sh_y), blur, shc);
            CGColorRelease(shc);
        }
        CGContextSetTextPosition(ctx, x, y);
        CTLineDraw(line, ctx);
        CGContextRestoreGState(ctx);

        CFRelease(line);
        CFRelease(astr);
        CFRelease(attrs);
        CFRelease(str);
        CFRelease(font);
        CGColorRelease(fg);
    }

    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, (const UInt8 *)out_path, (CFIndex)strlen(out_path), false
    );
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    int rc = 4;
    if (dst && img) {
        CGImageDestinationAddImage(dst, img, NULL);
        if (CGImageDestinationFinalize(dst)) rc = 0;
    }
    if (dst) CFRelease(dst);
    if (url) CFRelease(url);
    if (img) CGImageRelease(img);
    CGContextRelease(ctx);
    CGColorSpaceRelease(cs);
    return rc;
}
"""


def can_use_coretext() -> bool:
    return sys.platform == "darwin" and shutil.which("clang") is not None


def ensure_coretext_bin(work_dir: Path, dry_run: bool) -> Path:
    bin_path = work_dir / "ct_text"
    if dry_run or bin_path.is_file():
        return bin_path
    src_path = work_dir / "ct_text.c"
    src_path.write_text(CORETEXT_C, encoding="utf-8")
    run_cmd(
        [
            "clang", "-O2", str(src_path), "-o", str(bin_path),
            "-framework", "CoreFoundation",
            "-framework", "CoreGraphics",
            "-framework", "CoreText",
            "-framework", "ImageIO",
        ],
        dry_run=False,
    )
    return bin_path


def render_coretext_png(
    ct_bin: Path,
    out_png: Path,
    width: int,
    height: int,
    font_path: str | None,
    lines: list[tuple[str, float, str, float, float, float]],
    dry_run: bool,
) -> None:
    cmd = [str(ct_bin), str(out_png), str(width), str(height), font_path or "-"]
    for text, size, color, y_frac, sh_y, sh_a in lines:
        cmd.extend([str(text), f"{size:.2f}", str(color), f"{y_frac:.4f}", f"{sh_y:.2f}", f"{sh_a:.2f}"])
    run_cmd(cmd, dry_run)


def parse_only(spec: str | None, max_idx: int) -> set[int] | None:
    if not spec:
        return None
    out: set[int] = set()
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a_s, b_s = part.split("-", 1)
            a, b = int(a_s), int(b_s)
            for i in range(min(a, b), max(a, b) + 1):
                out.add(i)
        else:
            out.add(int(part))
    bad = [i for i in out if i < 1 or i > max_idx]
    if bad:
        raise ValueError(f"--only index out of range (1..{max_idx}): {bad}")
    return out


def validate_manifest(m: dict) -> None:
    shots = m.get("shots", [])
    if not shots:
        raise ValueError("Manifest contains no shots.")
    cur = 0.0
    for i, s in enumerate(shots, start=1):
        if int(s["index"]) != i:
            raise ValueError(f"Shot index mismatch at position {i}: got {s['index']}")
        st = float(s["start"])
        dur = float(s["duration"])
        if abs(st - cur) > 1e-4:
            raise ValueError(f"Shot {i} ({s['id']}) start {st} != expected {cur}")
        if dur <= 0:
            raise ValueError(f"Shot {i} has non-positive duration {dur}")
        sb = float(s.get("smash_black_s", 0.0))
        if sb < 0 or sb >= dur:
            raise ValueError(f"Shot {i} invalid smash_black_s={sb} for duration={dur}")
        cur += dur
    outro = m.get("outro", {})
    if outro:
        if abs(float(outro["start"]) - cur) > 1e-4:
            raise ValueError(f"Outro start {outro['start']} != expected {cur}")
        cur += float(outro["duration"])
    total = float(m.get("total_duration", cur))
    if abs(cur - total) > 1e-4:
        raise ValueError(f"Total duration {cur} != manifest total_duration {total}")
    limiter = float(m.get("defaults", {}).get("limiter_limit", 0.82))
    max_limiter = 10.0 ** (-1.0 / 20.0)  # -1.0 dBFS ceiling
    if not math.isfinite(limiter) or limiter <= 0.0 or limiter > max_limiter:
        raise ValueError(f"defaults.limiter_limit={limiter} must be in (0, {max_limiter:.5f}] (<= -1.0 dBFS)")
    for es in m.get("optional_editor_shots", []):
        eid = str(es.get("id", ""))
        preset = str(es.get("preset", ""))
        edur = float(es.get("duration", 0.0))
        if not eid or not preset:
            raise ValueError(f"Editor shot missing id or preset: {es!r}")
        if not math.isfinite(edur) or edur <= 0.0:
            raise ValueError(f"Editor shot {eid} has invalid duration {edur}")
        card = es.get("card")
        if card is not None:
            cst, cen = float(card.get("start", 0.0)), float(card.get("end", edur))
            if not (0.0 <= cst < cen <= edur + 1e-4):
                raise ValueError(f"Editor shot {eid} card [{cst}, {cen}] out of range [0, {edur}]")


def has_audio_stream(path: Path) -> bool:
    if not path.is_file() or not shutil.which("ffprobe"):
        return False
    p = subprocess.run(
        [
            "ffprobe", "-v", "error", "-select_streams", "a",
            "-show_entries", "stream=codec_type", "-of", "csv=p=0", str(path),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    return "audio" in p.stdout


def valid_media(path: Path) -> bool:
    return path.is_file() and path.stat().st_size > 1024


def build_bow_cmd(
    bow_bin: str,
    shot: dict,
    clip_path: Path,
    script_path: Path,
    width: int,
    height: int,
    fps: int,
    seed: int,
) -> tuple[list[str], float, int]:
    dur = float(shot["duration"])
    smash_black = float(shot.get("smash_black_s", 0.0))
    rec_dur = dur - smash_black
    frames = max(1, int(round(rec_dur * fps)))

    cmd = [
        bow_bin,
        "--record", str(clip_path),
        "--script", str(script_path),
        "--width", str(width),
        "--height", str(height),
        "--record-fps", str(fps),
        "--frames", str(frames),
        "--sandbox",
        "--no-title",
        "--no-hot-reload",
        "--seed", str(seed),
        "--mood", str(int(shot.get("mood", 0))),
    ]
    horde = int(shot.get("horde", 0))
    allies = int(shot.get("allies", 0))
    if horde <= 0:
        cmd.append("--no-horde")
    else:
        cmd.extend(["--horde", str(horde)])
    if allies > 0:
        cmd.extend(["--allies", str(allies)])
    if shot.get("hide_bow"):
        cmd.append("--hide-bow")
    if shot.get("hide_hud"):
        cmd.append("--hide-hud")
    inten = shot.get("intensity")
    if isinstance(inten, list) and inten:
        cmd.extend(["--trailer-intensity", f"{float(inten[0]):.2f}"])
    for fl in shot.get("cli_flags", []):
        cmd.append(str(fl))
    return cmd, rec_dur, frames


def prep_shot_clip(
    shot: dict,
    raw_clip: Path,
    prep_clip: Path,
    width: int,
    height: int,
    fps: int,
    font_path: str | None,
    can_drawtext: bool,
    dry_run: bool,
    ct_bin: Path | None = None,
) -> None:
    dur = float(shot["duration"])
    smash_black = float(shot.get("smash_black_s", 0.0))
    rec_dur = dur - smash_black
    scale_y = height / 1080.0

    vfilters = [
        f"scale={width}:{height}:flags=lanczos",
        f"fps={fps}",
        "format=yuv420p",
    ]
    tin = shot.get("transition_in", "cut")
    ts = float(shot.get("transition_s", 0.25))
    if tin == "fade_black":
        vfilters.append(f"fade=t=in:st=0:d={ts:.3f}:color=black")
    elif tin == "dawn_flash":
        vfilters.append(f"fade=t=in:st=0:d={ts:.3f}:color=0xFFF2D6")

    card = shot.get("card")
    use_ct_card = bool(card and (not can_drawtext) and ct_bin is not None)
    if card and can_drawtext:
        vfilters.append(build_card_filter(card, font_path, scale_y))

    sidecar_wav = raw_clip.with_suffix(".wav")
    use_sidecar = (not dry_run) and (not has_audio_stream(raw_clip)) and sidecar_wav.is_file()
    use_embedded = (shot.get("kind") != "editor_shot") if dry_run else has_audio_stream(raw_clip)

    inputs = ["-i", str(raw_clip)]
    next_in = 1
    if use_embedded:
        a_src = "[0:a]"
    elif use_sidecar:
        inputs.extend(["-i", str(sidecar_wav)])
        a_src = "[1:a]"
        next_in = 2
    else:
        inputs.extend(["-f", "lavfi", "-t", f"{rec_dur:.4f}", "-i", "anullsrc=r=48000:cl=stereo"])
        a_src = "[1:a]"
        next_in = 2

    vf_chain = ",".join(vfilters)
    v_target = "[v0]" if smash_black > 0.0 else "[vout]"
    if use_ct_card and card is not None and ct_bin is not None:
        st = float(card.get("start", 0.5))
        en = float(card.get("end", 3.5))
        fi = max(0.05, float(card.get("fade_in", 0.5)))
        fo = max(0.05, float(card.get("fade_out", 0.5)))
        size = max(16.0, float(card.get("size", 44)) * scale_y)
        color = str(card.get("color", "0xF6ECD9"))
        y_frac = 0.50 if card.get("position", "lower_third") == "center" else 0.80
        sh_y = max(1.0, 3.0 * scale_y)
        card_png = prep_clip.with_suffix(".card.png")
        render_coretext_png(ct_bin, card_png, width, height, font_path, [(str(card["text"]), size, color, y_frac, sh_y, 0.82)], dry_run)
        inputs.extend(["-loop", "1", "-framerate", str(fps), "-t", f"{rec_dur:.4f}", "-i", str(card_png)])
        card_idx = next_in
        fo_st = max(st, en - fo)
        v_part = (
            f"[0:v]trim=0:{rec_dur:.4f},setpts=PTS-STARTPTS,{vf_chain}[vbase];"
            f"[{card_idx}:v]format=rgba,fade=t=in:st={st:.3f}:d={fi:.3f}:alpha=1,"
            f"fade=t=out:st={fo_st:.3f}:d={fo:.3f}:alpha=1[vcard];"
            f"[vbase][vcard]overlay=0:0:shortest=1:enable='between(t,{st:.3f},{en:.3f})',format=yuv420p{v_target};"
        )
    else:
        v_part = f"[0:v]trim=0:{rec_dur:.4f},setpts=PTS-STARTPTS,{vf_chain}{v_target};"

    if smash_black > 0.0:
        # Hard smash-cut to quiet black/eclipse breath with 20 ms audio micro-fade.
        fade_st = max(0.0, rec_dur - 0.02)
        fc = (
            f"{v_part}"
            f"color=c=0x050406:s={width}x{height}:r={fps}:d={smash_black:.4f},format=yuv420p[vb];"
            f"[v0][vb]concat=n=2:v=1:a=0[vout];"
            f"{a_src}atrim=0:{rec_dur:.4f},asetpts=PTS-STARTPTS,aresample=48000,"
            f"aformat=sample_fmts=fltp:channel_layouts=stereo,apad=whole_dur={rec_dur:.4f},"
            f"afade=t=out:st={fade_st:.4f}:d=0.02[a0];"
            f"anullsrc=r=48000:cl=stereo,atrim=0:{smash_black:.4f},aformat=sample_fmts=fltp:channel_layouts=stereo[ab];"
            f"[a0][ab]concat=n=2:v=0:a=1[aout]"
        )
    else:
        fc = (
            f"{v_part}"
            f"{a_src}atrim=0:{dur:.4f},asetpts=PTS-STARTPTS,aresample=48000,"
            f"aformat=sample_fmts=fltp:channel_layouts=stereo,apad=whole_dur={dur:.4f}[aout]"
        )

    cmd = [
        "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
        *inputs,
        "-filter_complex", fc,
        "-map", "[vout]", "-map", "[aout]",
        "-t", f"{dur:.4f}",
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "14", "-pix_fmt", "yuv420p",
        "-c:a", "pcm_s16le", "-ar", "48000",
        str(prep_clip),
    ]
    run_cmd(cmd, dry_run)


def build_outro_clip(
    outro: dict,
    out_clip: Path,
    width: int,
    height: int,
    fps: int,
    font_path: str | None,
    can_drawtext: bool,
    dry_run: bool,
    ct_bin: Path | None = None,
) -> float:
    dur = float(outro.get("duration", 5.0))
    xf = float(outro.get("crossfade_s", 0.25))
    clip_dur = dur + xf  # compensates for 0.25 s xfade overlap so final total stays exact
    bg = outro.get("bg_color", "0x0B0908")
    fi = float(outro.get("fade_in", 0.7))
    fo = float(outro.get("fade_out", 1.1))
    scale_y = height / 1080.0
    t_sz = int(round(92 * scale_y))
    e_sz = int(round(30 * scale_y))
    c_sz = int(round(24 * scale_y))
    raw_title = str(outro.get("title", "S U N S T R I N G"))
    raw_epig = str(outro.get("epigraph", "THE HELD HOUR"))
    raw_cred = str(outro.get("credit", "Built overnight in Blood + Metal 3.2 · Real-time M1 Pro footage"))

    if (not can_drawtext) and ct_bin is not None:
        main_png = out_clip.with_suffix(".main.png")
        sub_png = out_clip.with_suffix(".sub.png")
        render_coretext_png(
            ct_bin, main_png, width, height, font_path,
            [(raw_title, float(t_sz), "0xF7EBD2", 0.43, max(1.5, 4.0 * scale_y), 0.85)],
            dry_run,
        )
        render_coretext_png(
            ct_bin, sub_png, width, height, font_path,
            [
                (raw_epig, float(e_sz), "0xD8AE62", 0.54, max(1.0, 2.0 * scale_y), 0.75),
                (raw_cred, float(c_sz), "0xB8AFA2", 0.64, max(1.0, 2.0 * scale_y), 0.75),
            ],
            dry_run,
        )
        fo_st = max(0.8, clip_dur - fo)
        fc = (
            f"[0:v]format=yuv420p[bg];"
            f"[2:v]format=rgba,fade=t=in:st=0.250:d={fi:.3f}:alpha=1,fade=t=out:st={fo_st:.3f}:d={fo:.3f}:alpha=1[tm];"
            f"[3:v]format=rgba,fade=t=in:st=0.750:d={fi:.3f}:alpha=1,fade=t=out:st={fo_st:.3f}:d={fo:.3f}:alpha=1[ts];"
            f"[bg][tm]overlay=0:0:shortest=1:enable='gte(t,0.25)'[b1];"
            f"[b1][ts]overlay=0:0:shortest=1:enable='gte(t,0.75)',"
            f"fade=t=out:st={clip_dur - 0.6:.3f}:d=0.6:color=black,format=yuv420p[vout]"
        )
        cmd = [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", f"color=c={bg}:s={width}x{height}:r={fps}:d={clip_dur:.4f}",
            "-f", "lavfi", "-t", f"{clip_dur:.4f}", "-i", "anullsrc=r=48000:cl=stereo",
            "-loop", "1", "-framerate", str(fps), "-t", f"{clip_dur:.4f}", "-i", str(main_png),
            "-loop", "1", "-framerate", str(fps), "-t", f"{clip_dur:.4f}", "-i", str(sub_png),
            "-filter_complex", fc,
            "-map", "[vout]", "-map", "1:a",
            "-t", f"{clip_dur:.4f}",
            "-c:v", "libx264", "-preset", "veryfast", "-crf", "14", "-pix_fmt", "yuv420p",
            "-c:a", "pcm_s16le", "-ar", "48000",
            str(out_clip),
        ]
        run_cmd(cmd, dry_run)
        return clip_dur

    vfs = ["format=yuv420p"]
    if can_drawtext:
        fs = font_spec(font_path)
        title = escape_drawtext(raw_title)
        epig = escape_drawtext(raw_epig)
        cred = escape_drawtext(raw_cred)
        a_main = (
            f"if(lt(t,0.25),0,if(lt(t,{0.25+fi:.2f}),(t-0.25)/{fi:.2f},"
            f"if(lt(t,{clip_dur-fo:.2f}),1,if(lt(t,{clip_dur:.2f}),({clip_dur:.2f}-t)/{fo:.2f},0))))"
        )
        a_sub = (
            f"if(lt(t,0.75),0,if(lt(t,{0.75+fi:.2f}),(t-0.75)/{fi:.2f},"
            f"if(lt(t,{clip_dur-fo:.2f}),1,if(lt(t,{clip_dur:.2f}),({clip_dur:.2f}-t)/{fo:.2f},0))))"
        )
        vfs.extend([
            f"drawtext={fs}:text='{title}':fontsize={t_sz}:fontcolor=0xF7EBD2:alpha='{a_main}':"
            f"x=(w-text_w)/2:y=h*0.43-text_h/2:shadowcolor=black@0.8:shadowx=0:shadowy=4",
            f"drawtext={fs}:text='{epig}':fontsize={e_sz}:fontcolor=0xD8AE62:alpha='{a_sub}':"
            f"x=(w-text_w)/2:y=h*0.54-text_h/2:shadowcolor=black@0.7:shadowx=0:shadowy=2",
            f"drawtext={fs}:text='{cred}':fontsize={c_sz}:fontcolor=0xB8AFA2:alpha='{a_sub}':"
            f"x=(w-text_w)/2:y=h*0.64-text_h/2:shadowcolor=black@0.7:shadowx=0:shadowy=2",
        ])
    vfs.append(f"fade=t=out:st={clip_dur - 0.6:.3f}:d=0.6:color=black")

    cmd = [
        "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
        "-f", "lavfi", "-i", f"color=c={bg}:s={width}x{height}:r={fps}:d={clip_dur:.4f}",
        "-f", "lavfi", "-t", f"{clip_dur:.4f}", "-i", "anullsrc=r=48000:cl=stereo",
        "-vf", ",".join(vfs),
        "-c:v", "libx264", "-preset", "veryfast", "-crf", "14", "-pix_fmt", "yuv420p",
        "-c:a", "pcm_s16le", "-ar", "48000",
        str(out_clip),
    ]
    run_cmd(cmd, dry_run)
    return clip_dur


def print_audio_and_probe_report(mp4_path: Path) -> None:
    print("\n=== Per-10-Second RMS Escalation Curve ===")
    p = subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error",
            "-i", str(mp4_path), "-vn", "-ac", "2", "-ar", "48000", "-f", "s16le", "-",
        ],
        capture_output=True,
        check=True,
    )
    raw = p.stdout
    bytes_per_10s = 48000 * 2 * 2 * 10
    idx = 0
    while idx < len(raw):
        chunk = raw[idx : idx + bytes_per_10s]
        n_samp = len(chunk) // 2
        if n_samp == 0:
            break
        vals = struct.unpack(f"<{n_samp}h", chunk[: n_samp * 2])
        sq = sum(v * v for v in vals) / (n_samp * 32768.0 * 32768.0)
        db = 10.0 * math.log10(max(sq, 1e-12))
        t0 = idx / (48000 * 4)
        t1 = (idx + len(chunk)) / (48000 * 4)
        bar = "#" * max(0, int(round((db + 40.0) * 0.8)))
        print(f"  {t0:4.0f}-{t1:4.1f}s : {db:6.2f} dBFS  {bar}")
        idx += bytes_per_10s

    print("\n=== ffmpeg volumedetect ===")
    vd = subprocess.run(
        ["ffmpeg", "-hide_banner", "-i", str(mp4_path), "-af", "volumedetect", "-f", "null", "-"],
        capture_output=True,
        text=True,
        check=False,
    )
    for line in vd.stderr.splitlines():
        if "mean_volume" in line or "max_volume" in line:
            print(f"  {line.strip()}")

    print("\n=== ffprobe Summary ===")
    fp = subprocess.run(
        [
            "ffprobe", "-v", "error",
            "-show_entries", "format=duration,size,bit_rate:stream=codec_type,codec_name,width,height,r_frame_rate,sample_rate,channels",
            "-of", "json", str(mp4_path),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    size_mb = mp4_path.stat().st_size / (1024 * 1024)
    print(f"  file: {mp4_path} ({size_mb:.2f} MB)")
    try:
        info = json.loads(fp.stdout)
        fmt = info.get("format", {})
        print(f"  duration: {float(fmt.get('duration', 0)):.2f}s  bitrate: {int(fmt.get('bit_rate', 0)) // 1000} kbps")
        for st in info.get("streams", []):
            if st.get("codec_type") == "video":
                print(f"  video: {st.get('codec_name')} {st.get('width')}x{st.get('height')} @ {st.get('r_frame_rate')} fps")
            elif st.get("codec_type") == "audio":
                print(f"  audio: {st.get('codec_name')} {st.get('sample_rate')} Hz {st.get('channels')}ch")
    except Exception:
        print(fp.stdout.strip())


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Build the SUNSTRING 1080p60 real-footage trailer.")
    ap.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST, help="Path to sunstring_trailer.json")
    ap.add_argument("--bin", default="./build/bow_mac", help="Path to bow_mac binary (default: ./build/bow_mac)")
    ap.add_argument("--cwd", type=Path, default=BOW_DIR, help="Working directory when invoking bow_mac (default: bow/)")
    ap.add_argument("--out", type=Path, default=Path("renders/sunstring_trailer.mp4"), help="Final MP4 output path")
    ap.add_argument("--work-dir", type=Path, default=Path("renders/.trailer_work"), help="Intermediate clip directory")
    ap.add_argument("--contact-sheet", type=Path, default=Path("renders/trailer_contact_sheet.png"), help="6x4 contact sheet PNG")
    ap.add_argument("--only", default=None, help="Render only specific 1-based shot(s), e.g. 5 or 1,4,5 or 1-3")
    ap.add_argument("--resume", action="store_true", help="Skip already-rendered raw shot clips")
    ap.add_argument("--skip-render", action="store_true", help="Skip bow_mac capture and assemble existing clips")
    ap.add_argument("--dry-run", action="store_true", help="Validate manifest and print commands without executing")
    ap.add_argument("--draft", action="store_true", help="Fast preview: 1280x720 @ 30 fps, veryfast encode")
    ap.add_argument("--include-editor", action="store_true", help="Include optional 3.0 s 3D/Animation Editor flash before outro")
    ap.add_argument("--keep-clips", action="store_true", help="Keep raw intermediate clip files after encoding")
    ap.add_argument("--game-gain", type=float, default=None, help="In-game audio mix gain (default: manifest 0.85)")
    ap.add_argument("--score-gain", type=float, default=None, help="Score stem mix gain (default: manifest 0.75)")
    ap.add_argument("--score-wav", type=Path, default=None, help="Use a pre-rendered score WAV instead of running trailer_score.py")
    ap.add_argument("--no-score", action="store_true", help="Disable synthesized score stem (in-game audio only)")
    args = ap.parse_args(argv)

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    validate_manifest(manifest)
    defs = manifest.get("defaults", {})
    shots = manifest["shots"]
    outro = manifest["outro"]
    editor_shots = manifest.get("optional_editor_shots", []) if args.include_editor else []

    width = int(defs.get("draft_width", 1280) if args.draft else defs.get("width", 1920))
    height = int(defs.get("draft_height", 720) if args.draft else defs.get("height", 1080))
    fps = int(defs.get("draft_fps", 30) if args.draft else defs.get("fps", 60))
    seed = int(defs.get("seed", 20261224))
    game_gain = float(args.game_gain if args.game_gain is not None else defs.get("game_audio_gain", 0.85))
    score_gain = float(args.score_gain if args.score_gain is not None else defs.get("score_audio_gain", 0.75))
    limiter = float(defs.get("limiter_limit", 0.82))
    crf = 24 if args.draft else int(defs.get("crf", 20))
    preset = "veryfast" if args.draft else "medium"
    maxrate = "4M" if args.draft else str(defs.get("maxrate", "8M"))
    bufsize = "8M" if args.draft else str(defs.get("bufsize", "16M"))
    abitrate = str(defs.get("audio_bitrate", "256k"))

    only_set = parse_only(args.only, len(shots))
    work_dir = args.work_dir.resolve()
    out_path = args.out.resolve()
    sheet_path = args.contact_sheet.resolve()

    font_path = find_serif_font()
    can_drawtext = ffmpeg_has_filter("drawtext")
    use_coretext = (not can_drawtext) and can_use_coretext()
    extra_editor_s = sum(float(e["duration"]) for e in editor_shots)
    total_dur = float(manifest["total_duration"]) + extra_editor_s

    print(
        f"[make_trailer] {manifest['title']} — {len(shots)} shots"
        + (f" + {len(editor_shots)} editor shots" if editor_shots else "")
        + f" + outro = {total_dur:.2f}s @ {width}x{height} {fps}fps"
        + (" [DRAFT]" if args.draft else "")
        + (" [DRY-RUN]" if args.dry_run else "")
    )
    print(
        f"[make_trailer] text={'drawtext' if can_drawtext else ('coretext-png' if use_coretext else 'NO (cards skipped)')}  "
        f"font={font_path or 'fontconfig:serif (fallback)'}  "
        f"gains: game={game_gain:.2f} score={0.0 if args.no_score else score_gain:.2f} limiter={limiter:.2f}"
    )

    if not args.dry_run:
        work_dir.mkdir(parents=True, exist_ok=True)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        sheet_path.parent.mkdir(parents=True, exist_ok=True)

    # 1. Capture real bow_mac shots
    print("\n[1/5] Capturing real bow_mac footage...")
    for s in shots:
        idx = int(s["index"])
        if only_set is not None and idx not in only_set:
            continue
        sid = s["id"]
        raw_clip = work_dir / f"{sid}_raw.mp4"
        script_json = work_dir / f"{sid}_script.json"
        cmd, rec_dur, frames = build_bow_cmd(args.bin, s, raw_clip, script_json, width, height, fps, seed)
        print(f"  Shot {idx:02d}/{len(shots):02d} [{s['start']:4.1f}-{s['start']+s['duration']:4.1f}s] {sid} ({frames}f, {rec_dur:.2f}s rec)")
        if args.skip_render:
            print("    (skip-render)")
            continue
        if args.resume and valid_media(raw_clip):
            print(f"    (resume: reusing {raw_clip.name})")
            continue
        if not args.dry_run:
            script_json.write_text(json.dumps(s["keys"], indent=2) + "\n", encoding="utf-8")
        run_cmd(cmd, args.dry_run, cwd=args.cwd)

    # Optional 3D Editor & Animation Editor flash shots
    for es in (editor_shots if only_set is None else []):
        eid = es["id"]
        png = work_dir / f"{eid}.png"
        raw_clip = work_dir / f"{eid}_raw.mp4"
        edur = float(es["duration"])
        print(f"  Editor shot {eid} (preset={es['preset']}, {edur:.2f}s)")
        if not args.skip_render and not (args.resume and valid_media(raw_clip)):
            run_cmd(
                [
                    args.bin, "--editor-shot", str(es["preset"]),
                    "--shot", str(png), "--width", str(width), "--height", str(height),
                    "--no-hot-reload",
                ],
                args.dry_run,
                cwd=args.cwd,
            )
            eframes = max(1, int(round(edur * fps)))
            sw = (int(round(width * 1.08)) // 2) * 2
            sh = (int(round(height * 1.08)) // 2) * 2
            zstep = 0.055 / max(1, eframes)
            run_cmd(
                [
                    "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
                    "-loop", "1", "-i", str(png),
                    "-vf", f"scale={sw}:{sh},zoompan=z='min(zoom+{zstep:.6f},1.06)':d={eframes}:x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':s={width}x{height}:fps={fps},format=yuv420p",
                    "-frames:v", str(eframes), "-t", f"{edur:.4f}",
                    "-c:v", "libx264", "-preset", "veryfast", "-crf", "14",
                    str(raw_clip),
                ],
                args.dry_run,
            )

    if only_set is not None:
        print(f"\n[make_trailer] --only {args.only} complete; keeping clips in {work_dir} (skipping full assembly).")
        return 0

    # 2. Overlay serif story cards, normalize A/V, apply smash-black & Dawn flash
    print("\n[2/5] Preparing shots (cards, smash-black, Dawn flash)...")
    ct_bin = ensure_coretext_bin(work_dir, args.dry_run) if use_coretext else None
    prep_clips: list[Path] = []
    for s in shots:
        sid = s["id"]
        raw_clip = work_dir / f"{sid}_raw.mp4"
        prep_clip = work_dir / f"{sid}_prep.mov"
        prep_shot_clip(s, raw_clip, prep_clip, width, height, fps, font_path, can_drawtext, args.dry_run, ct_bin=ct_bin)
        prep_clips.append(prep_clip)
    for es in editor_shots:
        eid = es["id"]
        raw_clip = work_dir / f"{eid}_raw.mp4"
        prep_clip = work_dir / f"{eid}_prep.mov"
        prep_shot_clip(es, raw_clip, prep_clip, width, height, fps, font_path, can_drawtext, args.dry_run, ct_bin=ct_bin)
        prep_clips.append(prep_clip)

    outro_clip = work_dir / "outro_prep.mov"
    build_outro_clip(outro, outro_clip, width, height, fps, font_path, can_drawtext, args.dry_run, ct_bin=ct_bin)

    # 3. Concatenate body shots (hard cuts) + 0.25 s crossfade into outro
    print("\n[3/5] Concatenating body shots + outro crossfade...")
    concat_list = work_dir / "concat.txt"
    if not args.dry_run:
        concat_list.write_text(
            "".join(f"file '{p.as_posix()}'\n" for p in prep_clips),
            encoding="utf-8",
        )
    body_mov = work_dir / "body.mov"
    run_cmd(
        [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-f", "concat", "-safe", "0", "-i", str(concat_list),
            "-c", "copy", str(body_mov),
        ],
        args.dry_run,
    )

    body_dur = sum(float(s["duration"]) for s in shots) + extra_editor_s
    xf = float(outro.get("crossfade_s", 0.25))
    xf_offset = max(0.0, body_dur - xf)

    # 4. Synthesize beat-synced cinematic score stem
    print("\n[4/5] Synthesizing beat-synced 48 kHz stereo score stem...")
    score_wav = args.score_wav.resolve() if args.score_wav else (work_dir / "trailer_score.wav")
    if not args.no_score and args.score_wav is None:
        score_cmd = [
            sys.executable, str(SCORE_SCRIPT),
            "--manifest", str(args.manifest.resolve()),
            "--out", str(score_wav),
        ]
        if extra_editor_s > 0:
            score_cmd.extend(["--extra-tail", f"{extra_editor_s:.4f}"])
        run_cmd(score_cmd, args.dry_run)

    # 5. Final mix (dynamic-preserving alimiter, NO loudnorm!) + Slack-friendly H.264 encode
    print("\n[5/5] Mastering audio & encoding final MP4 + 6x4 contact sheet...")
    if args.no_score:
        fc = (
            f"[0:v][1:v]xfade=transition=fade:duration={xf:.3f}:offset={xf_offset:.4f},format=yuv420p[vout];"
            f"[0:a][1:a]acrossfade=d={xf:.3f}:c1=tri:c2=tri,"
            f"volume={game_gain:.3f},alimiter=limit={limiter:.3f}:attack=5:release=60:level=false[aout]"
        )
        mix_inputs = ["-i", str(body_mov), "-i", str(outro_clip)]
    else:
        fc = (
            f"[0:v][1:v]xfade=transition=fade:duration={xf:.3f}:offset={xf_offset:.4f},format=yuv420p[vout];"
            f"[0:a][1:a]acrossfade=d={xf:.3f}:c1=tri:c2=tri,volume={game_gain:.3f}[agame];"
            f"[2:a]aresample=48000,aformat=sample_fmts=fltp:channel_layouts=stereo,volume={score_gain:.3f}[ascore];"
            f"[agame][ascore]amix=inputs=2:duration=first:dropout_transition=0:normalize=0,"
            f"alimiter=limit={limiter:.3f}:attack=5:release=60:level=false[aout]"
        )
        mix_inputs = ["-i", str(body_mov), "-i", str(outro_clip), "-i", str(score_wav)]

    run_cmd(
        [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            *mix_inputs,
            "-filter_complex", fc,
            "-map", "[vout]", "-map", "[aout]",
            "-t", f"{total_dur:.4f}",
            "-c:v", "libx264", "-preset", preset, "-crf", str(crf),
            "-maxrate", maxrate, "-bufsize", bufsize,
            "-pix_fmt", "yuv420p", "-movflags", "+faststart",
            "-c:a", "aac", "-b:a", abitrate, "-ar", "48000",
            str(out_path),
        ],
        args.dry_run,
    )

    # 6x4 (24-frame) contact sheet PNG (evenly spaced, offset past transition flashes)
    total_frames = max(24, int(round(total_dur * fps)))
    pick_frames = [min(total_frames - 1, int(round(((k + 0.65) / 24.0) * total_dur * fps))) for k in range(24)]
    sel_expr = "+".join(f"eq(n\\,{fn})" for fn in pick_frames)
    run_cmd(
        [
            "ffmpeg", "-y", "-hide_banner", "-loglevel", "error",
            "-i", str(out_path),
            "-vf", f"select='{sel_expr}',scale=480:270,tile=6x4:padding=4:margin=4:color=0x0B0908",
            "-fps_mode", "vfr",
            "-frames:v", "1",
            str(sheet_path),
        ],
        args.dry_run,
    )

    if not args.dry_run:
        print_audio_and_probe_report(out_path)
        if not args.keep_clips and work_dir.exists():
            shutil.rmtree(work_dir)
            print(f"\n[make_trailer] Cleaned up intermediate clips: {work_dir}")
        else:
            print(f"\n[make_trailer] Kept intermediate clips in: {work_dir}")
        print(f"[make_trailer] Contact sheet: {sheet_path}")
    else:
        print(
            f"\n[make_trailer] DRY-RUN OK — would write {out_path} and {sheet_path}"
            + (f", then remove {work_dir}" if not args.keep_clips else f", keeping {work_dir}")
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
