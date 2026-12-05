#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Synchronous Open-Source PnR Showcase Runner for MosaicRV Wave 22 Flagship Macros (Wave 23 Track 23-C)
# Targets: ihp_sg13g2 (IHP 130nm BiCMOS) & nangate45 (45nm Open Cell Library)
#
# Usage:
#   ./run_wave23_pnr.sh synth-only                            # host Yosys pre-PnR check (all 4 macros x 2 PDKs, zero Docker)
#   ./run_wave23_pnr.sh full ihp_sg13g2 all                   # full sequential OpenROAD+OpenRCX PnR (IHP SG13G2)
#   ./run_wave23_pnr.sh full nangate45 all                    # full sequential OpenROAD+OpenRCX PnR (Nangate45)
#   ./run_wave23_pnr.sh full all mosaic_smt_shared_ctrl       # single macro across both PDKs
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGE="${1:-synth-only}"
PDK="${2:-all}"
MACRO="${3:-all}"
THREADS="${THREADS:-4}"
exec python3 "${SCRIPT_DIR}/run_wave23_pnr.py" \
  --stage "${STAGE}" --pdk "${PDK}" --macro "${MACRO}" --threads "${THREADS}"
