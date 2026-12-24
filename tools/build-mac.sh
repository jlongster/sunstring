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
AIR_DIR="build/.air.$$"
cleanup() {
    rm -rf "$AIR_DIR" build/bow.metallib.new build/vfx.metallib.new build/horde.metallib.new build/bow_mac.new build/creatures.bcr.new
}
trap cleanup EXIT

if ! xcrun -sdk macosx --find metal >/dev/null 2>&1; then
    if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

MSL_COMMON=(-std=metal3.2 -O3 -Wall -Wextra -Werror -I bow_mac/mac -I shaders)
HAVE_METAL=0
PIDS=()
NAMES=()

if xcrun -sdk macosx --find metal >/dev/null 2>&1 && xcrun -sdk macosx --find metallib >/dev/null 2>&1; then
    HAVE_METAL=1
    mkdir -p "$AIR_DIR"

    echo "==> MSL 3.2 (parallel) -> build/{bow,vfx,horde}.metallib"

    (
        set -euo pipefail
        xcrun -sdk macosx metal "${MSL_COMMON[@]}" -ffast-math -c shaders/bow.metal -o "$AIR_DIR/bow.air"
        xcrun -sdk macosx metallib "$AIR_DIR/bow.air" -o build/bow.metallib.new
    ) &
    PIDS+=("$!"); NAMES+=("bow.metallib")

    (
        set -euo pipefail
        VFX_SRCS=(vfx_bake vfx_orrery vfx_post vfx_render vfx_sim vfx_splat)
        VFX_PIDS=()
        VFX_AIRS=()
        for name in "${VFX_SRCS[@]}"; do
            air="$AIR_DIR/${name}.air"
            VFX_AIRS+=("$air")
            xcrun -sdk macosx metal "${MSL_COMMON[@]}" -ffast-math -c "shaders/${name}.metal" -o "$air" &
            VFX_PIDS+=("$!")
        done
        for pid in "${VFX_PIDS[@]}"; do wait "$pid"; done
        xcrun -sdk macosx metallib "${VFX_AIRS[@]}" -o build/vfx.metallib.new
    ) &
    PIDS+=("$!"); NAMES+=("vfx.metallib")

    (
        set -euo pipefail
        xcrun -sdk macosx metal "${MSL_COMMON[@]}" -fno-fast-math -c shaders/horde_sim.metal -o "$AIR_DIR/horde_sim.air" &
        p_sim=$!
        xcrun -sdk macosx metal "${MSL_COMMON[@]}" -ffast-math -c shaders/horde_render.metal -o "$AIR_DIR/horde_render.air" &
        p_ren=$!
        xcrun -sdk macosx metal "${MSL_COMMON[@]}" -ffast-math -c shaders/impostor_bake.metal -o "$AIR_DIR/impostor_bake.air" &
        p_imp=$!
        wait "$p_sim"
        wait "$p_ren"
        wait "$p_imp"
        xcrun -sdk macosx metallib \
            "$AIR_DIR/horde_sim.air" \
            "$AIR_DIR/horde_render.air" \
            "$AIR_DIR/impostor_bake.air" \
            -o build/horde.metallib.new
    ) &
    PIDS+=("$!"); NAMES+=("horde.metallib")
else
    echo "error: xcrun metal/metallib unavailable (required for bow/vfx/horde.metallib)" >&2
    exit 1
fi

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

if (( HAVE_METAL )); then
    mv -f build/bow.metallib.new build/bow.metallib
    mv -f build/vfx.metallib.new build/vfx.metallib
    mv -f build/horde.metallib.new build/horde.metallib
fi
mv -f build/bow_mac.new build/bow_mac
rm -rf "$AIR_DIR"

if [[ -d assets/creatures ]] && compgen -G "assets/creatures/*.cjson" >/dev/null && [[ -f tools/pack_creatures.py ]]; then
    echo "==> pack_creatures.py -> build/creatures.bcr"
    python3 tools/pack_creatures.py --in assets/creatures --out build/creatures.bcr.new
    mv -f build/creatures.bcr.new build/creatures.bcr
elif [[ -f assets/creatures.bcr ]]; then
    echo "==> copy assets/creatures.bcr -> build/creatures.bcr"
    cp -f assets/creatures.bcr build/creatures.bcr.new
    mv -f build/creatures.bcr.new build/creatures.bcr
fi

echo "==> built build/{bow,vfx,horde}.metallib and build/bow_mac"

if (( RUN || BENCH )) || [[ -n "$SHOT" ]] || (( ${#EXTRA_ARGS[@]} > 0 )); then
    ARGS=()
    if [[ -n "$SHOT" ]]; then ARGS+=(--shot "$SHOT"); fi
    if (( BENCH )); then ARGS+=(--bench); fi
    if (( ${#EXTRA_ARGS[@]} > 0 )); then ARGS+=("${EXTRA_ARGS[@]}"); fi
    exec ./build/bow_mac "${ARGS[@]}"
fi
