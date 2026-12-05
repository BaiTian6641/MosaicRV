# ============================================================================
# Nangate45 45nm Open Cell Library (nangate45) Signoff Timing Constraints (TT 25C 1.10V)
# Wave 23 Showcase Macro (Wave 22 RTL): mosaic_cfi_unit (default)
# Signoff Clock: 666.7 MHz (1.500 ns period)
# ============================================================================

create_clock -name clk -period 1.500 [get_ports clk]
set_clock_uncertainty -setup 0.080 [get_clocks clk]
set_clock_uncertainty -hold  0.030 [get_clocks clk]
set_clock_transition 0.050 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  0.200 -clock clk $non_clk_inputs
set_output_delay 0.200 -clock clk [all_outputs]

# Asynchronous active-low reset (rst_n) via always_ff @(posedge clk or negedge rst_n)
set_false_path -from [get_ports rst_n]

set_driving_cell -lib_cell BUF_X4 -pin Z $non_clk_inputs
set_load 15.000 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 0.25 [current_design]
