#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Build & run official ICsprout55 v2 64x128_m4 Verilog behavioral-model testbench
# (`archive/sim_prototypes/tb_w24_tile_l0_ics55_opt.cpp`) + 2 mandatory fail-closed negative controls:
#   (a) -DMOSAIC_L0_ICS55_MUTANT_BAD_WEB (inverted WEB write-mask polarity -> MUST FAIL)
#   (b) -DMOSAIC_L0_ICS55_MUTANT_BAD_LAT (+1 cycle read latency -> MUST FAIL)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
cd "${REPO_ROOT}"

# Load fast verification acceleration environment (multi-worker safe, BUILD_JOBS=3)
# shellcheck disable=SC1091
source "${REPO_ROOT}/scripts/fast_verify_env.sh" multi
export BUILD_JOBS=3
export MOSAIC_BUILD_JOBS=3

SRAM_V="${ICS55_SRAM_64X128_V:-/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/verilog/ics55_ecos_sram_64x128_m4.v}"
if [[ ! -f "${SRAM_V}" ]]; then
  echo "ERROR: Official ICsprout55 64x128 Verilog model not found at: ${SRAM_V}" >&2
  exit 2
fi

BUILD_BASE="${REPO_ROOT}/build/w24_tile_l0_ics55_opt"
mkdir -p "${BUILD_BASE}"

VLT="${SCRIPT_DIR}/ics55_sram_vendor.vlt"
TOP_SV="${SCRIPT_DIR}/tb_w24_tile_l0_ics55_opt_top.sv"
WRAP_SV="${REPO_ROOT}/products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv"
BANK_SV="${REPO_ROOT}/rtl/core/lsu_cache/mosaic_tile_l0_bank.sv"
L0_SV="${REPO_ROOT}/rtl/core/lsu_cache/mosaic_tile_l0.sv"
TB_CPP="${REPO_ROOT}/archive/sim_prototypes/tb_w24_tile_l0_ics55_opt.cpp"

run_case() {
  local name="$1"
  local expect_rc="$2"   # 0 = must pass, 1 = must fail (negative control)
  shift 2
  local extra_defs=("$@")
  local mdir="${BUILD_BASE}/obj_${name}"
  local bin="${mdir}/Vtb_w24_tile_l0_ics55_opt_top"

  echo "=== [${name}] Verilating against official ics55_ecos_sram_64x128_m4.v ==="
  verilator --cc --exe --build \
    -j "${BUILD_JOBS}" --build-jobs "${BUILD_JOBS}" \
    --no-timing -Wall -Wno-DECLFILENAME \
    --output-split 15000 --output-split-cfuncs 500 \
    -CFLAGS "-O1 -Wall -Wextra" \
    -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" \
    -DMOSAIC_TILE_L0_OPT_PORTS -DNO_MESSAGE \
    ${extra_defs[@]+"${extra_defs[@]}"} \
    --Mdir "${mdir}" \
    --top-module tb_w24_tile_l0_ics55_opt_top \
    "${VLT}" "${SRAM_V}" "${WRAP_SV}" "${BANK_SV}" "${L0_SV}" "${TOP_SV}" "${TB_CPP}"

  echo "=== [${name}] Running simulation ==="
  set +e
  "${bin}" > "${BUILD_BASE}/${name}.log" 2>&1
  local rc=$?
  set -e
  tail -n 12 "${BUILD_BASE}/${name}.log"

  if [[ "${expect_rc}" == "0" ]]; then
    if [[ "${rc}" -ne 0 ]]; then
      echo "ERROR: Nominal case [${name}] FAILED with rc=${rc}!" >&2
      cat "${BUILD_BASE}/${name}.log" >&2
      exit 1
    fi
    echo "PASS: Nominal case [${name}] passed (rc=0)."
  else
    if [[ "${rc}" -eq 0 ]]; then
      echo "ERROR: Negative control [${name}] SURVIVED (returned rc=0)!" >&2
      exit 1
    fi
    echo "KILLED: Negative control [${name}] failed loudly as required (rc=${rc})."
  fi
}

run_case "nominal"        0
run_case "mutant_bad_web" 1 -DMOSAIC_L0_ICS55_MUTANT_BAD_WEB
run_case "mutant_bad_lat" 1 -DMOSAIC_L0_ICS55_MUTANT_BAD_LAT

echo "================================================================"
echo "ALL VERILATOR OFFICIAL 64x128_m4 TESTS + 2/2 NEG-CONTROLS PASSED"
echo "================================================================"
