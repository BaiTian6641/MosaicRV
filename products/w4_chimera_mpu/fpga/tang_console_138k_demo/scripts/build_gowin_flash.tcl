# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# build_gowin_flash.tcl -- Turnkey Zero-Edit Gowin EDA (`gw_sh`) Synthesis,
# Place & Route, Timing Closure, and Bitstream (`.fs` / `.bin`) Build Script
# for Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`).
#
# Usage on a workstation with Gowin EDA (`gw_sh`) installed:
#   cd products/w4_chimera_mpu/fpga/tang_console_138k_demo
#   gw_sh scripts/build_gowin_flash.tcl
#
# Output:
#   impl/pnr/tang_console_138k_demo.fs   (Gowin FPGA bitstream with embedded BootROM)
#   impl/pnr/tang_console_138k_demo.bin  (Raw binary for SPI Flash packer)
# ============================================================================

set script_dir [file dirname [file normalize [info script]]]
set demo_dir   [file normalize "$script_dir/.."]
set repo_root  [file normalize "$demo_dir/../../../.."]

# Target Device: Tang Console 138K (PG484) — change to GW5AST-LV138FPG676AC1/I0 for Tang Mega 138K
set_device -name GW5AST-138B GW5AST-LV138PG484AC1/I0

# Canonical MosaicRV RTL (100% unmodified)
add_file -type verilog "$repo_root/rtl/core/mosaic_pkg.sv"
add_file -type verilog "$repo_root/rtl/common/mosaic_icg.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_decoder.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_alu.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_branch_cmp.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_branch_target.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_muldiv.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_amo_alu.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_chimera_nano_mcu_fe.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_tile_l0_bank.sv"
add_file -type verilog "$repo_root/rtl/core/mosaic_tile_l0.sv"

# Tang Console 138K Demo SoC RTL
add_file -type verilog "$demo_dir/rtl/tang_bram_bootrom.sv"
add_file -type verilog "$demo_dir/rtl/tang_ddr3_subsys.sv"
add_file -type verilog "$demo_dir/rtl/tang_tile_l0_wb_bridge.sv"
add_file -type verilog "$demo_dir/rtl/tang_st7735s_spi_dma.sv"
add_file -type verilog "$demo_dir/rtl/tang_ws2812_ctrl.sv"
add_file -type verilog "$demo_dir/rtl/tang_gpio_btn_led.sv"
add_file -type verilog "$demo_dir/rtl/tang_spi_flash.sv"
add_file -type verilog "$demo_dir/rtl/tang_usb_cdc_soft.sv"
add_file -type verilog "$demo_dir/rtl/tang_uart_console.sv"
add_file -type verilog "$demo_dir/rtl/tang_nano_bsram_uoc.sv"
add_file -type verilog "$demo_dir/rtl/rv64ima_chimera_nano_core.sv"
add_file -type verilog "$demo_dir/rtl/tang_console_138k_demo_top.sv"

# Physical Pin & Timing Constraints
add_file -type cst "$demo_dir/constraints/tang_console_138k_demo.cst"
add_file -type sdc "$demo_dir/constraints/tang_console_138k_demo.sdc"

# Project Options (SystemVerilog 2017, MSPI as GPIO for Flash persistence, binary + .fs)
set_option -verilog_std sysv2017
set_option -top_module tang_console_138k_demo_top
set_option -include_path "$demo_dir/config;$repo_root/rtl/common;$repo_root/rtl/core;$demo_dir/rtl"
set_option -use_mspi_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -use_done_as_gpio 0
set_option -bit_compress 1
set_option -gen_bin 1
set_option -output_base_name tang_console_138k_demo

# Run Synthesis, Place & Route, Timing Report, and Bitstream Generation
run all

puts "========================================================================"
puts " DONE: Bitstream generated at impl/pnr/tang_console_138k_demo.fs"
puts " Next: python3 scripts/pack_flash_image.py && bash scripts/burn_flash.sh"
puts "========================================================================"
