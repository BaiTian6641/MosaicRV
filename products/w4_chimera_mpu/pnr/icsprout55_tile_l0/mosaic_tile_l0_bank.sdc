# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T SVT tt_v1p2_25c) SDC for Single-Bank Tile-L0 Macro
# (`mosaic_tile_l0_bank`, 4 KiB = 4 x ics55_ecos_sram_64x128_m4 hard SRAMs).
#
# Target clock: 250 MHz (4.0 ns period) conservative signoff floor for 55nm
# (ics55_ecos_sram_64x128_m4 trc = 1.418 ns TT / 3.033 ns SS_125C).

set CLK_PERIOD [expr {[info exists ::env(CLK_PERIOD)] ? $::env(CLK_PERIOD) : 4.0}]
set CLK_UNCERTAINTY 0.15

create_clock -name clk_i -period $CLK_PERIOD [get_ports clk_i]
set_clock_uncertainty $CLK_UNCERTAINTY [get_clocks clk_i]
set_clock_transition 0.08 [get_clocks clk_i]

set all_in_no_clk [remove_from_collection [all_inputs] [get_ports clk_i]]
set_input_delay  [expr {0.20 * $CLK_PERIOD}] -clock clk_i $all_in_no_clk
set_output_delay [expr {0.20 * $CLK_PERIOD}] -clock clk_i [all_outputs]

set_driving_cell -lib_cell BUFX4_9TSVT -pin Y $all_in_no_clk
set_load 0.020 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 0.35 [current_design]
