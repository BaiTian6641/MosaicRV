# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# build_vcu1525_w4_v31_vu9p4w.tcl -- Vivado 2026.2 Synthesis Script for
# W4 Chimera-Omni v3.1 Distinct-Identity 4-Wide VU9P Bring-Up Profile
# (`W4_VU9P_4W`, `SKU=SKU_130NM`, `W=4/4/4, ROB=128, PRF=160, C=1, IQ=8,
#  ALU=2, MD=1, LQ=8, SQ=8, LSU=1, IDEC=8, L1=16KiB, MSHR=2, RAS=4,
#  BR_CKPTS=4, CHIMERA_V31_FE_EN=1, LEGACY_PVM_FE_EN=0, UVRF=1, FP80=1,
#  RVV 1.0=1, SYNC_PRED_SRAM=1, W27_CORE_WCB_EN=1, ENABLE_TILE_L0=0,
#  HIER_MMU_V31_EN=0, TLB=4x2`) on Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`)
# + Verified C2 4 GiB @ 2400 MT/s DDR4 + Mandatory SYSMONE4 Thermal Guard.
#
# Consumes canonical `rtl/w4_v31_core.f` and `rtl/w4_v31_legacy_compat.f`
# directly from `REPO_ROOT` with zero edits to core RTL.
#
# Environment Overrides:
#   REPO_ROOT  : Path to MosaicRV repository root (default: auto from script path)
#   BUILD_DIR  : Build output root (default: $REPO_ROOT/build/vcu1525_w4_v31_silicon)
#   DUT_MHZ    : Initial MMCM target frequency in MHz (default: 12.5)
#   FPGA_PART  : Target FPGA part (default: xcvu9p-fsgd2104-2L-e)
#   JOBS       : Parallel OOC BD synthesis jobs (default: 6)
# ==============================================================================

set_param general.maxThreads 4
set_param synth.maxThreads 1
set_param synth.elaboration.rodinMoreOptions "rt::set_parameter earlyMuxRestructuring false; rt::set_parameter muxRestructuring false; rt::set_parameter conditionalConstProp false"

set script_dir [file normalize [file dirname [info script]]]
set kit_dir    [file normalize [file join $script_dir ".."]]
set repo_dir   [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $kit_dir "../../.."]]}]
set build_root [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_dir "build/vcu1525_w4_v31_silicon"]}]
set gen_dir    [file join $kit_dir "profile_W4_VU9P_4W"]
set fpga_part  [expr {[info exists ::env(FPGA_PART)] && $::env(FPGA_PART) ne "" \
                      ? $::env(FPGA_PART) : "xcvu9p-fsgd2104-2L-e"}]
set jobs       [expr {[info exists ::env(JOBS)] && $::env(JOBS) ne "" ? $::env(JOBS) : 6}]

set dut_mhz 12.5
if {[info exists ::env(DUT_MHZ)] && $::env(DUT_MHZ) ne ""} {
    set dut_mhz [expr {double($::env(DUT_MHZ))}]
}
set dut_hz  [expr {int(round($dut_mhz * 1000000.0))}]
set rtc_div [expr {int(round($dut_mhz / 10.0))}]
if {$rtc_div < 1} { set rtc_div 1 }

set mhz_tag   [string map {"." "p"} [format "%.1f" $dut_mhz]]
set build_tag "w4_v31_vu9p4w_${mhz_tag}mhz"
set build_dir [file join $build_root "build_$build_tag"]
set rpt_dir   [file join $build_dir "reports"]
file mkdir $build_dir
file mkdir $rpt_dir

puts "======================================================================"
puts " W4 Chimera-Omni v3.1 VU9P 4-Wide + C2 4 GiB @ 2400 MT/s Vivado 2026.2"
puts " REPO_ROOT=$repo_dir"
puts " BUILD_DIR=$build_dir"
puts " PART=$fpga_part | DUT_MHZ=$dut_mhz ($dut_hz Hz) | RTC_DIV=$rtc_div"
puts "======================================================================"

