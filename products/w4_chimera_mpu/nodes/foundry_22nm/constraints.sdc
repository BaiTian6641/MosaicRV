# ============================================================================
# Generic 22nm Ultra-Low-Leakage Foundry Timing Constraints for W4-Chimera-MPU
# Target Clock: 1.5 GHz (0.667 ns period, analytical ~24 FO4 target)
# ============================================================================

set clk_name   clk_i
set clk_port   clk_i
set clk_period 0.667

create_clock -name $clk_name -period $clk_period [get_ports $clk_port]

set_clock_uncertainty -setup 0.042 [get_clocks $clk_name]
set_clock_uncertainty -hold  0.018 [get_clocks $clk_name]
set_clock_transition 0.032 [get_clocks $clk_name]

set io_delay [expr {$clk_period * 0.20}]
set non_clk_inputs [remove_from_collection [all_inputs] [get_ports $clk_port]]

set_input_delay  $io_delay -clock $clk_name $non_clk_inputs
set_output_delay $io_delay -clock $clk_name [all_outputs]

set_false_path -from [get_ports rst_ni]
set_max_fanout 16 [current_design]
set_max_transition 0.095 [current_design]
