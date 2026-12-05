# SPDX-License-Identifier: Apache-2.0
# AWS EC2 F2 HDK Vivado Synthesis Entrypoint (`synth_cl_mosaicrv.tcl`)
#
# Enforces locked Vivado 2024.2 + VU47P (`xcvu47p-fsvh2892-2-e`) + W4_STD_PROD
# RTL closure and writes the post-synthesis DCP for AWS F2 HDK place & route.

set expected_vivado "2024.2"
set actual_vivado   [version -short]
if { ![string match "${expected_vivado}*" $actual_vivado] } {
    puts "ERROR: Vivado version lock violation! Expected ${expected_vivado}*, got ${actual_vivado}."
    exit 1
}

if { ![info exists ::env(CL_DIR)] } {
    puts "ERROR: CL_DIR must be set to products/w4_chimera_mpu/fpga/aws_f2"
    exit 1
}
set CL_DIR   $::env(CL_DIR)
set PROD_DIR [file normalize "${CL_DIR}/../.."]
set REPO_DIR [file normalize "${PROD_DIR}/../.."]
set GEN_DIR  "${PROD_DIR}/build/sku_W4_STD_PROD/rtl"

if { ![file isdirectory $GEN_DIR] } {
    puts "ERROR: Missing generated SKU manifest headers in ${GEN_DIR}. Run gen_product_manifest.py --sku W4_STD_PROD first."
    exit 1
}

set PART "xcvu47p-fsvh2892-2-e"
set OUT_DIR "${CL_DIR}/build/vivado_dcp"
file mkdir $OUT_DIR

set INC_DIRS [list \
    $GEN_DIR \
    "${REPO_DIR}/rtl/common" \
    "${REPO_DIR}/rtl/core" \
    "${PROD_DIR}/rtl" \
    "${PROD_DIR}/bus" \
    $CL_DIR \
    "${CL_DIR}/hdk" \
]

# Read core packages + W4_STD_PROD RTL + cl_mosaicrv F2 shell wrapper
read_verilog -sv "${CL_DIR}/hdk/cl_mosaicrv_defines.vh"
read_verilog -sv "${REPO_DIR}/rtl/core/mosaic_pkg.sv"
read_verilog -sv "${REPO_DIR}/rtl/core/mosaic_uop_pkg.sv"
read_verilog -sv "${PROD_DIR}/rtl/w4_chimera_mpu_pkg.sv"

foreach f [lsort [glob -nocomplain "${REPO_DIR}/rtl/common/*.sv"]] {
    read_verilog -sv $f
}
foreach f [lsort [glob -nocomplain "${REPO_DIR}/rtl/core/*.sv"]] {
    if { [string match "*_pkg.sv" $f] } { continue }
    read_verilog -sv $f
}
read_verilog -sv "${PROD_DIR}/rtl/w4_chimera_mpu_top.sv"
read_verilog -sv "${PROD_DIR}/bus/w4_chimera_mpu_axi4_bridge.sv"
read_verilog -sv "${PROD_DIR}/bus/w4_chimera_mpu_axi4_top.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv_ocl_regs.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv_axi_bridge.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv.sv"

read_xdc "${CL_DIR}/hdk/cl_mosaicrv_f2_constraints.xdc"

synth_design \
    -top cl_mosaicrv \
    -part $PART \
    -include_dirs $INC_DIRS \
    -verilog_define SYNTHESIS=1 \
    -verilog_define W4_ENFORCE_SKU_GEOM=1 \
    -verilog_define W4_DEFAULT_SKU_STD_PROD=1 \
    -mode out_of_context \
    -flatten_hierarchy rebuilt \
    -directive AlternateRoutability

write_checkpoint -force "${OUT_DIR}/cl_mosaicrv.post_synth.dcp"
report_utilization -hierarchical -file "${OUT_DIR}/cl_mosaicrv_utilization_hier.rpt"
report_timing_summary -file "${OUT_DIR}/cl_mosaicrv_timing_synth.rpt"
puts "PASS: cl_mosaicrv Vivado 2024.2 post-synth DCP written to ${OUT_DIR}/cl_mosaicrv.post_synth.dcp"
