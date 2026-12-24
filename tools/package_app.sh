#!/usr/bin/env bash
#
# package_app.sh — Build a clean, double-clickable, ad-hoc-signed Sunstring.app
#
# Uses APFS clonefile (`cp -c`) when supported so the bundle consumes ~0 MB of
# extra disk space. Never modifies or overwrites `build/bow_mac`.
#
# Path layout inside Contents/Resources/ matches host_mac.m & shaders.manifest.json:
#   - host_mac.m checks `build/shaders.manifest.json` (whose library paths are
#     `build/*.metallib`), `build/hud_atlas.bin`, `build/creatures.bcr`, and
#     `assets/...` relative to CWD.
#   - Contents/MacOS/Sunstring is the direct Mach-O binary (cloned from
#     build/bow_mac); host_mac.m chdirs to Contents/Resources when needed.
#   - Runtime build artifacts live solely in `Contents/Resources/build/`.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

OUT_APP="$ROOT/build/Sunstring.app"
ICON_SRC=""
VERSION="1.0.0"
DRY_RUN=0

usage() {
    cat <<USAGE
usage: $0 [--out PATH] [--icon PNG] [--version X.Y.Z] [--dry-run]

Packages build/bow_mac, build/*.metallib, shaders.manifest.json, creatures.bcr,
hud_atlas.bin (if present), and assets/ into an ad-hoc-signed macOS .app bundle.
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --out)     OUT_APP="${2:-}"; [[ -n "$OUT_APP" ]] || { echo "error: --out needs a path" >&2; exit 2; }; shift 2 ;;
        --icon)    ICON_SRC="${2:-}"; [[ -n "$ICON_SRC" ]] || { echo "error: --icon needs a path" >&2; exit 2; }; shift 2 ;;
        --version) VERSION="${2:-}"; [[ -n "$VERSION" ]] || { echo "error: --version needs a value" >&2; exit 2; }; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# Resolve default icon source (prefer orrery close-up, then eclipse finale).
if [[ -z "$ICON_SRC" ]]; then
    for cand in \
        "$ROOT/../renders/bow_v8_overlook.png" \
        "$ROOT/../renders/bow_v6_eclipse_finale.png" \
        "$ROOT/renders/bow_v8_overlook.png" \
        "$ROOT/renders/bow_v6_eclipse_finale.png"; do
        if [[ -f "$cand" ]]; then
            ICON_SRC="$cand"
            break
        fi
    done
fi

# Validate required build outputs without touching build/bow_mac.
REQ_FILES=(
    "build/bow_mac"
    "build/bow.metallib"
    "build/vfx.metallib"
    "build/horde.metallib"
    "build/pbr.metallib"
    "build/game.metallib"
    "build/editor.metallib"
    "build/shaders.manifest.json"
)
for f in "${REQ_FILES[@]}"; do
    if [[ ! -f "$ROOT/$f" ]]; then
        echo "error: missing required build artifact: $f (run tools/build-mac.sh first)" >&2
        exit 1
    fi
done
if [[ ! -d "$ROOT/assets" ]]; then
    echo "error: missing assets/ directory" >&2
    exit 1
fi

CREATURES_SRC=""
if [[ -f "$ROOT/build/creatures.bcr" ]]; then
    CREATURES_SRC="$ROOT/build/creatures.bcr"
elif [[ -f "$ROOT/assets/creatures.bcr" ]]; then
    CREATURES_SRC="$ROOT/assets/creatures.bcr"
fi

clone_file() {
    local src="$1" dst="$2"
    if (( DRY_RUN )); then
        echo "[dry-run] cp -c \"$src\" \"$dst\""
        return 0
    fi
    cp -c "$src" "$dst" 2>/dev/null || cp -p "$src" "$dst"
}

clone_dir() {
    local src="$1" dst="$2"
    if (( DRY_RUN )); then
        echo "[dry-run] cp -cR \"$src\" \"$dst\""
        return 0
    fi
    cp -cR "$src" "$dst" 2>/dev/null || cp -pR "$src" "$dst"
}

STAGE="${OUT_APP}.new"
MACOS_DIR="$STAGE/Contents/MacOS"
RES_DIR="$STAGE/Contents/Resources"
RES_BUILD="$RES_DIR/build"
TMP_ICON=""

cleanup() {
    if [[ -n "$TMP_ICON" && -d "$TMP_ICON" ]]; then
        rm -rf "$TMP_ICON"
    fi
    if (( ! DRY_RUN )) && [[ -d "$STAGE" ]]; then
        rm -rf "$STAGE"
    fi
}
trap cleanup EXIT

echo "==> Packaging $OUT_APP (version $VERSION)"
if [[ -n "$ICON_SRC" ]]; then
    echo "    icon source: $ICON_SRC"
else
    echo "    icon source: (none found; skipping AppIcon.icns)"
fi

if (( ! DRY_RUN )); then
    rm -rf "$STAGE"
    mkdir -p "$MACOS_DIR" "$RES_BUILD"
else
    echo "[dry-run] mkdir -p \"$MACOS_DIR\" \"$RES_BUILD\""
fi

# 1. Direct Mach-O executable (host_mac.m chdirs to Contents/Resources when launched from Finder).
clone_file "$ROOT/build/bow_mac" "$MACOS_DIR/Sunstring"
if (( ! DRY_RUN )); then
    chmod +x "$MACOS_DIR/Sunstring"
fi

# 2. Metallibs, manifest, creatures.bcr, hud_atlas.bin (Resources/build/ only — no duplicates).
shopt -s nullglob
for ml in "$ROOT"/build/*.metallib; do
    base="$(basename "$ml")"
    clone_file "$ml" "$RES_BUILD/$base"
done
shopt -u nullglob

clone_file "$ROOT/build/shaders.manifest.json" "$RES_BUILD/shaders.manifest.json"

if [[ -n "$CREATURES_SRC" ]]; then
    clone_file "$CREATURES_SRC" "$RES_BUILD/creatures.bcr"
fi

if [[ -f "$ROOT/build/hud_atlas.bin" ]]; then
    clone_file "$ROOT/build/hud_atlas.bin" "$RES_BUILD/hud_atlas.bin"
fi

# 2b. Assets (excluding *.blend source files to save ~36+ MiB).
clone_dir "$ROOT/assets" "$RES_DIR/assets"
if (( ! DRY_RUN )); then
    find "$RES_DIR/assets" -type f -name '*.blend' -delete
else
    echo "[dry-run] find \"$RES_DIR/assets\" -type f -name '*.blend' -delete"
fi

# 2c. Shaders, ABI headers, and runtime editor helper scripts (Shader Editor, hot-reload, GLB I/O).
if [[ -d "$ROOT/shaders" ]]; then
    clone_dir "$ROOT/shaders" "$RES_DIR/shaders"
fi
if (( ! DRY_RUN )); then
    mkdir -p "$RES_DIR/bow_mac/mac" "$RES_DIR/tools"
else
    echo "[dry-run] mkdir -p \"$RES_DIR/bow_mac/mac\" \"$RES_DIR/tools\""
fi
shopt -s nullglob
for hdr in "$ROOT"/bow_mac/mac/*.h; do
    clone_file "$hdr" "$RES_DIR/bow_mac/mac/$(basename "$hdr")"
done
shopt -u nullglob
for py in shader_build.py import_glb.py export_glb.py; do
    if [[ -f "$ROOT/tools/$py" ]]; then
        clone_file "$ROOT/tools/$py" "$RES_DIR/tools/$py"
    fi
done

# 3. Generate AppIcon.icns by center-cropping the render with sips + iconutil.
HAS_ICON=0
if [[ -n "$ICON_SRC" && -f "$ICON_SRC" ]]; then
    if (( DRY_RUN )); then
        echo "[dry-run] sips center-crop + iconutil -> $RES_DIR/AppIcon.icns"
        HAS_ICON=1
    elif command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
        TMP_ICON="$(mktemp -d "${TMPDIR:-/tmp}/sunstring_icon.XXXXXX")"
        ICONSET="$TMP_ICON/AppIcon.iconset"
        mkdir -p "$ICONSET"
        PW="$(sips -g pixelWidth "$ICON_SRC" | awk '/pixelWidth:/ {print $2}')"
        PH="$(sips -g pixelHeight "$ICON_SRC" | awk '/pixelHeight:/ {print $2}')"
        SIDE="$PW"
        if [[ "$PH" -lt "$PW" ]]; then SIDE="$PH"; fi
        SQ="$TMP_ICON/square.png"
        sips -s format png -c "$SIDE" "$SIDE" "$ICON_SRC" --out "$SQ" >/dev/null
        for sz in 16 32 128 256 512; do
            sz2=$(( sz * 2 ))
            sips -z "$sz" "$sz" "$SQ" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
            sips -z "$sz2" "$sz2" "$SQ" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
        done
        iconutil -c icns "$ICONSET" -o "$RES_DIR/AppIcon.icns"
        HAS_ICON=1
    else
        echo "warn: sips/iconutil unavailable; skipping AppIcon.icns" >&2
    fi
fi

# 4. Info.plist.
ICON_PLIST=""
if (( HAS_ICON )); then
    ICON_PLIST=$'    <key>CFBundleIconFile</key>\n    <string>AppIcon</string>\n'
fi

if (( ! DRY_RUN )); then
    cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Sunstring</string>
    <key>CFBundleName</key>
    <string>Sunstring</string>
    <key>CFBundleDisplayName</key>
    <string>Sunstring</string>
    <key>CFBundleIdentifier</key>
    <string>ly.anoma.sunstring</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
${ICON_PLIST}    <key>LSApplicationCategoryType</key>
    <string>public.app-category.action-games</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <false/>
</dict>
</plist>
PLIST
    if command -v plutil >/dev/null 2>&1; then
        plutil -lint "$STAGE/Contents/Info.plist" >/dev/null
    fi
else
    echo "[dry-run] write $STAGE/Contents/Info.plist"
fi

# 5. Ad-hoc code sign (inner binary first, then bundle) and atomic swap.
if (( ! DRY_RUN )); then
    if command -v codesign >/dev/null 2>&1; then
        codesign --force --sign - "$MACOS_DIR/Sunstring"
        codesign --force --sign - "$STAGE"
        codesign --verify --deep --strict "$STAGE"
    else
        echo "warn: codesign unavailable; bundle left unsigned" >&2
    fi
    rm -rf "$OUT_APP"
    mv -f "$STAGE" "$OUT_APP"
    echo "==> Ready: $OUT_APP"
else
    echo "[dry-run] codesign --force --sign - \"$MACOS_DIR/Sunstring\" && codesign --force --sign - \"$STAGE\""
    echo "[dry-run] mv -f \"$STAGE\" \"$OUT_APP\""
fi