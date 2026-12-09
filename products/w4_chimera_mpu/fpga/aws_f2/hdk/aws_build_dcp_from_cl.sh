#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# AWS EC2 F2 HDK DCP Build Entrypoint for `cl_mosaicrv` (Dec 12-17 Cloud Window).
#
# Strictly conforms to official AWS FPGA F2 HDK (`aws-fpga` `f2` branch):
#   aws_build_dcp_from_cl.py --cl cl_mosaicrv --clock_recipe_a A1 ...
#
# Usage on AWS FPGA Developer AMI (Vivado 2024.2 + aws-fpga f2 branch):
#   source $AWS_FPGA_REPO_DIR/hdk_setup.sh
#   ./hdk/aws_build_dcp_from_cl.sh [--cl-profile <profile>] \
#       [--clock_recipe_a A1] [--mode small_shell] [--aws_clk_gen] [--dry-run]
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export CL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROD_DIR="$(cd "${CL_DIR}/../.." && pwd)"
REPO_ROOT="$(cd "${PROD_DIR}/../.." && pwd)"

CL_NAME="${CL_NAME:-cl_mosaicrv}"
CL_PROFILE="${CL_PROFILE:-W4_STD_PROD}"
CLOCK_A="${CLOCK_RECIPE_A:-A1}"
CLOCK_B="${CLOCK_RECIPE_B:-B2}"
CLOCK_C="${CLOCK_RECIPE_C:-C0}"
CLOCK_HBM="${CLOCK_RECIPE_HBM:-H2}"
SHELL_MODE="${F2_SHELL_MODE:-small_shell}"
USE_AWS_CLK_GEN=0
PLACE_DIRECTIVE=""
PHY_OPT_DIRECTIVE=""
ROUTE_DIRECTIVE=""
DRY_RUN=0
SIMULATE_HDK_PY=""
EXTRA_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./hdk/aws_build_dcp_from_cl.sh [options] [-- <extra aws_build_dcp_from_cl.py args>]
  --cl <name>                 Custom Logic name (default: cl_mosaicrv)
  --cl-profile <profile>      W4_STD_PROD, W4_F2_BRINGUP, W4_POD_F2, or W8_POD_F2
  --clock_recipe_a <A0|A1|A2> AWS F2 Clock Group A recipe (default: A1, clk_main_a0=250 MHz)
  --clock_recipe_b <B0..B5>   AWS F2 Clock Group B recipe (default: B2)
  --clock_recipe_c <C0..C3>   AWS F2 Clock Group C recipe (default: C0)
  --clock_recipe_hbm <H0..H5> AWS F2 HBM clock recipe (default: H2)
  --mode <small_shell|xdma_shell> AWS F2 Shell mode (default: small_shell)
  --aws_clk_gen               Enable AWS_CLK_GEN IP flag for derived clocks
  --place <directive>         Optional Vivado place_design directive
  --phy_opt <directive>       Optional Vivado phys_opt_design directive
  --route <directive>         Optional Vivado route_design directive
  --dry-run                   Generate manifest/env & print exact build command without running Vivado
  --simulate-hdk-py <path>    (Dry-run testing) Override path to aws_build_dcp_from_cl.py
  -h, --help                  Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cl)
      CL_NAME="$2"; shift 2 ;;
    --cl=*)
      CL_NAME="${1#*=}"; shift ;;
    --cl-profile)
      CL_PROFILE="$2"; shift 2 ;;
    --cl-profile=*)
      CL_PROFILE="${1#*=}"; shift ;;
    --clock_recipe_a)
      CLOCK_A="$2"; shift 2 ;;
    --clock_recipe_a=*)
      CLOCK_A="${1#*=}"; shift ;;
    --clock_recipe_b)
      CLOCK_B="$2"; shift 2 ;;
    --clock_recipe_b=*)
      CLOCK_B="${1#*=}"; shift ;;
    --clock_recipe_c)
      CLOCK_C="$2"; shift 2 ;;
    --clock_recipe_c=*)
      CLOCK_C="${1#*=}"; shift ;;
    --clock_recipe_hbm)
      CLOCK_HBM="$2"; shift 2 ;;
    --clock_recipe_hbm=*)
      CLOCK_HBM="${1#*=}"; shift ;;
    --mode)
      SHELL_MODE="$2"; shift 2 ;;
    --mode=*)
      SHELL_MODE="${1#*=}"; shift ;;
    --aws_clk_gen)
      USE_AWS_CLK_GEN=1; shift ;;
    --place)
      PLACE_DIRECTIVE="$2"; shift 2 ;;
    --phy_opt)
      PHY_OPT_DIRECTIVE="$2"; shift 2 ;;
    --route)
      ROUTE_DIRECTIVE="$2"; shift 2 ;;
    --dry-run)
      DRY_RUN=1; shift ;;
    --simulate-hdk-py)
      SIMULATE_HDK_PY="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift
      EXTRA_ARGS+=("$@")
      break ;;
    *)
      echo "ERROR: unknown option '$1' (use --help for usage)" >&2
      exit 2 ;;
  esac
