# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# synth_cl_mosaicrv.tcl -- AWS EC2 F2 HDK Vivado 2024.2 Synthesis & OOC
# Implementation Entrypoint (`xcvu47p-fsvh2892-2-e`, Official Recipe A1 @ 250 MHz).
#
# Supports:
#   * Primary full-width target: `CL_PROFILE=W4_STD_PROD` (default)
#   * Distinct-identity VU47P bring-up fallback: `CL_PROFILE=W4_F2_BRINGUP`
#
# Automatically emits on AWS EC2 `f2.6xlarge` (Dec 12-17 cloud window):
#   * Hierarchical per-submodule utilization (`*_utilization_hier.rpt`)
#   * Flat utilization (`*_utilization.rpt`)
#   * Timing summary WNS / WHS / TNS / THS (`*_timing.rpt`)
#   * Vivado DRC report (`*_drc.rpt`)
#   * Post-synth DCP + Routed DCP (when `RUN_IMPL=1`, default `1`)
#   * Machine-readable `*_stage_status.json` with first-failure-stage capture
# ============================================================================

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

set CL_PROFILE "W4_STD_PROD"
if { [info exists ::env(CL_PROFILE)] && $::env(CL_PROFILE) ne "" } {
    set CL_PROFILE $::env(CL_PROFILE)
}
set CLOCK_RECIPE_A "A1"
if { [info exists ::env(CLOCK_RECIPE_A)] && $::env(CLOCK_RECIPE_A) ne "" } {
    set CLOCK_RECIPE_A $::env(CLOCK_RECIPE_A)
}
set CL_GIT_SHA "00000000"
if { [info exists ::env(CL_GIT_SHA)] && $::env(CL_GIT_SHA) ne "" } {
    set CL_GIT_SHA $::env(CL_GIT_SHA)
}
set EXPECTED_CFG_HASH "0000000000000000"
if { [info exists ::env(EXPECTED_CFG_HASH)] && $::env(EXPECTED_CFG_HASH) ne "" } {
    set EXPECTED_CFG_HASH $::env(EXPECTED_CFG_HASH)
}
set RUN_IMPL 1
if { [info exists ::env(RUN_IMPL)] && $::env(RUN_IMPL) ne "" } {
    set RUN_IMPL $::env(RUN_IMPL)
}

set profile_generics [list]
if { $CL_PROFILE eq "W4_STD_PROD" } {
    set CL_PROFILE_ID 0
    set GEN_DIR "${PROD_DIR}/build/sku_W4_STD_PROD/rtl"
    set EXTRA_DEFINES [list "SYNTHESIS=1" "W4_ENFORCE_SKU_GEOM=1" "W4_DEFAULT_SKU_STD_PROD=1"]
} elseif { $CL_PROFILE eq "W4_F2_BRINGUP" } {
    set CL_PROFILE_ID 1
    set GEN_DIR "${CL_DIR}/build/profile_W4_F2_BRINGUP/rtl"
    set EXTRA_DEFINES [list "SYNTHESIS=1" "W4_DEFAULT_SKU_130NM=1"]
    set profile_generics [list PMM_PMLEN16_EN=1 ENABLE_PG16K=1 ENABLE_CHIMERA_VM_FETCH=1]
} elseif { $CL_PROFILE in {W4_POD_F2 W8_POD_F2} } {
    set CL_PROFILE_ID [expr {$CL_PROFILE eq "W4_POD_F2" ? 2 : 3}]
    set GEN_DIR "${CL_DIR}/build/profile_${CL_PROFILE}/rtl"
    set EXTRA_DEFINES [list "SYNTHESIS=1" "W4_DEFAULT_SKU_130NM=1"]
    set profile_generics [list PMM_PMLEN16_EN=0 ENABLE_PG16K=0 ENABLE_CHIMERA_VM_FETCH=0]
} else {
    puts "ERROR: unsupported CL_PROFILE '${CL_PROFILE}'"
    exit 1
}

if { [info exists ::env(CL_MANIFEST_DIR)] && $::env(CL_MANIFEST_DIR) ne "" } {
    set GEN_DIR "$::env(CL_MANIFEST_DIR)/rtl"
}

if { ![file isdirectory $GEN_DIR] } {
    puts "ERROR: Missing generated manifest headers in ${GEN_DIR}. Run aws_build_dcp_from_cl.sh first."
    exit 1
}

switch -- $CLOCK_RECIPE_A {
    "A0" { set CLOCK_RECIPE_A_ID 0 }
    "A1" { set CLOCK_RECIPE_A_ID 1 }
    "A2" { set CLOCK_RECIPE_A_ID 2 }
    default {
        puts "ERROR: unsupported CLOCK_RECIPE_A '${CLOCK_RECIPE_A}' (expected A0, A1, or A2)"
        exit 1
    }
}

set PART    "xcvu47p-fsvh2892-2-e"
set OUT_DIR "${CL_DIR}/build/vivado_dcp/${CL_PROFILE}"
file mkdir $OUT_DIR

