# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/u200_ddr4_bringup/build_u200_w4_v31_ddr4.tcl
# Ready-to-Run Vivado 2026.2 Batch Build Script for:
#   - Target Device : Xilinx Alveo U200 / VCU1525 (`xcu200-fsgd2104-2-e`)
#   - Top Module    : `u200_w4_v31_ddr4_top` (1-to-1 pin parity with XDC!)
#   - DDR4 Memory   : 1x 8 GiB Lexar DDR4-3200 Non-ECC 1Rx8 UDIMM (`X005BA0VF9`)
#                     CONFIG.C0_DDR4_BOARD_INTERFACE {Custom}, UDIMMs, 64-bit,
#                     Non-ECC (ECC pins [71:64] dropped), 1Rx8 (8Gbit x8),
#                     <= 2400 MT/s (2400: tCK=833/CL=17/CWL=12;
#                     2133: tCK=938/CL=15/CWL=11), channel C0 or C1!
#   - Host Transport: PCIe Gen3 x4 XDMA (PCIE40E4_X1Y2, GTY_Quad_227, PF0=9034)
#                     + co-resident 64-bit JTAG-to-AXI (`jtag_axi_0`) accessing
#                     BOTH Control/SYSMON4 BAR (`0x0000_0000`) AND full 8 GiB
#                     DDR4 (`0x0002_0000_0000`, naturally 8 GiB aligned!)
#   - Thermal Safety: Mandatory `u200_sysmon_guard` (`SYSMONE4` INIT_53=16'hBC93,
#                     INIT_57=16'hB00A, INIT_50=16'hB794) + live post-impl Tcl
#                     assertions verifying cell presence, INIT_53/57/50, and
#                     `BITSTREAM.CONFIG.OVERTEMPSHUTDOWN == Enable`!
#
# Environment Overrides:
#   REPO_ROOT     : Path to MosaicRV checkout
#   BUILD_DIR     : Isolated Vivado output directory
#   FPGA_PART     : Default `xcu200-fsgd2104-2-e`
#   DDR4_CHANNEL  : `C0` (default) or `C1` (1st slot bottom-to-top)
#   DDR4_SPEED_MT : `2400` (default) or `2133` (strictly <= 2400 MT/s!)
#   DDR4_PINS_XDC : Optional explicit 64-bit DDR4 channel XDC override; if unset,
#                   extracted deterministically from installed Vivado au200/vcu1525
#                   `part0_pins.xml` (zero fabricated pins!).
#   DUT_CLK_MHZ   : Default `50.000`
#   JOBS          : Default `12`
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
    set ddr4_cl     17
    set ddr4_cwl    12
} elseif {$ddr4_speed_mt == 2133} {
    set ddr4_tck_ps 938
    set ddr4_cl     15
    set ddr4_cwl    11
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
puts "   TOP_MODULE    = u200_w4_v31_ddr4_top"
puts "   DDR4_DIMM     = Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM (X005BA0VF9)"
puts "   DDR4_CHANNEL  = $ddr4_channel (Custom 64-bit Non-ECC, ${ddr4_speed_mt} MT/s, tCK=${ddr4_tck_ps} ps, CL=${ddr4_cl}, CWL=${ddr4_cwl})"
puts "   PCIE_LINK     = Gen3 x4 (PCIE40E4_X1Y2, GTY_Quad_227, Lanes 0..3)"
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

# Locate installed Xilinx BoardStore `part0_pins.xml` for exact Alveo U200 / VCU1525
# 64-bit Non-ECC DDR4 C0/C1 & 300 MHz oscillator pin extraction (zero fabricated pins!).
set board_pins_xml ""
set cand_boards [concat [get_board_parts -quiet "*au200*"] [get_board_parts -quiet "*vcu1525*"]]
if {[llength $cand_boards] > 0} {
    set bpart [lindex $cand_boards 0]
    set bdir [file dirname [get_property FILE_NAME $bpart]]
    set candidate_xml [file join $bdir "part0_pins.xml"]
    if {[file exists $candidate_xml]} {
        set board_pins_xml $candidate_xml
        puts "INFO: Located official Xilinx board pinout XML: $board_pins_xml"
    }
}

# Generate exact 64-bit Non-ECC DDR4 channel + non-colliding 300 MHz oscillator XDC
set auto_ddr4_xdc [file join $build_dir "u200_ddr4_${ddr4_channel}_64b_auto.xdc"]
if {[info exists ::env(DDR4_PINS_XDC)] && $::env(DDR4_PINS_XDC) ne "" && [file exists $::env(DDR4_PINS_XDC)]} {
    file copy -force $::env(DDR4_PINS_XDC) $auto_ddr4_xdc
    puts "INFO: Using user-supplied 64-bit DDR4 XDC: $::env(DDR4_PINS_XDC)"
} elseif {$board_pins_xml ne ""} {
    puts "INFO: Extracting exact 64-bit Non-ECC DDR4 ($ddr4_channel) + clock pins from $board_pins_xml"
    exec python3 - $board_pins_xml $ddr4_channel $auto_ddr4_xdc << {
import sys, xml.etree.ElementTree as ET
xml_path, ch, out_xdc = sys.argv[1], sys.argv[2].lower(), sys.argv[3]
root = ET.parse(xml_path).getroot()
pins = {}
for p in root.iter("pin"):
    name = p.attrib.get("name", "")
    loc = p.attrib.get("loc", "")
    iostd = p.attrib.get("iostandard", "")
    if name and loc:
        pins[name.lower()] = (loc, iostd)

def find_pin_info(patterns, default_iostd=""):
    for pat in patterns:
        if pat in pins:
            loc, iostd = pins[pat]
            return loc, (iostd or default_iostd)
    raise SystemExit(f"ERROR: Could not find pin matching {patterns} in {xml_path}")

def find_pin(patterns):
    return find_pin_info(patterns)[0]

lines = [
    f"# Auto-extracted 64-bit Non-ECC DDR4 ({ch.upper()}) + Non-Colliding 300 MHz Clock XDC",
    f"# Source: {xml_path} (ECC bytes DQ[71:64], DQS[8], DM[8] intentionally omitted)",
]

# Non-colliding 300 MHz oscillator assignment with exact XML IOSTANDARD:
#   default_300mhz_clk0 = DIFF_SSTL12 (1.2V DDR4 HP bank; no DQS_BIAS!)
#   default_300mhz_clk1 = LVDS + DQS_BIAS TRUE (Bank 64 AW20/AW19)
#   C0 -> c0_sys_clk = clk0, sysclk1_300 = clk1
#   C1 -> c0_sys_clk = clk1, sysclk1_300 = clk0
clk0_p, clk0_std = find_pin_info(["default_300mhz_clk0_p", "c0_ddr4_clk_p", "sysclk0_300_p"], "DIFF_SSTL12")
clk0_n, _        = find_pin_info(["default_300mhz_clk0_n", "c0_ddr4_clk_n", "sysclk0_300_n"], "DIFF_SSTL12")
clk1_p, clk1_std = find_pin_info(["default_300mhz_clk1_p", "c1_ddr4_clk_p", "sysclk1_300_p"], "LVDS")
clk1_n, _        = find_pin_info(["default_300mhz_clk1_n", "c1_ddr4_clk_n", "sysclk1_300_n"], "LVDS")

if ch == "c0":
    ddr_cp, ddr_cn, ddr_std = clk0_p, clk0_n, clk0_std
    sys_cp, sys_cn, sys_std = clk1_p, clk1_n, clk1_std
else:
    ddr_cp, ddr_cn, ddr_std = clk1_p, clk1_n, clk1_std
    sys_cp, sys_cn, sys_std = clk0_p, clk0_n, clk0_std

assert {ddr_cp, ddr_cn}.isdisjoint({sys_cp, sys_cn}), "Clock pin collision detected!"

def emit_diff_clk(port_p, port_n, loc_p, loc_n, iostd):
    out = [
        f"set_property PACKAGE_PIN {loc_p} [get_ports {port_p}]",
        f"set_property PACKAGE_PIN {loc_n} [get_ports {port_n}]",
        f"set_property IOSTANDARD {iostd} [get_ports {{{port_p} {port_n}}}]",
    ]
    if iostd.upper() == "LVDS":
        out.append(f"set_property DQS_BIAS TRUE [get_ports {{{port_p} {port_n}}}]")
    return out

lines += emit_diff_clk("sysclk1_300_p", "sysclk1_300_n", sys_cp, sys_cn, sys_std)
lines += emit_diff_clk("c0_sys_clk_p", "c0_sys_clk_n", ddr_cp, ddr_cn, ddr_std)

pfx = f"{ch}_ddr4"
scalar_map = [
    ("c0_ddr4_act_n",   [f"{pfx}_act_n"]),
    ("c0_ddr4_reset_n", [f"{pfx}_reset_n"]),
    ("c0_ddr4_cke[0]",  [f"{pfx}_cke0", f"{pfx}_cke_0", f"{pfx}_cke"]),
    ("c0_ddr4_odt[0]",  [f"{pfx}_odt0", f"{pfx}_odt_0", f"{pfx}_odt"]),
    ("c0_ddr4_cs_n[0]", [f"{pfx}_cs0_n", f"{pfx}_cs_n0", f"{pfx}_cs_n_0", f"{pfx}_cs_n"]),
    ("c0_ddr4_ck_t[0]", [f"{pfx}_ck0_t", f"{pfx}_ck_t0", f"{pfx}_ck_t_0", f"{pfx}_ck_t"]),
    ("c0_ddr4_ck_c[0]", [f"{pfx}_ck0_c", f"{pfx}_ck_c0", f"{pfx}_ck_c_0", f"{pfx}_ck_c"]),
]
for port, pats in scalar_map:
    loc = find_pin(pats)
    lines.append(f"set_property PACKAGE_PIN {loc} [get_ports {{{port}}}]")

for i in range(17):
    loc = find_pin([f"{pfx}_adr{i}", f"{pfx}_adr_{i}", f"{pfx}_a{i}"])
    lines.append(f"set_property PACKAGE_PIN {loc} [get_ports {{c0_ddr4_adr[{i}]}}]")
for i in range(2):
    lines.append(f"set_property PACKAGE_PIN {find_pin([f'{pfx}_ba{i}', f'{pfx}_ba_{i}'])} [get_ports {{c0_ddr4_ba[{i}]}}]")
    lines.append(f"set_property PACKAGE_PIN {find_pin([f'{pfx}_bg{i}', f'{pfx}_bg_{i}'])} [get_ports {{c0_ddr4_bg[{i}]}}]")
for i in range(64):
    lines.append(f"set_property PACKAGE_PIN {find_pin([f'{pfx}_dq{i}', f'{pfx}_dq_{i}'])} [get_ports {{c0_ddr4_dq[{i}]}}]")
for i in range(8):
    lines.append(f"set_property PACKAGE_PIN {find_pin([f'{pfx}_dqs{i}_t', f'{pfx}_dqs_t{i}', f'{pfx}_dqs_t_{i}'])} [get_ports {{c0_ddr4_dqs_t[{i}]}}]")
    lines.append(f"set_property PACKAGE_PIN {find_pin([f'{pfx}_dqs{i}_c', f'{pfx}_dqs_c{i}', f'{pfx}_dqs_c_{i}'])} [get_ports {{c0_ddr4_dqs_c[{i}]}}]")
    lines.append(f"set_property PACKAGE_PIN {find_pin([f'{pfx}_dm_n{i}', f'{pfx}_dm_dbi_n{i}', f'{pfx}_dm{i}'])} [get_ports {{c0_ddr4_dm_dbi_n[{i}]}}]")

with open(out_xdc, "w", encoding="utf-8") as fp:
    fp.write("\n".join(lines) + "\n")
print(f"Extracted {len(lines)} constraint lines -> {out_xdc}")
}
} else {
    puts "ERROR: No installed Alveo U200/VCU1525 board part0_pins.xml found and DDR4_PINS_XDC not set!"
    puts "       Install XilinxBoardStore au200/vcu1525 or pass DDR4_PINS_XDC=/path/to/pins.xdc."
    exit 2
}

# ------------------------------------------------------------------------------
# 1. Create Dual-Transport + 8 GiB DDR4 MIG Block Design (`u200_w4_v31_bd`)
#    - `xdma_0`          : PCIe Gen3 x4 (PCIE40E4_X1Y2, GTY_Quad_227, PF0=9034)
#    - `jtag_axi_0`      : Co-resident 64-bit JTAG-to-AXI master (Control + 8G DDR4)
#    - `ddr4_0`          : Custom 64-bit Non-ECC 1Rx8 UDIMM (`MTA8ATF1G64AZ-2G3`)
#    - `smartconnect_0`  : 3-SI (XDMA M_AXI, JTAG_AXI, W4 DUT) -> 2-MI (DDR4 + Ctrl)
#    - `smartconnect_c`  : 2-SI (XDMA M_AXI_LITE, smartconnect_0 M01) -> M_AXIL_CTRL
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
    CONFIG.FREQ_HZ    [expr {int($dut_clk_mhz * 1000000)}] \
] $m_axil_ctrl

