# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/u200_ddr4_bringup/build_u200_w4_v31_ddr4.tcl
# Ready-to-Run Vivado 2026.2 Batch Build Script for:
#   - Target Device : Xilinx Alveo U200 / VCU1525 (`xcu200-fsgd2104-2-e`)
#                     (directly unlocked by `/home/baitian6641/.Xilinx/Xilinx.lic`
#                      License_Tier:ALVEO)
#   - DDR4 Memory   : 1x 8 GiB Lexar DDR4-3200 Non-ECC 1Rx8 UDIMM (`X005BA0VF9`)
#                     strictly configured as UDIMMs, 64-bit, ECC=Disabled, 1Rx8
#                     (8Gbit x8 dies), <= 2400 MT/s (2400 or 2133 MT/s),
#                     parameterizable channel C0 / C1 (1st slot bottom-to-top)
#   - Host Transport: PCIe Gen3 x4 XDMA (PCIE40E4_X1Y2, GTY_Quad_227, lanes [3:0])
#                     + co-resident JTAG-to-AXI (`jtag_axi_0`)
#   - Thermal Safety: Mandatory 3-Layer SYSMONE4 Over-Temperature Protection:
#                       L1: Hard OT <= 95.0 C (`INIT_53=16'hBC93`, `INIT_57=16'hB00A`,
#                           `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable`)
#                       L2: Soft hardware thermal guard >= 85.0 C (BUFGCE + DUT reset)
#                       L3: Host/JTAG watchdog <= 75.0 C
#
# Environment Overrides:
#   REPO_ROOT     : Path to MosaicRV checkout
#   BUILD_DIR     : Isolated Vivado output directory
#   FPGA_PART     : Default `xcu200-fsgd2104-2-e`
#   DDR4_CHANNEL  : `C0` (default) or `C1` (1st DIMM slot bottom-to-top)
#   DDR4_SPEED_MT : `2400` (default) or `2133` (strictly <= 2400 MT/s!)
#   DUT_CLK_MHZ   : W4 core clock in MHz (default `50.000`)
#   JOBS          : Parallel Vivado threads (default `12`)
#   BD_ONLY       : Set `1` to validate Block Design & IP generation without PnR
# ==============================================================================

set script_dir [file dirname [file normalize [info script]]]
if {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne ""} {
    set repo_root [file normalize $::env(REPO_ROOT)]
} else {
    set repo_root [file normalize [file join $script_dir ".." ".." ".."]]
}

if {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne ""} {
    set build_dir [file normalize $::env(BUILD_DIR)]
} else {
    set build_dir [file join $repo_root "build" "u200_w4_v31_ddr4"]
}

if {[info exists ::env(FPGA_PART)] && $::env(FPGA_PART) ne ""} {
    set fpga_part $::env(FPGA_PART)
} else {
    set fpga_part "xcu200-fsgd2104-2-e"
}

if {[info exists ::env(DDR4_CHANNEL)] && $::env(DDR4_CHANNEL) ne ""} {
    set ddr4_channel [string toupper $::env(DDR4_CHANNEL)]
} else {
    set ddr4_channel "C0"
}
if {$ddr4_channel ne "C0" && $ddr4_channel ne "C1"} {
    puts "ERROR: DDR4_CHANNEL must be C0 or C1 (got '$ddr4_channel')."
    exit 2
}

if {[info exists ::env(DDR4_SPEED_MT)] && $::env(DDR4_SPEED_MT) ne ""} {
    set ddr4_speed_mt $::env(DDR4_SPEED_MT)
} else {
    set ddr4_speed_mt 2400
}
if {$ddr4_speed_mt > 2400} {
    puts "ERROR: DDR4_SPEED_MT=$ddr4_speed_mt exceeds safe 2400 MT/s limit for U200 UDIMM!"
    exit 2
}
if {$ddr4_speed_mt == 2400} {
    set ddr4_tck_ps 833
} elseif {$ddr4_speed_mt == 2133} {
    set ddr4_tck_ps 938
} else {
    puts "ERROR: Supported DDR4_SPEED_MT values are 2400 or 2133 (got '$ddr4_speed_mt')."
    exit 2
}

