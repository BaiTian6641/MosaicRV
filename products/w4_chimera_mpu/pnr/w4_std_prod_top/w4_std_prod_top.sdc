# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# w4_std_prod_top.sdc -- Signoff Timing Constraints for MosaicRV W4_STD_PROD
# Top-Level Physical Floorplan / PDN / Congestion / STA (Part 2 OpenROAD Flow)
#
# Parameterized via TCL env vars `CLK_PERIOD_NS`, `IO_DELAY_NS`, `SETUP_UNC_NS`,
# `HOLD_UNC_NS`, `CLK_SLEW_NS`, `DRIVE_CELL`, `DRIVE_PIN`, `OUT_LOAD`, `MAX_SLEW`.
# Defaults target IHP SG13G2 130nm TT 1.20V (100 MHz / 10.000 ns period).
#
# Reset discipline:
#   - `rst_ni` on `w4_chimera_mpu_top` feeds a 2-stage async-assert / sync-deassert
#     reset synchronizer (`ff_rst_sync`), so `rst_ni` is genuinely asynchronous.
#   - Internal synchronized `rst_sync` is NEVER false-pathed!
# ============================================================================

set clk_period_ns [expr {[info exists ::env(CLK_PERIOD_NS)] ? $::env(CLK_PERIOD_NS) : 10.000}]
set io_delay_ns   [expr {[info exists ::env(IO_DELAY_NS)]   ? $::env(IO_DELAY_NS)   : 1.000}]
set setup_unc_ns  [expr {[info exists ::env(SETUP_UNC_NS)]  ? $::env(SETUP_UNC_NS)  : 0.250}]
set hold_unc_ns   [expr {[info exists ::env(HOLD_UNC_NS)]   ? $::env(HOLD_UNC_NS)   : 0.080}]
set clk_slew_ns   [expr {[info exists ::env(CLK_SLEW_NS)]   ? $::env(CLK_SLEW_NS)   : 0.150}]
set drive_cell    [expr {[info exists ::env(DRIVE_CELL)]    ? $::env(DRIVE_CELL)    : "sg13g2_buf_4"}]
set drive_pin     [expr {[info exists ::env(DRIVE_PIN)]     ? $::env(DRIVE_PIN)     : "X"}]
set out_load      [expr {[info exists ::env(OUT_LOAD)]      ? $::env(OUT_LOAD)      : 0.040}]
set max_slew_ns   [expr {[info exists ::env(MAX_SLEW)]      ? $::env(MAX_SLEW)      : 0.500}]

create_clock -name clk -period $clk_period_ns [get_ports clk_i]
set_clock_uncertainty -setup $setup_unc_ns [get_clocks clk]
set_clock_uncertainty -hold  $hold_unc_ns  [get_clocks clk]
set_clock_transition $clk_slew_ns [get_clocks clk]

set non_clk_inputs [remove_from_collection [all_inputs] [get_ports clk_i]]
set_input_delay  $io_delay_ns -clock clk $non_clk_inputs
set_output_delay $io_delay_ns -clock clk [all_outputs]

# Async external reset input (synchronized internally by 2-stage reset synchronizer)
if {[llength [get_ports -quiet rst_ni]] > 0} {
  set_false_path -from [get_ports rst_ni]
}

set_driving_cell -lib_cell $drive_cell -pin $drive_pin $non_clk_inputs
set_load $out_load [all_outputs]
set_max_fanout 16 [current_design]
set_max_transition $max_slew_ns [current_design]
