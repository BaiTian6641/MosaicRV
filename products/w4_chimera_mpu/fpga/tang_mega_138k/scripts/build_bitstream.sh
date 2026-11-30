#!/usr/bin/env bash
# ============================================================================
# build_bitstream.sh -- Open-Source Gowin GW5AST-LV138FPG676A Bitstream Flow
# Target: Sipeed Tang Mega 138K + Tang Console Carrier Board
#
# Steps:
#   1. Assemble bare-metal UART + Hardware Wasm monitor firmware (`boot_monitor.hex`)
#   2. Synthesize to Gowin GW5A JSON netlist via Yosys (`read_slang` + `synth_gowin -family gw5a`)
#   3. Place & Route via `nextpnr-himbaechel` (if installed via oss-cad-suite)
#   4. Pack bitstream `.fs` via `gowin_pack` (if installed via oss-cad-suite)
#   5. Print exact `openFPGALoader -b tangmega138k` flash command
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FPGA_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${FPGA_DIR}/../../../.." && pwd)"
BUILD_DIR="${FPGA_DIR}/build/synth"

DEVICE="GW5AST-LV138FPG676A"
CST_FILE="${FPGA_DIR}/constraints/tang_mega_138k_uart_bram.cst"
JSON_NETLIST="${BUILD_DIR}/tang138k_soc_top.json"
PNR_JSON="${BUILD_DIR}/tang138k_soc_top_pnr.json"
BITSTREAM_FS="${BUILD_DIR}/tang138k_soc_top.fs"

echo "=== [1/4] Generating Bare-Metal Firmware (fw/boot_monitor.hex) ==="
python3 "${FPGA_DIR}/fw/boot_monitor.py" "${FPGA_DIR}/fw/boot_monitor.hex"

echo "=== [2/4] Ensuring MosaicRV Manifest & Running Yosys synth_gowin -family gw5a ==="
if [ ! -f "${REPO_ROOT}/build/p0/rtl/mosaic_cfg_pkg.svh" ]; then
  make -C "${REPO_ROOT}" PROFILE=p0 manifest
fi
python3 "${FPGA_DIR}/scripts/synth_gowin.py" --profile p0 --build-dir "${BUILD_DIR}"

echo "=== [3/4] Checking Open-Source Place & Route (nextpnr-himbaechel + gowin_pack) ==="
if command -v nextpnr-himbaechel >/dev/null 2>&1 && command -v gowin_pack >/dev/null 2>&1; then
  nextpnr-himbaechel \
    --json "${JSON_NETLIST}" \
    --write "${PNR_JSON}" \
    --device "${DEVICE}" \
    --vopt family=GW5AST-138B \
    --vopt "cst=${CST_FILE}" \
    --freq 50
  echo "=== [4/4] Packing Bitstream (${BITSTREAM_FS}) ==="
  gowin_pack -d GW5AST-138B -o "${BITSTREAM_FS}" "${PNR_JSON}"
  echo "PASS: Bitstream generated at ${BITSTREAM_FS}"
  echo "Flash to Tang Mega 138K SRAM : openFPGALoader -b tangmega138k ${BITSTREAM_FS}"
  echo "Flash to Tang Mega 138K Flash: openFPGALoader -b tangmega138k -f ${BITSTREAM_FS}"
else
  echo "INFO: Real Yosys GW5A synthesis completed (${JSON_NETLIST})."
  echo "INFO: 'nextpnr-himbaechel' and/or 'gowin_pack' are not installed in PATH on this host."
  echo "      To complete P&R + .fs bitstream packing, install oss-cad-suite and run:"
  echo "        nextpnr-himbaechel --json ${JSON_NETLIST} --write ${PNR_JSON} \\"
  echo "          --device ${DEVICE} --vopt family=GW5AST-138B --vopt cst=${CST_FILE} --freq 50"
  echo "        gowin_pack -d GW5AST-138B -o ${BITSTREAM_FS} ${PNR_JSON}"
  echo "        openFPGALoader -b tangmega138k ${BITSTREAM_FS}"
fi