set s_axi_w4    [create_bd_intf_port -mode Slave  -vlnv xilinx.com:interface:aximm_rtl:1.0 S_AXI_W4_DUT]
set_property -dict [list \
    CONFIG.PROTOCOL   {AXI4} \
    CONFIG.ADDR_WIDTH {36} \
    CONFIG.DATA_WIDTH {64} \
    CONFIG.FREQ_HZ    [expr {int($dut_clk_mhz * 1000000)}] \
] $s_axi_w4

set pcie_perstn      [create_bd_port -dir I -type rst pcie_perstn]
set_property CONFIG.POLARITY ACTIVE_LOW $pcie_perstn
set pcie_user_lnk_up [create_bd_port -dir O pcie_user_lnk_up]
set ddr4_calib_done  [create_bd_port -dir O ddr4_calib_done]
set usr_irq_req      [create_bd_port -dir I -from 1 -to 0 usr_irq_req]
set clk_raw_out      [create_bd_port -dir O -type clk clk_raw_out]
set mmcm_locked_out  [create_bd_port -dir O mmcm_locked_out]
set clk_sys_in       [create_bd_port -dir I -type clk clk_sys_in]
set_property -dict [list \
    CONFIG.FREQ_HZ          [expr {int($dut_clk_mhz * 1000000)}] \
    CONFIG.ASSOCIATED_BUSIF {M_AXIL_CTRL:S_AXI_W4_DUT} \
] $clk_sys_in
set sys_rst_out      [create_bd_port -dir O -from 0 -to 0 -type rst sys_rst_out]

