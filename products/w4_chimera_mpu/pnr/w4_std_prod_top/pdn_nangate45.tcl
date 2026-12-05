# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# pdn_nangate45.tcl -- OpenROAD Power Distribution Network (PDN) Recipe
# for MosaicRV W4_STD_PROD Top-Level Macro-Tiled Floorplan on Nangate45
# (10-metal stack: metal1-metal10).
# ============================================================================

add_global_connection -net VDD -pin_pattern {^VDD$} -power
add_global_connection -net VSS -pin_pattern {^VSS$} -ground
global_connect

set_voltage_domain -name CORE -power VDD -ground VSS

define_pdn_grid -name stdcell_grid -voltage_domains CORE
add_pdn_ring -grid stdcell_grid \
  -layers {metal7 metal8} \
  -widths {2.0 2.0} \
  -spacings {1.2 1.2} \
  -core_offsets {3.0 3.0}

# Standard-cell followpin rails on metal1
add_pdn_stripe -grid stdcell_grid -layer metal1 -width 0.17 -followpins

# Vertical metal4 / metal7 and horizontal metal8 mesh
add_pdn_stripe -grid stdcell_grid -layer metal4 -width 0.48 -pitch 28.0 -offset 6.0 -extend_to_core_ring
add_pdn_stripe -grid stdcell_grid -layer metal7 -width 1.40 -pitch 40.0 -offset 8.0 -extend_to_core_ring
add_pdn_stripe -grid stdcell_grid -layer metal8 -width 1.40 -pitch 40.0 -offset 8.0 -extend_to_core_ring

add_pdn_connect -grid stdcell_grid -layers {metal1 metal4}
add_pdn_connect -grid stdcell_grid -layers {metal4 metal7}
add_pdn_connect -grid stdcell_grid -layers {metal7 metal8}

# Macro SRAM power grid halo (FakeRAM45 / OpenRAM macros)
define_pdn_grid -macro -name sram_macro_grid -voltage_domains CORE -halo {5.0 5.0}
add_pdn_connect -grid sram_macro_grid -layers {metal4 metal7}
add_pdn_connect -grid sram_macro_grid -layers {metal7 metal8}

pdngen