done

# Fail-closed validation of CL_PROFILE, CLOCK_RECIPE_A, SHELL_MODE, and CL_NAME
case "${CL_PROFILE}" in
  W4_STD_PROD)   CL_PROFILE_ID=0 ;;
  W4_F2_BRINGUP) CL_PROFILE_ID=1 ;;
  W4_POD_F2)     CL_PROFILE_ID=2 ;;
  W8_POD_F2)     CL_PROFILE_ID=3 ;;
  *)
    echo "ERROR: invalid --cl-profile '${CL_PROFILE}'" >&2
    exit 2 ;;
esac

case "${CLOCK_A}" in
  A0) CLOCK_RECIPE_A_ID=0 ;;
  A1) CLOCK_RECIPE_A_ID=1 ;;
  A2) CLOCK_RECIPE_A_ID=2 ;;
  *)
    echo "ERROR: invalid --clock_recipe_a '${CLOCK_A}' (official AWS F2 Clock Group A recipes: A0, A1, A2)" >&2
    exit 2 ;;
esac

case "${SHELL_MODE}" in
  small_shell|xdma_shell) ;;
  *)
    echo "ERROR: invalid --mode '${SHELL_MODE}' (expected small_shell or xdma_shell)" >&2
    exit 2 ;;
esac

if [[ "${CL_NAME}" == "A0" || "${CL_NAME}" == "A1" || "${CL_NAME}" == "A2" ]]; then
  echo "ERROR: --cl received clock recipe '${CL_NAME}' instead of Custom Logic name (expected cl_mosaicrv)" >&2
  exit 2
fi

CL_GIT_SHA="$(git -C "${REPO_ROOT}" rev-parse --short=8 HEAD 2>/dev/null || echo 00000000)"
export CL_NAME CL_PROFILE CL_PROFILE_ID CL_GIT_SHA
export CLOCK_RECIPE_A="${CLOCK_A}"
export CLOCK_RECIPE_A_ID

echo "=== [1/3] Generating ${CL_PROFILE} RTL Manifest (GIT_SHA=0x${CL_GIT_SHA}, CLOCK_RECIPE_A=${CLOCK_A} @ 250 MHz) ==="
if [[ "${CL_PROFILE}" == "W4_STD_PROD" ]]; then
  MANIFEST_OUT="${PROD_DIR}/build/sku_W4_STD_PROD"
  python3 "${PROD_DIR}/scripts/gen_product_manifest.py" --sku W4_STD_PROD --out "${MANIFEST_OUT}"
elif [[ "${CL_PROFILE}" == "W4_F2_BRINGUP" ]]; then
  MANIFEST_OUT="${CL_DIR}/build/profile_W4_F2_BRINGUP"
  python3 "${CL_DIR}/scripts/gen_f2_bringup_manifest.py" --out "${MANIFEST_OUT}"
else
  MANIFEST_OUT="${CL_DIR}/build/profile_${CL_PROFILE}"
  python3 "${CL_DIR}/scripts/gen_f2_pod_manifest.py" --profile "${CL_PROFILE}" --out "${MANIFEST_OUT}"
fi
EXPECTED_CFG_HASH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["hw_cfg_hash64_hex"].removeprefix("0x"))' "${MANIFEST_OUT}/sku_identity.json")"
export EXPECTED_CFG_HASH
export CL_MANIFEST_DIR="${MANIFEST_OUT}"