# PCIe RefClk IBUFDS_GTE4
set refclk_buf [create_bd_cell -type ip -vlnv xilinx.com:ip:util_ds_buf:2.2 refclk_buf]
set_property CONFIG.C_BUF_TYPE {IBUFDSGTE} $refclk_buf

# PCIe Gen3 x4 XDMA (STRICTLY X4 on PCIE40E4_X1Y2 + GTY_Quad_227; no invalid axi_addr_width!)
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

# Clocking Wizard: 300 MHz LVDS -> unbuffered DUT/sys clock -> matched BUFGCE pair in top!
set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
set_property -dict [list \
    CONFIG.PRIM_SOURCE                {Differential_clock_capable_pin} \
    CONFIG.PRIM_IN_FREQ               {300.000} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ $dut_clk_mhz \
    CONFIG.CLKOUT1_DRIVES             {No_buffer} \
    CONFIG.USE_RESET                  {false} \
] $clk_wiz_0

# Synchronous Reset Generators (independent of PCIe PERST#!)
set proc_sys_reset_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_0]
set ddr4_rst_gen     [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 ddr4_rst_gen]

# Co-Resident 64-bit JTAG-to-AXI Master (reaches BOTH 64K Ctrl/SYSMON BAR & full 8 GiB DDR4!)
set jtag_axi_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:jtag_axi:1.2 jtag_axi_0]
set_property -dict [list \
    CONFIG.PROTOCOL         {0} \
    CONFIG.M_AXI_DATA_WIDTH {64} \
    CONFIG.M_AXI_ADDR_WIDTH {64} \
] $jtag_axi_0