if {[info exists ::env(DUT_CLK_MHZ)] && $::env(DUT_CLK_MHZ) ne ""} {
    set dut_clk_mhz $::env(DUT_CLK_MHZ)
} else {
    set dut_clk_mhz 50.000
}

if {[info exists ::env(JOBS)] && $::env(JOBS) ne ""} {
    set num_jobs $::env(JOBS)
} else {
    set num_jobs 12
}

set bd_only 0
if {[info exists ::env(BD_ONLY)] && $::env(BD_ONLY) eq "1"} {
    set bd_only 1
}

puts "======================================================================"
puts " Alveo U200 W4 Chimera-Omni v3.1 + 8 GiB Lexar DDR4 Vivado Build"
puts "   REPO_ROOT     = $repo_root"
puts "   BUILD_DIR     = $build_dir"
puts "   FPGA_PART     = $fpga_part"
puts "   DDR4_DIMM     = Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM (X005BA0VF9)"
puts "   DDR4_CHANNEL  = $ddr4_channel (64-bit Non-ECC, ${ddr4_speed_mt} MT/s, tCK=${ddr4_tck_ps} ps)"
puts "   PCIE_LINK     = Gen3 x4 (PCIE40E4_X1Y2, GTY_Quad_227, Lanes 0..3)"
puts "   SYSMONE4      = OT<=95.0C (INIT_53=16'hBC93, INIT_57=16'hB00A), Soft>=85.0C"
puts "   DUT_CLK_MHZ   = $dut_clk_mhz MHz"
puts "   JOBS          = $num_jobs"
puts "======================================================================"

if {[llength [get_parts $fpga_part]] == 0} {
    puts "ERROR: Requested part '$fpga_part' is not available under active Vivado license."
    exit 2
}

file mkdir $build_dir
set rpt_dir [file join $build_dir "reports"]
file mkdir $rpt_dir

set proj_name "u200_w4_v31_ddr4_${ddr4_channel}_${ddr4_speed_mt}"
create_project -force $proj_name [file join $build_dir $proj_name] -part $fpga_part
set_property target_language Verilog [current_project]

# Bind Alveo U200 / VCU1525 board part if installed in Vivado BoardStore
set u200_boards [get_board_parts -quiet "*au200*"]
if {[llength $u200_boards] > 0} {
    set_property board_part [lindex $u200_boards 0] [current_project]
    puts "INFO: Bound Alveo U200 board_part = [lindex $u200_boards 0]"
} else {
    set vcu_boards [get_board_parts -quiet "*vcu1525*"]
    if {[llength $vcu_boards] > 0} {
        set_property board_part [lindex $vcu_boards 0] [current_project]
        puts "INFO: Bound VCU1525 board_part = [lindex $vcu_boards 0]"
    } else {
        puts "WARN: Neither au200 nor vcu1525 board_part installed; using explicit XDC pinouts."
    }
}

# ------------------------------------------------------------------------------
# 1. Create Dual-Transport + 8 GiB DDR4 MIG Block Design (`u200_w4_v31_bd`)
#    - `xdma_0`       : PCIe Gen3 x4 (PCIE40E4_X1Y2, GTY_Quad_227, PF0=0x9034)
#    - `jtag_axi_0`   : Co-resident 64-bit JTAG-to-AXI master (always-on clk_sys)
#    - `ddr4_0`       : UltraScale+ DDR4 MIG configured STRICTLY for:
#                         UDIMMs, 64-bit, ECC=Disabled, 1Rx8 (8Gbit x8), <=2400 MT/s
#    - `smartconnect` : Unified 36-bit AXI fabric (BAR0 Ctrl + 8 GiB DDR4 @ 0x8000_0000)
#    - `clk_wiz_0`    : 300 MHz diff -> DUT/sys unbuffered clock -> matched BUFGCE
# ------------------------------------------------------------------------------
create_bd_design "u200_w4_v31_bd"