set INC_DIRS [list \
    $GEN_DIR \
    "${REPO_DIR}/rtl/common" \
    "${REPO_DIR}/rtl/core/sram" \
    "${REPO_DIR}/rtl/core/frontend" \
    "${REPO_DIR}/rtl/core/chimera" \
    "${REPO_DIR}/rtl/core/mmu" \
    "${REPO_DIR}/rtl/core/backend" \
    "${REPO_DIR}/rtl/core/fpu_vpu" \
    "${REPO_DIR}/rtl/core/lsu_cache" \
    "${REPO_DIR}/rtl/soc" \
    "${REPO_DIR}/archive/rtl_legacy_chimera" \
    "${PROD_DIR}/rtl" \
    "${PROD_DIR}/bus" \
    $CL_DIR \
    "${CL_DIR}/hdk" \
]

# Read core packages + canonical RTL + cl_mosaicrv F2 shell wrapper
read_verilog -sv "${CL_DIR}/hdk/cl_mosaicrv_defines.vh"
read_verilog -sv "${REPO_DIR}/rtl/common/mosaic_pkg.sv"
read_verilog -sv "${REPO_DIR}/rtl/common/mosaic_uop_pkg.sv"
read_verilog -sv "${REPO_DIR}/rtl/common/mosaic_htlb_pkg.sv"
read_verilog -sv "${REPO_DIR}/rtl/core/backend/mosaic_core_internal_pkg.sv"
read_verilog -sv "${PROD_DIR}/rtl/w4_chimera_mpu_pkg.sv"

foreach f [lsort [glob -nocomplain "${REPO_DIR}/rtl/common/*.sv"]] {
    if { [string match "*_pkg.sv" $f] } { continue }
    read_verilog -sv $f
}
foreach d {sram frontend chimera mmu backend fpu_vpu lsu_cache} {
    foreach f [lsort [glob -nocomplain "${REPO_DIR}/rtl/core/${d}/*.sv"]] {
        if { [string match "*_pkg.sv" $f] } { continue }
        read_verilog -sv $f
    }
}
foreach f [lsort [glob -nocomplain "${REPO_DIR}/archive/rtl_legacy_chimera/*.sv"]] {
    read_verilog -sv $f
}
read_verilog -sv "${PROD_DIR}/rtl/w4_chimera_mpu_top.sv"
read_verilog -sv "${PROD_DIR}/rtl/w4_pod_top.sv"
read_verilog -sv "${PROD_DIR}/bus/w4_chimera_mpu_axi4_bridge.sv"
read_verilog -sv "${PROD_DIR}/bus/w4_chimera_mpu_axi4_top.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv_ocl_regs.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv_axi_bridge.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv_ddr_arb.sv"
read_verilog -sv "${CL_DIR}/cl_mosaicrv.sv"

# Load official AWS F2 Recipe A1 (250.0 MHz / 4.000 ns) clocks + physical constraints
read_xdc "${CL_DIR}/hdk/cl_mosaicrv_clocks.xdc"
read_xdc "${CL_DIR}/hdk/cl_mosaicrv_f2_constraints.xdc"

set stages_completed [list]
set first_failed_stage "NONE"
set failure_message ""
set wns_ns "NA"
set whs_ns "NA"
set tns_ns "NA"
set ths_ns "NA"
set drc_errors -1
set routed_dcp_path ""

proc json_string_content {value} {
    set result ""
    foreach ch [split $value ""] {
        scan $ch %c code
        if {$code < 32 || $code == 34 || $code == 92} {
            append result [format {\u%04x} $code]
        } else {
            append result $ch
        }
    }
    return $result
}

proc write_stage_status_json {path profile profile_id sha exp_hash recipe completed failed msg wns whs tns ths drc dcp} {
    set fp [open $path "w"]
    puts $fp "{"
    puts $fp "  \"cl_name\": \"cl_mosaicrv\","
    puts $fp "  \"cl_profile\": \"${profile}\","
    puts $fp "  \"cl_profile_id\": ${profile_id},"
    puts $fp "  \"cl_git_sha\": \"0x${sha}\","
    puts $fp "  \"expected_cfg_hash\": \"0x${exp_hash}\","
    puts $fp "  \"clock_recipe_a\": \"${recipe}\","
    puts $fp "  \"clk_main_a0_mhz\": 250.0,"
    puts $fp "  \"part\": \"xcvu47p-fsvh2892-2-e\","
    puts $fp "  \"vivado_version\": \"[version -short]\","
    puts $fp "  \"stages_completed\": \"[join $completed ,]\","
    puts $fp "  \"first_failed_stage\": \"${failed}\","
    puts $fp "  \"failure_message\": \"[json_string_content $msg]\","
    puts $fp "  \"wns_ns\": \"${wns}\","
    puts $fp "  \"whs_ns\": \"${whs}\","
    puts $fp "  \"tns_ns\": \"${tns}\","
    puts $fp "  \"ths_ns\": \"${ths}\","
    puts $fp "  \"drc_errors\": ${drc},"
    puts $fp "  \"routed_dcp\": \"[json_string_content $dcp]\""
    puts $fp "}"
    close $fp
}

