// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tang_console_138k_demo.sdc -- Timing Constraints for Sipeed Tang Console 138K
// (`GW5AST-LV138PG484AC1/I0` / `GW5AST-LV138FPG676A`, Gowin EDA `gw_sh`).
// ============================================================================

// 1. Primary 50 MHz Board Oscillator (V22, period = 20.000 ns)
create_clock -name sys_clk -period 20.000 -waveform {0 10} [get_ports {sys_clk}]

// 2. USB Full-Speed 48 MHz PLL Clock (when -DGOWIN_USB_PLL is enabled, 50*24/25 = 48.000 MHz)
//    Asynchronous CDC boundary inside tang_usb_cdc_soft uses 2-FF toggle handshakes!
// create_generated_clock -name usb_clk_48m -source [get_ports {sys_clk}] -multiply_by 24 -divide_by 25 [get_nets {usb_clk_48m_w}]
// set_clock_groups -asynchronous -group [get_clocks {sys_clk}] -group [get_clocks {usb_clk_48m}]

// 3. Generated Peripheral SPI Clocks (ST7735S LCD @ 25 MHz, SPI Flash @ 12.5 MHz)
create_generated_clock -name lcd_sck_clk   -source [get_ports {sys_clk}] -divide_by 2 [get_ports {lcd_sck}]
create_generated_clock -name flash_sck_clk -source [get_ports {sys_clk}] -divide_by 4 [get_ports {flash_sck}]

// 4. Asynchronous / Human-Speed I/O False Paths (synchronized in RTL via 2-FF synchronizers)
set_false_path -from [get_ports {btn_a_n btn_b_n rxp}]
set_false_path -to   [get_ports {pmod_led[*] ws2812_dout txp lcd_rst_n}]
