#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"

RUN=0
BENCH=0
SHOT=""
EXTRA_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --run)   RUN=1; shift ;;
        --bench) BENCH=1; shift ;;
        --shot)  SHOT="${2:-}"; [[ -n "$SHOT" ]] || { echo "error: --shot needs a path" >&2; exit 2; }; shift 2 ;;
        --)      shift; EXTRA_ARGS+=("$@"); break ;;
        -h|--help) echo "usage: $0 [--run] [--shot PATH] [--bench] [-- <bow_mac args...>]"; exit 0 ;;
        *) echo "error: unknown arg $1" >&2; exit 2 ;;
    esac
done

mkdir -p build
cleanup() {
    rm -f build/bow_mac.new build/creatures.bcr.new
}
trap cleanup EXIT

if ! xcrun -sdk macosx --find metal >/dev/null 2>&1; then
    if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

if ! xcrun -sdk macosx --find metal >/dev/null 2>&1 || ! xcrun -sdk macosx --find metallib >/dev/null 2>&1; then
    echo "error: xcrun metal/metallib unavailable (required for ShaderForge)" >&2
    exit 1
fi

PIDS=()
NAMES=()

echo "==> ShaderForge (ABI check + MSL 3.2) -> build/{bow,vfx,horde,pbr,game,editor}.metallib + shaders.manifest.json"
(
    set -euo pipefail
    python3 tools/shader_abi_check.py
    python3 tools/shader_build.py --out build --skip-abi-check
    for req in build/bow.metallib build/vfx.metallib build/horde.metallib build/pbr.metallib build/game.metallib build/editor.metallib build/shaders.manifest.json; do
        if [[ ! -f "$req" ]]; then
            echo "error: ShaderForge did not produce $req" >&2
            exit 1
        fi
    done
) &
PIDS+=("$!"); NAMES+=("ShaderForge")

echo "==> blood build bow_mac --release"
(
    set -euo pipefail
    blood build bow_mac --release -o build/bow_mac.new
) &
PIDS+=("$!"); NAMES+=("bow_mac")

FAIL=0
for idx in "${!PIDS[@]}"; do
    if ! wait "${PIDS[$idx]}"; then
        echo "error: failed building ${NAMES[$idx]}" >&2
        FAIL=1
    fi
done
if (( FAIL )); then
    exit 1
fi

mv -f build/bow_mac.new build/bow_mac

if [[ -d assets/creatures ]] && { compgen -G "assets/creatures/*.cjson" >/dev/null || compgen -G "assets/creatures/*/*.cjson" >/dev/null; } && [[ -f tools/pack_creatures.py ]]; then
    echo "==> pack_creatures.py -> build/creatures.bcr"
    PACK_ARGS=(--in assets/creatures)
    if [[ -d assets/creatures_extra ]]; then
        PACK_ARGS+=(--in assets/creatures_extra)
    fi
    python3 tools/pack_creatures.py "${PACK_ARGS[@]}" --out build/creatures.bcr.new
    mv -f build/creatures.bcr.new build/creatures.bcr
elif [[ -f assets/creatures.bcr ]]; then
    echo "==> copy assets/creatures.bcr -> build/creatures.bcr"
    cp -f assets/creatures.bcr build/creatures.bcr.new
    mv -f build/creatures.bcr.new build/creatures.bcr
fi

echo "==> built build/{bow,vfx,horde,pbr,game,editor}.metallib, build/shaders.manifest.json, and build/bow_mac"

if (( RUN || BENCH )) || [[ -n "$SHOT" ]] || (( ${#EXTRA_ARGS[@]} > 0 )); then
    ARGS=()
    if [[ -n "$SHOT" ]]; then ARGS+=(--shot "$SHOT"); fi
    if (( BENCH )); then ARGS+=(--bench); fi
    if (( ${#EXTRA_ARGS[@]} > 0 )); then ARGS+=("${EXTRA_ARGS[@]}"); fi
    exec ./build/bow_mac "${ARGS[@]}"
fi