set pcie_mgt    [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:pcie_7x_mgt_rtl:1.0 pcie_mgt]
set pcie_refclk [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0  pcie_refclk]
set_property CONFIG.FREQ_HZ 100000000 $pcie_refclk

set sysclk1_300 [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0  sysclk1_300]
set_property CONFIG.FREQ_HZ 300000000 $sysclk1_300

set ddr4_sysclk [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:diff_clock_rtl:1.0  ddr4_sysclk]
set_property CONFIG.FREQ_HZ 300000000 $ddr4_sysclk

set ddr4_if     [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:ddr4_rtl:1.0        c0_ddr4]

set m_axil_ctrl [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 M_AXIL_CTRL]
set_property -dict [list \
    CONFIG.PROTOCOL   {AXI4LITE} \
    CONFIG.ADDR_WIDTH {32} \
    CONFIG.DATA_WIDTH {32} \
] $m_axil_ctrl

set s_axi_w4    [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_W4_DUT]
set_property -dict [list \
    CONFIG.PROTOCOL   {AXI4} \
    CONFIG.ADDR_WIDTH {36} \
    CONFIG.DATA_WIDTH {64} \
] $s_axi_w4

set pcie_perstn      [create_bd_port -dir I -type rst pcie_perstn]
set_property CONFIG.POLARITY ACTIVE_LOW $pcie_perstn
set pcie_user_lnk_up [create_bd_port -dir O pcie_user_lnk_up]
set ddr4_calib_done  [create_bd_port -dir O ddr4_calib_done]
set usr_irq_req      [create_bd_port -dir I -from 1 -to 0 usr_irq_req]
set clk_raw_out      [create_bd_port -dir O -type clk clk_raw_out]
set mmcm_locked_out  [create_bd_port -dir O mmcm_locked_out]
set clk_sys_in       [create_bd_port -dir I -type clk clk_sys_in]
set_property CONFIG.ASSOCIATED_BUSIF {M_AXIL_CTRL:S_AXI_W4_DUT} $clk_sys_in
set sys_rst_out      [create_bd_port -dir O -from 0 -to 0 -type rst sys_rst_out]

# PCIe RefClk IBUFDS_GTE4
set refclk_buf [create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf:2.2 refclk_buf]
set_property CONFIG.C_BUF_TYPE {IBUFDSGTE} $refclk_buf

# PCIe Gen3 x4 XDMA (STRICTLY X4 on PCIE40E4_X1Y2 + GTY_Quad_227)
set xdma_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:xdma:4.2 xdma_0]
set_property -dict [list \
    CONFIG.mode_selection             {Advanced} \
    CONFIG.en_gt_selection            {true} \
    CONFIG.pcie_blk_locn              {X1Y2} \
    CONFIG.select_quad                {GTY_Quad_227} \
    CONFIG.pl_link_cap_max_link_width {X4} \
    CONFIG.pl_link_cap_max_link_speed {8.0_GT/s} \
    CONFIG.axi_data_width             {128_bit} \
    CONFIG.axi_addr_width             {64} \
    CONFIG.axisten_freq               {250} \
    CONFIG.axilite_master_en          {true} \
    CONFIG.axilite_master_size        {1} \
    CONFIG.axilite_master_scale       {Megabytes} \
    CONFIG.xdma_num_usr_irq           {2} \
    CONFIG.pf0_device_id              {9034} \
    CONFIG.msi_rx_pin_en              {TRUE} \
] $xdma_0