create_project -force $build_tag "$build_dir/proj" -part $fpga_part
set_property target_language Verilog [current_project]

# ----------------------------------------------------------------------------
# 1. Vivado Block Design: Exact Verified C2 4 GiB @ 2400 MT/s + JTAG-AXI + W4
# ----------------------------------------------------------------------------
create_bd_design "c2_w4_v31_bd"
set sysclk0 [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sysclk0_300]
set_property CONFIG.FREQ_HZ 300000000 $sysclk0
set c2clk   [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0 c2_sys_clk]
set_property CONFIG.FREQ_HZ 300000000 $c2clk
set c2if    [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddr4_rtl:1.0 c2_ddr4]

set m_axil  [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M_AXIL_CTRL]
set_property -dict [list \
    CONFIG.PROTOCOL   {AXI4LITE} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.DATA_WIDTH {32} \
    CONFIG.FREQ_HZ    $dut_hz \
] $m_axil

set s_w4    [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_W4_DUT]
set_property -dict [list \
    CONFIG.PROTOCOL             {AXI4} \
    CONFIG.ADDR_WIDTH           {36} \
    CONFIG.DATA_WIDTH           {64} \
    CONFIG.ID_WIDTH             {4} \
    CONFIG.FREQ_HZ              $dut_hz \
    CONFIG.HAS_BURST            {1} \
    CONFIG.HAS_LOCK             {1} \
    CONFIG.HAS_CACHE            {1} \
    CONFIG.HAS_PROT             {1} \
    CONFIG.HAS_QOS              {1} \
    CONFIG.HAS_WSTRB            {1} \
    CONFIG.HAS_BRESP            {1} \
    CONFIG.HAS_RRESP            {1} \
    CONFIG.SUPPORTS_NARROW_BURST {1} \
    CONFIG.MAX_BURST_LENGTH     {16} \
    CONFIG.NUM_READ_OUTSTANDING {4} \
    CONFIG.NUM_WRITE_OUTSTANDING {2} \
] $s_w4

set clk_raw_out     [create_bd_port -dir O -type clk clk_raw_out]
set mmcm_locked_out [create_bd_port -dir O mmcm_locked_out]
set clk_sys_in      [create_bd_port -dir I -type clk -freq_hz $dut_hz clk_sys_in]
set_property CONFIG.ASSOCIATED_BUSIF {M_AXIL_CTRL:S_AXI_W4_DUT} $clk_sys_in
set sys_rst_out     [create_bd_port -dir O -from 0 -to 0 -type rst sys_rst_out]
set c2_cal_done     [create_bd_port -dir O c2_cal_done]

set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
set_property -dict [list \
    CONFIG.PRIM_SOURCE             {Differential_clock_capable_pin} \
    CONFIG.PRIM_IN_FREQ            {300.000} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ [format "%.3f" $dut_mhz] \
    CONFIG.CLKOUT1_DRIVES          {No_buffer} \
    CONFIG.USE_RESET               {false} \
] $clk_wiz_0

set rst0   [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst0]
set rst_c2 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_c2]

set jtag_axi_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0]
set_property -dict [list CONFIG.PROTOCOL {0} CONFIG.M_AXI_DATA_WIDTH {64} CONFIG.M_AXI_ADDR_WIDTH {64}] $jtag_axi_0

