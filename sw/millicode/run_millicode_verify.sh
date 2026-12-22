#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build & run full live W4 Chimera-Omni v3.1 Phase 5A <= 16 KiB Millicode ROM
# verification on canonical `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`) across
# BOTH `H0` (`USE_ICS55_HARD_SRAM=0`) AND `H1` (`USE_ICS55_HARD_SRAM=1`, real
# official vendor `ics55_ecos_sram_*.v` models under `--timing`) + 160-digit
# Python Decimal Golden Oracle cross-check!
set -euo pipefail

WT_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$WT_ROOT"

if [ -f scripts/fast_verify_env.sh ]; then
  source scripts/fast_verify_env.sh multi || true
fi
BUILD_JOBS="${BUILD_JOBS:-4}"
export OMP_NUM_THREADS=1

echo "=== [1/5] Building <= 16 KiB CRC-32C Signed Millicode ROM ==="
python3 sw/millicode/build_millicode.py

echo "=== [2/5] Generating 600-Vector FP80 Golden Test Suite ==="
python3 sw/millicode/verify_millicode_oracles.py --gen-vectors

OUT_ROOT="build/w4_v31_millicode"
SKU_DIR="$OUT_ROOT/sku_W4_STD_PROD"
mkdir -p "$OUT_ROOT"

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
  verilator --cc --exe --build --timing \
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
    -CFLAGS "-O2 -std=c++17 -I$WT_ROOT/sw/millicode" \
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
    sim/tb/w4_v31/tb_w4_v31_millicode.cpp > "$OUT_ROOT/${tag}_build.log" 2>&1
}

echo "=== [3/5] Compiling H0 & H1 Verilator Binaries ==="
build_variant "H0" 0
build_variant "H1" 1

echo "=== [4/5] Running Live W4 Verilator Sims (H0 & H1) ==="
"$OUT_ROOT/obj_H0/sim_H0" --variant H0 --out "$OUT_ROOT/h0_dump.json"
"$OUT_ROOT/obj_H1/sim_H1" --variant H1 --out "$OUT_ROOT/h1_dump.json"

echo "=== [5/5] Cross-Checking 600 FP80 Outputs Against Independent 160-Digit Oracle + H0==H1 ==="
python3 sw/millicode/verify_millicode_oracles.py \
  --verify "$OUT_ROOT/h0_dump.json" \
  --h1 "$OUT_ROOT/h1_dump.json" \
  --out "$OUT_ROOT/oracle_report.json"

echo "ALL CHECKS PASSED (H0 == H1 BIT-EXACT + 160-DIGIT ORACLE VERIFIED)!"
