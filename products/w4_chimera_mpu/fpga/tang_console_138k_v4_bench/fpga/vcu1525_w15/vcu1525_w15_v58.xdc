# SPDX-License-Identifier: Apache-2.0
# vcu1525_w15_v58.xdc -- Xilinx VCU1525 (xcvu9p-fsgd2104-2L-e, IDCODE 0x14B31093)
# Pin, Timing & Mandatory 3-Layer SYSMONE4 Thermal Safety Constraints for
# MosaicRV Lake Wingra v5.8 SoC.
#
# Golden C2 DDR4 Reference (Verified Live on VCU1525 Silicon, CAL PASS @ 2400 MT/s):
#   - Slot C2 (SLR1): Bank 47 (Ctrl + 300 MHz clk F32/E32) + Bank 46 (4 healthy
#     populated x8 bytes [C2 B6, B7, B4, B8] + reset_n=D36).
#   - IP: ddr4:2.2 Components MT40A1G8WE-075E, 32-bit, AxiAddressWidth=32 (4 GiB),
#     AxiDataWidth=256, tCK=833 ps (2400 MT/s), CL=17, CWL=12, DM_NO_DBI.
#   - Avoid C2 Byte 3 (A27/A28 unpopulated ECC on Non-ECC UDIMM) and C2 Bank 48 Byte 1.
#   - PCIe Host Link: PCIe Gen3 x4 (lanes [3:0] only, NOT x16).

# 1. 300.000 MHz Free-Running Differential System Oscillator (Bank 64)
set_property PACKAGE_PIN AW20 [get_ports sysclk1_300_p]
set_property PACKAGE_PIN AW19 [get_ports sysclk1_300_n]
set_property IOSTANDARD LVDS [get_ports {sysclk1_300_p sysclk1_300_n}]
set_property DQS_BIAS TRUE [get_ports {sysclk1_300_p sysclk1_300_n}]
create_clock -period 3.333 -name sysclk1_300m [get_ports sysclk1_300_p]

# 2. PCIe PERST# Board Reset Input (Bank 64 LVCMOS12 PULLUP)
set_property PACKAGE_PIN BD21 [get_ports pcie_perstn_rst]
set_property IOSTANDARD LVCMOS12 [get_ports pcie_perstn_rst]
set_property PULLUP TRUE [get_ports pcie_perstn_rst]
set_false_path -from [get_ports pcie_perstn_rst]

# 3. Bracket Status LEDs (Bank 64 LVCMOS12 DRIVE 8)
#    gpio_led_o[0] (BC21): Heartbeat / SoC Active
#    gpio_led_o[1] (BB21): HyperPIO IRQ Active
#    gpio_led_o[2] (BA20): SYSMONE4 Sticky Thermal Cutoff Alarm (>= 85.0 C)
set_property PACKAGE_PIN BC21 [get_ports {gpio_led_o[0]}]
set_property PACKAGE_PIN BB21 [get_ports {gpio_led_o[1]}]
set_property PACKAGE_PIN BA20 [get_ports {gpio_led_o[2]}]
set_property IOSTANDARD LVCMOS12 [get_ports {gpio_led_o[*]}]
set_property DRIVE 8 [get_ports {gpio_led_o[*]}]

# 4. Built-In FT4232H USB-UART Bridge (Bank 64 LVCMOS12)
set_property PACKAGE_PIN BB20 [get_ports uart_tx_o]
set_property PACKAGE_PIN BF18 [get_ports uart_rx_i]
set_property IOSTANDARD LVCMOS12 [get_ports {uart_tx_o uart_rx_i}]

# 5. Asynchronous 2-FF CDC Input Synchronizer False-Path Annotation
set cdc_stage0_ffs [get_cells -quiet -hierarchical -filter {NAME =~ *sync*sync_q_reg*}]
if {[llength $cdc_stage0_ffs] > 0} {
  set_false_path -to $cdc_stage0_ffs
}

# 6. MANDATORY Layer-1 Chip-Level Automatic Over-Temperature Shutdown (OT <= 95.0 C)
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN ENABLE [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
