# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# build_vcu1525_w15_v58_c2.tcl -- Vivado 2026.2 Build Script for MosaicRV
# Lake Wingra W1.5 v5.8 (commit 593067ba, Chimera-Nano v3.2 UOC_KB=8 +
# 128-bit VPU FP64_INSNS==0 + HyperPIO v2.1 + CLINT/PLIC/NS16550A + Sv39)
# on Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) + Verified C2 4 GiB @ 2400 MT/s
# DDR4 + Mandatory 3-Layer SYSMONE4 Thermal Protection Guard!
#
# Consumes canonical Lake Wingra W1.5 v5.8 RTL directly from `REPO_ROOT` with
# zero edits to canonical RTL.
#
# Environment Overrides:
#   REPO_ROOT  : Path to MosaicRV repository root (default: auto from script path)
#   BUILD_DIR  : Build output root (default: $REPO_ROOT/build/vcu1525_w15_v58_silicon)
#   DUT_MHZ    : Lake Wingra W1.5 DUT clock in MHz (default: 25.0)
#   FPGA_PART  : Target FPGA part (default: xcvu9p-fsgd2104-2L-e)
#   JOBS       : Parallel Vivado synthesis/impl jobs (default: 8)
#   SYNTH_ONLY : Set to 1 to stop after post-synth SYSMONE4 & timing gate (default: 0)
# ==============================================================================

set script_dir [file normalize [file dirname [info script]]]
set kit_dir    [file normalize [file join $script_dir ".."]]
set repo_dir   [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $kit_dir "../../../../../../.."]]}]
set bench_dir  [file join $repo_dir "products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench"]
set shell_dir  [file join $kit_dir "rtl"]
set xdc_file   [file join $kit_dir "xdc/vcu1525_w15_v58_c2.xdc"]
set build_root [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_dir "build/vcu1525_w15_v58_silicon"]}]
set fpga_part  [expr {[info exists ::env(FPGA_PART)] && $::env(FPGA_PART) ne "" \
                      ? $::env(FPGA_PART) : "xcvu9p-fsgd2104-2L-e"}]
set jobs       [expr {[info exists ::env(JOBS)] && $::env(JOBS) ne "" ? $::env(JOBS) : 8}]

set dut_mhz 25.0
if {[info exists ::env(DUT_MHZ)] && $::env(DUT_MHZ) ne ""} {
    set dut_mhz [expr {double($::env(DUT_MHZ))}]
}
set dut_hz [expr {int(round($dut_mhz * 1000000.0))}]

# Choose SYSMONE4 ADC divider so ADCCLK stays cleanly in 2.5..5.0 MHz
set adc_div [expr {int(ceil($dut_mhz / 5.0))}]
if {$adc_div < 2} { set adc_div 2 }
set adc_div_int [expr {$adc_div << 8}]
set adc_div_hex [format "0x%04X" $adc_div_int]

set mhz_tag   [string map {"." "p"} [format "%.0f" $dut_mhz]]
set build_tag "w15_v58_c2_${mhz_tag}mhz"
set build_dir [file join $build_root "build_$build_tag"]
set rpt_dir   [file join $build_dir "reports"]
file mkdir $build_dir
file mkdir $rpt_dir

puts "======================================================================"
puts " Lake Wingra W1.5 v5.8 VCU1525 C2 4 GiB @ 2400 MT/s Vivado 2026.2 Build"
puts " REPO_ROOT=$repo_dir"
puts " BUILD_DIR=$build_dir"
puts " PART=$fpga_part | DUT_MHZ=$dut_mhz ($dut_hz Hz) | ADC_DIV=$adc_div_hex | JOBS=$jobs"
puts "======================================================================"

create_project -force $build_tag "$build_dir/proj" -part $fpga_part
set_property target_language Verilog [current_project]

# ----------------------------------------------------------------------------
# 1. Vivado Block Design: Exact Verified C2 4 GiB @ 2400 MT/s + JTAG-AXI + W1.5
# ----------------------------------------------------------------------------
create_bd_design "c2_w15_v58_bd"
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

