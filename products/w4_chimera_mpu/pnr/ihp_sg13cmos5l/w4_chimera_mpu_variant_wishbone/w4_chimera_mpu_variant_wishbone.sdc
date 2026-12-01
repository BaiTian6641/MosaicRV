# ============================================================================
# IHP 130nm 5-Metal Pure CMOS (ihp-sg13cmos5l) Signoff Timing Constraints (TT 25C 1.20V)
# Macro: w4_chimera_mpu_variant_wishbone
# Signoff Clock: 300.0 MHz (3.333 ns period)
# ============================================================================

create_clock -name clk -period 3.333 [get_ports clk_i]
set_clock_uncertainty -setup 0.200 [get_clocks clk]
set_clock_uncertainty -hold  0.060 [get_clocks clk]
set_clock_transition 0.150 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  1.000 -clock clk $non_clk_inputs
set_output_delay 1.000 -clock clk [all_outputs]

set_false_path -from [get_ports rst_ni]

set_driving_cell -lib_cell sg13cmos5l_buf_4 -pin X $non_clk_inputs
set_load 0.040 [all_outputs]
set_max_fanout 8 [current_design]
set_max_transition 0.50 [current_design]
