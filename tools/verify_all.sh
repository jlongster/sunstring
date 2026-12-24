#!/usr/bin/env bash
#
# verify_all.sh — 1-command master QA runner for bow / Sunstring on macOS.
#
# Default runs:
#   1. tools/shader_abi_check.py
#   2. blood test --release {vfx_core,ecs_core,bow_core}
#   3. blood check bow_mac
#   4. tools/validate_all_assets.py
#   5. tools/test_maps_physics.py
#   6. tools/test_glb_roundtrip.py
#   7. tools/e2e_playtest.py --with-editor        (skipped with --quick)
#   8. tools/verify_editor.sh --require-shots     (--skip-shots with --quick)
#   9. codesign --verify --deep --strict Sunstring.app
#  10. Sunstring.app cwd="/" headless smoke render
#
# Compatible with macOS stock Bash 3.2+.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN=""
APP=""
QUICK=0
FAIL_FAST=0
NO_COLOR=0

usage() {
    cat <<USAGE
usage: $0 [--quick] [--fail-fast] [--root DIR] [--bin PATH] [--app PATH] [--no-color]

Options:
  --quick       Skip e2e_playtest.py and verify_editor.sh screenshot passes
  --fail-fast   Stop immediately on the first failing check
  --root DIR    bow/ repository root (default: parent of this script)
  --bin PATH    bow_mac binary (default: <root>/build/bow_mac)
  --app PATH    Sunstring.app bundle (default: <root>/build/Sunstring.app)
  --no-color    Disable ANSI color output
  -h, --help    Show this help
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --quick)     QUICK=1; shift ;;
        --fail-fast) FAIL_FAST=1; shift ;;
        --no-color)  NO_COLOR=1; shift ;;
        --root)      ROOT="${2:-}"; [[ -n "$ROOT" ]] || { echo "error: --root needs a path" >&2; exit 2; }; shift 2 ;;
        --bin)       BIN="${2:-}";  [[ -n "$BIN"  ]] || { echo "error: --bin needs a path"  >&2; exit 2; }; shift 2 ;;
        --app)       APP="${2:-}";  [[ -n "$APP"  ]] || { echo "error: --app needs a path"  >&2; exit 2; }; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "error: unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

ROOT="$(cd "$ROOT" && pwd)"
cd "$ROOT"

if [[ -z "$BIN" ]]; then
    BIN="$ROOT/build/bow_mac"