# Exact Verified Golden C2 32-bit (4 GiB) @ 2400 MT/s Configuration
set ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr4_c2]
set_property -dict [list \
    CONFIG.C0_DDR4_BOARD_INTERFACE     {Custom} \
    CONFIG.C0_CLOCK_BOARD_INTERFACE    {Custom} \
    CONFIG.C0.DDR4_MemoryType          {Components} \
    CONFIG.C0.DDR4_MemoryPart          {MT40A1G8WE-075E} \
    CONFIG.C0.DDR4_DataWidth           {32} \
    CONFIG.C0.DDR4_TimePeriod          {833} \
    CONFIG.C0.DDR4_InputClockPeriod    {3332} \
    CONFIG.C0.DDR4_CasLatency          {17} \
    CONFIG.C0.DDR4_CasWriteLatency     {12} \
    CONFIG.C0.DDR4_AxiSelection        {true} \
    CONFIG.C0.DDR4_AxiDataWidth        {256} \
    CONFIG.C0.DDR4_AxiArbitrationScheme {RD_PRI_REG} \
    CONFIG.C0.DDR4_AxiNarrowBurst      {false} \
    CONFIG.C0.DDR4_DataMask            {DM_NO_DBI} \
] $ddr

set sc0 [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_0]
set_property -dict [list CONFIG.NUM_SI {2} CONFIG.NUM_MI {2} CONFIG.NUM_CLKS {2}] $sc0

connect_bd_intf_net $sysclk0 [get_bd_intf_pins clk_wiz_0/CLK_IN1_D]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] $clk_raw_out
connect_bd_net [get_bd_pins clk_wiz_0/locked]   $mmcm_locked_out
connect_bd_net $clk_sys_in [get_bd_pins rst0/slowest_sync_clk]
connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins rst0/ext_reset_in]
connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins rst0/dcm_locked]
connect_bd_net [get_bd_pins rst0/peripheral_reset] $sys_rst_out

connect_bd_intf_net $c2clk [get_bd_intf_pins ddr4_c2/C0_SYS_CLK]
connect_bd_intf_net [get_bd_intf_pins ddr4_c2/C0_DDR4] $c2if
connect_bd_net [get_bd_pins rst0/peripheral_reset] [get_bd_pins ddr4_c2/sys_rst]
connect_bd_net [get_bd_pins ddr4_c2/c0_init_calib_complete] $c2_cal_done
connect_bd_net [get_bd_pins ddr4_c2/c0_ddr4_ui_clk] [get_bd_pins rst_c2/slowest_sync_clk]
connect_bd_net [get_bd_pins ddr4_c2/c0_ddr4_ui_clk_sync_rst] [get_bd_pins rst_c2/ext_reset_in]
connect_bd_net [get_bd_pins rst_c2/peripheral_aresetn] [get_bd_pins ddr4_c2/c0_ddr4_aresetn]

connect_bd_net $clk_sys_in [get_bd_pins jtag_axi_0/aclk]
connect_bd_net [get_bd_pins rst0/interconnect_aresetn] [get_bd_pins jtag_axi_0/aresetn]
connect_bd_net $clk_sys_in [get_bd_pins smartconnect_0/aclk]
connect_bd_net [get_bd_pins ddr4_c2/c0_ddr4_ui_clk] [get_bd_pins smartconnect_0/aclk1]
connect_bd_net [get_bd_pins rst0/interconnect_aresetn] [get_bd_pins smartconnect_0/aresetn]

connect_bd_intf_net [get_bd_intf_pins jtag_axi_0/M_AXI] [get_bd_intf_pins smartconnect_0/S00_AXI]
connect_bd_intf_net $s_w4                               [get_bd_intf_pins smartconnect_0/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] $m_axil
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M01_AXI] [get_bd_intf_pins ddr4_c2/C0_DDR4_S_AXI]

