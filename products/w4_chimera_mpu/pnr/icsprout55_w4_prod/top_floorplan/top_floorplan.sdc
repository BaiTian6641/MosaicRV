# SPDX-License-Identifier: Apache-2.0
# Track R3 SDC for hardened 148-macro `w4_std_prod_55nm_top` on honest-sized 55nm die.
# NOTE: Reset synchronizer input `rst_ni` and internal `rst_sync_q` paths are
# strictly constrained (NO hidden set_false_path!).
create_clock -name core_clk -period 6.000 [get_ports ext_clk_i]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.050 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]
set non_clk_in [all_inputs -no_clocks]
set_input_delay  0.900 -clock [get_clocks core_clk] $non_clk_in
set_output_delay 0.900 -clock [get_clocks core_clk] [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