# Native 256-bit AXI4 Slave Port from W1.5 64 KiB WB L2 Cache (zero width-conversion overhead!)
set s_w15   [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_W15_DUT]
set_property -dict [list \
    CONFIG.PROTOCOL              {AXI4} \
    CONFIG.ADDR_WIDTH            {32} \
    CONFIG.DATA_WIDTH            {256} \
    CONFIG.ID_WIDTH              {2} \
    CONFIG.FREQ_HZ               $dut_hz \
    CONFIG.HAS_BURST             {1} \
    CONFIG.HAS_LOCK              {1} \
    CONFIG.HAS_CACHE             {1} \
    CONFIG.HAS_PROT              {1} \
    CONFIG.HAS_QOS               {1} \
    CONFIG.HAS_WSTRB             {1} \
    CONFIG.HAS_BRESP             {1} \
    CONFIG.HAS_RRESP             {1} \
    CONFIG.SUPPORTS_NARROW_BURST {0} \
    CONFIG.MAX_BURST_LENGTH      {1} \
    CONFIG.NUM_READ_OUTSTANDING  {2} \
    CONFIG.NUM_WRITE_OUTSTANDING {2} \
] $s_w15

set clk_raw_out     [create_bd_port -dir O -type clk clk_raw_out]
set mmcm_locked_out [create_bd_port -dir O mmcm_locked_out]
set clk_sys_in      [create_bd_port -dir I -type clk -freq_hz $dut_hz clk_sys_in]
set_property CONFIG.ASSOCIATED_BUSIF {M_AXIL_CTRL:S_AXI_W15_DUT} $clk_sys_in
set sys_rst_out     [create_bd_port -dir O -from 0 -to 0 -type rst sys_rst_out]
set c2_cal_done     [create_bd_port -dir O c2_cal_done]

set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
set_property -dict [list \
    CONFIG.PRIM_SOURCE                {Differential_clock_capable_pin} \
    CONFIG.PRIM_IN_FREQ               {300.000} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ [format "%.3f" $dut_mhz] \
    CONFIG.CLKOUT1_DRIVES             {No_buffer} \
    CONFIG.USE_RESET                  {false} \
] $clk_wiz_0

set rst0   [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst0]
set rst_c2 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_c2]

set jtag_axi_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0]
set_property -dict [list CONFIG.PROTOCOL {0} CONFIG.M_AXI_DATA_WIDTH {64} CONFIG.M_AXI_ADDR_WIDTH {64}] $jtag_axi_0

# Exact Verified Golden C2 32-bit (4 GiB) @ 2400 MT/s Configuration
set ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr4_c2]
set_property -dict [list \
    CONFIG.C0_DDR4_BOARD_INTERFACE      {Custom} \
    CONFIG.C0_CLOCK_BOARD_INTERFACE     {Custom} \
    CONFIG.C0.DDR4_MemoryType           {Components} \
    CONFIG.C0.DDR4_MemoryPart           {MT40A1G8WE-075E} \
    CONFIG.C0.DDR4_DataWidth            {32} \
    CONFIG.C0.DDR4_TimePeriod           {833} \
    CONFIG.C0.DDR4_InputClockPeriod     {3332} \
    CONFIG.C0.DDR4_CasLatency           {17} \
    CONFIG.C0.DDR4_CasWriteLatency      {12} \
    CONFIG.C0.DDR4_AxiSelection         {true} \
    CONFIG.C0.DDR4_AxiDataWidth         {256} \
    CONFIG.C0.DDR4_AxiArbitrationScheme {RD_PRI_REG} \
    CONFIG.C0.DDR4_AxiNarrowBurst       {false} \
    CONFIG.C0.DDR4_DataMask             {DM_NO_DBI} \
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
connect_bd_intf_net $s_w15                              [get_bd_intf_pins smartconnect_0/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] $m_axil
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M01_AXI] [get_bd_intf_pins ddr4_c2/C0_DDR4_S_AXI]

