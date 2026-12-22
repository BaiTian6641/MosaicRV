#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build & run W4 Chimera-Omni v3.1 Phase 5B Pack v3 full-core benchmarks
# on canonical `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, DEFAULT
# `CHIMERA_V31_FE_EN=1, LEGACY_PVM_FE_EN=0, L2_UOC_EN=0`) across BOTH
# `H0` (`USE_ICS55_HARD_SRAM=0`) and `H1` (`USE_ICS55_HARD_SRAM=1`, 12
# official ICS55 `.v` SRAM models under `--timing`)!
set -euo pipefail

WT_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$WT_ROOT"

if [ -f scripts/fast_verify_env.sh ]; then
  source scripts/fast_verify_env.sh multi || true
fi
BUILD_JOBS="${BUILD_JOBS:-4}"
export OMP_NUM_THREADS=1

OUT_ROOT="/tmp/w4_v31_pack_v3_build"
SKU_DIR="$OUT_ROOT/sku_W4_STD_PROD"
W4_FROZEN_4ISA_DIR="${W4_FROZEN_4ISA_DIR:-/tmp/w4_4isa_build}"
W4_LARGEAPP_DIR="${W4_LARGEAPP_DIR:-/tmp/w4_largeapp_jit_bench}"
mkdir -p "$OUT_ROOT"

echo "=== [1/5] Compiling & Verifying All 14 CRC-32C Signed Pack v3 Binaries ==="
python3 sw/packs_v3/pack_v3_compiler.py --verify
python3 sw/packs_v3/audit_frozen_binaries.py \
  --frozen-4isa-dir "$W4_FROZEN_4ISA_DIR" \
  --largeapp-dir "$W4_LARGEAPP_DIR"

if [ ! -f "$SKU_DIR/rtl/mosaic_cfg_pkg.svh" ]; then
  python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
    --sku W4_STD_PROD --out "$SKU_DIR"
fi

SRAM=/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros
MODELS=(
  "$SRAM/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/verilog/ics55_ecos_sram_64x128_m4.v"
  "$SRAM/ics55_ecos_sram_64x128_m4_ww/ics55_ecos_sram_64x128_m4_ww/verilog/ics55_ecos_sram_64x128_m4_ww.v"
  "$SRAM/ics55_ecos_sram_64x64_m4_ww/ics55_ecos_sram_64x64_m4_ww/verilog/ics55_ecos_sram_64x64_m4_ww.v"
  "$SRAM/ics55_ecos_sram_32x128_m4_vt2/ics55_ecos_sram_32x128_m4_vt2/verilog/ics55_ecos_sram_32x128_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/verilog/ics55_ecos_sram_256x128_m4.v"
  "$SRAM/ics55_ecos_sram_256x128_m4_vt2/ics55_ecos_sram_256x128_m4_vt2/verilog/ics55_ecos_sram_256x128_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_256x128_m4_ww/ics55_ecos_sram_256x128_m4_ww/verilog/ics55_ecos_sram_256x128_m4_ww.v"
  "$SRAM/ics55_ecos_sram_256x32_m4_lp/ics55_ecos_sram_256x32_m4_lp/verilog/ics55_ecos_sram_256x32_m4_lp.v"
  "$SRAM/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/verilog/ics55_ecos_sram_256x64_m4_ww.v"
  "$SRAM/ics55_ecos_sram_128x64_m4_vt2/ics55_ecos_sram_128x64_m4_vt2/verilog/ics55_ecos_sram_128x64_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_128x32_m4_ww/ics55_ecos_sram_128x32_m4_ww/verilog/ics55_ecos_sram_128x32_m4_ww.v"
  "$SRAM/ics55_ecos_sram_512x64_m4/ics55_ecos_sram_512x64_m4/verilog/ics55_ecos_sram_512x64_m4.v"
)

