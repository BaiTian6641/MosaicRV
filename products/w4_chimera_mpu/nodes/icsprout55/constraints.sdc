# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T SVT, 1.20V core / 2.50V IO) SDC template for W4_STD_PROD
set clk_period 4.000
set clk_port [get_ports -quiet {clk clk_i}]
if {[llength $clk_port] > 0} {
  create_clock -name core_clk -period $clk_period $clk_port
  set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
  set_clock_uncertainty -hold  0.050 [get_clocks core_clk]
  set_clock_transition 0.100 [get_clocks core_clk]
  set all_in  [all_inputs -no_clocks]
  set all_out [all_outputs]
  if {[llength $all_in] > 0} {
    set_input_delay  [expr {$clk_period * 0.20}] -clock [get_clocks core_clk] $all_in
  }
  if {[llength $all_out] > 0} {
    set_output_delay [expr {$clk_period * 0.20}] -clock [get_clocks core_clk] $all_out
  }
}
set_max_transition 0.400 [current_design]
set_max_fanout 16 [current_design]
