#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build and run `tb_w4_bist_verify` on hardened `w4_std_prod_55nm_top.sv`
# compiled DIRECTLY against ALL 8 unmodified official `ics55_ecos_sram_*.v`
# behavioral/timing models (Verilator --timing):
#   (a) Healthy full-array BIST (148 macros, full depth 0..511)
#   (b) 148/148 per-macro real bitcell fault injection
#   (c) Exact last-line boundary (31, 63, 127, 255, 511) fault + healthy check
#   (d) Single-cycle W -> idle -> R -> idle (ICG + CEB=1 hold verification)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
cd "$REPO_ROOT"

source scripts/fast_verify_env.sh multi
BUILD_JOBS=3

SRAM=/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros
MODELS=(
  "$SRAM/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/verilog/ics55_ecos_sram_256x128_m4.v"
  "$SRAM/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/verilog/ics55_ecos_sram_256x64_m4_ww.v"
  "$SRAM/ics55_ecos_sram_128x64_m4_vt2/ics55_ecos_sram_128x64_m4_vt2/verilog/ics55_ecos_sram_128x64_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_128x32_m4_ww/ics55_ecos_sram_128x32_m4_ww/verilog/ics55_ecos_sram_128x32_m4_ww.v"
  "$SRAM/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/verilog/ics55_ecos_sram_64x128_m4.v"
  "$SRAM/ics55_ecos_sram_32x128_m4_vt2/ics55_ecos_sram_32x128_m4_vt2/verilog/ics55_ecos_sram_32x128_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_256x32_m4_lp/ics55_ecos_sram_256x32_m4_lp/verilog/ics55_ecos_sram_256x32_m4_lp.v"
  "$SRAM/ics55_ecos_sram_512x64_m4/ics55_ecos_sram_512x64_m4/verilog/ics55_ecos_sram_512x64_m4.v"
)

N=products/w4_chimera_mpu/nodes/icsprout55
P=products/w4_chimera_mpu/pnr/icsprout55_w4_prod
OUT_ROOT=build/ics55_pnr/bist_verify
mkdir -p "$OUT_ROOT"

echo "=== Building tb_w4_bist_verify against ALL 8 official ics55_ecos_sram_*.v models ==="
verilator --cc --exe --build --timing \
  -j "$BUILD_JOBS" --build-jobs "$BUILD_JOBS" \
  --output-split 15000 --output-split-cfuncs 500 \
  -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" \
  -Wno-lint -Wno-SPECIFYIGN -Wno-BLKSEQ -Wno-WIDTH -Wno-UNOPTFLAT \
  -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD \
  -DNO_MESSAGE -DW4_BIST_FAULT_INJ \
  -I"$N" \
  --top-module w4_std_prod_55nm_top \
  --Mdir "$OUT_ROOT/obj" -o sim_w4_bist_verify \
  "${MODELS[@]}" \
  "$N/w4_icg_ics55.sv" \
  "$N/w4_sram_1rw_ics55.sv" \
  "$N/w4_l1i_data_ics55.sv" \
  "$N/w4_l1d_data_ics55.sv" \
  "$P/w4_std_prod_55nm_top.sv" \
  "$P/tb_w4_bist_verify.cpp" > "$OUT_ROOT/build.log" 2>&1

echo "=== Running sim_w4_bist_verify ==="
"$OUT_ROOT/obj/sim_w4_bist_verify" | tee "$OUT_ROOT/run.log"
