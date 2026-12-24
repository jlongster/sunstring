#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BIN="build/bow_mac"
OUT_DIR=""
REQUIRE_SHOTS=0
SKIP_SHOTS=0
WIDTH=1280
HEIGHT=720

while [[ $# -gt 0 ]]; do
    case "$1" in
        --bin)           BIN="${2:-}"; shift 2 ;;
        --out-dir)       OUT_DIR="${2:-}"; shift 2 ;;
        --width)         WIDTH="${2:-}"; shift 2 ;;
        --height)        HEIGHT="${2:-}"; shift 2 ;;
        --require-shots) REQUIRE_SHOTS=1; shift ;;
        --skip-shots)    SKIP_SHOTS=1; shift ;;
        -h|--help)
            echo "usage: $0 [--bin PATH] [--out-dir DIR] [--width W] [--height H] [--require-shots|--skip-shots]"
            exit 0
            ;;
        *) echo "error: unknown arg $1" >&2; exit 2 ;;
    esac
done

if ! xcrun -sdk macosx --find metal >/dev/null 2>&1; then
    if [[ -d /Applications/Xcode.app/Contents/Developer ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bow_verify_ed.XXXXXX")"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> [1/3] shader_abi_check.py"
python3 tools/shader_abi_check.py

echo "==> [2/3] 8-creature Rig / IK / Skin / BCR1 round-trip check"
cat > "$TMP_DIR/rig_test.m" <<'OBJC_EOF'
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ed_rig.h"

static bool pose_is_finite(const EdPoseSample *p, uint32_t bc) {
    for (uint32_t b = 0; b < bc; ++b) {
        const EdKeyTrks *k = &p->local[b];
        for (int i = 0; i < 4; ++i) {
            if (!isfinite(k->t[i]) || !isfinite(k->q[i]) ||
                !isfinite(k->s[i]) || !isfinite(k->k[i])) return false;
        }
        for (int i = 0; i < 12; ++i) {
            if (!isfinite(p->model[b].r[i]) || !isfinite(p->skin[b].r[i])) return false;
        }
    }
    return true;
}

static bool clip_is_finite(const EdRig *r, uint32_t ci) {
    const EdClip *c = &r->clips[ci];
    if (c->frames == 0 || !c->keys) return false;
    EdPoseSample ps;
    for (uint32_t f = 0; f < c->frames; ++f) {
        memset(&ps, 0, sizeof(ps));
        ed_rig_eval_frame(r, ci, f, &ps);
        if (!pose_is_finite(&ps, r->bone_count)) return false;
    }
    return true;
}

static uint8_t *read_file(const char *path, size_t *out_len) {
    FILE *fp = fopen(path, "rb");
    if (!fp) return NULL;
    fseek(fp, 0, SEEK_END);
    long sz = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    if (sz <= 0) { fclose(fp); return NULL; }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) { fclose(fp); return NULL; }
    size_t nr = fread(buf, 1, (size_t)sz, fp);
    fclose(fp);
    if (nr != (size_t)sz) { free(buf); return NULL; }
    *out_len = (size_t)sz;
    return buf;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: rig_test <out.bcr>\n"); return 2; }
        const char *out_bcr = argv[1];
        static const char *kPaths[8] = {
            "assets/creatures/ash_wolf/ash_wolf.cjson",
            "assets/creatures/wendigo/wendigo.cjson",
            "assets/creatures/wyvern/wyvern.cjson",
            "assets/creatures/blight_beetle/blight_beetle.cjson",
            "assets/creatures/behemoth/behemoth.cjson",
            "assets/creatures_extra/dawn_sentinel/dawn_sentinel.cjson",
            "assets/creatures_extra/dawn_stag/dawn_stag.cjson",
            "assets/creatures_extra/rift_archon/rift_archon.cjson",
        };

        int fails = 0;
        EdRig rigs[8];
        memset(rigs, 0, sizeof(rigs));
        bool loaded[8] = { false };
        char err[512];

        for (uint32_t i = 0; i < 8; ++i) {
            err[0] = 0;
            if (!ed_rig_load(kPaths[i], &rigs[i], err, sizeof(err))) {
                fprintf(stderr, "FAIL load [%u] %s: %s\n", i, kPaths[i], err);
                fails++;
                continue;
            }
            loaded[i] = true;
            if (!ed_rig_validate(&rigs[i], err, sizeof(err))) {
                fprintf(stderr, "FAIL validate [%u] %s: %s\n", i, rigs[i].name, err);
                fails++;
            }
            float max_err = 0.0f;
            uint32_t f16_diffs = 0;
            bool rt_ok = ed_rig_verify_roundtrip(&rigs[i], &max_err, &f16_diffs);

            float eval_max = 0.0f;
            uint32_t bake_f16_diffs = 0, orig_clips = 0;
            for (uint32_t c = 0; c < BCR_CLIP_COUNT; ++c) {
                EdClip *cl = &rigs[i].clips[c];
                ed_rig_eval_clip(&rigs[i], c);
                if (!cl->orig_m34 || cl->frames == 0) continue;
                orig_clips++;
                EdPoseSample ps;
                for (uint32_t f = 0; f < cl->frames; ++f) {
                    ed_rig_eval_frame(&rigs[i], c, f, &ps);
                    for (uint32_t b = 0; b < rigs[i].bone_count; ++b) {
                        const float *om = cl->orig_m34 + ((size_t)f * rigs[i].bone_count + b) * 12u;
                        for (int k = 0; k < 12; ++k) {
                            float d = fabsf(ps.skin[b].r[k] - om[k]);
                            if (!isfinite(d) || d > eval_max) eval_max = d;
                        }
                    }
                }
                size_t n = (size_t)cl->frames * rigs[i].bone_count * 12u;
                uint16_t *packed = (uint16_t *)malloc(n * sizeof(uint16_t));
                ed_bcr_pack_clip_f16(&rigs[i], c, packed);
                for (size_t k = 0; k < n; ++k) {
                    if (packed[k] != ed_bcr_f32_to_f16_canon(cl->orig_m34[k])) bake_f16_diffs++;
                }
                free(packed);
            }
            printf("  rt [%u] %-14s arch=%u bones=%2u max|dM|=%.3e eval=%.3e f16_diffs=%u/%u\n",
                   i, rigs[i].name, rigs[i].arch, rigs[i].bone_count,
                   max_err, eval_max, f16_diffs, bake_f16_diffs);
            if (!rt_ok || !(max_err < 1e-5f) || !(eval_max < 1e-5f) ||
                (orig_clips > 0 && (f16_diffs != 0 || bake_f16_diffs != 0))) {
                fprintf(stderr, "FAIL roundtrip [%u] %s\n", i, rigs[i].name);
                fails++;
            }
        }

        /* BCR1 5-arch & 8-arch splice + atomic write + readback validation */
        {
            size_t cur_len = 0;
            uint8_t *cur = read_file("assets/creatures.bcr", &cur_len);
            if (cur) {
                BcrHeader bh;
                if (!ed_bcr_validate_memory(cur, cur_len, &bh, err, sizeof(err))) {
                    fprintf(stderr, "FAIL base BCR validate: %s\n", err);
                    fails++;
                }
            }
            for (uint32_t i = 0; i < 8; ++i) {
                if (!loaded[i]) continue;
                uint8_t *next = NULL; size_t next_len = 0;
                EdBcrBakeStats st; memset(&st, 0, sizeof(st));
                if (!ed_bcr_splice_pack(cur, cur_len, &rigs[i], &next, &next_len, &st)) {
                    fprintf(stderr, "FAIL splice [%u] %s\n", i, rigs[i].name);
                    fails++; continue;
                }
                BcrHeader nh;
                if (!ed_bcr_validate_memory(next, next_len, &nh, err, sizeof(err)) || st.f16_diff_count != 0) {
                    fprintf(stderr, "FAIL validate spliced [%u] %s (f16_diffs=%u): %s\n",
                            i, rigs[i].name, st.f16_diff_count, err);
                    fails++;
                }
                free(cur); cur = next; cur_len = next_len;
            }
            if (cur && cur_len > 0) {
                if (!ed_bcr_write_atomic(out_bcr, cur, cur_len, false, err, sizeof(err))) {
                    fprintf(stderr, "FAIL write_atomic %s: %s\n", out_bcr, err);
                    fails++;
                } else {
                    size_t rb_len = 0;
                    uint8_t *rb = read_file(out_bcr, &rb_len);
                    BcrHeader rbh;
                    if (!rb || rb_len != cur_len ||
                        !ed_bcr_validate_memory(rb, rb_len, &rbh, err, sizeof(err)) ||
                        rbh.arch_count != 8u) {
                        fprintf(stderr, "FAIL readback BCR1: %s\n", err);
                        fails++;
                    } else {
                        BcrArchMeta metas[8];
                        memcpy(metas, rb + sizeof(BcrHeader), sizeof(metas));
                        uint32_t present = 0;
                        for (uint32_t a = 0; a < 8; ++a) if (metas[a].present) present++;
                        printf("  bcr1 splice OK: arch_count=%u present=%u/8 bytes=%zu\n",
                               rbh.arch_count, present, rb_len);
                        if (present != 8u) fails++;
                    }
                    free(rb);
                }
                free(cur);
            }
            const EdRig *arr5[5] = { &rigs[0], &rigs[1], &rigs[2], &rigs[3], &rigs[4] };
            uint8_t *p5 = NULL; size_t p5_len = 0;
            BcrHeader h5;
            if (!ed_bcr_build_pack(arr5, 5u, &p5, &p5_len, NULL) ||
                !ed_bcr_validate_memory(p5, p5_len, &h5, err, sizeof(err)) || h5.arch_count != 5u) {
                fprintf(stderr, "FAIL 5-arch build_pack: %s\n", err);
                fails++;
            } else {
                printf("  bcr1 build_pack(5) OK: bytes=%zu\n", p5_len);
            }
            free(p5);
        }

        /* Auto-skin on fresh copy of ash_wolf */
        {
            EdRig wolf; memset(&wolf, 0, sizeof(wolf));
            if (!ed_rig_load(kPaths[0], &wolf, err, sizeof(err)) || !ed_skin_build_weld(&wolf)) {
                fprintf(stderr, "FAIL ash_wolf load/weld: %s\n", err);
                fails++;
            } else {
                EdAutoSkinCfg cfg = {
                    .geodesic = true, .soft_visibility = true,
                    .lock_parts = false, .rigid_islands = true,
                    .smooth_passes = 2, .smooth_lambda = 0.45f,
                    .prune_eps = 1.0f / 255.0f,
                };
                ed_skin_autoskin(&wolf, &cfg);
                ed_skin_quantize_lod0(&wolf);
                ed_skin_transfer_lods(&wolf);
                EdSkinAudit aud = ed_skin_audit(&wolf);
                uint32_t bad_sum = 0, bad_sort = 0, bad_joint = 0, total_v = 0;
                for (uint32_t l = 0; l < BCR_LOD_COUNT; ++l) {
                    const EdLodMesh *m = &wolf.lods[l];
                    for (uint32_t v = 0; v < m->vert_count; ++v) {
                        const EdLodVert *lv = &m->verts[v];
                        uint32_t s = (uint32_t)lv->weights[0] + lv->weights[1] +
                                     lv->weights[2] + lv->weights[3];
                        if (s != 255u) bad_sum++;
                        if (lv->weights[0] < lv->weights[1] ||
                            lv->weights[1] < lv->weights[2] ||
                            lv->weights[2] < lv->weights[3]) bad_sort++;
                        for (int k = 0; k < 4; ++k) if (lv->joints[k] >= wolf.bone_count) bad_joint++;
                        total_v++;
                    }
                }
                printf("  autoskin ash_wolf: verts=%u bad_sum=%u bad_sort=%u bad_joint=%u unw=%u\n",
                       total_v, bad_sum, bad_sort, bad_joint, aud.unweighted_verts);
                if (bad_sum || bad_sort || bad_joint || aud.unweighted_verts ||
                    aud.non_255_verts || aud.unsorted_verts) fails++;
                ed_rig_free(&wolf);
            }
        }

        /* 2-bone IK + FABRIK + mirror pose + procedural gait + seamless loop + springs */
        uint32_t n2b = 0, nfab = 0;
        for (uint32_t i = 0; i < 8; ++i) {
            if (!loaded[i]) continue;
            EdRig *r = &rigs[i];
            if (r->chain_count == 0) ed_ik_auto_detect_chains(r);
            EdPoseSample ps;
            ed_rig_eval_frame(r, ED_RIG_CLIP_RUN, 0, &ps);
            for (uint32_t ci = 0; ci < r->chain_count; ++ci) {
                EdLimbChain ch = r->chains[ci];
                if (ch.end >= r->bone_count) continue;
                float tgt[4] = { ps.model[ch.end].r[3] + 0.05f, ps.model[ch.end].r[7] + 0.08f,
                                 ps.model[ch.end].r[11] - 0.04f, 1.0f };
                if (ed_ik_solve_2bone(r, &ch, &ps, tgt, NULL)) n2b++;
                if (!pose_is_finite(&ps, r->bone_count)) { fprintf(stderr, "FAIL 2bone NaN %s\n", r->name); fails++; }
            }
            uint8_t best[4] = {0}; uint32_t blen = 0;
            for (uint32_t b = 0; b < r->bone_count; ++b) {
                uint8_t tmp[4]; uint32_t n = 0; int16_t cur = (int16_t)b;
                while (cur >= 0 && n < 4) { tmp[n++] = (uint8_t)cur; cur = r->bones[cur].parent; }
                if (n > blen) { blen = n; for (uint32_t k = 0; k < n; ++k) best[k] = tmp[n - 1 - k]; }
            }
            if (blen >= 2) {
                uint8_t eb = best[blen - 1];
                float tgt[4] = { ps.model[eb].r[3] - 0.06f, ps.model[eb].r[7] + 0.10f,
                                 ps.model[eb].r[11] + 0.05f, 1.0f };
                if (ed_ik_solve_fabrik(r, best, blen, &ps, tgt, 12, 1e-4f)) nfab++;
                if (!pose_is_finite(&ps, r->bone_count)) { fprintf(stderr, "FAIL FABRIK NaN %s\n", r->name); fails++; }
            }
            EdPoseSample cp; memset(&cp, 0, sizeof(cp));
            uint32_t mask = (r->bone_count >= 32) ? 0xFFFFFFFFu : ((1u << r->bone_count) - 1u);
            ed_rig_copy_pose(r, ED_RIG_CLIP_RUN, 0, mask, &cp);
            ed_rig_paste_pose(r, ED_RIG_CLIP_RUN, 0, &cp, true);
            if (!clip_is_finite(r, ED_RIG_CLIP_RUN)) { fprintf(stderr, "FAIL mirror NaN %s\n", r->name); fails++; }

            EdGaitCfg gcfg = {
                .plan = ed_proc_detect_body_plan(r), .style = ED_GAIT_DEFAULT,
                .clip_idx = ED_RIG_CLIP_RUN, .in_place = 1, .frames = 24, .fps = 24.0f,
                .stride_m = 0.6f, .lift_m = 0.15f, .speed_mps = 4.0f,
                .body_bob_m = 0.04f, .spine_sway_rad = 0.08f,
            };
            ed_proc_gen_gait(r, &gcfg);
            if (!clip_is_finite(r, ED_RIG_CLIP_RUN)) { fprintf(stderr, "FAIL gait NaN %s\n", r->name); fails++; }

            ed_proc_make_seamless_loop(r, ED_RIG_CLIP_RUN, 4);
            if (!clip_is_finite(r, ED_RIG_CLIP_RUN)) { fprintf(stderr, "FAIL loop NaN %s\n", r->name); fails++; }

            EdClip *rc = &r->clips[ED_RIG_CLIP_RUN];
            for (uint32_t b = 1; b < r->bone_count; ++b) {
                if (r->bones[b].role == ED_ROLE_TAIL || r->bones[b].role == ED_ROLE_WING || b == r->bone_count - 1) {
                    rc->springs[b] = ed_proc_spring_preset(ED_SPRING_TAIL, 0.25f);
                    rc->springs[b].enabled = 1;
                }
            }
            EdPoseSample *frames = (EdPoseSample *)calloc(rc->frames, sizeof(EdPoseSample));
            for (uint32_t f = 0; f < rc->frames; ++f) ed_rig_eval_frame(r, ED_RIG_CLIP_RUN, f, &frames[f]);
            ed_proc_eval_springs_clip(r, rc, frames, 3);
            for (uint32_t f = 0; f < rc->frames; ++f) {
                if (!pose_is_finite(&frames[f], r->bone_count)) {
                    fprintf(stderr, "FAIL spring NaN %s f=%u\n", r->name, f);
                    fails++; break;
                }
            }
            free(frames);
            ed_rig_free(r);
        }
        printf("  ik/proc OK: 2bone=%u fabrik=%u\n", n2b, nfab);
        if (n2b == 0 || nfab == 0) fails++;
        return fails == 0 ? 0 : 1;
    }
}
OBJC_EOF

