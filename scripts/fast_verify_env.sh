#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# scripts/fast_verify_env.sh
# Cross-worktree verification acceleration environment for MosaicRV.
# Usage: source scripts/fast_verify_env.sh [single|multi]
#   single : 1 active host build (BUILD_JOBS=8, SIM_JOBS=12, SBY_JOBS=8)
#   multi  : 2-4 concurrent swarm workers (BUILD_JOBS=4, SIM_JOBS=8, SBY_JOBS=6)
# ============================================================================

MOSAIC_ACCEL_MODE="${1:-multi}"

if [ -d "/opt/homebrew/opt/ccache/libexec" ]; then
  case ":${PATH}:" in
    *":/opt/homebrew/opt/ccache/libexec:"*) ;;
    *) export PATH="/opt/homebrew/opt/ccache/libexec:${PATH}" ;;
  esac
fi

# Shared cache across main workspace and all git worktrees (zero provenance drift)
export CCACHE_DIR="${CCACHE_DIR:-/Users/flare/MosaicRV/build/.ccache}"
export CCACHE_BASEDIR="${CCACHE_BASEDIR:-/Users/flare}"
export CCACHE_NOHASHDIR=1
export CCACHE_SLOPPINESS="time_macros,include_file_mtime"
mkdir -p "${CCACHE_DIR}" 2>/dev/null || true

# Fast Verilator C++ compilation profile:
# Smaller split chunks (~350 MB peak RAM per clang++ vs ~2 GB monolithic)
# + -O1 hot / -O0 cold cuts compile wall time ~2.5x without altering RTL semantics.
export VERILATOR_FAST_SPLIT="--output-split 15000 --output-split-cfuncs 500"
export VERILATOR_FAST_MAKEFLAGS="OPT_FAST=-O1 OPT_SLOW=-O0"

if [ "${MOSAIC_ACCEL_MODE}" = "single" ]; then
  export MOSAIC_BUILD_JOBS=8
  export MOSAIC_SIM_JOBS=12
  export MOSAIC_SBY_JOBS=8
  export JOBS=6
  export BUILD_JOBS=4
else
  export MOSAIC_BUILD_JOBS=4
  export MOSAIC_SIM_JOBS=8
  export MOSAIC_SBY_JOBS=6
  export JOBS=4
  export BUILD_JOBS=4
fi

mosaic_verilator_fast() {
  verilator --cc --exe --build \
    -j "${MOSAIC_BUILD_JOBS}" --build-jobs "${MOSAIC_BUILD_JOBS}" \
    --output-split 15000 --output-split-cfuncs 500 \
    -MAKEFLAGS "${VERILATOR_FAST_MAKEFLAGS}" \
    "$@"
}

mosaic_ccache_stats() {
  if command -v ccache >/dev/null 2>&1; then
    ccache -s
  else
    echo "ccache not installed"
  fi
}