assign_bd_address -target_address_space /jtag_axi_0/Data [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 64K -offset 0x00000000
assign_bd_address -target_address_space /jtag_axi_0/Data [get_bd_addr_segs ddr4_c2/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 4G -offset 0x000200000000
assign_bd_address -target_address_space /S_AXI_W15_DUT   [get_bd_addr_segs ddr4_c2/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 4G -offset 0x00000000
catch { exclude_bd_addr_seg [get_bd_addr_segs -quiet -of_objects [get_bd_addr_spaces S_AXI_W15_DUT] -filter {NAME =~ *M_AXIL_CTRL*}] }

validate_bd_design
save_bd_design
set bd_file [get_files c2_w15_v58_bd.bd]
set_property synth_checkpoint_mode Hierarchical $bd_file
generate_target all $bd_file

# ----------------------------------------------------------------------------
# 2. Stage Certified Lake Wingra W1.5 v5.8 RTL (default_nettype none -> wire)
#    Zero RTL semantic changes: Vivado rejects `input logic` under default_nettype none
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

stage_sv_dir "$bench_dir/config"               "$staged_root/config"
stage_sv_dir "$repo_dir/rtl/common"            "$staged_root/canon/common"
stage_sv_dir "$repo_dir/rtl/core"              "$staged_root/canon/core"
stage_sv_dir "$bench_dir/rtl/chimera_v32"      "$staged_root/rtl/chimera_v32"
stage_sv_dir "$bench_dir/rtl/mcu_core"         "$staged_root/rtl/mcu_core"
stage_sv_dir "$bench_dir/rtl/mem"              "$staged_root/rtl/mem"
stage_sv_dir "$bench_dir/rtl/soc"              "$staged_root/rtl/soc"
stage_sv_dir "$bench_dir/rtl/periph/hyperpio"  "$staged_root/rtl/periph/hyperpio"
stage_sv_dir "$bench_dir/rtl/linux_soc"        "$staged_root/rtl/linux_soc"

set staged_sm    [stage_sv_file "$shell_dir/w15_sysmon_guard.sv"       "$staged_root/w15_sysmon_guard.sv"]
set staged_shell [stage_sv_file "$shell_dir/w15_vcu1525_soc_shell.sv"  "$staged_root/w15_vcu1525_soc_shell.sv"]
set staged_top   [stage_sv_file "$shell_dir/vcu1525_w15_v58_c2_top.sv" "$staged_root/vcu1525_w15_v58_c2_top.sv"]

set inc_dirs [list \
    "$staged_root/config" \
    "$staged_root/canon/common" \
    "$staged_root/canon/core" \
    "$staged_root/rtl" \
    "$staged_root/rtl/chimera_v32" \
    "$staged_root/rtl/mcu_core" \
    "$staged_root/rtl/mem" \
    "$staged_root/rtl/soc" \
    "$staged_root/rtl/periph/hyperpio" \
    "$staged_root/rtl/linux_soc" \
]

# Exact Canonical + Lake Wingra v5.8 RTL List (mirrors build_vcu1525_w15_v58.tcl & rtl_sources.f)
set sv_files [list \
    "$staged_root/canon/core/mosaic_pkg.sv" \
    "$staged_root/canon/common/mosaic_icg.sv" \
    "$staged_root/canon/core/mosaic_decoder.sv" \
    "$staged_root/canon/core/mosaic_alu.sv" \
    "$staged_root/canon/core/mosaic_branch_cmp.sv" \
    "$staged_root/canon/core/mosaic_branch_target.sv" \
    "$staged_root/canon/core/mosaic_muldiv.sv" \
    "$staged_root/canon/core/mosaic_amo_alu.sv" \
    "$staged_root/canon/core/mosaic_ptw.sv" \
    "$staged_root/canon/core/mosaic_ptw2.sv" \
    "$staged_root/canon/core/mosaic_tlb.sv" \
    "$staged_root/canon/core/mosaic_pmp.sv" \
    "$staged_root/canon/core/mosaic_tile_l0_bank.sv" \
    "$staged_root/canon/core/mosaic_tile_l0.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_v32_pkg.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_slot0_hook_cam_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_ucode_patch_ctrl_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_bndry_predec_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_d0_slicer_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_d1_d2_pipe_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_microstate_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_dyn_engine_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_elastic_q_v32.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_d3_fuser.sv" \
    "$staged_root/rtl/chimera_v32/mosaic_chimera_v32_fe_top.sv" \
    "$staged_root/rtl/mcu_core/mcu_core_pkg.sv" \
    "$staged_root/rtl/mcu_core/mcu_amo_alu.sv" \
    "$staged_root/rtl/mcu_core/mcu_muldiv_dsp.sv" \
    "$staged_root/rtl/mcu_core/mcu_bpu.sv" \
    "$staged_root/rtl/mcu_core/mcu_fp_lane.sv" \
    "$staged_root/rtl/mcu_core/mcu_fp_divsqrt.sv" \
    "$staged_root/rtl/mcu_core/mcu_fpr_rf.sv" \
    "$staged_root/rtl/mcu_core/mcu_vpu_128.sv" \
    "$staged_root/rtl/mcu_core/mcu_icache_32k.sv" \
    "$staged_root/rtl/mcu_core/mcu_if_stage.sv" \
    "$staged_root/rtl/mcu_core/mcu_id_rf_stage.sv" \
    "$staged_root/rtl/mcu_core/mcu_ex_stage.sv" \
    "$staged_root/rtl/mem/w4_tile_l0_data_gw5a.sv" \
    "$staged_root/rtl/mcu_core/mcu_lsu_1p5.sv" \
    "$staged_root/rtl/mcu_core/mcu_l1d_cache_16k.sv" \
    "$staged_root/rtl/mcu_core/mcu_mmu_wrap.sv" \
    "$staged_root/rtl/mcu_core/mcu_csr_pmu_trap.sv" \
    "$staged_root/rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv" \
    "$staged_root/rtl/mcu_core/mcu_chimera_fe.sv" \
    "$staged_root/rtl/mcu_core/mcu_core_top.sv" \
    "$staged_root/rtl/mem/tang_xip_cache_prefetch.sv" \
    "$staged_root/rtl/mem/tang_l2_cache_64k.sv" \
    "$staged_root/rtl/soc/rr_arbiter.sv" \
    "$staged_root/rtl/soc/skid_buffer.sv" \
    "$staged_root/rtl/soc/tang_axi4_reg_slice64.sv" \
    "$staged_root/rtl/soc/tang_axi4_smart_hub.sv" \
    "$staged_root/rtl/soc/tang_st7735s_spi_dma.sv" \
    "$staged_root/rtl/soc/tang_ws2812_ctrl.sv" \
    "$staged_root/rtl/soc/tang_gpio_btn_led.sv" \
    "$staged_root/rtl/soc/tang_spi_flash.sv" \
    "$staged_root/rtl/soc/tang_uart_console.sv" \
    "$staged_root/rtl/periph/hyperpio/bus_pkg.sv" \
    "$staged_root/rtl/periph/hyperpio/tech_cdc_sync.sv" \
    "$staged_root/rtl/periph/hyperpio/tech_icg.sv" \
    "$staged_root/rtl/periph/hyperpio/tech_sram_sp_portable.sv" \
    "$staged_root/rtl/periph/hyperpio/pio_fifo.sv" \
    "$staged_root/rtl/periph/hyperpio/pio_sm.sv" \
    "$staged_root/rtl/periph/hyperpio/pio_core.sv" \
    "$staged_root/rtl/periph/hyperpio/tang_hyperpio_wb_bridge.sv" \
    "$staged_root/rtl/linux_soc/w15_clint.sv" \
    "$staged_root/rtl/linux_soc/w15_plic.sv" \
    "$staged_root/rtl/linux_soc/w15_ns16550_wb.sv" \
    $staged_sm \
    $staged_shell \
    $staged_top \
]

add_files -norecurse $sv_files
set_property file_type SystemVerilog [get_files $sv_files]
set_property include_dirs $inc_dirs [get_filesets sources_1]
set_property verilog_define [list "SYNTHESIS=1" "GOWIN_DISABLE_USB_CDC=1"] [get_filesets sources_1]
set_property generic [list "CLK_HZ=$dut_hz" "ADC_DIV_INIT42=$adc_div_int"] [get_filesets sources_1]
set_property top vcu1525_w15_v58_c2_top [current_fileset]

add_files -fileset constrs_1 -norecurse $xdc_file

set_property -name {STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY} -value {rebuilt} -objects [get_runs synth_1]
set_property -name {STEPS.OPT_DESIGN.ARGS.DIRECTIVE}           -value {Explore} -objects [get_runs impl_1]
set_property -name {STEPS.PLACE_DESIGN.ARGS.DIRECTIVE}         -value {Explore} -objects [get_runs impl_1]
set_property -name {STEPS.PHYS_OPT_DESIGN.IS_ENABLED}          -value {true} -objects [get_runs impl_1]
set_property -name {STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE}      -value {Explore} -objects [get_runs impl_1]
set_property -name {STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE}         -value {Explore} -objects [get_runs impl_1]

# ----------------------------------------------------------------------------
# 3. Synthesis + Mandatory Post-Synth SYSMONE4 & Resource/Timing Gate
# ----------------------------------------------------------------------------
puts "=== STAGE 1: Launching synth_1 ($jobs jobs) ==="
launch_runs synth_1 -jobs $jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    puts "ERROR: synth_1 failed! STATUS=[get_property STATUS [get_runs synth_1]]"
    exit 3
}

open_run synth_1
set sm_cell [lindex [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}] 0]
if {$sm_cell eq ""} { puts "FATAL: No SYSMONE4 cell found post-synth!"; exit 5 }
set i53 [string toupper [get_property INIT_53 $sm_cell]]
set i57 [string toupper [get_property INIT_57 $sm_cell]]
set i50 [string toupper [get_property INIT_50 $sm_cell]]
puts "W15_SYNTH_SYSMONE4: $sm_cell INIT_53=$i53 INIT_57=$i57 INIT_50=$i50"
if {![string match "*BC93" $i53] || ![string match "*B00A" $i57] || ![string match "*B794" $i50]} {
    puts "FATAL: SYSMONE4 thermal threshold mismatch post-synth!"
    exit 5
}

report_utilization -file "$rpt_dir/util_synth.rpt"
report_utilization -hierarchical -hierarchical_depth 4 -file "$rpt_dir/util_hier_synth.rpt"
report_timing_summary -delay_type min_max -max_paths 20 -file "$rpt_dir/timing_synth.rpt"

set synth_wns [get_property SLACK [get_timing_paths -max_paths 1 -setup]]
puts "W15_SYNTH_COMPLETE: WNS=${synth_wns} ns (target ${dut_mhz} MHz)"

if {[info exists ::env(SYNTH_ONLY)] && $::env(SYNTH_ONLY) eq "1"} {
    puts "SYNTH_ONLY=1 requested; stopping after post-synth signoff."
    close_design
    exit 0
}
close_design

# ----------------------------------------------------------------------------
# 4. Implementation + Bitstream + Mandatory Post-Impl Signoff
# ----------------------------------------------------------------------------
puts "=== STAGE 2: Launching impl_1 -to_step write_bitstream ($jobs jobs) ==="
launch_runs impl_1 -to_step write_bitstream -jobs $jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    puts "ERROR: impl_1 failed! STATUS=[get_property STATUS [get_runs impl_1]]"
    exit 4
}