clang -std=c23 -fobjc-arc -O3 -Wall -Wextra -Werror -I bow_mac/mac \
    "$TMP_DIR/rig_test.m" \
    bow_mac/mac/ed_rig_io.m \
    bow_mac/mac/ed_bcr_pack.c \
    bow_mac/mac/ed_rig_ik.c \
    bow_mac/mac/ed_rig_proc.c \
    bow_mac/mac/ed_skin.c \
    -framework Foundation -lm -o "$TMP_DIR/rig_test"
"$TMP_DIR/rig_test" "$TMP_DIR/test.bcr"

echo "==> [3/3] --editor-shot + ed_audit matrix"
if (( SKIP_SHOTS )); then
    echo "SKIP: --skip-shots specified"
    exit 0
fi

if [[ ! -x "$BIN" ]] || ! strings "$BIN" 2>/dev/null | grep -q -- '--editor-shot'; then
    if (( REQUIRE_SHOTS )); then
        echo "error: $BIN missing or does not support --editor-shot" >&2
        exit 1
    fi
    echo "SKIP: $BIN missing or does not yet support --editor-shot"
    exit 0
fi

SHOT_DIR="${OUT_DIR:-$TMP_DIR/shots}"
mkdir -p "$SHOT_DIR"

PRESETS=(
    world
    world_brush
    ecs
    playground
    anim_pose
    anim_curves
    anim_weight
    vfx
    story
    palette
    help
)

