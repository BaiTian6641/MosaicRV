# ============================================================================
# IHP 130nm SG13G2 (ihp-sg13g2) Timing Constraints for MosaicRV W4-Chimera-MPU
# Target Clock: 200 MHz (5.000 ns period, ~24 FO4 post-Wave-13 engineering target)
# ============================================================================

set clk_name   clk_i
set clk_port   clk_i
set clk_period 5.000

create_clock -name $clk_name -period $clk_period [get_ports $clk_port]

set_clock_uncertainty -setup 0.25 [get_clocks $clk_name]
set_clock_uncertainty -hold  0.08 [get_clocks $clk_name]
set_clock_transition 0.20 [get_clocks $clk_name]

set io_delay [expr {$clk_period * 0.20}]
set non_clk_inputs [remove_from_collection [all_inputs] [get_ports $clk_port]]

set_input_delay  $io_delay -clock $clk_name $non_clk_inputs
set_output_delay $io_delay -clock $clk_name [all_outputs]

set_false_path -from [get_ports rst_ni]

set_driving_cell -lib_cell sg13g2_buf_4 -pin X $non_clk_inputs
set_load 0.04 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 0.8 [current_design]
