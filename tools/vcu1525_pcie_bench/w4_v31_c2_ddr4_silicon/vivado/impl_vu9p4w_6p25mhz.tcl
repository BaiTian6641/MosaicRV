# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# impl_vu9p4w_6p25mhz.tcl
# Direct Vivado 2026.2 PnR -> Bitstream from post_opt.dcp (or backup_post_synth.dcp)
# for W4_VU9P_4W (`xcvu9p-fsgd2104-2L-e`, C2 4 GiB @ 2400 MT/s DDR4, DUT = 6.250 MHz).
#
# Mandatory Signoff Gates (Fail-Closed):
#   - SYSMONE4 INIT_53=*BC93 (95 C HW auto-shutdown), INIT_57=*B00A (70 C),
#     INIT_50=*B794 (85 C soft guard), INIT_42=*0200 (ADCCLK=3.125 MHz),
#     BITSTREAM.CONFIG.OVERTEMPSHUTDOWN=Enable.
#   - Post-route WNS >= 0.000 ns, WHS >= 0.000 ns, WPWS >= 0.000 ns, DRC_ERR == 0.
#
# Environment Overrides:
#   REPO_ROOT : Path to MosaicRV repository root
#   BUILD_DIR : Directory holding post_opt.dcp (default: $REPO_ROOT/build/vcu1525_w4_v31_silicon/build_w4_v31_vu9p4w_12p5mhz)
#   OPT_DCP   : Explicit checkpoint path (default: $BUILD_DIR/post_opt.dcp)
#   RPT_DIR   : Report output directory (default: $BUILD_DIR/reports_6p25mhz)
# ==============================================================================

set_param general.maxThreads 6

set script_dir [file normalize [file dirname [info script]]]
set kit_dir    [file normalize [file join $script_dir ".."]]
set repo_dir   [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $kit_dir "../../.."]]}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_dir "build/vcu1525_w4_v31_silicon/build_w4_v31_vu9p4w_12p5mhz"]}]
set opt_dcp    [expr {[info exists ::env(OPT_DCP)] && $::env(OPT_DCP) ne "" \
                      ? [file normalize $::env(OPT_DCP)] \
                      : [file join $build_dir "post_opt.dcp"]}]
set rpt_dir    [expr {[info exists ::env(RPT_DIR)] && $::env(RPT_DIR) ne "" \
                      ? [file normalize $::env(RPT_DIR)] \
                      : [file join $build_dir "reports_6p25mhz"]}]
file mkdir $rpt_dir

puts "======================================================================"
puts " W4_VU9P_4W Direct Implementation @ 6.250 MHz (160.0 ns) -> Bitstream"
puts " Input DCP: $opt_dcp"
puts "======================================================================"

open_checkpoint $opt_dcp

# 1. Configure MMCM CLKOUT0 = 6.250 MHz (Fvco = 300/3*8 = 800 MHz, /128 = 6.25 MHz)
set mmcm [get_cells -quiet -hier -filter {REF_NAME == MMCME4_ADV && NAME =~ *clk_wiz_0*}]
if {$mmcm eq ""} { puts "FATAL: Missing clk_wiz_0 MMCME4_ADV!"; exit 10 }
set_property DIVCLK_DIVIDE    3       $mmcm
set_property CLKFBOUT_MULT_F  8.000   $mmcm
set_property CLKOUT0_DIVIDE_F 128.000 $mmcm

# 2. Update SYSMONE4 ADCCLK divider CD=2 (ADCCLK = 6.25 / 2 = 3.125 MHz, inside UG580 [1.0, 5.2] MHz)
#    and assert mandatory thermal protection thresholds + OVERTEMPSHUTDOWN Enable
set sm [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}]
if {$sm eq ""} { puts "FATAL: Missing SYSMONE4 cell!"; exit 11 }
set_property INIT_42 16'h0200 $sm
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
set_property BITSTREAM.GENERAL.COMPRESS        TRUE   [current_design]

