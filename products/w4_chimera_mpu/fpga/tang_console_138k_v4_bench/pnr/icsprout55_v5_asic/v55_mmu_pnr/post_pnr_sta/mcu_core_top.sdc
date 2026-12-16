# SPDX-License-Identifier: Apache-2.0
# ICsprout55 55nm (SC9T) Signoff SDC for `mcu_core_top` (W1.5-v5.5 MMU+PMP+L1D Dedicated ICS55 ASIC)
# Synchronous `rst_i` is explicitly constrained (ZERO `set_false_path`!).

create_clock -name core_clk -period 8.000 [get_ports clk_i]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.080 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]

set non_clk_in [all_inputs -no_clocks]
if {[llength $non_clk_in] > 0} {
  set_input_delay  1.600 -clock [get_clocks core_clk] $non_clk_in
  set_driving_cell -lib_cell BUFX4_9TSVT -pin Y $non_clk_in
}
set_output_delay 1.600 -clock [get_clocks core_clk] [all_outputs]
set_load 0.020 [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