# Resolve official AWS F2 HDK build script path
HDK_BUILD_PY=""
if [[ -n "${SIMULATE_HDK_PY}" ]]; then
  HDK_BUILD_PY="${SIMULATE_HDK_PY}"
elif [[ -n "${HDK_SHELL_DIR:-}" && -f "${HDK_SHELL_DIR}/build/scripts/aws_build_dcp_from_cl.py" ]]; then
  HDK_BUILD_PY="${HDK_SHELL_DIR}/build/scripts/aws_build_dcp_from_cl.py"
elif [[ -n "${HDK_DIR:-}" && -f "${HDK_DIR}/common/shell_stable/build/scripts/aws_build_dcp_from_cl.py" ]]; then
  HDK_BUILD_PY="${HDK_DIR}/common/shell_stable/build/scripts/aws_build_dcp_from_cl.py"
fi

if [[ -n "${HDK_BUILD_PY}" ]]; then
  BUILD_CMD=(
    python3 "${HDK_BUILD_PY}"
    --cl "${CL_NAME}"
    --mode "${SHELL_MODE}"
    --clock_recipe_a "${CLOCK_A}"
    --clock_recipe_b "${CLOCK_B}"
    --clock_recipe_c "${CLOCK_C}"
    --clock_recipe_hbm "${CLOCK_HBM}"
  )
  if [[ "${USE_AWS_CLK_GEN}" -eq 1 ]]; then
    BUILD_CMD+=(--aws_clk_gen)
  fi
  if [[ -n "${PLACE_DIRECTIVE}" ]]; then
    BUILD_CMD+=(--place "${PLACE_DIRECTIVE}")
  fi
  if [[ -n "${PHY_OPT_DIRECTIVE}" ]]; then
    BUILD_CMD+=(--phy_opt "${PHY_OPT_DIRECTIVE}")
  fi
  if [[ -n "${ROUTE_DIRECTIVE}" ]]; then
    BUILD_CMD+=(--route "${ROUTE_DIRECTIVE}")
  fi
  if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
    BUILD_CMD+=("${EXTRA_ARGS[@]}")
  fi
  MODE_DESC="Official AWS F2 HDK DCP Build"
else
  BUILD_CMD=(
    vivado -mode batch -source "${SCRIPT_DIR}/synth_cl_mosaicrv.tcl"
  )
  MODE_DESC="Standalone Out-of-Context Vivado 2024.2 DCP Flow"
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo "=== [2/3] DRY-RUN (${MODE_DESC}) ==="
  echo "DRY_RUN_ENV: CL_NAME=${CL_NAME} CL_PROFILE=${CL_PROFILE} CL_PROFILE_ID=${CL_PROFILE_ID} CL_GIT_SHA=0x${CL_GIT_SHA} EXPECTED_CFG_HASH=0x${EXPECTED_CFG_HASH} CLOCK_RECIPE_A=${CLOCK_A} SHELL_MODE=${SHELL_MODE}"
  printf 'DRY_RUN_CMD:'
  printf ' %q' "${BUILD_CMD[@]}"
  printf '\n'
  echo "=== [3/3] Dry-Run Complete (Vivado NOT executed locally) ==="
  exit 0
fi

if ! command -v vivado >/dev/null 2>&1; then
  echo "ERROR: Vivado 2024.2 not found on PATH. Run on AWS EC2 FPGA Developer AMI (or pass --dry-run locally)." >&2
  exit 1
fi

VIVADO_VER="$(vivado -version | head -n 1)"
if [[ "${VIVADO_VER}" != *"2024.2"* ]]; then
  echo "ERROR: Vivado version lock requires 2024.2; detected: ${VIVADO_VER}" >&2
  exit 1
fi

echo "=== [2/3] Invoking ${MODE_DESC} (cl=${CL_NAME}, profile=${CL_PROFILE}, clock_recipe_a=${CLOCK_A}, mode=${SHELL_MODE}) ==="
"${BUILD_CMD[@]}"

echo "=== [3/3] DCP Build Complete ==="
