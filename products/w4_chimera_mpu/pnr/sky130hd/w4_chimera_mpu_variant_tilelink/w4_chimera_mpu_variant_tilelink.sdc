# ============================================================================
# SkyWater 130nm HD (sky130hd) Signoff Timing Constraints (TT 25C 1.80V)
# Macro: w4_chimera_mpu_variant_tilelink
# Signoff Clock: 150.0 MHz (6.667 ns period)
# ============================================================================

create_clock -name clk -period 6.667 [get_ports clk_i]
set_clock_uncertainty -setup 0.250 [get_clocks clk]
set_clock_uncertainty -hold  0.080 [get_clocks clk]
set_clock_transition 0.200 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  1.000 -clock clk $non_clk_inputs
set_output_delay 1.000 -clock clk [all_outputs]

set_false_path -from [get_ports rst_ni]

set_driving_cell -lib_cell sky130_fd_sc_hd__buf_4 -pin X $non_clk_inputs
set_load 0.050 [all_outputs]
set_max_fanout 10 [current_design]
set_max_transition 0.75 [current_design]
