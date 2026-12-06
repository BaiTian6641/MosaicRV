# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# cl_mosaicrv_clocks.xdc -- Official AWS EC2 F2 Clock Constraints (`VU47P`)
#
# Strictly aligned with the official AWS FPGA F2 Clock Recipes User Guide:
#   https://awsdocs-fpga-f2.readthedocs-hosted.com/latest/hdk/docs/Clock-Recipes-User-Guide.html
#
# Official AWS F2 Clock Group A Table:
#   Recipe A0: clk_main_a0 = 250.0 MHz (4.000 ns), clk_extra_a1 =  62.5 MHz (16.000 ns)
#   Recipe A1: clk_main_a0 = 250.0 MHz (4.000 ns), clk_extra_a1 = 125.0 MHz ( 8.000 ns) [DEFAULT]
#   Recipe A2: clk_main_a0 = 250.0 MHz (4.000 ns), clk_extra_a1 = 15.625 MHz (64.000 ns)
#
# NOTE: On AWS EC2 F2, `clk_main_a0` is FIXED at 250.0 MHz (4.000 ns) across
# recipes A0, A1, and A2. Selecting a slower derived core clock (e.g., 125 MHz
# on `clk_extra_a1` under Recipe A1) requires instantiating AWS_CLK_GEN IP.
# ============================================================================

set cl_clock_recipe_a "A1"
if { [info exists ::env(CLOCK_RECIPE_A)] && $::env(CLOCK_RECIPE_A) ne "" } {
    set cl_clock_recipe_a $::env(CLOCK_RECIPE_A)
}

switch -- $cl_clock_recipe_a {
    "A0" {
        set clk_main_a0_period_ns  4.000
        set clk_extra_a1_period_ns 16.000
    }
    "A1" {
        set clk_main_a0_period_ns  4.000
        set clk_extra_a1_period_ns 8.000
    }
    "A2" {
        set clk_main_a0_period_ns  4.000
        set clk_extra_a1_period_ns 64.000
    }
    default {
        error "cl_mosaicrv_clocks.xdc: unsupported AWS F2 Clock Group A recipe '${cl_clock_recipe_a}' (expected A0, A1, or A2)"
    }
}

# Primary AWS F2 Shell clock: 250.0 MHz (4.000 ns) under Recipe A1 (and A0/A2)
if { [llength [get_clocks -quiet clk_main_a0]] == 0 } {
    create_clock -name clk_main_a0 -period $clk_main_a0_period_ns [get_ports clk_main_a0]
}

# Conservative OOC clock uncertainty for VU47P -2 speed grade @ 250 MHz
set_clock_uncertainty -setup 0.150 [get_clocks clk_main_a0]
set_clock_uncertainty -hold  0.050 [get_clocks clk_main_a0]

# Optional derived clock constraint when AWS_CLK_GEN `clk_extra_a1` port is present
if { [llength [get_ports -quiet clk_extra_a1]] > 0 && [llength [get_clocks -quiet clk_extra_a1]] == 0 } {
    create_clock -name clk_extra_a1 -period $clk_extra_a1_period_ns [get_ports clk_extra_a1]
}
