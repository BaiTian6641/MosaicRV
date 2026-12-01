#!/usr/bin/env bash
# Reproducible 5-Metal 0-DRC / 0-Hold OpenROAD + OpenRCX SPEF P&R Runner -- IHP 130nm SG13CMOS5L
# Metal Stack: Strictly Metal1-Metal4 signal/clock routing + TopMetal1 PDN (NO Metal5/TopMetal2)
# Usage:
#   ./run_pnr.sh                                 # run all 5 per-bus + W1 MCU macros on ihp_sg13cmos5l
#   ./run_pnr.sh w4_chimera_mpu_bus_macro        # run unified bus-exposing macro
#   ./run_pnr.sh w4_chimera_mpu_variant_axi4     # run standalone 64b AXI4 variant
#   ./run_pnr.sh w4_chimera_mpu_variant_tilelink # run standalone 64b TileLink TL-C variant
#   ./run_pnr.sh w4_chimera_mpu_variant_wishbone # run standalone 64b Wishbone B4 variant
#   ./run_pnr.sh w4_ztso_snoop_banked            # run standalone 14-FO4 4-bank Ztso
#   ./run_pnr.sh w1_mosaic_mcu_wb_macro          # run full assembled RV64IM W1 MCU + Wishbone B4
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACRO="${1:-w4_chimera_mpu_bus_macro,w4_chimera_mpu_variant_axi4,w4_chimera_mpu_variant_tilelink,w4_chimera_mpu_variant_wishbone,w4_ztso_snoop_banked,w1_mosaic_mcu_wb_macro}"
THREADS="${THREADS:-4}"
exec python3 "${SCRIPT_DIR}/../scripts/run_130nm_pnr.py" \
  --pdk ihp_sg13cmos5l --macro "${MACRO}" --threads "${THREADS}"
