# ============================================================================
# Nangate45 45nm Open Cell Library (nangate45) Signoff Timing Constraints (TT 25C 1.10V)
# Wave 22 Cluster Macro: mosaic_l2_xor_comp (-GNUM_DOMAINS=4 -GQUANTA_PER_SET=8 -GSTRICT_DOM_ISO=1 -GCONST_LAT_EN=1)
# Signoff Clock: 666.7 MHz (1.500 ns period)
# ============================================================================

create_clock -name clk -period 1.500 [get_ports clk_i]
set_clock_uncertainty -setup 0.080 [get_clocks clk]
set_clock_uncertainty -hold  0.030 [get_clocks clk]
set_clock_transition 0.050 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  0.250 -clock clk $non_clk_inputs
set_output_delay 0.250 -clock clk [all_outputs]

set_false_path -from [get_ports rst_i]

set_driving_cell -lib_cell BUF_X4 -pin Z $non_clk_inputs
set_load 15.000 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 0.25 [current_design]
