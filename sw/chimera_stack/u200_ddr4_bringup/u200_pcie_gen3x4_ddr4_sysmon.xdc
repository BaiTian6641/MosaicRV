# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/u200_ddr4_bringup/u200_pcie_gen3x4_ddr4_sysmon.xdc
# Verified Pinout, Clocking, DDR4 Slot Binding, & Mandatory Over-Temperature
# Safety Constraints for Xilinx Alveo U200 / VCU1525 (`xcu200-fsgd2104-2-e`).
#
# Physical Hardware Verified on `baitian6641@192.168.8.235`:
#   - FPGA Part      : xcu200-fsgd2104-2-e (VU9P, IDCODE 0x14B31093)
#   - PCIe Edge Link : Gen3 x4 (PCIE40E4_X1Y2 + GTY_Quad_227, Lanes [3:0])
#   - DDR4 DIMM      : 1x 8 GiB Lexar DDR4-3200 Non-ECC 1Rx8 UDIMM (X005BA0VF9)
#                      Installed in 1st slot bottom-to-top (nearest PCIe edge,
#                      UG1268 channel C0 or C1; MIG pinout bound by board/channel)
#   - Thermal Safety : 3-Layer SYSMONE4 protection:
#                        L1 Hard OT shutdown <= 95.0 C (OVERTEMPSHUTDOWN Enable)
#                        L2 Soft hardware guard >= 85.0 C (BUFGCE + DUT reset)
#                        L3 Host CLI / JTAG watchdog <= 75.0 C
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. MANDATORY HARDWARE OVER-TEMPERATURE SHUTDOWN & BITSTREAM SAFETY (NEVER SKIP)
# ------------------------------------------------------------------------------
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CFGBVS GND [current_design]

# ------------------------------------------------------------------------------
# 2. Free-Running 300 MHz System Oscillator (`default_300mhz_clk1`, Bank 64)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN AW20 [get_ports sysclk1_300_p]
set_property PACKAGE_PIN AW19 [get_ports sysclk1_300_n]
set_property IOSTANDARD  LVDS [get_ports {sysclk1_300_p sysclk1_300_n}]
set_property DQS_BIAS    TRUE [get_ports {sysclk1_300_p sysclk1_300_n}]

# ------------------------------------------------------------------------------
# 3. PCIe Gen3 x4 Edge Connector (`PCIE40E4_X1Y2` + `GTY_Quad_227`, Lanes 0..3)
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
# 4. FTDI FT4232HQ USB-UART Bridge (Channel BD, Bank 64 `LVCMOS12`, 115200 8N1)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN BB20     [get_ports usb_uart_txd]
set_property IOSTANDARD  LVCMOS12 [get_ports usb_uart_txd]

set_property PACKAGE_PIN BF18     [get_ports usb_uart_rxd]
set_property IOSTANDARD  LVCMOS12 [get_ports usb_uart_rxd]
set_false_path -from [get_ports usb_uart_rxd]
set_false_path -to   [get_ports usb_uart_txd]

# ------------------------------------------------------------------------------
# 5. Bracket Status LEDs (`GPIO_LED_0..2_LS`, Bank 64 `LVCMOS12`)
#    [0]: PCIe link / heartbeat, [1]: DDR4 init_calib_complete, [2]: Thermal alarm
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN BC21     [get_ports {gpio_led[0]}]
set_property PACKAGE_PIN BB21     [get_ports {gpio_led[1]}]
set_property PACKAGE_PIN BA20     [get_ports {gpio_led[2]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_led[*]}]
set_property DRIVE       8        [get_ports {gpio_led[*]}]
set_false_path -to [get_ports {gpio_led[*]}]

# ------------------------------------------------------------------------------
# 6. DDR4 64-bit Non-ECC UDIMM Reference Clock & Channel Notes (UG1268 / Alveo U200)
#    Physical DIMM: Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM (X005BA0VF9)
#    Installed in 1st slot from bottom to top (nearest PCIe edge connector).
#    UltraScale+ DDR4 MIG IP (`ddr4_0`) consumes the Alveo U200 / VCU1525 board
#    interface `ddr4_sdram_c0` (300 MHz refclk `default_300mhz_clk0`: AY37/AY38)
#    or `ddr4_sdram_c1` (300 MHz refclk `default_300mhz_clk1`: AW20/AW19) selected
#    by `DDR4_CHANNEL=C0|C1` in `build_u200_w4_v31_ddr4.tcl`, with ECC disabled
#    (64-bit DQ[63:0], DQS[7:0], DM_DBI_N[7:0]; unused DQ[71:64] left floating).
# ------------------------------------------------------------------------------

# ------------------------------------------------------------------------------
# 7. Asynchronous Clock Groups (PCIe 250 MHz <-> System MMCM <-> DDR4 UI Clock)
# ------------------------------------------------------------------------------
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks pcie_refclk_100] \
    -group [get_clocks -include_generated_clocks -of_objects [get_ports sysclk1_300_p]]
