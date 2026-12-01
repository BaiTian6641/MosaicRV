#!/usr/bin/env bash
# Reproducible 0-DRC / 0-Hold OpenROAD + OpenRCX SPEF P&R Runner -- IHP 130nm SG13G2 (ihp_sg13g2)
# Usage:
#   ./run_pnr.sh                                 # run all 9 hardened 130nm macros
#   ./run_pnr.sh w4_chimera_mpu_bus_macro        # run unified bus-exposing macro
#   ./run_pnr.sh w4_chimera_mpu_variant_axi4     # run standalone 64b AXI4 variant
#   ./run_pnr.sh w4_chimera_mpu_variant_tilelink # run standalone 64b TileLink TL-C variant
#   ./run_pnr.sh w4_chimera_mpu_variant_wishbone # run standalone 64b Wishbone B4 variant
#   ./run_pnr.sh w1_mosaic_mcu_wb_macro          # run full assembled RV64IM W1 MCU + Wishbone B4
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACRO="${1:-all}"
THREADS="${THREADS:-4}"
exec python3 "${SCRIPT_DIR}/../scripts/run_130nm_pnr.py" \
  --pdk ihp_sg13g2 --macro "${MACRO}" --threads "${THREADS}"
