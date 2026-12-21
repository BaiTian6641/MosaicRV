# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/u200_ddr4_bringup/u200_pcie_gen3x4_ddr4_sysmon.xdc
# Verified Pinout, Clocking, & Mandatory Over-Temperature Safety Constraints
# for Xilinx Alveo U200 / VCU1525 (`xcu200-fsgd2104-2-e`).
#
# 100% 1-to-1 Top-Level Port Parity with `u200_w4_v31_ddr4_top.sv`:
#   - PCIe Gen3 x4  : pcie_mgt_clkp/n, pcie_perstn_rst, pci_exp_rxp/n[3:0],
#                     pci_exp_txp/n[3:0] (PCIE40E4_X1Y2, GTY_Quad_227)
#   - USB-UART      : usb_uart_txd (BB20), usb_uart_rxd (BF18)
#   - Status LEDs   : gpio_led[2:0] (BC21, BB21, BA20)
#   - System 300MHz : sysclk1_300_p/n (AW20/AW19 on C0; swapped cleanly to
#                     default_300mhz_clk0 by build_u200_w4_v31_ddr4.tcl on C1
#                     so AW20/AW19 is NEVER double-bound!)
#   - DDR4 64-bit   : c0_sys_clk_p/n + c0_ddr4_* constrained by auto-generated
#                     `u200_ddr4_<C0|C1>_64b_auto.xdc` (extracted directly from
#                     Vivado's installed au200/vcu1525 `part0_pins.xml` with
#                     ECC bits [71:64] stripped, zero fabricated pins!)
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. MANDATORY HARDWARE OVER-TEMPERATURE SHUTDOWN & BITSTREAM SAFETY (NEVER SKIP)
# ------------------------------------------------------------------------------
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CFGBVS GND [current_design]

# ------------------------------------------------------------------------------
# 2. PCIe Gen3 x4 Edge Connector (`PCIE40E4_X1Y2` + `GTY_Quad_227`, Lanes 0..3)
#    STRICTLY x4 (NOT x16)!
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN AM11 [get_ports pcie_mgt_clkp]
set_property PACKAGE_PIN AM10 [get_ports pcie_mgt_clkn]
create_clock -period 10.000 -name pcie_refclk_100 [get_ports pcie_mgt_clkp]

set_property PACKAGE_PIN BD21     [get_ports pcie_perstn_rst]
set_property IOSTANDARD  LVCMOS12 [get_ports pcie_perstn_rst]
set_property PULLUP      true     [get_ports pcie_perstn_rst]
set_false_path -from [get_ports pcie_perstn_rst]

# Lane 0
set_property PACKAGE_PIN AF2 [get_ports {pci_exp_rxp[0]}]
set_property PACKAGE_PIN AF1 [get_ports {pci_exp_rxn[0]}]
set_property PACKAGE_PIN AF7 [get_ports {pci_exp_txp[0]}]
set_property PACKAGE_PIN AF6 [get_ports {pci_exp_txn[0]}]

# Lane 1
set_property PACKAGE_PIN AG4 [get_ports {pci_exp_rxp[1]}]
set_property PACKAGE_PIN AG3 [get_ports {pci_exp_rxn[1]}]
set_property PACKAGE_PIN AG9 [get_ports {pci_exp_txp[1]}]
set_property PACKAGE_PIN AG8 [get_ports {pci_exp_txn[1]}]

# Lane 2
set_property PACKAGE_PIN AH2 [get_ports {pci_exp_rxp[2]}]
set_property PACKAGE_PIN AH1 [get_ports {pci_exp_rxn[2]}]
set_property PACKAGE_PIN AH7 [get_ports {pci_exp_txp[2]}]
set_property PACKAGE_PIN AH6 [get_ports {pci_exp_txn[2]}]

# Lane 3
set_property PACKAGE_PIN AJ4 [get_ports {pci_exp_rxp[3]}]
set_property PACKAGE_PIN AJ3 [get_ports {pci_exp_rxn[3]}]
set_property PACKAGE_PIN AJ9 [get_ports {pci_exp_txp[3]}]
set_property PACKAGE_PIN AJ8 [get_ports {pci_exp_txn[3]}]

# ------------------------------------------------------------------------------
# 3. FTDI FT4232HQ USB-UART Bridge (Channel BD, Bank 64 `LVCMOS12`, 115200 8N1)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN BB20     [get_ports usb_uart_txd]
set_property IOSTANDARD  LVCMOS12 [get_ports usb_uart_txd]

set_property PACKAGE_PIN BF18     [get_ports usb_uart_rxd]
set_property IOSTANDARD  LVCMOS12 [get_ports usb_uart_rxd]
set_false_path -from [get_ports usb_uart_rxd]
set_false_path -to   [get_ports usb_uart_txd]

# ------------------------------------------------------------------------------
# 4. Bracket Status LEDs (`GPIO_LED_0..2_LS`, Bank 64 `LVCMOS12`)
#    [0]: PCIe link / heartbeat, [1]: DDR4 init_calib_complete, [2]: Thermal alarm
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN BC21     [get_ports {gpio_led[0]}]
set_property PACKAGE_PIN BB21     [get_ports {gpio_led[1]}]
set_property PACKAGE_PIN BA20     [get_ports {gpio_led[2]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_led[*]}]
set_property DRIVE       8        [get_ports {gpio_led[*]}]
set_false_path -to [get_ports {gpio_led[*]}]

# ------------------------------------------------------------------------------
# 5. System & DDR4 300 MHz Clock Pin & IOSTANDARD Binding:
#    Emitted dynamically per DDR4_CHANNEL (C0 vs C1) in the auto-generated
#    channel XDC directly from Vivado's installed `part0_pins.xml`:
#      - default_300mhz_clk0 -> DIFF_SSTL12 (1.2V DDR4 HP bank, no DQS_BIAS)
#      - default_300mhz_clk1 -> LVDS + DQS_BIAS TRUE (Bank 64 AW20/AW19)
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# 6. Asynchronous Clock Groups (PCIe 250 MHz <-> System MMCM <-> DDR4 UI Clock)
# ------------------------------------------------------------------------------
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks pcie_refclk_100] \
    -group [get_clocks -include_generated_clocks -of_objects [get_ports sysclk1_300_p]] \
    -group [get_clocks -include_generated_clocks -of_objects [get_ports c0_sys_clk_p]]
