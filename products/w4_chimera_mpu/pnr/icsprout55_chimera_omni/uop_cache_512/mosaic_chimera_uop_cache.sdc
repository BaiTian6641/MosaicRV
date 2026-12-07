# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T) SDC for `mosaic_chimera_uop_cache`
# Synchronous reset is explicitly constrained (NO set_false_path!).

create_clock -name core_clk -period 7.000 [get_ports clk_i]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.050 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]

set non_clk_in [all_inputs -no_clocks]
if {[llength $non_clk_in] > 0} {
  set_input_delay  0.875 -clock [get_clocks core_clk] $non_clk_in
  set_driving_cell -lib_cell BUFX4_9TSVT -pin Y $non_clk_in
}
set_output_delay 0.875 -clock [get_clocks core_clk] [all_outputs]
set_load 0.020 [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