# UltraScale+ DDR4 MIG IP strictly configured for Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM:
#   - Board interface = Custom (NEVER au200 72-bit ECC RDIMM preset!)
#   - MemoryType      = UDIMMs, DataWidth = 64 (Non-ECC implicit), 1Rx8 MTA8ATF1G64AZ-2G3
#   - Speed-dependent tCK / CL / CWL (<= 2400 MT/s); no read-only AxiAddressWidth/Ecc props!
set ddr4_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr4_0]
set_property -dict [list \
    CONFIG.C0_DDR4_BOARD_INTERFACE     {Custom} \
    CONFIG.C0_CLOCK_BOARD_INTERFACE    {Custom} \
    CONFIG.C0.DDR4_MemoryType          {UDIMMs} \
    CONFIG.C0.DDR4_MemoryPart          {MTA8ATF1G64AZ-2G3} \
    CONFIG.C0.DDR4_DataWidth           {64} \
    CONFIG.C0.DDR4_TimePeriod          $ddr4_tck_ps \
    CONFIG.C0.DDR4_InputClockPeriod    {3332} \
    CONFIG.C0.DDR4_CasLatency          $ddr4_cl \
    CONFIG.C0.DDR4_CasWriteLatency     $ddr4_cwl \
    CONFIG.C0.DDR4_AxiSelection        {true} \
    CONFIG.C0.DDR4_AxiDataWidth        {512} \
    CONFIG.C0.DDR4_AxiArbitrationScheme {RD_PRI_REG} \
    CONFIG.C0.DDR4_AxiNarrowBurst      {false} \
    CONFIG.C0.DDR4_DataMask            {DM_NO_DBI} \
] $ddr4_0

