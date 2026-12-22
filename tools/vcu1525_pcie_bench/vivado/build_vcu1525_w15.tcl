# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# build_vcu1525_w15.tcl -- Self-Contained Vivado 2026.2 Batch Build Script for
# the Reusable Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`) PCIe Gen3 x4 + JTAG-AXI
# + SYSMONE4 Verification Platform + W1.5 v5.6 (`Lake Wingra`) DUT.
#
# Environment Overrides:
#   REPO_ROOT : Path to synced MosaicRV workspace root
#   BUILD_DIR : Isolated Vivado output directory (default ./vivado_build)
#   FPGA_PART : Target part (default `xcvu9p-fsgd2104-2L-e`; supports
#               `xcu200-fsgd2104-2-e` for ALVEO-license PnR/timing validation)
#   JOBS      : Parallel Vivado worker threads (default 12)
# ==============================================================================

set script_dir [file dirname [file normalize [info script]]]
set bench_root [file normalize [file join $script_dir ".."]]
if {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne ""} {
    set repo_root [file normalize $::env(REPO_ROOT)]
} else {
    set repo_root [file normalize [file join $bench_root ".." ".."]]
}

if {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne ""} {
    set build_dir [file normalize $::env(BUILD_DIR)]
} else {
    set build_dir [file join $bench_root "vivado_build"]
}

if {[info exists ::env(FPGA_PART)] && $::env(FPGA_PART) ne ""} {
    set fpga_part $::env(FPGA_PART)
} else {
    set fpga_part "xcvu9p-fsgd2104-2L-e"
}

if {[info exists ::env(JOBS)] && $::env(JOBS) ne ""} {
    set num_jobs $::env(JOBS)
} else {
    set num_jobs 12
}

puts "======================================================================"
puts " VCU1525 PCIe Gen3 x4 + JTAG-AXI + SYSMONE4 + W1.5 v5.6 Vivado Build"
puts "   REPO_ROOT = $repo_root"
puts "   BENCH_ROOT= $bench_root"
puts "   BUILD_DIR = $build_dir"
puts "   FPGA_PART = $fpga_part"
puts "   JOBS      = $num_jobs"
puts "======================================================================"

if {[llength [get_parts $fpga_part]] == 0} {
    puts "ERROR: Requested part '$fpga_part' is not available under the active Vivado license."
    puts "       Available parts: [get_parts]"
    exit 2
}

file mkdir $build_dir
set rpt_dir [file join $build_dir "reports"]
file mkdir $rpt_dir

set proj_name "vcu1525_w15_bench"
create_project -force $proj_name [file join $build_dir $proj_name] -part $fpga_part
set_property target_language Verilog [current_project]

# ------------------------------------------------------------------------------
# 1. Create Dual-Transport Host Block Design (`vcu_host_bd`)
#    - `xdma_0` (PCIe Gen3 x4, X1Y2 / GTY_Quad_227, M_AXI + M_AXI_LITE + 2 MSI)
#    - `axi_clkconv_mm` + `axi_clkconv_lite` (isolates PCIe clock/reset domain
#      so `jtag_axi_0` works 100% independently even when PERST# is asserted!)
#    - `jtag_axi_0` (64-bit AXI4 Master on always-on 25 MHz `clk_sys_in`)
#    - `smartconnect_0` (2x1 crossbar on `clk_sys_in`: M_AXI_MEM; M_AXIL_CTRL direct)
#    - `clk_wiz_0` (300 MHz LVDS `sysclk1_300` -> 25 MHz unbuffered -> matched BUFGCE)
# ------------------------------------------------------------------------------
create_bd_design "vcu_host_bd"

# External interfaces & ports
set pcie_mgt    [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pcie_mgt]
set pcie_refclk [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0  pcie_refclk]
set_property CONFIG.FREQ_HZ 100000000 $pcie_refclk

set sysclk1_300 [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0  sysclk1_300]
set_property CONFIG.FREQ_HZ 300000000 $sysclk1_300

set m_axil_ctrl [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M_AXIL_CTRL]
set_property -dict [list \
    CONFIG.PROTOCOL   {AXI4LITE} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.DATA_WIDTH {32} \
    CONFIG.FREQ_HZ    {25000000} \
] $m_axil_ctrl

set m_axi_mem   [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M_AXI_MEM]
set_property -dict [list \
    CONFIG.PROTOCOL   {AXI4} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.DATA_WIDTH {64} \
    CONFIG.HAS_BURST  {1} \
    CONFIG.HAS_LOCK   {1} \
    CONFIG.HAS_CACHE  {1} \
    CONFIG.HAS_QOS    {1} \
    CONFIG.HAS_PROT   {1} \
    CONFIG.FREQ_HZ    {25000000} \
] $m_axi_mem

