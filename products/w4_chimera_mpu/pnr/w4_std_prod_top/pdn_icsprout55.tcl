# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# pdn_icsprout55.tcl -- OpenROAD Power Distribution Network (PDN) Recipe
# for MosaicRV W4_STD_PROD First-Silicon Tapeout on ICsprout55 v2 (55nm MPW)
#
# PDK Target: openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1
#   - 9-track standard cells, 1.2V core / 2.5V IO
#   - Official Hard-SRAM macros: 256x128 & 128x64 1RW
#   - Metal layer names parameterized via env vars so exact PDK tech-LEF
#     naming binds cleanly on Part 2 mount (defaults: M1/M4/M5/M6).
# ============================================================================

set m_rail [expr {[info exists ::env(ICS55_M_RAIL)] ? $::env(ICS55_M_RAIL) : "MET1"}]
set m_mid  [expr {[info exists ::env(ICS55_M_MID)]  ? $::env(ICS55_M_MID)  : "MET4"}]
set m_top1 [expr {[info exists ::env(ICS55_M_TOP1)] ? $::env(ICS55_M_TOP1) : "MET5"}]
set m_top2 [expr {[info exists ::env(ICS55_M_TOP2)] ? $::env(ICS55_M_TOP2) : "T4M2"}]

add_global_connection -net VDD -pin_pattern {^(VDD|VPWR|vdd)$} -power
add_global_connection -net VSS -pin_pattern {^(VSS|VGND|vss)$} -ground
global_connect

set_voltage_domain -name CORE -power VDD -ground VSS

define_pdn_grid -name stdcell_grid -voltage_domains CORE
add_pdn_ring -grid stdcell_grid \
  -layers [list $m_top1 $m_top2] \
  -widths {3.0 3.0} \
  -spacings {1.6 1.6} \
  -core_offsets {5.0 5.0}

# 9-track standard-cell followpin rails
add_pdn_stripe -grid stdcell_grid -layer $m_rail -width 0.24 -followpins

# Mid/top power mesh straps (1.2V core grid)
add_pdn_stripe -grid stdcell_grid -layer $m_mid  -width 0.80 -pitch 32.0 -offset 8.0  -extend_to_core_ring
add_pdn_stripe -grid stdcell_grid -layer $m_top1 -width 2.00 -pitch 48.0 -offset 12.0 -extend_to_core_ring
add_pdn_stripe -grid stdcell_grid -layer $m_top2 -width 2.00 -pitch 48.0 -offset 12.0 -extend_to_core_ring

add_pdn_connect -grid stdcell_grid -layers [list $m_rail $m_mid]
add_pdn_connect -grid stdcell_grid -layers [list $m_mid  $m_top1]
add_pdn_connect -grid stdcell_grid -layers [list $m_top1 $m_top2]

# Hard-SRAM macro power grid + 6.0 um routing halo (256x128 & 128x64 macros)
define_pdn_grid -macro -name sram_macro_grid -voltage_domains CORE -halo {6.0 6.0}
add_pdn_connect -grid sram_macro_grid -layers [list $m_mid  $m_top1]
add_pdn_connect -grid sram_macro_grid -layers [list $m_top1 $m_top2]

pdngen