SHOT_FAILS=0
for preset in "${PRESETS[@]}"; do
    png="$SHOT_DIR/${preset}.png"
    log="$TMP_DIR/${preset}.log"
    rm -f "$png" "$log"
    if ! "$BIN" --editor-shot "$preset" --shot "$png" \
            --width "$WIDTH" --height "$HEIGHT" --no-hot-reload >"$log" 2>&1; then
        echo "FAIL shot $preset (non-zero exit)" >&2
        tail -n 10 "$log" >&2
        SHOT_FAILS=$((SHOT_FAILS + 1))
        continue
    fi
    if [[ ! -s "$png" ]]; then
        echo "FAIL shot $preset (missing/empty $png)" >&2
        SHOT_FAILS=$((SHOT_FAILS + 1))
        continue
    fi
    audit_line="$(grep -E '^ed_audit ' "$log" | tail -n 1 || true)"
    if [[ -z "$audit_line" ]]; then
        echo "FAIL shot $preset (no ed_audit line)" >&2
        SHOT_FAILS=$((SHOT_FAILS + 1))
        continue
    fi
    if ! python3 - "$audit_line" <<'PY_EOF'
import math, sys
line = sys.argv[1]
kv = {}
for tok in line.split()[1:]:
    if "=" in tok:
        k, v = tok.split("=", 1)
        kv[k] = v
try:
    ov = int(kv["ui_overlaps"])
    so = int(kv["scissor_oob"])
    mg = int(kv["missing_glyphs"])
    nv = int(kv["nan_verts"])
    mean = float(kv["mean"])
    dark = float(kv["dark_lt10"])
except (KeyError, ValueError) as e:
    print(f"bad ed_audit line: {e}: {line}", file=sys.stderr)
    sys.exit(1)
ok = (
    ov == 0 and so == 0 and mg == 0 and nv == 0
    and math.isfinite(mean) and math.isfinite(dark)
    and mean >= 2.0 and dark <= 99.0
)
sys.exit(0 if ok else 1)
PY_EOF
    then
        echo "FAIL audit $preset: $audit_line" >&2
        SHOT_FAILS=$((SHOT_FAILS + 1))
    else
        echo "  OK $preset: $audit_line"
    fi
done

if (( SHOT_FAILS > 0 )); then
    echo "FAIL: $SHOT_FAILS/${#PRESETS[@]} editor shots failed" >&2
    exit 1
fi
echo "==> verify_editor.sh PASS"