assign_bd_address -target_address_space /jtag_axi_0/Data [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 64K -offset 0x00000000
assign_bd_address -target_address_space /jtag_axi_0/Data [get_bd_addr_segs ddr4_c2/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 4G -offset 0x000200000000
assign_bd_address -target_address_space /S_AXI_W4_DUT    [get_bd_addr_segs ddr4_c2/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 4G -offset 0x00000000
catch { exclude_bd_addr_seg [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces S_AXI_W4_DUT] -filter {NAME =~ *M_AXIL_CTRL*}] }

validate_bd_design
save_bd_design
set bd_file [get_files c2_w4_v31_bd.bd]
set_property synth_checkpoint_mode Hierarchical $bd_file
generate_target all $bd_file

# ----------------------------------------------------------------------------
# 2. Stage Certified W4 Chimera-Omni v3.1 RTL from Canonical Filelists
#    (Applies Vivado default_nettype wire staging without editing repo RTL)
# ----------------------------------------------------------------------------
set staged_root "$build_dir/rtl_staged"
proc stage_sv_file {src dst} {
    file mkdir [file dirname $dst]
    set fi [open $src "r"]; set raw [read $fi]; close $fi
    set fo [open $dst "w"]
    puts -nonewline $fo [regsub -all {`default_nettype\s+none} $raw "`default_nettype wire"]
    close $fo
    return $dst
}
proc stage_sv_dir {src_dir dst_dir} {
    file mkdir $dst_dir
    foreach f [lsort [glob -nocomplain "$src_dir/*.sv" "$src_dir/*.svh" "$src_dir/*.vh"]] {
        stage_sv_file $f "$dst_dir/[file tail $f]"
    }
}
proc stage_headers_in_dir {src_dir dst_dir} {
    file mkdir $dst_dir
    foreach f [lsort [glob -nocomplain "$src_dir/*.svh" "$src_dir/*.vh"]] {
        stage_sv_file $f "$dst_dir/[file tail $f]"
    }
}

set inc_dirs [list "$staged_root/gen_rtl"]
set sv_files [list]
stage_sv_dir "$gen_dir" "$staged_root/gen_rtl"

# Parse canonical release/w4-v3.1-unified filelists (domain-organized rtl/)
foreach flist [list "$repo_dir/rtl/w4_v31_core.f" "$repo_dir/rtl/w4_v31_legacy_compat.f"] {
    if {![file exists $flist]} {
        puts "FATAL: Canonical filelist missing: $flist"
        exit 2
    }
    set fp [open $flist "r"]
    while {[gets $fp line] >= 0} {
        set line [string trim $line]
        if {$line eq "" || [string match "//*" $line] || [string match "#*" $line]} { continue }
        if {[string match "+incdir+*" $line]} {
            set rel_dir [string range $line 8 end]
            set dst_dir "$staged_root/$rel_dir"
            stage_headers_in_dir "$repo_dir/$rel_dir" $dst_dir
            if {[lsearch -exact $inc_dirs $dst_dir] < 0} { lappend inc_dirs $dst_dir }
        } else {
            set dst_f [stage_sv_file "$repo_dir/$line" "$staged_root/$line"]
            lappend sv_files $dst_f
        }
    }
    close $fp
}

stage_sv_dir "$repo_dir/rtl/soc"                      "$staged_root/rtl/soc"
stage_sv_dir "$repo_dir/products/w4_chimera_mpu/rtl"  "$staged_root/products/w4_chimera_mpu/rtl"
stage_sv_dir "$repo_dir/products/w4_chimera_mpu/bus"  "$staged_root/products/w4_chimera_mpu/bus"
lappend inc_dirs "$staged_root/rtl/soc" \
                 "$staged_root/products/w4_chimera_mpu/rtl" \
                 "$staged_root/products/w4_chimera_mpu/bus"

set staged_sm    [stage_sv_file "$repo_dir/sw/chimera_stack/u200_ddr4_bringup/u200_sysmon_guard.sv" "$staged_root/u200_sysmon_guard.sv"]
set staged_vu9p  [stage_sv_file "$kit_dir/rtl/w4_vu9p_mpu_top.sv"        "$staged_root/w4_vu9p_mpu_top.sv"]
set staged_shell [stage_sv_file "$kit_dir/rtl/w4_vcu1525_soc_shell.sv"   "$staged_root/w4_vcu1525_soc_shell.sv"]
set staged_top   [stage_sv_file "$kit_dir/rtl/vcu1525_w4_v31_c2_top.sv"  "$staged_root/vcu1525_w4_v31_c2_top.sv"]

lappend sv_files "$staged_root/products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv"
lappend sv_files "$staged_root/rtl/soc/mosaic_aclint.sv"
lappend sv_files "$staged_root/rtl/soc/mosaic_plic.sv"
lappend sv_files "$staged_root/rtl/soc/mosaic_uart16550.sv"
lappend sv_files "$staged_root/products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv"
lappend sv_files "$staged_root/products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv"
lappend sv_files "$staged_root/products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_top.sv"
lappend sv_files $staged_vu9p
lappend sv_files $staged_sm
lappend sv_files $staged_shell
lappend sv_files $staged_top

add_files -norecurse $sv_files
set_property file_type SystemVerilog [get_files $sv_files]
set_property include_dirs $inc_dirs [get_filesets sources_1]
set_property verilog_define [list \
    "SYNTHESIS=1" \
    "W4_DEFAULT_SKU_130NM=1" \
] [get_filesets sources_1]
set_property generic [list "RTC_DIV=$rtc_div" "USE_F2_BRINGUP=1"] [get_filesets sources_1]
set_property top vcu1525_w4_v31_c2_top [current_fileset]

add_files -fileset constrs_1 -norecurse [file join $kit_dir "xdc/vcu1525_w4_v31_c2.xdc"]

set pre_hook "$build_dir/synth_pre_hook.tcl"
set fh [open $pre_hook w]
puts $fh "set_param general.maxThreads 4"
puts $fh "set_param synth.maxThreads 1"
puts $fh "set_param synth.elaboration.rodinMoreOptions \"rt::set_parameter earlyMuxRestructuring false; rt::set_parameter muxRestructuring false; rt::set_parameter conditionalConstProp false\""
close $fh

set_property -name {STEPS.SYNTH_DESIGN.TCL.PRE}               -value $pre_hook            -objects [get_runs synth_1]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY} -value {rebuilt}            -objects [get_runs synth_1]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.DIRECTIVE}         -value {AreaOptimized_high} -objects [get_runs synth_1]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.FSM_EXTRACTION}    -value {off}                -objects [get_runs synth_1]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS}      -value {-no_timing_driven}  -objects [get_runs synth_1]

