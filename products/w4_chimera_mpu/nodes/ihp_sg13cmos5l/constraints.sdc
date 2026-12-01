# ============================================================================
# IHP 130nm 5-Metal Pure CMOS (ihp-sg13cmos5l) Timing Constraints
# Product: MosaicRV W4-Chimera-MPU / W1-MCU (Secondary 5-Metal 130nm Node)
# Corner : sg13cmos5l_stdcell_typ_1p20V_25C.lib (1.20V TT 25C)
# Signoff Clock: 300.0 MHz (3.333 ns period, strict conservative uncertainty)
# ============================================================================

set clk_name   clk_i
set clk_port   clk_i
set clk_period 3.333

create_clock -name $clk_name -period $clk_period [get_ports $clk_port]

set_clock_uncertainty -setup 0.200 [get_clocks $clk_name]
set_clock_uncertainty -hold  0.060 [get_clocks $clk_name]
set_clock_transition 0.150 [get_clocks $clk_name]

set io_delay 1.000
set non_clk_inputs [all_inputs -no_clocks]

set_input_delay  $io_delay -clock $clk_name $non_clk_inputs
set_output_delay $io_delay -clock $clk_name [all_outputs]

set_false_path -from [get_ports rst_ni]

set_driving_cell -lib_cell sg13cmos5l_buf_4 -pin X $non_clk_inputs
set_load 0.040 [all_outputs]
set_max_fanout 8 [current_design]
set_max_transition 0.50 [current_design]
