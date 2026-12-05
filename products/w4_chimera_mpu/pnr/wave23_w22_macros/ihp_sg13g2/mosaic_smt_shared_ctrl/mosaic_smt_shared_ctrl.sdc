# ============================================================================
# IHP 130nm BiCMOS SG13G2 (ihp-sg13g2) Signoff Timing Constraints (TT 25C 1.20V)
# Wave 23 Showcase Macro (Wave 22 RTL): mosaic_smt_shared_ctrl (default)
# Signoff Clock: 277.8 MHz (3.600 ns period)
# ============================================================================

create_clock -name clk -period 3.600 [get_ports clk_i]
set_clock_uncertainty -setup 0.200 [get_clocks clk]
set_clock_uncertainty -hold  0.060 [get_clocks clk]
set_clock_transition 0.150 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  0.800 -clock clk $non_clk_inputs
set_output_delay 0.800 -clock clk [all_outputs]

# Synchronous reset (rst_n_i) is fully timing-constrained via set_input_delay above (ZERO set_false_path).

set_driving_cell -lib_cell sg13g2_buf_4 -pin X $non_clk_inputs
set_load 0.040 [all_outputs]
set_max_fanout 8 [current_design]
set_max_transition 0.50 [current_design]
