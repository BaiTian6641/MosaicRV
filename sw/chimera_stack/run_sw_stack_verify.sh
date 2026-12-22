#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/run_sw_stack_verify.sh
# End-to-End Build & Live Verification Runner for W4 Chimera-Omni v3.1 Phase 6A
# Three-Domain Software Stack + Alveo U200 8 GiB DDR4 Bring-Up Kit.
#
# Runs:
#   1. Real RV64 ThunkLibs build (`chimera_thunks.S` + `chimera_thunks.c`)
#   2. Static & unit checks across Python, Bash, JSON, DTS (`dtc`), Tcl, and C
#   3. Canonical `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`, DEFAULT
#      `CHIMERA_V31_FE_EN=1, LEGACY_PVM_FE_EN=0`) Verilator builds & live runs
#      across BOTH `H0` (`USE_ICS55_HARD_SRAM=0`) AND `H1` (`USE_ICS55_HARD_SRAM=1`,
#      12 official ICS55 `.v` models under `--timing --timescale 1ns/1ps`)
#   4. Exact 0-byte `H0 == H1` diff + live `chimera_frame_report.py` report!
# ==============================================================================
set -euo pipefail

WT_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$WT_ROOT"

if [ -f scripts/fast_verify_env.sh ]; then
    source scripts/fast_verify_env.sh multi || true
fi
BUILD_JOBS="${BUILD_JOBS:-4}"
export OMP_NUM_THREADS=1

OUT_ROOT="build/w4_v31_sw_stack"
SKU_DIR="$OUT_ROOT/sku_W4_STD_PROD"
mkdir -p "$OUT_ROOT"

echo "=== [1/6] Building Real RV64 ThunkLibs Binary ==="
python3 sw/chimera_stack/thunklibs/build_thunks.py

echo "=== [2/6] Running Static & Unit Validation (Python, Bash, JSON, DTS, Tcl, 8G Manifest) ==="
python3 -m py_compile \
    sw/chimera_stack/chimera_vm/chimera_vm_launch.py \
    sw/chimera_stack/chimera_container/chimera_oci_runtime.py \
    sw/chimera_stack/thunklibs/chimera_frame_report.py \
    sw/chimera_stack/thunklibs/build_thunks.py
python3 sw/chimera_stack/chimera_vm/chimera_vm_launch.py --self-test > "$OUT_ROOT/vm_selftest.json"
python3 sw/chimera_stack/chimera_container/chimera_oci_runtime.py --self-test > "$OUT_ROOT/oci_selftest.json"
python3 sw/chimera_stack/thunklibs/chimera_frame_report.py --self-test > "$OUT_ROOT/cf_selftest.json"

bash -n sw/chimera_stack/chimera_container/register_binfmt_chimera.sh
bash -n sw/chimera_stack/u200_ddr4_bringup/run_u200_bringup.sh
bash -n sw/chimera_stack/run_sw_stack_verify.sh
bash sw/chimera_stack/chimera_container/register_binfmt_chimera.sh --dry-run > "$OUT_ROOT/binfmt_dryrun.txt"

if command -v dtc >/dev/null 2>&1; then
    dtc -I dts -O dtb -o "$OUT_ROOT/w4_v31_u200_ddr4_8g.dtb" \
        sw/chimera_stack/chimera_vm/w4_v31_u200_ddr4_8g.dts 2> "$OUT_ROOT/dtc.stderr"
    if [ -s "$OUT_ROOT/dtc.stderr" ]; then
        echo "ERROR: dtc emitted warnings:" >&2
        cat "$OUT_ROOT/dtc.stderr" >&2
        exit 1
    fi
fi

python3 - <<'PY'
import json
from pathlib import Path

for jf in [
    "sw/chimera_stack/chimera_container/seccomp_chimera_v31.json",
    "sw/chimera_stack/chimera_container/crun_libkrun_config.json",
    "sw/chimera_stack/u200_ddr4_bringup/memory_u200_ddr4_8g.json",
]:
    json.loads(Path(jf).read_text(encoding="utf-8"))

# Balanced brace/bracket/quote check for Tcl & XDC
for tf in [
    "sw/chimera_stack/u200_ddr4_bringup/build_u200_w4_v31_ddr4.tcl",
    "sw/chimera_stack/u200_ddr4_bringup/probe_ddr4_channel_cal.tcl",
    "sw/chimera_stack/u200_ddr4_bringup/u200_pcie_gen3x4_ddr4_sysmon.xdc",
]:
    txt = Path(tf).read_text(encoding="utf-8")
    # Note: build_u200_w4_v31_ddr4.tcl embeds a Python block inside `<< { ... }`
    brace = bracket = 0
    for line in txt.splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        brace += s.count("{") - s.count("}")
        bracket += s.count("[") - s.count("]")
    assert brace == 0, f"Unbalanced braces in {tf}: {brace}"
    assert bracket == 0, f"Unbalanced brackets in {tf}: {bracket}"

print("JSON & Tcl/XDC balanced syntax checks PASS")
PY

python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
    --sku W4_STD_PROD \
    --memory-map sw/chimera_stack/u200_ddr4_bringup/memory_u200_ddr4_8g.json \
    --out "$OUT_ROOT/sku_W4_U200_8G"

echo "=== [3/6] Generating Canonical W4_STD_PROD SKU Manifest ==="
if [ ! -f "$SKU_DIR/rtl/mosaic_cfg_pkg.svh" ]; then
    python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
        --sku W4_STD_PROD --out "$SKU_DIR"
fi