set synth_args [list \
    -top cl_mosaicrv \
    -part $PART \
    -include_dirs $INC_DIRS \
    -mode out_of_context \
    -flatten_hierarchy rebuilt \
    -directive AlternateRoutability \
    -generic "CL_GIT_SHA=32'h${CL_GIT_SHA}" \
    -generic "EXPECTED_CFG_HASH=64'h${EXPECTED_CFG_HASH}" \
    -generic "CL_PROFILE_ID=${CL_PROFILE_ID}" \
    -generic "CLOCK_RECIPE_A_ID=${CLOCK_RECIPE_A_ID}" \
    -generic "SYNC_PRED_SRAM=1'b1" \
]
foreach d $EXTRA_DEFINES {
    lappend synth_args -verilog_define $d
}
foreach generic $profile_generics {
    lappend synth_args -generic $generic
}

puts "=== Stage 1/5 synth_design (CL_PROFILE=${CL_PROFILE}, CLOCK_RECIPE_A=${CLOCK_RECIPE_A} @ 250 MHz) ==="
if { [catch { synth_design {*}$synth_args } err] } {
    set first_failed_stage "synth_design"
    set failure_message $err
    write_stage_status_json "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_stage_status.json" \
        $CL_PROFILE $CL_PROFILE_ID $CL_GIT_SHA $EXPECTED_CFG_HASH $CLOCK_RECIPE_A \
        $stages_completed $first_failed_stage $failure_message $wns_ns $whs_ns $tns_ns $ths_ns $drc_errors $routed_dcp_path
    puts "ERROR: synth_design failed: $err"
    exit 1
}
lappend stages_completed "synth_design"

write_checkpoint -force "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}.post_synth.dcp"
report_utilization -hierarchical -hierarchical_depth 4 -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_utilization_hier_synth.rpt"
report_utilization -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_utilization_synth.rpt"
report_timing_summary -delay_type min_max -max_paths 25 -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_timing_synth.rpt"

if { $RUN_IMPL } {
    set impl_stages [list \
        [list "opt_design"      { opt_design -directive Explore }] \
        [list "place_design"    { place_design -directive SSI_SpreadLogic_high }] \
        [list "phys_opt_design" { phys_opt_design -directive AggressiveExplore }] \
        [list "route_design"    { route_design -directive AggressiveExplore }] \
    ]
    foreach pair $impl_stages {
        set st_name [lindex $pair 0]
        set st_cmd  [lindex $pair 1]
        puts "=== Running ${st_name} (${CL_PROFILE}) ==="
        if { [catch { eval $st_cmd } err] } {
            set first_failed_stage $st_name
            set failure_message $err
            catch { report_utilization -hierarchical -hierarchical_depth 4 -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_utilization_hier_${st_name}_fail.rpt" }
            catch { report_timing_summary -delay_type min_max -max_paths 25 -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_timing_${st_name}_fail.rpt" }
            write_stage_status_json "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_stage_status.json" \
                $CL_PROFILE $CL_PROFILE_ID $CL_GIT_SHA $EXPECTED_CFG_HASH $CLOCK_RECIPE_A \
                $stages_completed $first_failed_stage $failure_message $wns_ns $whs_ns $tns_ns $ths_ns $drc_errors $routed_dcp_path
            puts "ERROR: ${st_name} failed: $err"
            exit 1
        }
        lappend stages_completed $st_name
    }

    set routed_dcp_path "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}.routed.dcp"
    write_checkpoint -force $routed_dcp_path
    report_utilization -hierarchical -hierarchical_depth 4 -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_utilization_hier_routed.rpt"
    report_utilization -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_utilization_routed.rpt"
    report_timing_summary -delay_type min_max -max_paths 25 -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_timing_routed.rpt"
    report_drc -file "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_drc_routed.rpt"

    catch { set wns_ns [get_property SLACK [get_timing_paths -max_paths 1 -setup]] }
    catch { set whs_ns [get_property SLACK [get_timing_paths -max_paths 1 -hold]] }
    catch { set drc_errors [llength [get_drc_violations -filter {SEVERITY == "Error"}]] }
}

write_stage_status_json "${OUT_DIR}/cl_mosaicrv_${CL_PROFILE}_stage_status.json" \
    $CL_PROFILE $CL_PROFILE_ID $CL_GIT_SHA $EXPECTED_CFG_HASH $CLOCK_RECIPE_A \
    $stages_completed $first_failed_stage $failure_message $wns_ns $whs_ns $tns_ns $ths_ns $drc_errors $routed_dcp_path

puts "PASS: cl_mosaicrv (${CL_PROFILE}) Vivado 2024.2 flow complete. WNS=${wns_ns} ns, WHS=${whs_ns} ns, DRC_ERR=${drc_errors}, DCP=${routed_dcp_path}"
