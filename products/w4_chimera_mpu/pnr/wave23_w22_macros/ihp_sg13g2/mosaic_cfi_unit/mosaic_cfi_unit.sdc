# ============================================================================
# IHP 130nm BiCMOS SG13G2 (ihp-sg13g2) Signoff Timing Constraints (TT 25C 1.20V)
# Wave 23 Showcase Macro (Wave 22 RTL): mosaic_cfi_unit (default)
# Signoff Clock: 217.4 MHz (4.600 ns period)
# ============================================================================

create_clock -name clk -period 4.600 [get_ports clk]
set_clock_uncertainty -setup 0.200 [get_clocks clk]
set_clock_uncertainty -hold  0.060 [get_clocks clk]
set_clock_transition 0.150 [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  0.800 -clock clk $non_clk_inputs
set_output_delay 0.800 -clock clk [all_outputs]

# Asynchronous active-low reset (rst_n) via always_ff @(posedge clk or negedge rst_n)
set_false_path -from [get_ports rst_n]

set_driving_cell -lib_cell sg13g2_buf_4 -pin X $non_clk_inputs
set_load 0.040 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 0.50 [current_design]
