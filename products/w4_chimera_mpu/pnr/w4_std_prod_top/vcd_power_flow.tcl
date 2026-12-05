# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# vcd_power_flow.tcl -- OpenSTA / OpenROAD VCD/SAIF Switching-Activity Power
# Analysis Helper for Part 2 Signoff (`W4_STD_PROD` & `mosaic_l2_xor_comp`).
#
# Usage inside OpenROAD after `read_spef` (or `estimate_parasitics -global_routing`):
#   set ::env(ACTIVITY_FILE) "/work/activity.saif"   ;# or .vcd
#   set ::env(ACTIVITY_SCOPE) "tb/dut"
#   set ::env(POWER_RPT_OUT) "/tmp/out/power_vcd.rpt"
#   source /work/vcd_power_flow.tcl
#
# If no VCD/SAIF file is supplied, explicitly logs `STATIC_TOGGLE_FALLBACK`
# (`set_power_activity -input -activity 0.2`) so power provenance is NEVER
# mislabeled as vector-driven VCD/SAIF power.
# ============================================================================

set out_rpt [expr {[info exists ::env(POWER_RPT_OUT)] ? $::env(POWER_RPT_OUT) : "/tmp/out/power_vcd.rpt"}]
set act_file [expr {[info exists ::env(ACTIVITY_FILE)] ? $::env(ACTIVITY_FILE) : ""}]
set act_scope [expr {[info exists ::env(ACTIVITY_SCOPE)] ? $::env(ACTIVITY_SCOPE) : ""}]

set fp [open $out_rpt w]
if {$act_file ne "" && [file exists $act_file]} {
  puts $fp "# Power Analysis Provenance: VECTOR_DRIVEN ($act_file, scope=$act_scope)"
  if {[string match "*.saif" $act_file] || [string match "*.saif.gz" $act_file]} {
    if {$act_scope ne ""} {
      read_saif -scope $act_scope $act_file
    } else {
      read_saif $act_file
    }
  } else {
    if {$act_scope ne ""} {
      read_vcd -scope $act_scope $act_file
    } else {
      read_vcd $act_file
    }
  }
} else {
  puts $fp "# Power Analysis Provenance: STATIC_TOGGLE_FALLBACK (input_activity=0.20; no VCD/SAIF supplied)"
  set_power_activity -input -activity 0.20
}

set out [with_output_to_variable rpt_pwr {report_power -digits 4}]
puts $fp $rpt_pwr
close $fp
puts "Wrote power report to $out_rpt"