# Clocking Wizard: 300 MHz LVDS -> DUT/sys unbuffered clock (fed into BUFGCE thermal gate!)
set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
set_property -dict [list \
    CONFIG.PRIM_SOURCE                {Differential_clock_capable_pin} \
    CONFIG.PRIM_IN_FREQ               {300.000} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $dut_clk_mhz \
    CONFIG.CLKOUT1_DRIVES             {No_buffer} \
    CONFIG.USE_RESET                  {false} \
] $clk_wiz_0

# Synchronous Reset Generator (independent of PCIe PERST#!)
set proc_sys_reset_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_0]
set ddr4_rst_gen     [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 ddr4_rst_gen]

# Co-Resident JTAG-to-AXI Master (64-bit AXI4 on always-on `clk_sys_in`)
set jtag_axi_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0]
set_property -dict [list \
    CONFIG.PROTOCOL         {0} \
    CONFIG.M_AXI_DATA_WIDTH {64} \
    CONFIG.M_AXI_ADDR_WIDTH {32} \
] $jtag_axi_0

# UltraScale+ DDR4 MIG IP strictly configured for Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM:
#   - MemoryType  = UDIMMs (NOT RDIMMs!)
#   - DataWidth   = 64     (NOT 72!)
#   - Ecc         = false  (ECC=Disabled!)
#   - MemoryPart  = MTA8ATF1G64AZ-2G3 (1Rx8, 8Gbit x8 dies = 8 GiB)
#   - TimePeriod  = 833 ps (2400 MT/s) or 938 ps (2133 MT/s) (strictly <= 2400 MT/s!)
set ddr4_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr4_0]
set ddr4_cfg_list [list \
    CONFIG.C0.DDR4_MemoryType      {UDIMMs} \
    CONFIG.C0.DDR4_MemoryPart      {MTA8ATF1G64AZ-2G3} \
    CONFIG.C0.DDR4_DataWidth       {64} \
    CONFIG.C0.DDR4_Ecc             {false} \
    CONFIG.C0.DDR4_TimePeriod      $ddr4_tck_ps \
    CONFIG.C0.DDR4_InputClockPeriod {3332} \
    CONFIG.C0.DDR4_AxiSelection    {true} \
    CONFIG.C0.DDR4_AxiDataWidth    {512} \
    CONFIG.C0.DDR4_AxiAddressWidth {33} \
    CONFIG.C0.DDR4_AxiArbitrationScheme {RD_PRI_REG} \
    CONFIG.C0.DDR4_AxiNarrowBurst  {false} \
    CONFIG.C0.DDR4_CasLatency      {17} \
    CONFIG.C0.DDR4_CasWriteLatency {12} \
    CONFIG.C0.DDR4_DataMask        {DM_NO_DBI} \
]
if {[llength [get_board_parts -quiet "*au200*"]] > 0 || [llength [get_board_parts -quiet "*vcu1525*"]] > 0} {
    if {$ddr4_channel eq "C0"} {
        lappend ddr4_cfg_list CONFIG.C0_DDR4_BOARD_INTERFACE {ddr4_sdram_c0}
        lappend ddr4_cfg_list CONFIG.C0_CLOCK_BOARD_INTERFACE {default_300mhz_clk0}
    } else {
        lappend ddr4_cfg_list CONFIG.C0_DDR4_BOARD_INTERFACE {ddr4_sdram_c1}
        lappend ddr4_cfg_list CONFIG.C0_CLOCK_BOARD_INTERFACE {default_300mhz_clk1}
    }
}
set_property -dict $ddr4_cfg_list $ddr4_0

# Clock Domain Converters & Unified 3x2 SmartConnect
# Slaves: S00=XDMA M_AXI, S01=JTAG_AXI, S02=W4 Chimera-Omni v3.1 DUT
# Masters: M00=8 GiB DDR4 MIG (`0x8000_0000..0x2_7FFF_FFFF`), M01=Control/MMIO BAR
set axi_cc_lite [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_clock_converter:2.1 axi_cc_lite]
set smartconnect_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_0]
set_property -dict [list \
    CONFIG.NUM_SI   {3} \
    CONFIG.NUM_MI   {1} \
    CONFIG.NUM_CLKS {3} \
] $smartconnect_0

