# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# build_c2_32b_2400.tcl -- Standalone Vivado 2026.2 Build Script for
# Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) Golden C2 32-bit (4 GiB) @ 2400 MT/s
# DDR4 Calibration & Verification Bitstream + Mandatory SYSMONE4 Thermal Guard.
#
# Environment Overrides (all optional; defaults derive from script location):
#   REPO_ROOT  : Path to MosaicRV repository root
#   BUILD_DIR  : Output build directory (default: $REPO_ROOT/build/vcu1525_c2_32b_2400)
#   FPGA_PART  : Target FPGA part (default: xcvu9p-fsgd2104-2L-e)
#   JOBS       : Parallel synthesis/implementation jobs (default: 14)
# ==============================================================================

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $script_dir "../../../.."]]}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_root "build/vcu1525_c2_32b_2400"]}]
set fpga_part  [expr {[info exists ::env(FPGA_PART)] && $::env(FPGA_PART) ne "" \
                      ? $::env(FPGA_PART) : "xcvu9p-fsgd2104-2L-e"}]
set jobs       [expr {[info exists ::env(JOBS)] && $::env(JOBS) ne "" ? $::env(JOBS) : 14}]

set sysmon_sv  [file join $repo_root "sw/chimera_stack/u200_ddr4_bringup/u200_sysmon_guard.sv"]
set top_sv     [file join $script_dir "vcu1525_c2_32b_2400_top.sv"]
set auto_xdc   [file join $script_dir "vcu1525_c2_32b_2400.xdc"]

file mkdir $build_dir

create_project -force c2_32b_2400 "$build_dir/proj" -part $fpga_part
set_property target_language Verilog [current_project]

create_bd_design "c2_32b_2400_bd"
set sysclk0 [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 sysclk0_300]
set_property CONFIG.FREQ_HZ 300000000 $sysclk0
set c2clk [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:diff_clock_rtl:1.0 c2_sys_clk]
set_property CONFIG.FREQ_HZ 300000000 $c2clk
set c2if  [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddr4_rtl:1.0 c2_ddr4]
set m_axil [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M_AXIL_CTRL]
set_property -dict [list CONFIG.PROTOCOL {AXI4LITE} CONFIG.ADDR_WIDTH {32} CONFIG.DATA_WIDTH {32} CONFIG.FREQ_HZ {50000000}] $m_axil

set clk_raw_out     [create_bd_port -dir O -type clk clk_raw_out]
set mmcm_locked_out [create_bd_port -dir O mmcm_locked_out]
set clk_sys_in      [create_bd_port -dir I -type clk -freq_hz 50000000 clk_sys_in]
set_property CONFIG.ASSOCIATED_BUSIF {M_AXIL_CTRL} $clk_sys_in
set sys_rst_out     [create_bd_port -dir O -from 0 -to 0 -type rst sys_rst_out]
set c2_cal_done     [create_bd_port -dir O c2_cal_done]

set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
set_property -dict [list CONFIG.PRIM_SOURCE {Differential_clock_capable_pin} CONFIG.PRIM_IN_FREQ {300.000} CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {50.000} CONFIG.CLKOUT1_DRIVES {No_buffer} CONFIG.USE_RESET {false}] $clk_wiz_0
set rst0 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst0]
set rst_c2 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_c2]

set jtag_axi_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0]
set_property -dict [list CONFIG.PROTOCOL {0} CONFIG.M_AXI_DATA_WIDTH {64} CONFIG.M_AXI_ADDR_WIDTH {64}] $jtag_axi_0

# Golden Verified VCU1525 C2 Bank 46/47 32-bit (4 GiB) @ 2400 MT/s DDR4 Config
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
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {2} CONFIG.NUM_CLKS {2}] $sc0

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
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] $m_axil
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M01_AXI] [get_bd_intf_pins ddr4_c2/C0_DDR4_S_AXI]

assign_bd_address -target_address_space /jtag_axi_0/Data [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 64K -offset 0x00000000
assign_bd_address -target_address_space /jtag_axi_0/Data [get_bd_addr_segs ddr4_c2/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 4G -offset 0x000200000000

validate_bd_design
save_bd_design
set bd_file [get_files c2_32b_2400_bd.bd]
set_property synth_checkpoint_mode Hierarchical $bd_file
generate_target all $bd_file

set staged_sm "$build_dir/u200_sysmon_guard_staged.sv"
set fp_in [open $sysmon_sv "r"]; set raw [read $fp_in]; close $fp_in
set fp_out [open $staged_sm "w"]; puts -nonewline $fp_out [regsub -all {`default_nettype\s+none} $raw "`default_nettype wire"]; close $fp_out
add_files -norecurse [list $staged_sm $top_sv]
set_property file_type SystemVerilog [get_files [list $staged_sm $top_sv]]
set_property top vcu1525_c2_32b_2400_top [current_fileset]
add_files -fileset constrs_1 -norecurse $auto_xdc

launch_runs synth_1 -jobs $jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} { puts "ERROR: synth_1 failed"; exit 3 }

open_run synth_1
set sm_cell [lindex [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}] 0]
if {$sm_cell eq ""} { puts "FATAL: No SYSMONE4!"; exit 5 }
set i53 [string toupper [get_property INIT_53 $sm_cell]]
set i57 [string toupper [get_property INIT_57 $sm_cell]]
set i50 [string toupper [get_property INIT_50 $sm_cell]]
puts "C2_32B_2400_SYNTH_SYSMONE4: $sm_cell INIT_53=$i53 INIT_57=$i57 INIT_50=$i50"
if {![string match "*BC93" $i53] || ![string match "*B00A" $i57] || ![string match "*B794" $i50]} { exit 5 }
close_design

launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} { puts "ERROR: impl_1 failed"; exit 4 }

open_run impl_1
set ot [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
set sm_impl [lindex [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}] 0]
set wns [get_property STATS.WNS [get_runs impl_1]]
set whs [get_property STATS.WHS [get_runs impl_1]]
puts "C2_32B_2400_IMPL_SAFETY: OT=$ot SYSMONE4=$sm_impl WNS=$wns WHS=$whs"
if {[string tolower $ot] ne "enable" || $sm_impl eq ""} { exit 5 }
file copy -force "$build_dir/proj/c2_32b_2400.runs/impl_1/vcu1525_c2_32b_2400_top.bit" "$build_dir/c2_32b_2400.bit"
file copy -force "$build_dir/proj/c2_32b_2400.runs/impl_1/vcu1525_c2_32b_2400_top.ltx" "$build_dir/c2_32b_2400.ltx"
puts "C2_32B_2400_BITSTREAM_READY=$build_dir/c2_32b_2400.bit"
exit 0
