// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_console_138k_demo.sdc -- Timing Constraints for Sipeed Tang Console 138K
// (`GW5AST-LV138PG484AC1/I0`, Official Gowin EDA `gw_sh` with Real 1 GiB DDR3).
// ============================================================================

// 1. Primary 50 MHz Crystal Oscillator (`V22`)
create_clock -name sys_clk -period 20.000 -waveform {0 10} [get_ports {sys_clk}]

// 2. Hard PLL (`PLL_L[0]`) Derived Global Clocks (Fvco=1250 MHz: 10.000M SoC [ODIV0=125], 48.077M USB, 312.5M DDR3 / 78.125M UI)
create_clock -name clk_sys_pll -period 100.000 -waveform {0 50.000} [get_nets {clk_sys_pll_w}]
create_clock -name clk_usb_48m -period 20.800 -waveform {0 10.400} [get_nets {clk_usb_48m_w}]
create_clock -name ddr_mem_clk -period 3.200  -waveform {0 1.600}  [get_nets {ddr_mem_clk_w}]
create_clock -name ddr_ui_clk  -period 12.800 -waveform {0 6.400}  [get_pins {u_soc/g_slv0_l2_ddr3.u_ddr3_subsys/u_ddr3_emif/gw3_top/u_ddr_phy_top/fclkdiv/CLKOUT}]

// 3. Asynchronous Clock Domain Groups (Glitch-free 2-FF toggle CDC bridges in RTL!)
set_clock_groups -asynchronous -group [get_clocks {sys_clk}] -group [get_clocks {clk_sys_pll}] -group [get_clocks {clk_usb_48m}] -group [get_clocks {ddr_mem_clk}] -group [get_clocks {ddr_ui_clk}]

// 4. Slow / Async Peripheral I/O False Paths
set_false_path -from [get_ports {btn_a_n btn_b_n rxp flash_miso usb_dp usb_dn}]
set_false_path -to   [get_ports {pmod_led[*] ws2812_dout txp lcd_sck lcd_rst_n lcd_dc lcd_sda lcd_cs_n flash_sck flash_cs_n flash_mosi usb_dp usb_dn}]
