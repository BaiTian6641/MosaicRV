# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T SVT) SDC for `mosaic_tile_l0_bank`
# (4 KiB = 4 x ics55_ecos_sram_64x128_m4 hard SRAMs).
# NOTE: Synchronous reset `rst_i` is explicitly constrained (NO set_false_path!).

create_clock -name clk_i -period 8.500 [get_ports clk_i]
set_clock_uncertainty -setup 0.150 [get_clocks clk_i]
set_clock_uncertainty -hold  0.050 [get_clocks clk_i]
set_clock_transition 0.100 [get_clocks clk_i]

set non_clk_in [all_inputs -no_clocks]
set_input_delay  1.062 -clock [get_clocks clk_i] $non_clk_in
set_output_delay 1.062 -clock [get_clocks clk_i] [all_outputs]

set_driving_cell -lib_cell BUFX4_9TSVT -pin Y $non_clk_in
set_load 0.020 [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