set pcie_perstn      [create_bd_port -dir I -type rst pcie_perstn]
set_property CONFIG.POLARITY ACTIVE_LOW $pcie_perstn
set pcie_user_lnk_up [create_bd_port -dir O pcie_user_lnk_up]
set usr_irq_req      [create_bd_port -dir I -from 1 -to 0 usr_irq_req]

set clk_raw_out      [create_bd_port -dir O -type clk clk_raw_out]
set mmcm_locked_out  [create_bd_port -dir O mmcm_locked_out]
set clk_sys_in       [create_bd_port -dir I -type clk clk_sys_in]
set_property -dict [list \
    CONFIG.FREQ_HZ            {25000000} \
    CONFIG.ASSOCIATED_BUSIF   {M_AXIL_CTRL:M_AXI_MEM} \
] $clk_sys_in
set sys_rst_out      [create_bd_port -dir O -from 0 -to 0 -type rst sys_rst_out]

# PCIe RefClk IBUFDS_GTE4
set refclk_buf [create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf:2.2 refclk_buf]
set_property CONFIG.C_BUF_TYPE {IBUFDSGTE} $refclk_buf

# PCIe Gen3 x4 XDMA (Quad 227, PCIE40E4_X1Y2)
set xdma_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.2 xdma_0]
set_property -dict [list \
    CONFIG.mode_selection             {Advanced} \
    CONFIG.en_gt_selection            {true} \
    CONFIG.pcie_blk_locn              {X1Y2} \
    CONFIG.select_quad                {GTY_Quad_227} \
    CONFIG.pl_link_cap_max_link_width {X4} \
    CONFIG.pl_link_cap_max_link_speed {8.0_GT/s} \
    CONFIG.axi_data_width             {128_bit} \
    CONFIG.axisten_freq               {250} \
    CONFIG.axilite_master_en          {true} \
    CONFIG.axilite_master_size        {1} \
    CONFIG.axilite_master_scale       {Megabytes} \
    CONFIG.xdma_num_usr_irq           {2} \
    CONFIG.pf0_device_id              {9034} \
    CONFIG.msi_rx_pin_en              {TRUE} \
] $xdma_0

# Clocking Wizard: 300 MHz diff -> 25 MHz unbuffered (driven into top-level matched BUFGCEs;
# W1.5 single-cycle FPGA path closes at ~34.15 MHz Fmax on VU9P -2, giving > +10 ns setup margin @ 25 MHz)
set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
set_property -dict [list \
    CONFIG.PRIM_SOURCE                {Differential_clock_capable_pin} \
    CONFIG.PRIM_IN_FREQ               {300.000} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {25.000} \
    CONFIG.CLKOUT1_DRIVES             {No_buffer} \
    CONFIG.USE_RESET                  {false} \
] $clk_wiz_0

# Synchronous Reset Generator for `clk_sys_in` (independent of PCIe PERST#!)
set proc_sys_reset_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_0]

# Independent Async Clock-Domain Converters for XDMA M_AXI and M_AXI_LITE
set axi_cc_mm [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 axi_cc_mm]
set axi_cc_lite [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 axi_cc_lite]

# Co-Resident JTAG-to-AXI Master (64-bit AXI4 on `clk_sys_in`)
set jtag_axi_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0]
set_property -dict [list \
    CONFIG.PROTOCOL         {0} \
    CONFIG.M_AXI_DATA_WIDTH {64} \
    CONFIG.M_AXI_ADDR_WIDTH {32} \
] $jtag_axi_0

# Unified `clk_sys_in` SmartConnect Crossbar (2 Slaves: XDMA M_AXI + JTAG_AXI -> 1 Master 4G `M_AXI_MEM`)
# while `axi_cc_lite` drives `M_AXIL_CTRL` (1M BAR0) directly; `vcu_host_router` in RTL steers
# JTAG_AXI/XDMA_M_AXI `0x0000_0000..0x000F_FFFF` into Control BAR with exact 64b->32b lane alignment!
set smartconnect_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_0]
set_property -dict [list \
    CONFIG.NUM_SI   {2} \
    CONFIG.NUM_MI   {1} \
    CONFIG.NUM_CLKS {1} \
] $smartconnect_0

