# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# cl_mosaicrv_f2_constraints.xdc -- AWS EC2 F2 (VU47P / xcvu47p-fsvh2892-2-e)
# Physical, CDC, SRAM Inference & Shell Errata Constraints.
#
# Primary clock (`clk_main_a0 = 250.0 MHz / 4.000 ns`, Official F2 Recipe A1)
# is defined in `hdk/cl_mosaicrv_clocks.xdc`.
# ============================================================================

# Two-stage asynchronous reset synchronizer (`rst_sync_s0_q` -> `rst_sync_s1_q`)
set_property ASYNC_REG TRUE [get_cells -hier -regexp {.*rst_sync_s[01]_q.*}]
set_false_path -from [get_ports rst_main_n] -to [get_pins -hier -regexp {.*rst_sync_s0_q.*/CLR}]

# Prefer UltraScale+ BRAM36 / URAM288 for L1I/L1D/fe_lbuf/predictor/MoXOR-L2 synchronous SRAM arrays
set_property RAM_STYLE block [get_cells -hier -regexp {.*(way_data_q|way_tag_q|word_data_q|way_mem_q|bk_mem[01]).*}]

# Keep AWS F2 zero-LOCK hardwired boundaries (`u_axi_bridge` & `u_ddr_arb`) intact through optimization
set_property DONT_TOUCH TRUE [get_cells -hier -regexp {.*(u_axi_bridge|u_ddr_arb).*}]