SRAM=/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros
MODELS=(
    "$SRAM/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/verilog/ics55_ecos_sram_64x128_m4.v"
    "$SRAM/ics55_ecos_sram_64x128_m4_ww/ics55_ecos_sram_64x128_m4_ww/verilog/ics55_ecos_sram_64x128_m4_ww.v"
    "$SRAM/ics55_ecos_sram_64x64_m4_ww/ics55_ecos_sram_64x64_m4_ww/verilog/ics55_ecos_sram_64x64_m4_ww.v"
    "$SRAM/ics55_ecos_sram_32x128_m4_vt2/ics55_ecos_sram_32x128_m4_vt2/verilog/ics55_ecos_sram_32x128_m4_vt2.v"
    "$SRAM/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/verilog/ics55_ecos_sram_256x128_m4.v"
    "$SRAM/ics55_ecos_sram_256x128_m4_vt2/ics55_ecos_sram_256x128_m4_vt2/verilog/ics55_ecos_sram_256x128_m4_vt2.v"
    "$SRAM/ics55_ecos_sram_256x128_m4_ww/ics55_ecos_sram_256x128_m4_ww/verilog/ics55_ecos_sram_256x128_m4_ww.v"
    "$SRAM/ics55_ecos_sram_256x32_m4_lp/ics55_ecos_sram_256x32_m4_lp/verilog/ics55_ecos_sram_256x32_m4_lp.v"
    "$SRAM/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/verilog/ics55_ecos_sram_256x64_m4_ww.v"
    "$SRAM/ics55_ecos_sram_128x64_m4_vt2/ics55_ecos_sram_128x64_m4_vt2/verilog/ics55_ecos_sram_128x64_m4_vt2.v"
    "$SRAM/ics55_ecos_sram_128x32_m4_ww/ics55_ecos_sram_128x32_m4_ww/verilog/ics55_ecos_sram_128x32_m4_ww.v"
    "$SRAM/ics55_ecos_sram_512x64_m4/ics55_ecos_sram_512x64_m4/verilog/ics55_ecos_sram_512x64_m4.v"
)

build_variant() {
    local tag="$1"
    local hard_sram="$2"
    local mdir="$OUT_ROOT/obj_$tag"
    mkdir -p "$mdir"
    echo "=== Building Verilator w4_chimera_mpu_top ($tag: USE_ICS55_HARD_SRAM=$hard_sram) ==="
    local extra_models=()
    if [ "$hard_sram" = "1" ]; then
        extra_models=("${MODELS[@]}")
    fi
    verilator --cc --exe --build --timing --timescale 1ns/1ps \
        -j "$BUILD_JOBS" --build-jobs "$BUILD_JOBS" \
        --output-split 15000 --output-split-cfuncs 500 \
        -MAKEFLAGS "OPT_FAST=-O1 OPT_SLOW=-O0" \
        -Wno-lint -Wno-SPECIFYIGN -Wno-BLKSEQ -Wno-WIDTH -Wno-UNOPTFLAT \
        -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN -Wno-TIMESCALEMOD \
        -Wno-DECLFILENAME -Wno-VARHIDDEN \
        -DNO_MESSAGE -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \
        -GUSE_ICS55_HARD_SRAM="$hard_sram" -GENABLE_TILE_L0=1 \
        -I"$SKU_DIR/rtl" -Iproducts/w4_chimera_mpu/rtl \
        -Iproducts/w4_chimera_mpu/nodes/icsprout55 \
        -f rtl/w4_v31_vlib.f -f rtl/w4_v31_legacy_vlib.f \
        -y products/w4_chimera_mpu/nodes/icsprout55 \
        products/w4_chimera_mpu/verify/mosaic_core_lint.vlt \
        -CFLAGS "-O2 -std=c++17 -I$WT_ROOT/sw/millicode -I$WT_ROOT/sw/chimera_stack/chimera_vm -I$WT_ROOT/sw/chimera_stack/thunklibs" \
        --top-module w4_chimera_mpu_top \
        --Mdir "$mdir" -o "sim_$tag" \
        ${extra_models[@]+"${extra_models[@]}"} \
        rtl/common/mosaic_pkg.sv \
        rtl/common/mosaic_uop_pkg.sv \
        rtl/common/mosaic_htlb_pkg.sv \
        products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
        products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \
        products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \
        products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \
        rtl/core/lsu_cache/mosaic_ztso_snoop.sv \
        rtl/core/backend/mosaic_core.sv \
        products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv \
        sw/chimera_stack/chimera_vm/chimera_vm_ctl.c \
        sw/chimera_stack/thunklibs/chimera_thunks.c \
        sim/tb/w4_v31/tb_w4_v31_sw_stack.cpp > "$OUT_ROOT/${tag}_build.log" 2>&1
}

echo "=== [4/6] Compiling H0 & H1 Verilator Binaries ==="
build_variant "H0" 0
build_variant "H1" 1

echo "=== [5/6] Running Live W4 Verilator Sims (H0 & H1) ==="
"$OUT_ROOT/obj_H0/sim_H0" --variant H0 --out "$OUT_ROOT/h0_sw_stack.json"
"$OUT_ROOT/obj_H1/sim_H1" --variant H1 --out "$OUT_ROOT/h1_sw_stack.json"

echo "=== [6/6] Verifying Exact 0-Byte H0 == H1 Parity + ChimeraFrame Report ==="
diff -u "$OUT_ROOT/h0_sw_stack.json" "$OUT_ROOT/h1_sw_stack.json"
python3 sw/chimera_stack/thunklibs/chimera_frame_report.py \
    --input-json "$OUT_ROOT/h0_sw_stack.json" \
    --out "$OUT_ROOT/chimera_frame_live_report.json"
cat "$OUT_ROOT/chimera_frame_live_report.json"

echo "ALL CHECKS PASSED: H0 == H1 0-BYTE DIFF + LIVE THREE-DOMAIN STACK VERIFIED!"