# Connect PCIe & System Clocks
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

# Connect DDR4 MIG
connect_bd_intf_net $ddr4_sysclk                      [get_bd_intf_pins ddr4_0/C0_SYS_CLK]
connect_bd_intf_net [get_bd_intf_pins ddr4_0/C0_DDR4] $ddr4_if
connect_bd_net [get_bd_pins proc_sys_reset_0/peripheral_reset] [get_bd_pins ddr4_0/sys_rst]
connect_bd_net [get_bd_pins ddr4_0/c0_init_calib_complete] $ddr4_calib_done
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]    [get_bd_pins ddr4_rst_gen/slowest_sync_clk]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk_sync_rst] [get_bd_pins ddr4_rst_gen/ext_reset_in]
connect_bd_net [get_bd_pins ddr4_rst_gen/peripheral_aresetn] [get_bd_pins ddr4_0/c0_ddr4_aresetn]

# Connect AXI-Lite Control BAR (XDMA -> Clock Converter -> M_AXIL_CTRL)
connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI_LITE] [get_bd_intf_pins axi_cc_lite/S_AXI]
connect_bd_net [get_bd_pins xdma_0/axi_aclk]             [get_bd_pins axi_cc_lite/s_axi_aclk]
connect_bd_net [get_bd_pins xdma_0/axi_aresetn]          [get_bd_pins axi_cc_lite/s_axi_aresetn]
connect_bd_net $clk_sys_in                               [get_bd_pins axi_cc_lite/m_axi_aclk]
connect_bd_net $sys_aresetn                              [get_bd_pins axi_cc_lite/m_axi_aresetn]
connect_bd_intf_net [get_bd_intf_pins axi_cc_lite/M_AXI] $m_axil_ctrl

# Connect SmartConnect (3 clocks: aclk=xdma, aclk1=clk_sys_in, aclk2=ddr4_ui_clk)
connect_bd_net [get_bd_pins xdma_0/axi_aclk]          [get_bd_pins smartconnect_0/aclk]
connect_bd_net $clk_sys_in                            [get_bd_pins smartconnect_0/aclk1]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]    [get_bd_pins smartconnect_0/aclk2]
connect_bd_net $sys_aresetn                           [get_bd_pins smartconnect_0/aresetn]

connect_bd_net $clk_sys_in                            [get_bd_pins jtag_axi_0/aclk]
connect_bd_net $sys_aresetn                           [get_bd_pins jtag_axi_0/aresetn]

connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI]       [get_bd_intf_pins smartconnect_0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins jtag_axi_0/M_AXI]   [get_bd_intf_pins smartconnect_0/S01_AXI]
connect_bd_intf_net $s_axi_w4                             [get_bd_intf_pins smartconnect_0/S02_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] [get_bd_intf_pins ddr4_0/C0_DDR4_S_AXI]