puts "=== STAGE 1: Launching synth_1 (BD OOC IPs + AreaOptimized_high single-worker synth) ==="
launch_runs synth_1 -jobs $jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    puts "ERROR: synth_1 failed! STATUS=[get_property STATUS [get_runs synth_1]]"
    exit 3
}

set synth_dcp "$build_dir/proj/${build_tag}.runs/synth_1/vcu1525_w4_v31_c2_top.dcp"
file copy -force $synth_dcp "$build_dir/backup_post_synth.dcp"

open_run synth_1
set sm_cell [lindex [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}] 0]
if {$sm_cell eq ""} { puts "FATAL: No SYSMONE4 cell found post-synth!"; exit 5 }
set i53 [string toupper [get_property INIT_53 $sm_cell]]
set i57 [string toupper [get_property INIT_57 $sm_cell]]
set i50 [string toupper [get_property INIT_50 $sm_cell]]
puts "W4_VU9P4W_SYNTH_SYSMONE4: $sm_cell INIT_53=$i53 INIT_57=$i57 INIT_50=$i50"
if {![string match "*BC93" $i53] || ![string match "*B00A" $i57] || ![string match "*B794" $i50]} {
    puts "FATAL: SYSMONE4 thermal threshold mismatch post-synth!"
    exit 5
}

report_utilization -file "$rpt_dir/util_synth.rpt"
report_utilization -hierarchical -hierarchical_depth 4 -file "$rpt_dir/util_hier_synth.rpt"
report_timing_summary -delay_type min_max -max_paths 15 -file "$rpt_dir/timing_synth.rpt"
set synth_wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
puts "W4_VU9P4W_SYNTH_COMPLETE: DUT_MHZ=$dut_mhz | POST_SYNTH_WNS=${synth_wns} ns | SYSMONE4_OK=1"
close_design
close_project
exit 0
