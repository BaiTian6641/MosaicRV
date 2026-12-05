# ============================================================================
# Nangate45 45nm Open Cell Library (nangate45) Signoff Timing Constraints (TT 25C 1.10V)
# Wave 23 Showcase Macro (Wave 22 RTL): mosaic_aux6_rename (-GNUM_THREADS=2 -GPHYS_AUX_N=16 -GBR_CKPTS=8)
# Signoff Clock: 500.0 MHz (2.000 ns period)
# ============================================================================

create_clock -name clk -period 2.000 [get_ports clk_i]
set_clock_uncertainty -setup 0.080 [get_clocks clk]
set_clock_uncertainty -hold  0.030 [get_clocks clk]
set_clock_transition 0.050 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  0.220 -clock clk $non_clk_inputs
set_output_delay 0.220 -clock clk [all_outputs]

# Synchronous reset (rst_n_i) is fully timing-constrained via set_input_delay above (ZERO set_false_path).

set_driving_cell -lib_cell BUF_X4 -pin Z $non_clk_inputs
set_load 15.000 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 0.25 [current_design]
