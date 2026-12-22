#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Live Verilator software R/W, coherence & CoreMark regression directly on
# `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, `ENABLE_TILE_L0=1`):
#   1. `USE_ICS55_HARD_SRAM=1` compiled DIRECTLY against all 5 unmodified
#      official vendor `ics55_ecos_sram_*.v` timing models (116 real macros:
#      16x Tile-L0 + 20x L1I + 80x L1D) under Verilator `--timing`.
#   2. `USE_ICS55_HARD_SRAM=0` behavioral reference build.
# Proves 100% bit-exact agreement across RV64 16-macro kernel, cache_en=0
# bypass, AND fixed CoreMark ELF (`coremark_perf_rva23.elf`).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
cd "$REPO_ROOT"

source scripts/fast_verify_env.sh multi
BUILD_JOBS=3
export OMP_NUM_THREADS=1

SKU_DIR="build/ics55_pnr/sku_W4_STD_PROD"
if [ ! -f "$SKU_DIR/rtl/mosaic_cfg_pkg.svh" ] || [ ! -f "$SKU_DIR/sim/w4_sku_expected.h" ]; then
  python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
    --sku W4_STD_PROD --check-cfg-hash 0x5bb15599ff778996 --out "$SKU_DIR"
fi

SRAM=/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros
MODELS=(
  "$SRAM/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/verilog/ics55_ecos_sram_64x128_m4.v"
  "$SRAM/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/verilog/ics55_ecos_sram_256x128_m4.v"
  "$SRAM/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/verilog/ics55_ecos_sram_256x64_m4_ww.v"
  "$SRAM/ics55_ecos_sram_128x64_m4_vt2/ics55_ecos_sram_128x64_m4_vt2/verilog/ics55_ecos_sram_128x64_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_128x32_m4_ww/ics55_ecos_sram_128x32_m4_ww/verilog/ics55_ecos_sram_128x32_m4_ww.v"
)

OUT_ROOT="build/ics55_pnr/prod_tile_l0_16macro_sim"
mkdir -p "$OUT_ROOT"

build_variant() {
  local tag="$1"
  local hard_sram="$2"
  local mdir="$OUT_ROOT/obj_$tag"
  mkdir -p "$mdir"
  echo "=== Building w4_chimera_mpu_top ($tag: USE_ICS55_HARD_SRAM=$hard_sram, ENABLE_TILE_L0=1) ==="
  local extra_models=()
  if [ "$hard_sram" = "1" ]; then
    extra_models=("${MODELS[@]}")
  fi
  verilator --cc --exe --build --timing \
    -j "$BUILD_JOBS" --build-jobs "$BUILD_JOBS" \
    --output-split 15000 --output-split-cfuncs 500 \
    -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" \
    -Wno-lint -Wno-SPECIFYIGN -Wno-BLKSEQ -Wno-WIDTH -Wno-UNOPTFLAT \
    -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD \
    -Wno-DECLFILENAME -Wno-VARHIDDEN \
    -DNO_MESSAGE -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
    -GUSE_ICS55_HARD_SRAM="$hard_sram" -GENABLE_TILE_L0=1 \
    -I"$SKU_DIR/rtl" -Irtl/common -Irtl/core -Iproducts/w4_chimera_mpu/rtl \
    -Iproducts/w4_chimera_mpu/nodes/icsprout55 \
    -y rtl/core -y rtl/common -y products/w4_chimera_mpu/nodes/icsprout55 \
    products/w4_chimera_mpu/verify/mosaic_core_lint.vlt \
    products/w4_chimera_mpu/pnr/icsprout55_w4_prod/prod_tile_l0_obs.vlt \
    -CFLAGS "-O1 -std=c++17 -I$REPO_ROOT/products/w4_chimera_mpu/verify -I$REPO_ROOT/$SKU_DIR/sim" \
    --top-module w4_chimera_mpu_top \
    --Mdir "$mdir" -o "sim_$tag" \
    ${extra_models[@]+"${extra_models[@]}"} \
    rtl/common/mosaic_pkg.sv \
    rtl/common/mosaic_uop_pkg.sv \
    products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
    products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
    products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
    products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \
    rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
    rtl/core/backend/mosaic_core.sv \
    products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv \
    archive/sim_prototypes/tb_w24_prod_tile_l0_16macro.cpp > "$OUT_ROOT/${tag}_build.log" 2>&1
}

