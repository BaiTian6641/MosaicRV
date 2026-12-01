#!/usr/bin/env bash
# Reproducible 0-DRC / 0-Hold OpenROAD + OpenRCX SPEF P&R Runner -- Nangate45 (45nm)
# Usage:
#   ./run_pnr.sh                         # run full assembled W1 MCU + Wishbone B4 on Nangate45
#   ./run_pnr.sh w1_mosaic_mcu_wb_macro  # run full assembled W1 MCU + Wishbone B4
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACRO="${1:-w1_mosaic_mcu_wb_macro}"
THREADS="${THREADS:-4}"
exec python3 "${SCRIPT_DIR}/../scripts/run_130nm_pnr.py" \
  --pdk nangate45 --macro "${MACRO}" --threads "${THREADS}"
