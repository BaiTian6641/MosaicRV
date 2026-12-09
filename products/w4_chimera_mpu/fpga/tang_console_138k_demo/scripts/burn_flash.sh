#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# burn_flash.sh -- Turnkey SPI Flash Programming Script for Sipeed Tang Console 138K
# (`GW5AST-LV138PG484AC1/I0` / `GW5AST-LV138FPG676A`).
#
# Supports:
#   1. `openFPGALoader` (recommended CLI: programs FPGA bitstream .fs to external
#      SPI Flash AND burns signed Wasm container payload at offset 0x00400000)
#   2. Gowin Programmer GUI / CLI (`programmer_cli`):
#      Access Mode = "External Flash Mode"
#      Operation   = "exFlash Erase, Program through GAO-Bridge 5A"
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEMO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FS_FILE="${1:-$DEMO_DIR/impl/pnr/tang_console_138k_demo.fs}"
PAYLOAD_BIN="${2:-$DEMO_DIR/build/flash_payload_0x400000.bin}"
BOARD="${TANG_BOARD:-tangconsole138k}"

echo "========================================================================"
echo " Tang Console 138K Chimera-Nano Demo — SPI Flash Persistence Programmer"
echo "========================================================================"
echo " Bitstream (.fs)     : $FS_FILE"
echo " Wasm Flash Payload  : $PAYLOAD_BIN (@ 0x00400000)"
echo " Board Profile       : $BOARD"
echo ""

if [ ! -f "$PAYLOAD_BIN" ]; then
  echo "[1/3] Generating signed SPI Flash Wasm payload..."
  python3 -B "$DEMO_DIR/scripts/pack_flash_image.py"
fi

if [ ! -f "$FS_FILE" ]; then
  echo "NOTE: Bitstream '$FS_FILE' not yet built on this host."
  echo "      Run Gowin EDA first on a workstation with gw_sh:"
  echo "        cd $DEMO_DIR && gw_sh scripts/build_gowin_flash.tcl"
  echo ""
  echo "      Or open '$DEMO_DIR/tang_console_138k_demo.gprj' in Gowin EDA GUI,"
  echo "      click 'Run All', and then program using Gowin Programmer:"
  echo "        Access Mode : External Flash Mode"
  echo "        Operation   : exFlash Erase, Program through GAO-Bridge 5A"
  echo "        File Name   : impl/pnr/tang_console_138k_demo.fs (Start Addr: 0x000000)"
  echo "      Optional Wasm Persistence Slot:"
  echo "        File Name   : build/flash_payload_0x400000.bin   (Start Addr: 0x400000)"
  exit 1
fi

if command -v openFPGALoader >/dev/null 2>&1; then
  echo "[2/3] Burning FPGA Bitstream to external SPI Flash via openFPGALoader..."
  openFPGALoader -b "$BOARD" -f --verify "$FS_FILE"
  echo "[3/3] Burning signed W3C Wasm container manifest at SPI Flash 0x00400000..."
  openFPGALoader -b "$BOARD" --external-flash -o 0x00400000 --verify "$PAYLOAD_BIN"
  echo "PASS: Tang Console 138K SPI Flash programmed & verified! Power-cycle board to boot."
elif command -v programmer_cli >/dev/null 2>&1; then
  echo "[2/3] Burning FPGA Bitstream via Gowin programmer_cli (GAO-Bridge 5A)..."
  programmer_cli --device GW5AST-138B --operation_index 5 --fsFile "$FS_FILE"
  echo "PASS: Bitstream burned to external SPI Flash! Reboot board to start demo."
else
  echo "ERROR: Neither 'openFPGALoader' nor 'programmer_cli' found in PATH."
  echo "Install openFPGALoader (brew install openfpgaloader / apt install openfpgaloader)"
  echo "or flash '$FS_FILE' using Gowin Programmer GUI:"
  echo "  Operation: exFlash Erase, Program through GAO-Bridge 5A"
  exit 2
fi