open_run impl_1
set ot_prop  [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
set sm_impl  [lindex [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}] 0]
set impl_i53 [string toupper [get_property INIT_53 $sm_impl]]
set impl_i57 [string toupper [get_property INIT_57 $sm_impl]]
set impl_i50 [string toupper [get_property INIT_50 $sm_impl]]
set wns      [get_property STATS.WNS [get_runs impl_1]]
set tns      [get_property STATS.TNS [get_runs impl_1]]
set whs      [get_property STATS.WHS [get_runs impl_1]]
set ths      [get_property STATS.THS [get_runs impl_1]]

report_utilization -file "$rpt_dir/util_impl.rpt"
report_utilization -hierarchical -hierarchical_depth 4 -file "$rpt_dir/util_hier_impl.rpt"
report_timing_summary -delay_type min_max -max_paths 25 -file "$rpt_dir/timing_impl.rpt"
report_clocks -file "$rpt_dir/clocks_impl.rpt"
report_power -file "$rpt_dir/power_impl.rpt"
report_drc -file "$rpt_dir/drc_impl.rpt"

set drc_errs [llength [get_drc_violations -quiet -filter {SEVERITY == "Error"}]]
set latches  [llength [get_cells -quiet -hier -filter {PRIMITIVE_SUBGROUP == "LATCH"}]]

