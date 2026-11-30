#!/usr/bin/env bash
# Reproducible 0-DRC OpenROAD + OpenRCX SPEF P&R Runner -- SkyWater 130nm HD (sky130hd)
# Usage:
#   ./run_pnr.sh                          # run all 5 hardened 130nm macros
#   ./run_pnr.sh w4_chimera_mpu_bus_macro # run a single macro
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACRO="${1:-all}"
THREADS="${THREADS:-4}"
exec python3 "${SCRIPT_DIR}/../scripts/run_130nm_pnr.py" \
  --pdk sky130hd --macro "${MACRO}" --threads "${THREADS}"
