#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# archive/tag_historical_milestones.sh
# Non-destructive Git tag creation script for certified MosaicRV historical
# milestones across both W4 (Chimera-Omni) and W1.5 (Lake Wingra) tracks.
#
# Safety Policy:
#   - Default mode is --dry-run (prints exact git tag commands; touches nothing).
#   - Pass --apply to create local annotated tags only (never deletes branches,
#     never runs `git push` automatically).
#   - After reviewing local tags with `git tag -l 'archive/*'`, push explicitly
#     only if desired: `git push origin --tags`.
# ==============================================================================
set -euo pipefail

MODE="dry-run"
if [ "${1:-}" = "--apply" ]; then
    MODE="apply"
elif [ "${1:-}" = "--dry-run" ] || [ -z "${1:-}" ]; then
    MODE="dry-run"
else
    echo "Usage: $0 [--dry-run | --apply]" >&2
    exit 2
fi

tag_ref() {
    local tag="$1"
    local sha="$2"
    local msg="$3"
    if ! git rev-parse --verify "${sha}^{commit}" >/dev/null 2>&1; then
        echo "[SKIP] ${tag}: commit ${sha} not present in local object store"
        return 0
    fi
    if [ "$MODE" = "dry-run" ]; then
        echo "[DRY-RUN] git tag -a \"${tag}\" \"${sha}\" -m \"${msg}\""
    else
        if git rev-parse -q --verify "refs/tags/${tag}" >/dev/null 2>&1; then
            echo "[EXISTS]  ${tag} -> $(git rev-parse --short "refs/tags/${tag}^{commit}")"
        else
            git tag -a "${tag}" "${sha}" -m "${msg}"
            echo "[CREATED] ${tag} -> ${sha}"
        fi
    fi
}

echo "=== MosaicRV Historical Milestone Tagging (${MODE}) ==="

# --- W4 Chimera-Omni Track ---
tag_ref "archive/w26-final-polish"          "c323adc2" "Wave 26 RVA23S64 60/60 frozen RTL signoff"
tag_ref "archive/w27-phase274b-ics55"       "986125a7" "Wave 27 55nm ICsprout55 W4/Pod silicon signoff"
tag_ref "archive/w4-v2.7-near-native"       "4bf5fec2" "W4 Chimera-Omni v2.7 near-native 4-ISA & Ztso signoff"
tag_ref "archive/w4-v2.7-alpine-qemu-jit"   "7681b240" "W4 v2.7 Alpine RV64 + QEMU TCG & large-app/nested-JIT kit"
tag_ref "archive/w4-v2.7.1-os-smc-pack-fix" "7d9b31d6" "W4 v2.7.1 SMC macro-boundary & varlen branch closure"
tag_ref "archive/w4-v3.0-phase1-os-perf"    "f5d70422" "W4 v3.0 Phase 1 OS/Perf closure (11/11 red-team findings)"
tag_ref "archive/w4-v3.1-core-unified"      "46a84965" "W4 v3.1 certified unified core RTL (528/528 H0==H1, 152 ICS55 macros)"
tag_ref "archive/w4-v3.1-p5a-millicode"     "ff7579d7" "W4 v3.1 Phase 5A certified 16 KiB Millicode ROM (CRC-32C 0xDFC73E92)"
tag_ref "archive/w4-v3.1-p5b-pack-v3"       "ba6c5aa2" "W4 v3.1 Phase 5B certified 14-ISA Pack v3 suite (189/189 H0==H1)"
tag_ref "archive/w4-v3.1-p6a-sw-stack"      "0e7b651a" "W4 v3.1 Phase 6A certified Three-Domain SW Stack & U200 DDR4 kit"
tag_ref "archive/w4-v4.0-p1-preview"        "8e9a6a2b" "W4 v4.0 Phase 1 backend/UVRF preview branch"

# --- W1.5 Lake Wingra Track (Independent Frozen Track) ---
tag_ref "archive/gw5a-mini-mosaic-v4.6"     "5223ff67" "W1.5 Tang Console 138K v4.6 + 55nm 0-DRC PnR (155.4 MHz)"
tag_ref "archive/w15-v5.1-unified"          "b05402e5" "W1.5 v5.1 55nm ICS55 6.11mm^2 Post-CTS signoff"
tag_ref "archive/w15-v5.4-a0-final"         "46ee30e3" "W1.5 v5.4 A0 final frozen RTL"
tag_ref "archive/w15-v5.5-gate3-fpga"       "1d128d6d" "W1.5 v5.5 Tang Console 138K GW5AST-LV138B live silicon gate"
tag_ref "archive/w15-v5.5-gate4-ics55-pnr"  "83fed6e1" "W1.5 v5.5 0-DRC Pure-SVT 63-macro 55nm PnR + 4-corner STA/MBIST"
tag_ref "archive/w15-v5.6-uoc-snoop"        "df505c11" "W1.5 Lake Wingra v5.6 frozen release (1024-UOC + HW M3 DMA snoop + ARM7 VM)"

# --- Shared FPGA Infrastructure ---
tag_ref "archive/vcu1525-pcie-bench-v1"     "638c53ea" "VCU1525 PCIe Gen3 x4 + JTAG-AXI + SYSMONE4 verification platform"

echo "=== Done (${MODE}). Review tags locally before any manual push. ==="