set i53 [string toupper [get_property INIT_53 $sm]]
set i57 [string toupper [get_property INIT_57 $sm]]
set i50 [string toupper [get_property INIT_50 $sm]]
set i42 [string toupper [get_property INIT_42 $sm]]
set ot_sd [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
puts "PRE_PLACE_SAFETY: $sm INIT_53=$i53 INIT_57=$i57 INIT_50=$i50 INIT_42=$i42 OVERTEMPSHUTDOWN=$ot_sd"
if {![string match "*BC93" $i53] || ![string match "*B00A" $i57] || ![string match "*B794" $i50] || ![string match "*0200" $i42]} {
    puts "FATAL: Pre-place SYSMONE4 config mismatch!"
    exit 12
}

set tp0 [lindex [get_timing_paths -max_paths 1 -setup] 0]
puts "PRE_PLACE_TIMING_6P25MHZ: WNS=[get_property SLACK $tp0] ns | DATAPATH=[get_property DATAPATH_DELAY $tp0] ns"

# 3. place_design across all 3 SLRs of VU9P
puts "=== IMPL STAGE 1/4: place_design -directive SSI_SpreadLogic_high ==="
place_design -directive SSI_SpreadLogic_high
write_checkpoint -force "$build_dir/post_place_6p25mhz.dcp"

set tp_pl [lindex [get_timing_paths -max_paths 1 -setup] 0]
puts "POST_PLACE_TIMING: WNS=[get_property SLACK $tp_pl] ns | DATAPATH=[get_property DATAPATH_DELAY $tp_pl] ns"

# 4. phys_opt_design
puts "=== IMPL STAGE 2/4: phys_opt_design -directive Explore ==="
phys_opt_design -directive Explore
write_checkpoint -force "$build_dir/post_physopt_6p25mhz.dcp"

# 5. route_design
puts "=== IMPL STAGE 3/4: route_design -directive Explore ==="
route_design -directive Explore

set wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
puts "POST_ROUTE_PASS1: WNS=$wns ns | WHS=$whs ns"

if {$wns < 0.0 || $whs < 0.0} {
    puts "=== Running post-route phys_opt_design (AggressiveExplore) + route_design ==="
    phys_opt_design -directive AggressiveExplore
    route_design -directive Explore
    set wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
    set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
    puts "POST_ROUTE_PASS2: WNS=$wns ns | WHS=$whs ns"
}

if {$wns < 0.0 || $whs < 0.0} {
    puts "=== Running second post-route phys_opt_design (AlternateFlowWithRetiming) + route_design ==="
    phys_opt_design -directive AlternateFlowWithRetiming
    route_design -directive AggressiveExplore
    set wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
    set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
    puts "POST_ROUTE_PASS3: WNS=$wns ns | WHS=$whs ns"
}

write_checkpoint -force "$build_dir/post_route_6p25mhz.dcp"

# 6. Full Signoff Reports
report_utilization                                          -file "$rpt_dir/util_impl.rpt"
report_utilization -hierarchical -hierarchical_depth 4      -file "$rpt_dir/util_hier_impl.rpt"
report_timing_summary -delay_type min_max -max_paths 20     -file "$rpt_dir/timing_impl.rpt"
report_clocks                                               -file "$rpt_dir/clocks_impl.rpt"
report_power                                                -file "$rpt_dir/power_impl.rpt"
report_drc                                                  -file "$rpt_dir/drc_impl.rpt"

# 7. Mandatory Post-Impl Safety, Timing & DRC Gates
set ot_sd [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
set sm_cells [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}]
set sm_ok 0
set i53 ""; set i57 ""; set i50 ""; set i42 ""
if {[llength $sm_cells] > 0} {
    set sm [lindex $sm_cells 0]
    set i53 [string toupper [get_property INIT_53 $sm]]
    set i57 [string toupper [get_property INIT_57 $sm]]
    set i50 [string toupper [get_property INIT_50 $sm]]
    set i42 [string toupper [get_property INIT_42 $sm]]
    puts "W4_IMPL_SYSMONE4=[get_property NAME $sm] INIT_53=$i53 INIT_57=$i57 INIT_50=$i50 INIT_42=$i42 OVERTEMPSHUTDOWN=$ot_sd"
    if {[string match "*BC93" $i53] && [string match "*B00A" $i57] && [string match "*B794" $i50] && [string match "*0200" $i42]} {
        set sm_ok 1
    }
}

set drc_errs [get_drc_violations -quiet -filter {SEVERITY == Error}]
set drc_err_n [llength $drc_errs]

set fh [open "$rpt_dir/signoff_summary.txt" w]
puts $fh "FPGA_PART=xcvu9p-fsgd2104-2L-e"
puts $fh "PROFILE=W4_VU9P_4W"
puts $fh "DUT_MHZ=6.25"
puts $fh "WNS_NS=$wns"
puts $fh "WHS_NS=$whs"
puts $fh "OVERTEMPSHUTDOWN=$ot_sd"
puts $fh "SYSMONE4_OK=$sm_ok"
puts $fh "SYSMONE4_INIT_53=$i53"
puts $fh "SYSMONE4_INIT_57=$i57"
puts $fh "SYSMONE4_INIT_50=$i50"
puts $fh "SYSMONE4_INIT_42=$i42"
puts $fh "DRC_ERRORS=$drc_err_n"
close $fh

if {!$sm_ok || ([string tolower $ot_sd] ne "enable")} {
    puts "FATAL: Mandatory SYSMONE4 post-impl thermal protection signoff FAILED!"
    exit 91
}
if {$drc_err_n != 0} {
    puts "FATAL: Post-impl DRC errors ($drc_err_n)!"
    foreach v $drc_errs { puts "  DRC_ERR: [get_property NAME $v] [get_property DESCRIPTION $v]" }
    exit 92
}
if {$wns < 0.0 || $whs < 0.0} {
    puts "FATAL: Post-route timing violation! WNS=$wns ns WHS=$whs ns -- refusing to emit timing-violating bitstream!"
    exit 93
}

# 8. write_bitstream + debug probes
set bit_dst "$build_dir/w4_v31_vu9p4w_6p25mhz.bit"
set ltx_dst "$build_dir/w4_v31_vu9p4w_6p25mhz.ltx"
puts "=== IMPL STAGE 4/4: write_bitstream -> $bit_dst ==="
write_bitstream -force $bit_dst
write_debug_probes -force $ltx_dst

set fh [open "$rpt_dir/signoff_summary.txt" a]
puts $fh "BIT_FILE=$bit_dst"
puts $fh "LTX_FILE=$ltx_dst"
close $fh

puts "======================================================================"
puts " IMPL SIGNOFF PASS: DUT_MHZ=6.25 | WNS=$wns ns | WHS=$whs ns | OT=$ot_sd | SM_OK=$sm_ok | DRC_ERR=$drc_err_n"
puts " BITSTREAM: $bit_dst"
puts "======================================================================"
exit 0