puts "W15_IMPL_SAFETY: OT=$ot_prop SYSMONE4=$sm_impl INIT_53=$impl_i53 INIT_57=$impl_i57 INIT_50=$impl_i50 LATCHES=$latches"
puts "W15_IMPL_TIMING: DUT_MHZ=$dut_mhz WNS=$wns TNS=$tns WHS=$whs THS=$ths DRC_ERR=$drc_errs"

set sfp [open "$rpt_dir/signoff_summary.txt" "w"]
puts $sfp "FPGA_PART=$fpga_part"
puts $sfp "TOP_MODULE=vcu1525_w15_v58_c2_top"
puts $sfp "DUT_MHZ=$dut_mhz"
puts $sfp "DUT_HZ=$dut_hz"
puts $sfp "ADC_DIV_INIT42=$adc_div_hex"
puts $sfp "OVERTEMPSHUTDOWN=$ot_prop"
puts $sfp "SYSMONE4_CELL=$sm_impl"
puts $sfp "SYSMONE4_INIT_53=$impl_i53"
puts $sfp "SYSMONE4_INIT_57=$impl_i57"
puts $sfp "SYSMONE4_INIT_50=$impl_i50"
puts $sfp "WNS_NS=$wns"
puts $sfp "TNS_NS=$tns"
puts $sfp "WHS_NS=$whs"
puts $sfp "THS_NS=$ths"
puts $sfp "DRC_ERRORS=$drc_errs"
puts $sfp "LATCHES=$latches"
close $sfp

if {[string tolower $ot_prop] ne "enable" || $sm_impl eq ""} {
    puts "FATAL: Post-impl thermal safety check failed!"
    exit 5
}
if {![string match "*BC93" $impl_i53] || ![string match "*B00A" $impl_i57] || ![string match "*B794" $impl_i50]} {
    puts "FATAL: Post-impl SYSMONE4 INIT mismatch!"
    exit 5
}

file copy -force "$build_dir/proj/${build_tag}.runs/impl_1/vcu1525_w15_v58_c2_top.bit" "$build_dir/${build_tag}.bit"
file copy -force "$build_dir/proj/${build_tag}.runs/impl_1/vcu1525_w15_v58_c2_top.ltx" "$build_dir/${build_tag}.ltx"
puts "W15_BITSTREAM_READY=$build_dir/${build_tag}.bit"
if {$wns < 0.0 || $whs < 0.0 || $drc_errs > 0 || $latches > 0} {
    puts "WARNING: Timing, DRC, or Latch check failed (WNS=$wns, WHS=$whs, DRC_ERR=$drc_errs, LATCHES=$latches)!"
    exit 6
}
exit 0