# BD Connections
connect_bd_intf_net $pcie_refclk [get_bd_intf_pins refclk_buf/CLK_IN_D]
connect_bd_net [get_bd_pins refclk_buf/IBUF_OUT]      [get_bd_pins xdma_0/sys_clk_gt]
connect_bd_net [get_bd_pins refclk_buf/IBUF_DS_ODIV2] [get_bd_pins xdma_0/sys_clk]
connect_bd_net $pcie_perstn                           [get_bd_pins xdma_0/sys_rst_n]
connect_bd_intf_net [get_bd_intf_pins xdma_0/pcie_mgt] $pcie_mgt
connect_bd_net [get_bd_pins xdma_0/user_lnk_up]       $pcie_user_lnk_up
connect_bd_net $usr_irq_req                           [get_bd_pins xdma_0/usr_irq_req]

connect_bd_intf_net $sysclk1_300                      [get_bd_intf_pins clk_wiz_0/CLK_IN1_D]
connect_bd_net [get_bd_pins clk_wiz_0/clk_out1]       $clk_raw_out
connect_bd_net [get_bd_pins clk_wiz_0/locked]         $mmcm_locked_out

connect_bd_net $clk_sys_in                            [get_bd_pins proc_sys_reset_0/slowest_sync_clk]
connect_bd_net [get_bd_pins clk_wiz_0/locked]         [get_bd_pins proc_sys_reset_0/ext_reset_in]
connect_bd_net [get_bd_pins clk_wiz_0/locked]         [get_bd_pins proc_sys_reset_0/dcm_locked]
connect_bd_net [get_bd_pins proc_sys_reset_0/peripheral_reset] $sys_rst_out

set sys_aresetn [get_bd_pins proc_sys_reset_0/interconnect_aresetn]

# XDMA -> Clock Converters -> SmartConnect S00 & S01
connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI]      [get_bd_intf_pins axi_cc_mm/S_AXI]
connect_bd_net [get_bd_pins xdma_0/axi_aclk]             [get_bd_pins axi_cc_mm/s_axi_aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aresetn]          [get_bd_pins axi_cc_mm/s_axi_aresetn]
connect_bd_net $clk_sys_in                               [get_bd_pins axi_cc_mm/m_axi_aclk]
connect_bd_net $sys_aresetn                              [get_bd_pins axi_cc_mm/m_axi_aresetn]

connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI_LITE] [get_bd_intf_pins axi_cc_lite/S_AXI]
connect_bd_net [get_bd_pins xdma_0/axi_aclk]             [get_bd_pins axi_cc_lite/s_axi_aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aresetn]          [get_bd_pins axi_cc_lite/s_axi_aresetn]
connect_bd_net $clk_sys_in                               [get_bd_pins axi_cc_lite/m_axi_aclk]
connect_bd_net $sys_aresetn                              [get_bd_pins axi_cc_lite/m_axi_aresetn]

# JTAG_AXI -> SmartConnect S02
connect_bd_net $clk_sys_in                               [get_bd_pins jtag_axi_0/aclk]
connect_bd_net $sys_aresetn                              [get_bd_pins jtag_axi_0/aresetn]

connect_bd_net $clk_sys_in                               [get_bd_pins smartconnect_0/aclk]
connect_bd_net $sys_aresetn                              [get_bd_pins smartconnect_0/aresetn]

connect_bd_intf_net [get_bd_intf_pins axi_cc_mm/M_AXI]   [get_bd_intf_pins smartconnect_0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins jtag_axi_0/M_AXI]  [get_bd_intf_pins smartconnect_0/S01_AXI]

connect_bd_intf_net [get_bd_intf_pins axi_cc_lite/M_AXI]     $m_axil_ctrl
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] $m_axi_mem

