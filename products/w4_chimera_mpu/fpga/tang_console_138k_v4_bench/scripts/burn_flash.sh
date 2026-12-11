#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# burn_flash.sh -- Turnkey SRAM & SPI Flash Programmer for Sipeed Tang Console
# 138K (`GW5AST-LV138PG484AC1/I0`, JTAG IDCODE `0x1081b`, Winbond `W25Q64`
# JEDEC `0xef4017` 64 Mbit / 8 MiB SPI Flash).
#
# Usage:
#   ./scripts/burn_flash.sh --sram  [path/to/bitstream.fs]
#   ./scripts/burn_flash.sh --flash [path/to/bitstream.fs]
#   ./scripts/burn_flash.sh --flash --with-payload [path/to/bitstream.fs] [payload.bin]
#
# Notes:
#   * Open-source `gowin_pack` `.fs` bitstreams (`build/oss/tang_console_138k_demo_top.fs`)
#     embed the complete 64 KiB RV64IMA RTOS + 3D Wasm + attack payloads directly
#     inside initialized BSRAM (`INIT_RAM`), so burning ONLY the `.fs` gives full
#     standalone power-cycle persistence on the 8 MiB W25Q64 (`0x000000..0x4EC000`).
#   * Pass `--with-payload` only with compressed (<4 MiB) Gowin EDA `.fs` builds
#     or a payload offset (`PAYLOAD_OFFSET=0x00600000`) beyond the bitstream end.
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEMO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OSS_CAD_BIN="${OSS_CAD_BIN:-/Users/flare/mosaic-ref/eda/oss-cad-suite/bin}"
if [ -d "${OSS_CAD_BIN}" ]; then
  export PATH="${OSS_CAD_BIN}:${PATH}"
fi

MODE="flash"
WITH_PAYLOAD=0
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --sram)         MODE="sram" ;;
    --flash)        MODE="flash" ;;
    --with-payload) WITH_PAYLOAD=1 ;;
    *)              ARGS+=("$arg") ;;
  esac
done

DEFAULT_FS="$DEMO_DIR/impl/pnr/tang_console_138k_v4.fs"
if [ ! -f "$DEFAULT_FS" ] && [ -f "$DEMO_DIR/build/oss/tang_console_138k_demo_top.fs" ]; then
  DEFAULT_FS="$DEMO_DIR/build/oss/tang_console_138k_demo_top.fs"
fi

FS_FILE="${ARGS[0]:-$DEFAULT_FS}"
PAYLOAD_BIN="${ARGS[1]:-$DEMO_DIR/build/flash_payload_0x400000.bin}"
XIP_FW_BIN="${XIP_FW_BIN:-$DEMO_DIR/build/fw/firmware_flash.bin}"
PAYLOAD_OFFSET="${PAYLOAD_OFFSET:-0x00580000}"
XIP_FW_OFFSET="${XIP_FW_OFFSET:-0x00600000}"
BOARD="${TANG_BOARD:-tangconsole}"
JTAG_FREQ="${JTAG_FREQ:-2000000}"

echo "========================================================================"
echo " Tang Console 138K Chimera-Nano Demo — Hardware Programmer (${MODE})"
echo "========================================================================"
echo " Bitstream (.fs)     : $FS_FILE"
echo " Board Profile       : $BOARD"
if [ "$WITH_PAYLOAD" -eq 1 ]; then
  echo " Wasm Flash Payload  : $PAYLOAD_BIN (@ ${PAYLOAD_OFFSET})"
fi
echo ""

if [ ! -f "$FS_FILE" ]; then
  echo "ERROR: Bitstream '$FS_FILE' not found."
  echo "Build with open-source oss-cad-suite:"
  echo "  make -C $DEMO_DIR oss-bitstream"
  echo "Or build with Gowin EDA:"
  echo "  cd $DEMO_DIR && gw_sh scripts/build_gowin_flash.tcl"
  exit 1
fi

if ! command -v openFPGALoader >/dev/null 2>&1; then
  if command -v programmer_cli >/dev/null 2>&1 && [ "$MODE" = "flash" ]; then
    echo "Burning FPGA Bitstream via Gowin programmer_cli (GAO-Bridge 5A)..."
    programmer_cli --device GW5AST-138B --operation_index 5 --fsFile "$FS_FILE"
    exit 0
  fi
  echo "ERROR: 'openFPGALoader' not found in PATH (OSS_CAD_BIN=${OSS_CAD_BIN})." >&2
  exit 2
fi

if [ "$MODE" = "sram" ]; then
  echo "[1/1] Loading volatile SRAM via openFPGALoader -b ${BOARD} --freq ${JTAG_FREQ}..."
  openFPGALoader -b "$BOARD" --freq "$JTAG_FREQ" "$FS_FILE"
  echo "PASS: Volatile SRAM loaded! Open UART (/dev/cu.usbserial-* @ 115200 8N1)."
else
  echo "[1/3] Burning & verifying FPGA Bitstream in Winbond W25Q64 SPI Flash (0x000000)..."
  openFPGALoader -b "$BOARD" --freq "$JTAG_FREQ" -f --verify "$FS_FILE"
  if [ "$WITH_PAYLOAD" -eq 1 ]; then
    if [ ! -f "$PAYLOAD_BIN" ]; then
      python3 -B "$DEMO_DIR/scripts/pack_flash_image.py"
    fi
    echo "[2/3] Burning signed CHM5 Wasm payload at SPI Flash ${PAYLOAD_OFFSET}..."
    openFPGALoader -b "$BOARD" --freq "$JTAG_FREQ" -f -o "$PAYLOAD_OFFSET" --verify "$PAYLOAD_BIN"
    if [ -f "$XIP_FW_BIN" ]; then
      echo "[3/3] Burning MRV4 Hardware XIP firmware at SPI Flash ${XIP_FW_OFFSET}..."
      openFPGALoader -b "$BOARD" --freq "$JTAG_FREQ" -f -o "$XIP_FW_OFFSET" --verify "$XIP_FW_BIN"
    fi
  fi
  echo "[RELOAD] Triggering cold reload from external SPI Flash (openFPGALoader -b ${BOARD} --freq ${JTAG_FREQ} -r)..."
  openFPGALoader -b "$BOARD" --freq "$JTAG_FREQ" -r
  sleep 5.0
  openFPGALoader -b "$BOARD" -r
  echo "PASS: Tang Console 138K SPI Flash programmed, verified, and booted!"
fi
