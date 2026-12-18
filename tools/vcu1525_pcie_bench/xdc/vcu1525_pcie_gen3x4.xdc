# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# vcu1525_pcie_gen3x4.xdc -- Official Pinout, Clocking, & Thermal Safety
# Constraints for Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`, UG1268 / XilinxBoardStore
# `boards/Xilinx/vcu1525/1.3/part0_pins.xml` + `board.xml` + `preset.xml`).
# ==============================================================================

# ------------------------------------------------------------------------------
# 1. MANDATORY HARDWARE OVER-TEMPERATURE SHUTDOWN & CONFIGURATION SAFETY
# ------------------------------------------------------------------------------
set_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN Enable [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CFGBVS GND [current_design]

# ------------------------------------------------------------------------------
# 2. Free-Running 300 MHz System Oscillator (`default_300mhz_clk1`, Bank 64)
#    Verified from official `vcu1525/1.3/part0_pins.xml`:
#      AW20 = default_300mhz_clk1_p (LVDS, DQS_BIAS = TRUE)
#      AW19 = default_300mhz_clk1_n (LVDS, DQS_BIAS = TRUE)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN AW20 [get_ports sysclk1_300_p]
set_property PACKAGE_PIN AW19 [get_ports sysclk1_300_n]
set_property IOSTANDARD  LVDS [get_ports {sysclk1_300_p sysclk1_300_n}]
set_property DQS_BIAS    TRUE [get_ports {sysclk1_300_p sysclk1_300_n}]
# Note: Primary 300 MHz clock + 0.033 ns jitter on `sysclk1_300_p` are created automatically by `clk_wiz_0`.

# ------------------------------------------------------------------------------
# 3. PCIe Gen3 x4 Edge Connector (`PCIE40E4_X1Y2` + `GTY_Quad_227`)
#    Verified from official `vcu1525/1.3/part0_pins.xml` & `preset.xml`:
#      RefClk 100 MHz : AM11 (P) / AM10 (N) (`MGTREFCLK0_226`)
#      PERST#         : BD21 (`LVCMOS12`, Bank 64, async active-low)
#      Lane 0         : RXP/N = AF2 / AF1, TXP/N = AF7 / AF6 (`MGTY*3_227`)
#      Lane 1         : RXP/N = AG4 / AG3, TXP/N = AG9 / AG8 (`MGTY*2_227`)
#      Lane 2         : RXP/N = AH2 / AH1, TXP/N = AH7 / AH6 (`MGTY*1_227`)
#      Lane 3         : RXP/N = AJ4 / AJ3, TXP/N = AJ9 / AJ8 (`MGTY*0_227`)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN AM11 [get_ports pcie_mgt_clkp]
set_property PACKAGE_PIN AM10 [get_ports pcie_mgt_clkn]
create_clock -period 10.000 -name pcie_refclk_100 [get_ports pcie_mgt_clkp]

set_property PACKAGE_PIN BD21     [get_ports pcie_perstn_rst]
set_property IOSTANDARD  LVCMOS12 [get_ports pcie_perstn_rst]
set_property PULLUP      true     [get_ports pcie_perstn_rst]
set_false_path -from [get_ports pcie_perstn_rst]

set_property PACKAGE_PIN AF2 [get_ports {pci_exp_rxp[0]}]
set_property PACKAGE_PIN AF1 [get_ports {pci_exp_rxn[0]}]
set_property PACKAGE_PIN AF7 [get_ports {pci_exp_txp[0]}]
set_property PACKAGE_PIN AF6 [get_ports {pci_exp_txn[0]}]

set_property PACKAGE_PIN AG4 [get_ports {pci_exp_rxp[1]}]
set_property PACKAGE_PIN AG3 [get_ports {pci_exp_rxn[1]}]
set_property PACKAGE_PIN AG9 [get_ports {pci_exp_txp[1]}]
set_property PACKAGE_PIN AG8 [get_ports {pci_exp_txn[1]}]

set_property PACKAGE_PIN AH2 [get_ports {pci_exp_rxp[2]}]
set_property PACKAGE_PIN AH1 [get_ports {pci_exp_rxn[2]}]
set_property PACKAGE_PIN AH7 [get_ports {pci_exp_txp[2]}]
set_property PACKAGE_PIN AH6 [get_ports {pci_exp_txn[2]}]

set_property PACKAGE_PIN AJ4 [get_ports {pci_exp_rxp[3]}]
set_property PACKAGE_PIN AJ3 [get_ports {pci_exp_rxn[3]}]
set_property PACKAGE_PIN AJ9 [get_ports {pci_exp_txp[3]}]
set_property PACKAGE_PIN AJ8 [get_ports {pci_exp_txn[3]}]

# ------------------------------------------------------------------------------
# 4. FTDI FT4232HQ USB-UART Bridge (Channel BD, Bank 64 `LVCMOS12`)
#    Verified from official `vcu1525/1.3/board.xml` (`rs232_uart`):
#      TxD (FPGA output) -> USB_UART_TX = BB20
#      RxD (FPGA input)  -> USB_UART_RX = BF18
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN BB20     [get_ports usb_uart_txd]
set_property IOSTANDARD  LVCMOS12 [get_ports usb_uart_txd]

set_property PACKAGE_PIN BF18     [get_ports usb_uart_rxd]
set_property IOSTANDARD  LVCMOS12 [get_ports usb_uart_rxd]
set_false_path -from [get_ports usb_uart_rxd]
set_false_path -to   [get_ports usb_uart_txd]

# ------------------------------------------------------------------------------
# 5. Bracket Status LEDs (`GPIO_LED_0..2_LS`, Bank 64 `LVCMOS12`)
# ------------------------------------------------------------------------------
set_property PACKAGE_PIN BC21     [get_ports {gpio_led[0]}]
set_property PACKAGE_PIN BB21     [get_ports {gpio_led[1]}]
set_property PACKAGE_PIN BA20     [get_ports {gpio_led[2]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_led[*]}]
set_property DRIVE       8        [get_ports {gpio_led[*]}]
set_false_path -to [get_ports {gpio_led[*]}]

# ------------------------------------------------------------------------------
# 6. Asynchronous Clock Group Between PCIe `axi_aclk` (crossed via axi_clock_converter)
#    and `sysclk1_300` MMCM `clk_sys`/`clk_dut`
# ------------------------------------------------------------------------------
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks pcie_refclk_100] \
    -group [get_clocks -include_generated_clocks -of_objects [get_ports sysclk1_300_p]]