# Address Map Assignment (100% power-of-2 naturally aligned!):
#   M_AXIL_CTRL : 0x0000_0000 [1M] in `/xdma_0/M_AXI_LITE` (PCIe BAR0)
#   M_AXI_MEM   : 0x0000_0000 [4G] in `/xdma_0/M_AXI` and `/jtag_axi_0/Data`
assign_bd_address -target_address_space /xdma_0/M_AXI_LITE [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 1M -offset 0x00000000
assign_bd_address -target_address_space /xdma_0/M_AXI      [get_bd_addr_segs M_AXI_MEM/Reg]   -range 4G -offset 0x00000000
assign_bd_address -target_address_space /jtag_axi_0/Data   [get_bd_addr_segs M_AXI_MEM/Reg]   -range 4G -offset 0x00000000

validate_bd_design
save_bd_design

set bd_file [get_files vcu_host_bd.bd]
set_property synth_checkpoint_mode Hierarchical $bd_file
generate_target all $bd_file

# ------------------------------------------------------------------------------
# 2. Add Read-Only W1.5 v5.6 DUT RTL + Reusable VCU1525 Platform RTL
# ------------------------------------------------------------------------------
set w15_dir [file join $repo_root "products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench"]
set inc_dirs [list \
    [file join $w15_dir "config"] \
    [file join $repo_root "rtl/common"] \
    [file join $repo_root "rtl/core"] \
    [file join $w15_dir "rtl"] \
    [file join $w15_dir "rtl/mcu_core"] \
    [file join $w15_dir "rtl/mem"] \
    [file join $w15_dir "rtl/soc"] \
    [file join $bench_root "rtl"] \
]

set rtl_files [list \
    [file join $repo_root "rtl/common/mosaic_pkg.sv"] \
    [file join $repo_root "rtl/common/mosaic_icg.sv"] \
    [file join $repo_root "rtl/core/frontend/mosaic_decoder.sv"] \
    [file join $repo_root "rtl/core/backend/mosaic_alu.sv"] \
    [file join $repo_root "rtl/core/frontend/mosaic_branch_cmp.sv"] \
    [file join $repo_root "rtl/core/frontend/mosaic_branch_target.sv"] \
    [file join $repo_root "rtl/core/backend/mosaic_muldiv.sv"] \
    [file join $repo_root "rtl/core/lsu_cache/mosaic_amo_alu.sv"] \
    [file join $repo_root "rtl/core/mmu/mosaic_ptw.sv"] \
    [file join $repo_root "rtl/core/mmu/mosaic_ptw2.sv"] \
    [file join $repo_root "rtl/core/mmu/mosaic_tlb.sv"] \
    [file join $repo_root "rtl/core/mmu/mosaic_pmp.sv"] \
    [file join $repo_root "rtl/core/chimera/mosaic_chimera_nano_mcu_fe.sv"] \
    [file join $repo_root "rtl/core/lsu_cache/mosaic_tile_l0_bank.sv"] \
    [file join $repo_root "rtl/core/lsu_cache/mosaic_tile_l0.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_core_pkg.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_amo_alu.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_muldiv_dsp.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_bsram_uoc.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_bpu.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_fp_lane.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_fp_divsqrt.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_fpr_rf.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_vpu_128.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_icache_32k.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_if_stage.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_id_rf_stage.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_ex_stage.sv"] \
    [file join $w15_dir "rtl/mem/w4_tile_l0_data_gw5a.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_lsu_1p5.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_l1d_cache_16k.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_mmu_wrap.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_csr_pmu_trap.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_chimera_ucode_seq.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_chimera_fillopt.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_chimera_fe.sv"] \
    [file join $w15_dir "rtl/mcu_core/mcu_core_top.sv"] \
    [file join $w15_dir "rtl/mem/tang_xip_cache_prefetch.sv"] \
    [file join $w15_dir "rtl/soc/rr_arbiter.sv"] \
    [file join $w15_dir "rtl/soc/skid_buffer.sv"] \
    [file join $w15_dir "rtl/soc/tang_axi4_reg_slice64.sv"] \
    [file join $w15_dir "rtl/soc/tang_axi4_smart_hub.sv"] \
    [file join $w15_dir "rtl/soc/tang_st7735s_spi_dma.sv"] \
    [file join $bench_root "rtl/vcu_bench_pkg.sv"] \
    [file join $bench_root "rtl/vcu_sysmon_guard.sv"] \
    [file join $bench_root "rtl/vcu_dma_coherence_inj.sv"] \
    [file join $bench_root "rtl/vcu_emu_ram_axi.sv"] \
    [file join $bench_root "rtl/vcu_emu_flash_psram.sv"] \
    [file join $bench_root "rtl/vcu_emu_periph.sv"] \
    [file join $bench_root "rtl/vcu_ctrl_sysmon_regs.sv"] \
    [file join $bench_root "rtl/vcu_dut_w15_adapter.sv"] \
    [file join $bench_root "rtl/vcu_bench_core.sv"] \
    [file join $bench_root "rtl/vcu_host_router.sv"] \
    [file join $bench_root "rtl/vcu1525_pcie_shell_top.sv"] \
]

# Vivado 2026.2 IEEE-1800 [Synth 8-6735] rejects `input logic` ports when
# `` `default_nettype none `` is active because `logic` is a data type rather than
# an explicit `wire`/`var` net type. To keep `rtl/core/*` and W1.5 RTL 100%
# unmodified in git while Verilator `-Wall` enforces `default_nettype none`,
# stage sanitized copies into `$build_dir/rtl_staged/` for Vivado synthesis.
set staged_dir [file join $build_dir "rtl_staged"]
file mkdir $staged_dir
set staged_rtl_files [list]
set idx 0
foreach src_f $rtl_files {
    set base_n [format "%02d_%s" $idx [file tail $src_f]]
    set dst_f  [file join $staged_dir $base_n]
    set fp_in  [open $src_f "r"]
    set raw    [read $fp_in]
    close $fp_in
    set clean  [regsub -all {`default_nettype\s+none} $raw "`default_nettype wire"]
    set fp_out [open $dst_f "w"]
    puts -nonewline $fp_out $clean
    close $fp_out
    lappend staged_rtl_files $dst_f
    incr idx
}

add_files -norecurse $staged_rtl_files
set_property file_type SystemVerilog [get_files *.sv]
set_property include_dirs $inc_dirs [current_fileset]
set_property top vcu1525_pcie_shell_top [current_fileset]

add_files -fileset constrs_1 -norecurse [file join $bench_root "xdc/vcu1525_pcie_gen3x4.xdc"]

# ------------------------------------------------------------------------------
# 3. Launch Out-of-Context IP Synthesis + Top Synthesis + Implementation + Bitstream
# ------------------------------------------------------------------------------
launch_runs synth_1 -jobs $num_jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    puts "ERROR: synth_1 failed! Status = [get_property STATUS [get_runs synth_1]]"
    exit 3
}

launch_runs impl_1 -to_step write_bitstream -jobs $num_jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    puts "ERROR: impl_1 / write_bitstream failed! Status = [get_property STATUS [get_runs impl_1]]"
    exit 4
}

# ------------------------------------------------------------------------------
# 4. Open Implemented Design, Verify OVERTEMPSHUTDOWN + Timing Closure, Archive Reports
# ------------------------------------------------------------------------------
open_run impl_1

set ot_prop [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
puts "VERIFY BITSTREAM.CONFIG.OVERTEMPSHUTDOWN = $ot_prop"
if {[string tolower $ot_prop] ne "enable"} {
    puts "FATAL SAFETY ERROR: BITSTREAM.CONFIG.OVERTEMPSHUTDOWN is '$ot_prop' (MUST BE Enable)!"
    exit 5
}

report_utilization     -file [file join $rpt_dir "utilization_impl.rpt"]
report_utilization -hierarchical -file [file join $rpt_dir "utilization_hier.rpt"]
report_timing_summary  -max_paths 20 -file [file join $rpt_dir "timing_summary.rpt"]
report_clock_interaction -file [file join $rpt_dir "clock_interaction.rpt"]
report_power           -file [file join $rpt_dir "power_summary.rpt"]
report_drc             -file [file join $rpt_dir "drc_impl.rpt"]

set wns [get_property STATS.WNS [get_runs impl_1]]
set tns [get_property STATS.TNS [get_runs impl_1]]
set whs [get_property STATS.WHS [get_runs impl_1]]
set ths [get_property STATS.THS [get_runs impl_1]]

set summary_fp [open [file join $rpt_dir "build_signoff_summary.txt"] "w"]
puts $summary_fp "FPGA_PART=$fpga_part"
puts $summary_fp "OVERTEMPSHUTDOWN=$ot_prop"
puts $summary_fp "WNS_NS=$wns"
puts $summary_fp "TNS_NS=$tns"
puts $summary_fp "WHS_NS=$whs"
puts $summary_fp "THS_NS=$ths"
close $summary_fp

set bit_src [file join $build_dir $proj_name "${proj_name}.runs" "impl_1" "vcu1525_pcie_shell_top.bit"]
set ltx_src [file join $build_dir $proj_name "${proj_name}.runs" "impl_1" "vcu1525_pcie_shell_top.ltx"]
set bit_dst [file join $build_dir "vcu1525_w15_${fpga_part}.bit"]
set ltx_dst [file join $build_dir "vcu1525_w15_${fpga_part}.ltx"]

if {[file exists $bit_src]} {
    file copy -force $bit_src $bit_dst
    puts "BITSTREAM_READY=$bit_dst"
}
if {[file exists $ltx_src]} {
    file copy -force $ltx_src $ltx_dst
    puts "PROBES_READY=$ltx_dst"
}

puts "=== VIVADO BUILD COMPLETE: WNS=$wns ns, TNS=$tns ns, WHS=$whs ns, THS=$ths ns ==="
if {$wns < 0.0 || $whs < 0.0} {
    puts "ERROR: Timing violation detected (WNS=$wns, WHS=$whs)!"
    exit 6
}
exit 0