build_variant() {
  local tag="$1"
  local hard_sram="$2"
  local mdir="$OUT_ROOT/obj_$tag"
  mkdir -p "$mdir"
  echo "=== Building Verilator w4_chimera_mpu_top ($tag: USE_ICS55_HARD_SRAM=$hard_sram) ==="
  local extra_models=()
  if [ "$hard_sram" = "1" ]; then
    extra_models=("${MODELS[@]}")
  fi
  verilator --cc --exe --build --timing --timescale 1ns/1ps \
    -j "$BUILD_JOBS" --build-jobs "$BUILD_JOBS" \
    --output-split 15000 --output-split-cfuncs 500 \
    -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" \
    -Wno-lint -Wno-SPECIFYIGN -Wno-BLKSEQ -Wno-WIDTH -Wno-UNOPTFLAT \
    -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD \
    -Wno-DECLFILENAME -Wno-VARHIDDEN \
    -DNO_MESSAGE -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
    -GUSE_ICS55_HARD_SRAM="$hard_sram" -GENABLE_TILE_L0=1 \
    -I"$SKU_DIR/rtl" -Iproducts/w4_chimera_mpu/rtl \
    -Iproducts/w4_chimera_mpu/nodes/icsprout55 \
    -f rtl/w4_v31_vlib.f -f rtl/w4_v31_legacy_vlib.f \
    -y products/w4_chimera_mpu/nodes/icsprout55 \
    products/w4_chimera_mpu/verify/mosaic_core_lint.vlt \
    -CFLAGS "-O2 -std=c++17 -I$WT_ROOT/sw/packs_v3/generated -I$WT_ROOT/sw/millicode" \
    --top-module w4_chimera_mpu_top \
    --Mdir "$mdir" -o "sim_$tag" \
    ${extra_models[@]+"${extra_models[@]}"} \
    rtl/common/mosaic_pkg.sv \
    rtl/common/mosaic_uop_pkg.sv \
    rtl/common/mosaic_htlb_pkg.sv \
    products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
    products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
    products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
    products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \
    rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
    rtl/core/backend/mosaic_core.sv \
    products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv \
    sim/tb/w4_v31/tb_w4_v31_pack_v3_bench.cpp > "$OUT_ROOT/${tag}_build.log" 2>&1
}

echo "=== [2/5] Compiling H0 & H1 Verilator Binaries ==="
build_variant "H0" 0
build_variant "H1" 1

echo "=== [3-4/5] Running Live W4 v3.1 Full-Core Benchmarks (H0 & H1 --timing ICS55 in parallel) ==="
"$OUT_ROOT/obj_H0/sim_H0" --variant H0 --wt "$WT_ROOT" \
  --frozen-4isa-dir "$W4_FROZEN_4ISA_DIR" --largeapp-dir "$W4_LARGEAPP_DIR" \
  --out "$OUT_ROOT/h0_results.json" > "$OUT_ROOT/h0_run.log" 2>&1 &
PID_H0=$!
"$OUT_ROOT/obj_H1/sim_H1" --variant H1 --wt "$WT_ROOT" \
  --frozen-4isa-dir "$W4_FROZEN_4ISA_DIR" --largeapp-dir "$W4_LARGEAPP_DIR" \
  --out "$OUT_ROOT/h1_results.json" > "$OUT_ROOT/h1_run.log" 2>&1 &
PID_H1=$!
RC_H0=0; wait "$PID_H0" || RC_H0=$?
RC_H1=0; wait "$PID_H1" || RC_H1=$?
echo "--- H0 Output (rc=$RC_H0) ---"
cat "$OUT_ROOT/h0_run.log"
echo "--- H1 Output (rc=$RC_H1) ---"
cat "$OUT_ROOT/h1_run.log"
if [ "$RC_H0" -ne 0 ] || [ "$RC_H1" -ne 0 ]; then
  echo "FAIL: sim_H0 rc=$RC_H0, sim_H1 rc=$RC_H1" >&2
  exit 1
fi

echo "=== [5/5] Merging H0 & H1 Parity Signoff Report ==="
python3 sw/packs_v3/merge_signoff_report.py \
  --h0 "$OUT_ROOT/h0_results.json" \
  --h1 "$OUT_ROOT/h1_results.json" \
  --manifest sw/packs_v3/pack_v3_manifest.json \
  --audit sw/packs_v3/frozen_binary_audit.json \
  --out sw/packs_v3/pack_v3_signoff_results.json

echo "ALL W4 v3.1 PHASE 5B PACK v3 CHECKS & H0==H1 BENCHMARKS PASSED!"
