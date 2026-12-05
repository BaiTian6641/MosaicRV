# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# pdn_ihp_sg13g2.tcl -- OpenROAD Power Distribution Network (PDN) Recipe
# for MosaicRV W4_STD_PROD Top-Level Macro-Tiled Floorplan on IHP SG13G2
# (7-metal stack: Metal1-Metal5 + TopMetal1 + TopMetal2).
# ============================================================================

add_global_connection -net VDD -pin_pattern {^VDD$} -power
add_global_connection -net VDD -pin_pattern {^VDDPE$}
add_global_connection -net VDD -pin_pattern {^VDDCE$}
add_global_connection -net VSS -pin_pattern {^VSS$} -ground
add_global_connection -net VSS -pin_pattern {^VSSE$}
global_connect

set_voltage_domain -name CORE -power VDD -ground VSS

define_pdn_grid -name stdcell_grid -voltage_domains CORE
add_pdn_ring -grid stdcell_grid \
  -layers {TopMetal1 TopMetal2} \
  -widths {5.0 5.0} \
  -spacings {3.0 3.0} \
  -core_offsets {6.0 6.0}

# Standard-cell followpin rails on Metal1
add_pdn_stripe -grid stdcell_grid -layer Metal1 -width 0.44 -followpins

# Upper-metal distribution mesh (TopMetal1 vertical + TopMetal2 horizontal)
add_pdn_stripe -grid stdcell_grid -layer TopMetal1 -width 2.20 -pitch 75.60 -offset 13.60 -extend_to_core_ring
add_pdn_stripe -grid stdcell_grid -layer TopMetal2 -width 2.20 -pitch 75.60 -offset 13.60 -extend_to_core_ring

add_pdn_connect -grid stdcell_grid -layers {Metal1 TopMetal1}
add_pdn_connect -grid stdcell_grid -layers {TopMetal1 TopMetal2}

# Macro SRAM power grid connection (for RM_IHPSG13_1P_* hard SRAM halos)
define_pdn_grid -macro -name sram_macro_grid -voltage_domains CORE -halo {10.0 10.0}
add_pdn_connect -grid sram_macro_grid -layers {Metal4 TopMetal1}
add_pdn_connect -grid sram_macro_grid -layers {TopMetal1 TopMetal2}

pdngen