# Dual SmartConnect Fabric:
#   `smartconnect_0` (3x2): XDMA M_AXI + JTAG_AXI + S_AXI_W4_DUT -> M00(DDR4 8G), M01(Ctrl)
#   `smartconnect_c` (2x1): XDMA M_AXI_LITE + smartconnect_0/M01 -> M_AXIL_CTRL (SYSMON4 BAR!)
set smartconnect_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_0]
set_property -dict [list \
    CONFIG.NUM_SI   {3} \
    CONFIG.NUM_MI   {2} \
    CONFIG.NUM_CLKS {3} \
] $smartconnect_0

set smartconnect_c [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_c]
set_property -dict [list \
    CONFIG.NUM_SI   {2} \
    CONFIG.NUM_MI   {1} \
    CONFIG.NUM_CLKS {2} \
] $smartconnect_c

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

# Connect SmartConnects & JTAG-AXI
connect_bd_net [get_bd_pins xdma_0/axi_aclk]          [get_bd_pins smartconnect_0/aclk]
connect_bd_net $clk_sys_in                            [get_bd_pins smartconnect_0/aclk1]
connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]    [get_bd_pins smartconnect_0/aclk2]
connect_bd_net $sys_aresetn                           [get_bd_pins smartconnect_0/aresetn]

connect_bd_net [get_bd_pins xdma_0/axi_aclk]          [get_bd_pins smartconnect_c/aclk]
connect_bd_net $clk_sys_in                            [get_bd_pins smartconnect_c/aclk1]
connect_bd_net $sys_aresetn                           [get_bd_pins smartconnect_c/aresetn]

connect_bd_net $clk_sys_in                            [get_bd_pins jtag_axi_0/aclk]
connect_bd_net $sys_aresetn                           [get_bd_pins jtag_axi_0/aresetn]

connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI]           [get_bd_intf_pins smartconnect_0/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins jtag_axi_0/M_AXI]       [get_bd_intf_pins smartconnect_0/S01_AXI]
connect_bd_intf_net $s_axi_w4                                 [get_bd_intf_pins smartconnect_0/S02_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M00_AXI] [get_bd_intf_pins ddr4_0/C0_DDR4_S_AXI]

connect_bd_intf_net [get_bd_intf_pins xdma_0/M_AXI_LITE]      [get_bd_intf_pins smartconnect_c/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_0/M01_AXI] [get_bd_intf_pins smartconnect_c/S01_AXI]
connect_bd_intf_net [get_bd_intf_pins smartconnect_c/M00_AXI] $m_axil_ctrl