build_variant "hard16" 1
build_variant "behav0" 0

echo "=== Running Test 1: RV64 16-Macro Tile-L0 R/W + Store-Update + Eviction + AMO + Snoop ==="
"$OUT_ROOT/obj_hard16/sim_hard16" --mode kernel --cache-en 1 --out "$OUT_ROOT/hard16_kernel.json"
"$OUT_ROOT/obj_behav0/sim_behav0" --mode kernel --cache-en 1 --out "$OUT_ROOT/behav0_kernel.json"

echo "=== Running Test 2: cache_en=0 Bypass Equivalence ==="
"$OUT_ROOT/obj_hard16/sim_hard16" --mode kernel --cache-en 0 --out "$OUT_ROOT/hard16_bypass.json"
"$OUT_ROOT/obj_behav0/sim_behav0" --mode kernel --cache-en 0 --out "$OUT_ROOT/behav0_bypass.json"

echo "=== Running Test 3: Fixed CoreMark ELF (coremark_perf_rva23.elf) ==="
"$OUT_ROOT/obj_hard16/sim_hard16" --mode elf --cache-en 1 --max-cycles 350000 \
  --elf tests/benchmarks/elf/coremark_perf_rva23.elf --out "$OUT_ROOT/hard16_coremark.json"
"$OUT_ROOT/obj_behav0/sim_behav0" --mode elf --cache-en 1 --max-cycles 350000 \
  --elf tests/benchmarks/elf/coremark_perf_rva23.elf --out "$OUT_ROOT/behav0_coremark.json"

python3 - <<'PY'
import json
from pathlib import Path

root = Path("build/ics55_pnr/prod_tile_l0_16macro_sim")
pairs = [
    ("kernel_cache_en1", "hard16_kernel.json", "behav0_kernel.json"),
    ("kernel_cache_en0", "hard16_bypass.json", "behav0_bypass.json"),
    ("coremark_rva23",   "hard16_coremark.json", "behav0_coremark.json"),
]
summary = {"verdict": "PASS", "cases": {}}
for name, h_fn, b_fn in pairs:
    h = json.loads((root / h_fn).read_text())
    b = json.loads((root / b_fn).read_text())
    eq = (
        h["ok"] and b["ok"]
        and h["tohost"] == b["tohost"] == "0x1"
        and h["frame"] == b["frame"]
        and h["sig"] == b["sig"]
        and h["commits"] == b["commits"]
    )
    if not eq:
        summary["verdict"] = "FAIL"
    summary["cases"][name] = {
        "bit_exact_match": eq,
        "hard_sram_1": h,
        "behav_sram_0": b,
    }

out_p = Path("products/w4_chimera_mpu/pnr/icsprout55_w4_prod/prod_tile_l0_16macro_sim_summary.json")
out_p.write_text(json.dumps(summary, indent=2) + "\n")
print(json.dumps({
    "verdict": summary["verdict"],
    "cases": {
        k: {
            "bit_exact_match": v["bit_exact_match"],
            "hard1_commits": v["hard_sram_1"]["commits"],
            "behav0_commits": v["behav_sram_0"]["commits"],
            "hard1_cycles": v["hard_sram_1"]["cycles"],
            "behav0_cycles": v["behav_sram_0"]["cycles"],
            "hard1_l0_hits": v["hard_sram_1"]["l0_hits"],
            "hard1_l0_invs": v["hard_sram_1"]["l0_invs"],
        }
        for k, v in summary["cases"].items()
    },
}, indent=2))
if summary["verdict"] != "PASS":
    raise SystemExit(1)
PY
echo "PASS: w4_chimera_mpu_top USE_ICS55_HARD_SRAM=1 (116 real vendor SRAMs) bit-exact vs USE_ICS55_HARD_SRAM=0!"