elif [[ "$BIN" != /* ]]; then
    BIN="$ROOT/$BIN"
fi

if [[ -z "$APP" ]]; then
    APP="$ROOT/build/Sunstring.app"
elif [[ "$APP" != /* ]]; then
    APP="$ROOT/$APP"
fi

export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"

if command -v xcrun >/dev/null 2>&1 && ! xcrun -sdk macosx --find metal >/dev/null 2>&1; then
    if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

if [[ "$NO_COLOR" -eq 0 && -t 1 && -z "${NO_COLOR_ENV:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_GREEN=$'\033[32m'
    C_RED=$'\033[31m'
    C_YELLOW=$'\033[33m'
    C_DIM=$'\033[2m'
else
    C_RESET=""
    C_BOLD=""
    C_GREEN=""
    C_RED=""
    C_YELLOW=""
    C_DIM=""
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bow_verify_all.XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

STEP_NAMES=()
STEP_STATUS=()
STEP_SECS=()
STEP_NOTES=()
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
T_START="$(date +%s)"

record_step() {
    local name="$1" status="$2" secs="$3" note="$4"
    STEP_NAMES+=("$name")
    STEP_STATUS+=("$status")
    STEP_SECS+=("$secs")
    STEP_NOTES+=("$note")
    case "$status" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)) ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
        SKIP) SKIP_COUNT=$((SKIP_COUNT + 1)) ;;
    esac
}

run_step() {
    local name="$1"
    shift
    local t0 t1 dt rc=0
    printf "\n%s==> %s%s\n" "$C_BOLD" "$name" "$C_RESET"
    t0="$(date +%s)"
    if "$@"; then
        rc=0
    else
        rc=$?
    fi
    t1="$(date +%s)"
    dt=$((t1 - t0))
    if [[ "$rc" -eq 0 ]]; then
        printf "%s[PASS]%s %s (%ds)\n" "$C_GREEN" "$C_RESET" "$name" "$dt"
        record_step "$name" "PASS" "$dt" "ok"
    else
        printf "%s[FAIL]%s %s (exit %d, %ds)\n" "$C_RED" "$C_RESET" "$name" "$rc" "$dt"
        record_step "$name" "FAIL" "$dt" "exit $rc"
        if [[ "$FAIL_FAST" -eq 1 ]]; then
            print_summary
            exit 1
        fi
    fi
}

skip_step() {
    local name="$1" reason="$2"
    printf "\n%s[SKIP]%s %s (%s)\n" "$C_YELLOW" "$C_RESET" "$name" "$reason"
    record_step "$name" "SKIP" "0" "$reason"
}

app_codesign_check() {
    if [[ ! -d "$APP" ]]; then
        echo "error: app bundle not found: $APP (run tools/package_app.sh first)" >&2
        return 1
    fi
    codesign --verify --deep --strict "$APP"
}

app_cwd_root_smoke() {
    local exe="$APP/Contents/MacOS/Sunstring"
    local shot="$TMP_DIR/sunstring_cwd_root.png"
    local log="$TMP_DIR/sunstring_cwd_root.log"
    if [[ ! -x "$exe" ]]; then
        echo "error: missing executable: $exe" >&2
        return 1
    fi
    rm -f "$shot" "$log"
    (
        cd /
        MTL_DEBUG_LAYER=1 "$exe" \
            --demo-title \
            --shot "$shot" \
            --frames 8 \
            --width 960 \
            --height 540 \
            --no-audio \
            --no-hot-reload
    ) >"$log" 2>&1 || {
        tail -n 25 "$log" >&2 || true
        return 1
    }
    if [[ ! -s "$shot" ]]; then
        echo "error: Sunstring.app cwd=/ smoke produced missing/empty screenshot: $shot" >&2
        tail -n 25 "$log" >&2 || true
        return 1
    fi
    if grep -Eiq 'validateFunctionArguments|MTLDebug|Metal Validation|Execution of the command buffer was aborted' "$log"; then
        echo "error: Metal validation error during Sunstring.app cwd=/ smoke:" >&2
        grep -Ei 'validateFunctionArguments|MTLDebug|Metal Validation|Execution of the command buffer was aborted' "$log" | head -n 10 >&2
        return 1
    fi
    local bytes
    bytes="$(wc -c < "$shot" | tr -d ' ')"
    echo "Sunstring.app cwd=/ smoke ok (${bytes} bytes)"
}

print_summary() {
    local total_dt i st col
    total_dt=$(( $(date +%s) - T_START ))
    printf "\n%s==================== verify_all.sh summary ====================%s\n" "$C_BOLD" "$C_RESET"
    printf "%-28s %-6s %6s  %s\n" "CHECK" "STATUS" "TIME" "NOTE"
    printf "%-28s %-6s %6s  %s\n" "----------------------------" "------" "------" "--------------------"
    for ((i = 0; i < ${#STEP_NAMES[@]}; i++)); do
        st="${STEP_STATUS[$i]}"
        case "$st" in
            PASS) col="$C_GREEN" ;;
            FAIL) col="$C_RED" ;;
            *)    col="$C_YELLOW" ;;
        esac
        printf "%-28s %s%-6s%s %5ss  %s%s%s\n" \
            "${STEP_NAMES[$i]}" "$col" "$st" "$C_RESET" \
            "${STEP_SECS[$i]}" "$C_DIM" "${STEP_NOTES[$i]}" "$C_RESET"
    done
    printf "%s---------------------------------------------------------------%s\n" "$C_BOLD" "$C_RESET"
    printf "Total: %s%d PASS%s, %s%d FAIL%s, %s%d SKIP%s  (%ds)\n" \
        "$C_GREEN" "$PASS_COUNT" "$C_RESET" \
        "$C_RED" "$FAIL_COUNT" "$C_RESET" \
        "$C_YELLOW" "$SKIP_COUNT" "$C_RESET" \
        "$total_dt"
}

printf "%sSunstring Master QA%s  root=%s  mode=%s\n" \
    "$C_BOLD" "$C_RESET" "$ROOT" "$([[ "$QUICK" -eq 1 ]] && echo quick || echo full)"

run_step "shader_abi_check"      python3 tools/shader_abi_check.py
run_step "blood_test:vfx_core"   blood test --release vfx_core
run_step "blood_test:ecs_core"   blood test --release ecs_core
run_step "blood_test:bow_core"   blood test --release bow_core
run_step "blood_check:bow_mac"   blood check bow_mac
run_step "validate_all_assets"   python3 tools/validate_all_assets.py
run_step "test_maps_physics"     python3 tools/test_maps_physics.py
run_step "test_glb_roundtrip"    python3 tools/test_glb_roundtrip.py

if [[ "$QUICK" -eq 1 ]]; then
    skip_step "e2e_playtest" "--quick"
    run_step "verify_editor:noshots" bash tools/verify_editor.sh --bin "$BIN" --skip-shots
else
    run_step "e2e_playtest"      python3 tools/e2e_playtest.py --with-editor --bin "$BIN"
    run_step "verify_editor"     bash tools/verify_editor.sh --bin "$BIN" --require-shots
fi

run_step "app_codesign"          app_codesign_check
run_step "app_smoke_cwd_root"    app_cwd_root_smoke

print_summary

if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi
exit 0