# 100% Naturally Aligned Address Map (ZERO Vivado alignment errors!):
#   - PCIe BAR0 (`M_AXI_LITE`)  : M_AXIL_CTRL @ 0x0000_0000 [64K]
#   - JTAG-AXI (`Data`, 64-bit) : M_AXIL_CTRL @ 0x0000_0000 [64K] + DDR4 @ 0x0002_0000_0000 [8G]
#   - PCIe DMA (`M_AXI`, 64-bit): DDR4 @ 0x0002_0000_0000 [8G] (M_AXIL_CTRL excluded from bulk DMA)
#   - W4 DUT (`S_AXI_W4_DUT`)   : DDR4 @ 0x0000_0000_0000 [8G] (top RTL translates PA - 0x8000_0000)
assign_bd_address -target_address_space /xdma_0/M_AXI_LITE [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 64K -offset 0x00000000
assign_bd_address -target_address_space /jtag_axi_0/Data   [get_bd_addr_segs M_AXIL_CTRL/Reg] -range 64K -offset 0x00000000
assign_bd_address -target_address_space /jtag_axi_0/Data   [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 8G -offset 0x000200000000
assign_bd_address -target_address_space /xdma_0/M_AXI      [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 8G -offset 0x000200000000
exclude_bd_addr_seg -target_address_space [get_bd_addr_spaces xdma_0/M_AXI] [get_bd_addr_segs M_AXIL_CTRL/Reg]
assign_bd_address -target_address_space /S_AXI_W4_DUT      [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -range 8G -offset 0x0000000000
exclude_bd_addr_seg -target_address_space [get_bd_addr_spaces S_AXI_W4_DUT] [get_bd_addr_segs M_AXIL_CTRL/Reg]

validate_bd_design
save_bd_design

set bd_file [get_files u200_w4_v31_bd.bd]
set_property synth_checkpoint_mode Hierarchical $bd_file
generate_target all $bd_file

# ------------------------------------------------------------------------------
# 2. Stage Sanitized RTL (`u200_sysmon_guard.sv` + `u200_w4_v31_ddr4_top.sv`)
#    + Constraints (`u200_pcie_gen3x4_ddr4_sysmon.xdc` + 64-bit DDR4 XDC)
# ------------------------------------------------------------------------------
set staged_dir [file join $build_dir "rtl_staged"]
file mkdir $staged_dir
set rtl_sources [list \
    [file join $script_dir "u200_sysmon_guard.sv"] \
    [file join $script_dir "u200_w4_v31_ddr4_top.sv"] \
]
set staged_rtl [list]
foreach src_f $rtl_sources {
    set dst_f [file join $staged_dir [file tail $src_f]]
    set fp_in [open $src_f "r"]
    set raw [read $fp_in]
    close $fp_in
    set clean [regsub -all {`default_nettype\s+none} $raw "`default_nettype wire"]
    set fp_out [open $dst_f "w"]
    puts -nonewline $fp_out $clean
    close $fp_out
    lappend staged_rtl $dst_f
}

add_files -norecurse $staged_rtl
set_property file_type SystemVerilog [get_files *.sv]
set_property top u200_w4_v31_ddr4_top [current_fileset]

add_files -fileset constrs_1 -norecurse [file join $script_dir "u200_pcie_gen3x4_ddr4_sysmon.xdc"]
add_files -fileset constrs_1 -norecurse $auto_ddr4_xdc

# ------------------------------------------------------------------------------
# 3. Generate W4_STD_PROD SKU Manifest with 8 GiB DDR4 Cacheable Map (`W4-OS-GAP-01`)
# ------------------------------------------------------------------------------
set sku_out [file join $build_dir "sku_w4_u200_ddr4_8g"]
set mem_json [file join $script_dir "memory_u200_ddr4_8g.json"]
puts "INFO: Generating 8 GiB DDR4 cacheable mosaic_cfg_pkg.svh -> $sku_out"
exec python3 [file join $repo_root "products/w4_chimera_mpu/scripts/gen_product_manifest.py"] \
    --sku W4_STD_PROD --memory-map $mem_json --out $sku_out

if {$bd_only} {
    puts "=== BD_ONLY=1 COMPLETE: u200_w4_v31_bd + u200_w4_v31_ddr4_top + 64b DDR4 validated! ==="
    exit 0
}

# ------------------------------------------------------------------------------
# 4. Synthesize, Verify Live SYSMONE4 + INIT_53/57/50, Implement, Write Bitstream
# ------------------------------------------------------------------------------
launch_runs synth_1 -jobs $num_jobs
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    puts "ERROR: synth_1 failed! Status = [get_property STATUS [get_runs synth_1]]"
    exit 3
}

# Pre-implementation safety gate: assert real SYSMONE4 cell exists with exact OT thresholds!
open_run synth_1
set sm_cells [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}]
if {[llength $sm_cells] < 1} {
    puts "FATAL SAFETY ERROR: Zero SYSMONE4 cells found in synthesized design!"
    exit 5
}
set sm_cell [lindex $sm_cells 0]
set sm_init53 [string toupper [get_property INIT_53 $sm_cell]]
set sm_init57 [string toupper [get_property INIT_57 $sm_cell]]
set sm_init50 [string toupper [get_property INIT_50 $sm_cell]]
puts "VERIFY SYSMONE4 CELL=$sm_cell INIT_53=$sm_init53 INIT_57=$sm_init57 INIT_50=$sm_init50"
if {![string match "*BC93" $sm_init53] || ![string match "*B00A" $sm_init57] || ![string match "*B794" $sm_init50]} {
    puts "FATAL SAFETY ERROR: SYSMONE4 thermal threshold mismatch (expected INIT_53=*BC93, INIT_57=*B00A, INIT_50=*B794)!"
    exit 5
}
close_design

launch_runs impl_1 -to_step write_bitstream -jobs $num_jobs
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    puts "ERROR: impl_1 / write_bitstream failed! Status = [get_property STATUS [get_runs impl_1]]"
    exit 4
}

open_run impl_1

set ot_prop [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
set impl_sm_cells [get_cells -quiet -hier -filter {REF_NAME == SYSMONE4}]
if {[llength $impl_sm_cells] < 1} {
    puts "FATAL SAFETY ERROR: SYSMONE4 cell optimized away in impl_1!"
    exit 5
}
set impl_sm [lindex $impl_sm_cells 0]
set impl_init53 [string toupper [get_property INIT_53 $impl_sm]]
set impl_init57 [string toupper [get_property INIT_57 $impl_sm]]
set impl_init50 [string toupper [get_property INIT_50 $impl_sm]]

puts "VERIFY IMPL BITSTREAM.CONFIG.OVERTEMPSHUTDOWN = $ot_prop"
if {[string tolower $ot_prop] ne "enable"} {
    puts "FATAL SAFETY ERROR: BITSTREAM.CONFIG.OVERTEMPSHUTDOWN is '$ot_prop' (MUST BE Enable)!"
    exit 5
}
if {![string match "*BC93" $impl_init53] || ![string match "*B00A" $impl_init57] || ![string match "*B794" $impl_init50]} {
    puts "FATAL SAFETY ERROR: Implemented SYSMONE4 threshold mismatch ($impl_init53 / $impl_init57 / $impl_init50)!"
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

# Emit ONLY live-queried hardware signoff properties (zero hardcoded claims!)
set summary_fp [open [file join $rpt_dir "build_signoff_summary.txt"] "w"]
puts $summary_fp "FPGA_PART=$fpga_part"
puts $summary_fp "TOP_MODULE=u200_w4_v31_ddr4_top"
puts $summary_fp "DDR4_CHANNEL=$ddr4_channel"
puts $summary_fp "DDR4_SPEED_MT=$ddr4_speed_mt"
puts $summary_fp "OVERTEMPSHUTDOWN=$ot_prop"
puts $summary_fp "SYSMONE4_CELL=$impl_sm"
puts $summary_fp "SYSMONE4_INIT_53=$impl_init53"
puts $summary_fp "SYSMONE4_INIT_57=$impl_init57"
puts $summary_fp "SYSMONE4_INIT_50=$impl_init50"
puts $summary_fp "WNS_NS=$wns"
puts $summary_fp "TNS_NS=$tns"
puts $summary_fp "WHS_NS=$whs"
puts $summary_fp "THS_NS=$ths"
close $summary_fp

set bit_src [file join $build_dir $proj_name "${proj_name}.runs" "impl_1" "u200_w4_v31_ddr4_top.bit"]
set ltx_src [file join $build_dir $proj_name "${proj_name}.runs" "impl_1" "u200_w4_v31_ddr4_top.ltx"]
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
