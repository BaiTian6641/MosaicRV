# SPDX-License-Identifier: Apache-2.0
# AWS EC2 F2 (VU47P / xcvu47p-fsvh2892-2-e) Vivado Timing & Physical Constraints
# Loaded during HDK DCP build (`synth_cl_mosaicrv.tcl` / `aws_build_dcp_from_cl.sh`).

# Primary shell clock (125 MHz bring-up recipe A1 = 8.0 ns; override to 4.0 ns for A0 250 MHz)
if { [llength [get_clocks -quiet clk_main_a0]] == 0 } {
    create_clock -name clk_main_a0 -period 8.000 [get_ports clk_main_a0]
}

# Two-stage asynchronous reset synchronizer (`rst_sync_s0_q` -> `rst_sync_s1_q`)
set_property ASYNC_REG TRUE [get_cells -hier -regexp {.*rst_sync_s[01]_q.*}]
set_false_path -from [get_ports rst_main_n] -to [get_pins -hier -regexp {.*rst_sync_s0_q.*/CLR}]

# Prefer UltraScale+ BRAM36 / URAM288 for L1I/L1D/MoXOR-L2 synchronous SRAM arrays
set_property RAM_STYLE block [get_cells -hier -regexp {.*(way_data_q|way_tag_q|word_data_q|way_mem_q).*}]

# Keep AWS F2 zero-LOCK hardwired ports intact through optimization
set_property DONT_TOUCH TRUE [get_cells -hier -regexp {.*u_axi_bridge.*}]