# Address Map Assignment:
#   - PCIe BAR0 AXI-Lite Control/SYSMON4: 0x0000_0000 [1M]
#   - 8 GiB Lexar DDR4 Main Memory      : 0x00_8000_0000 [8G] (matches memory_u200_ddr4_8g.json!)
#   - JTAG-AXI 32-bit low-2G alias      : 0x8000_0000 [2G] (for instant JTAG calibration & boot)
assign_bd_address -target_address_space /xdma_0/M_AXI_LITE [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 1M -offset 0x00000000
assign_bd_address -target_address_space /xdma_0/M_AXI      [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 8G -offset 0x0080000000
assign_bd_address -target_address_space /S_AXI_W4_DUT      [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 8G -offset 0x0080000000
assign_bd_address -target_address_space /jtag_axi_0/Data   [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 2G -offset 0x80000000

validate_bd_design
save_bd_design

set bd_file [get_files u200_w4_v31_bd.bd]
set_property synth_checkpoint_mode Hierarchical $bd_file
generate_target all $bd_file

# Add verified Alveo U200 PCIe Gen3 x4 + SYSMONE4 OVERTEMPSHUTDOWN XDC
add_files -fileset constrs_1 -norecurse [file join $script_dir "u200_pcie_gen3x4_ddr4_sysmon.xdc"]

# ------------------------------------------------------------------------------
# 2. Generate W4_STD_PROD SKU Manifest with 8 GiB DDR4 Cacheable Map (`W4-OS-GAP-01`)
# ------------------------------------------------------------------------------
set sku_out [file join $build_dir "sku_w4_u200_ddr4_8g"]
set mem_json [file join $script_dir "memory_u200_ddr4_8g.json"]
puts "INFO: Generating 8 GiB DDR4 cacheable mosaic_cfg_pkg.svh -> $sku_out"
exec python3 [file join $repo_root "products/w4_chimera_mpu/scripts/gen_product_manifest.py"] \
    --sku W4_STD_PROD --memory-map $mem_json --out $sku_out

if {$bd_only} {
    puts "=== BD_ONLY=1 COMPLETE: u200_w4_v31_bd + 8 GiB DDR4 MIG + PCIe Gen3 x4 validated! ==="
    exit 0
}

# ------------------------------------------------------------------------------
# 3. Synthesize, Implement, Verify Mandatory SYSMONE4 OVERTEMPSHUTDOWN, Write Bitstream
# ------------------------------------------------------------------------------
set bd_wrapper [make_wrapper -files $bd_file -top]
add_files -norecurse $bd_wrapper
set_property top u200_w4_v31_bd_wrapper [current_fileset]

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

open_run impl_1

# MANDATORY HARDWARE SAFETY CHECK: NEVER emit a bitstream without OVERTEMPSHUTDOWN Enable!
set ot_prop [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
puts "VERIFY BITSTREAM.CONFIG.OVERTEMPSHUTDOWN = $ot_prop"
if {[string tolower $ot_prop] ne "enable"} {
    puts "FATAL SAFETY ERROR: BITSTREAM.CONFIG.OVERTEMPSHUTDOWN is '$ot_prop' (MUST BE Enable)!"
    exit 5
}

report_utilization     -file [file join $rpt_dir "utilization_impl.rpt"]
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
puts $summary_fp "DDR4_CHANNEL=$ddr4_channel"
puts $summary_fp "DDR4_SPEED_MT=$ddr4_speed_mt"
puts $summary_fp "OVERTEMPSHUTDOWN=$ot_prop"
puts $summary_fp "SYSMON_OT_UPPER_C=95.0 (INIT_53=16'hBC93)"
puts $summary_fp "SYSMON_OT_LOWER_C=70.0 (INIT_57=16'hB00A)"
puts $summary_fp "SYSMON_SOFT_GUARD_C=85.0 (INIT_50=16'hB794)"
puts $summary_fp "WNS_NS=$wns"
puts $summary_fp "TNS_NS=$tns"
puts $summary_fp "WHS_NS=$whs"
puts $summary_fp "THS_NS=$ths"
close $summary_fp

set bit_src [file join $build_dir $proj_name "${proj_name}.runs" "impl_1" "u200_w4_v31_bd_wrapper.bit"]
set ltx_src [file join $build_dir $proj_name "${proj_name}.runs" "impl_1" "u200_w4_v31_bd_wrapper.ltx"]
set bit_dst [file join $build_dir "u200_w4_v31_ddr4_${ddr4_channel}_${ddr4_speed_mt}.bit"]
set ltx_dst [file join $build_dir "u200_w4_v31_ddr4_${ddr4_channel}_${ddr4_speed_mt}.ltx"]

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
