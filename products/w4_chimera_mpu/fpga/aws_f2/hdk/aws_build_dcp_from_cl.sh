#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# AWS EC2 F2 HDK DCP Build Entrypoint for `cl_mosaicrv` (Dec 12-17 Cloud Window).
#
# Usage on AWS FPGA Developer AMI (Vivado 2024.2 + aws-fpga f2 branch):
#   source $AWS_FPGA_REPO_DIR/hdk_setup.sh
#   ./hdk/aws_build_dcp_from_cl.sh [--clock_recipe_a A1] [--strategy TIMING]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROD_DIR="$(cd "${CL_DIR}/../.." && pwd)"
CLOCK_A="${CLOCK_RECIPE_A:-A1}"
STRATEGY="${VIVADO_STRATEGY:-TIMING}"

if ! command -v vivado >/dev/null 2>&1; then
  echo "ERROR: Vivado 2024.2 not found on PATH. Run on AWS EC2 FPGA Developer AMI." >&2
  exit 1
fi

VIVADO_VER="$(vivado -version | head -n 1)"
if [[ "${VIVADO_VER}" != *"2024.2"* ]]; then
  echo "ERROR: Vivado version lock requires 2024.2; detected: ${VIVADO_VER}" >&2
  exit 1
fi

echo "=== [1/3] Generating W4_STD_PROD RTL Manifest ==="
python3 "${PROD_DIR}/scripts/gen_product_manifest.py" --sku W4_STD_PROD --out "${PROD_DIR}/build/sku_W4_STD_PROD"

if [[ -n "${HDK_SHELL_DIR:-}" && -x "${HDK_DIR}/common/shell_stable/build/scripts/aws_build_dcp_from_cl.py" ]]; then
  echo "=== [2/3] Invoking Official AWS F2 HDK DCP Build (clock_recipe_a=${CLOCK_A}, strategy=${STRATEGY}) ==="
  python3 "${HDK_DIR}/common/shell_stable/build/scripts/aws_build_dcp_from_cl.py" \
    -c "${CLOCK_A}" \
    -s "${STRATEGY}" \
    -d "${CL_DIR}" \
    "$@"
else
  echo "=== [2/3] HDK_SHELL_DIR not set; running standalone out-of-context Vivado 2024.2 DCP synth ==="
  vivado -mode batch -source "${SCRIPT_DIR}/synth_cl_mosaicrv.tcl"
fi

echo "=== [3/3] DCP Build Complete ==="
