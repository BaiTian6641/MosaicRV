#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build and run tb_w24_ics55_sram_wrappers against unmodified official
# ics55_ecos_sram_*.v behavioral models (Clean + BAD_WEB + BAD_LAT neg-controls).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
cd "$REPO_ROOT"

source scripts/fast_verify_env.sh multi
BUILD_JOBS=3

SRAM=/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros
MODELS=(
  "$SRAM/ics55_ecos_sram_128x64_m4_vt2/ics55_ecos_sram_128x64_m4_vt2/verilog/ics55_ecos_sram_128x64_m4_vt2.v"
  "$SRAM/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/verilog/ics55_ecos_sram_256x128_m4.v"
  "$SRAM/ics55_ecos_sram_512x64_m4/ics55_ecos_sram_512x64_m4/verilog/ics55_ecos_sram_512x64_m4.v"
  "$SRAM/ics55_ecos_sram_128x32_m4_ww/ics55_ecos_sram_128x32_m4_ww/verilog/ics55_ecos_sram_128x32_m4_ww.v"
  "$SRAM/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/verilog/ics55_ecos_sram_256x64_m4_ww.v"
  "$SRAM/ics55_ecos_sram_256x32_m4_lp/ics55_ecos_sram_256x32_m4_lp/verilog/ics55_ecos_sram_256x32_m4_lp.v"
)

N=products/w4_chimera_mpu/nodes/icsprout55
OUT_ROOT=build/ics55_pnr/sram_wrapper_verify
mkdir -p "$OUT_ROOT"

build_and_run() {
  local tag="$1"
  local extra_def="$2"
  local expect_rc="$3"
  local mdir="$OUT_ROOT/$tag"
  mkdir -p "$mdir"
  echo "=== Building $tag ($extra_def) ==="
  verilator --cc --exe --build --timing \
    -j "$BUILD_JOBS" --build-jobs "$BUILD_JOBS" \
    --output-split 15000 --output-split-cfuncs 500 \
    -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" \
    -Wno-lint -Wno-SPECIFYIGN -Wno-BLKSEQ -Wno-WIDTH -Wno-UNOPTFLAT \
    -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD \
    -DNO_MESSAGE $extra_def \
    -Irtl/core \
    --top-module tb_w24_ics55_sram_top \
    --Mdir "$mdir" -o "sim_$tag" \
    "${MODELS[@]}" \
    "$N/w4_sram_1rw_ics55.sv" \
    "$N/w4_l1i_data_ics55.sv" \
    "$N/w4_l1d_data_ics55.sv" \
    rtl/core/lsu_cache/mosaic_cache_bank.sv \
    rtl/core/lsu_cache/mosaic_cache.sv \
    rtl/core/frontend/mosaic_icache.sv \
    "$N/tb_w24_ics55_sram_top.sv" \
    archive/sim_prototypes/tb_w24_ics55_sram_wrappers.cpp > "$OUT_ROOT/${tag}_build.log" 2>&1

  set +e
  "$mdir/sim_$tag" > "$OUT_ROOT/${tag}_run.log" 2>&1
  local rc=$?
  set -e
  echo "=== $tag finished with RC=$rc (expected $expect_rc) ==="
  tail -n 12 "$OUT_ROOT/${tag}_run.log"
  if [ "$expect_rc" = "0" ] && [ "$rc" -ne 0 ]; then
    echo "ERROR: $tag FAILED unexpectedly!" >&2
    exit 1
  fi
  if [ "$expect_rc" != "0" ] && [ "$rc" -eq 0 ]; then
    echo "ERROR: Negative control $tag PASSED when it MUST FAIL!" >&2
    exit 1
  fi
}

build_and_run "clean" "" "0"
build_and_run "mutant_bad_web" "-DMOSAIC_ICS55_MUTANT_BAD_WEB" "nonzero"
build_and_run "mutant_bad_lat" "-DMOSAIC_ICS55_MUTANT_BAD_LAT" "nonzero"

echo "PASS: Clean behavioral proof + BOTH negative controls (BAD_WEB, BAD_LAT) verified!"
