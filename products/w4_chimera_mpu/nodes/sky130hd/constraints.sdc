# ============================================================================
# SkyWater 130nm HD (sky130hd) Timing Constraints for MosaicRV W4-Chimera-MPU
# Target Clock: 150 MHz (6.667 ns period, ~24 FO4 post-Wave-13 pipeline target)
# ============================================================================

set clk_name  clk_i
set clk_port  clk_i
set clk_period 6.667

create_clock -name $clk_name -period $clk_period [get_ports $clk_port]

set_clock_uncertainty -setup 0.35 [get_clocks $clk_name]
set_clock_uncertainty -hold  0.10 [get_clocks $clk_name]
set_clock_transition 0.25 [get_clocks $clk_name]

# External I/O budgets (20% of period)
set io_delay [expr {$clk_period * 0.20}]
set non_clk_inputs [remove_from_collection [all_inputs] [get_ports $clk_port]]

set_input_delay  $io_delay -clock $clk_name $non_clk_inputs
set_output_delay $io_delay -clock $clk_name [all_outputs]

# Asynchronous active-low reset input
set_false_path -from [get_ports rst_ni]

# Nominal sky130_fd_sc_hd drive/load assumptions
set_driving_cell -lib_cell sky130_fd_sc_hd__buf_4 -pin X $non_clk_inputs
set_load 0.05 [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition 1.0 [current_design]
