# Auto-generated Part 2 OpenROAD Floorplan / PDN / Hard-SRAM Halo / GRT / STA / VCD Power
# Target PDK: ICsprout55 v2 (55nm open-source MPW) (openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1 (b021e8329b29a8407550563ed769f7f7a15a8683))
# Official Hard SRAM Macros: ics55_ecos_sram_256x128_m4, ics55_ecos_sram_128x64_m4_vt2, ics55_ecos_sram_256x64_m4_ww, ics55_ecos_sram_512x64_m4
set_thread_count 4

# PDK views resolved from mounted /pdk inside container (matching official local PDK layout)
set pdk_root [expr {[info exists ::env(ICSPROUT55_PDK_DIR)] ? $::env(ICSPROUT55_PDK_DIR) : "/pdk/icsprout55-pdk"}]
set tlef     [expr {[info exists ::env(ICS55_TLEF)]      ? $::env(ICS55_TLEF)      : "$pdk_root/prtech/techLEF/N551P6M_ecos.lef"}]
set mlef     [expr {[info exists ::env(ICS55_MLEF)]      ? $::env(ICS55_MLEF)      : "$pdk_root/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef"}]
set lib_tt   [expr {[info exists ::env(ICS55_LIB)]       ? $::env(ICS55_LIB)       : [lindex [lsort [glob -nocomplain "$pdk_root/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/*tt*.lib" "$pdk_root/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/*.lib"]] 0]}]
set sram_dir [expr {[info exists ::env(ICS55_SRAM_DIR)]  ? $::env(ICS55_SRAM_DIR)  : "/pdk/ics55_ecos_sram/macros"}]
set site_nm  [expr {[info exists ::env(ICS55_SITE)]      ? $::env(ICS55_SITE)      : "SC9T_site"}]

foreach req [list $tlef $mlef $lib_tt] {
  if {![file exists $req]} {
    puts "ERROR: Missing required ICsprout55 v2 PDK view: $req"
    exit 2
  }
}

read_lef $tlef
read_lef $mlef
foreach slef [lsort [glob -nocomplain "$sram_dir/*/*.lef" "$sram_dir/*.lef"]] {
  puts "INFO: Reading ICsprout55 v2 Hard-SRAM LEF: $slef"
  read_lef $slef
}
read_liberty $lib_tt
foreach slib [lsort [glob -nocomplain "$sram_dir/*/*typ*.lib" "$sram_dir/*typ*.lib"]] {
  puts "INFO: Reading ICsprout55 v2 Hard-SRAM Liberty: $slib"
  read_liberty $slib
}

read_verilog /work/w4_std_prod_top_icsprout55_v2.v
link_design w4_chimera_mpu_top

set ::env(CLK_PERIOD_NS) 5.000
set ::env(IO_DELAY_NS)   0.500
set ::env(SETUP_UNC_NS)  0.150
set ::env(HOLD_UNC_NS)   0.050
set ::env(CLK_SLEW_NS)   0.080
set ::env(DRIVE_CELL)    [expr {[info exists ::env(ICS55_DRIVE_CELL)] ? $::env(ICS55_DRIVE_CELL) : "BUFX4H9C"}]
set ::env(DRIVE_PIN)     [expr {[info exists ::env(ICS55_DRIVE_PIN)]  ? $::env(ICS55_DRIVE_PIN)  : "Y"}]
set ::env(OUT_LOAD)      0.025
set ::env(MAX_SLEW)      0.350
read_sdc /work/w4_std_prod_top.sdc

puts "=== STAGE: FLOORPLAN_AND_SRAM_HALO (ICsprout55 v2 55nm) ==="
initialize_floorplan -die_area {0 0 2400.0 2400.0} \
  -core_area {25.0 25.0 2375.0 2375.0} \
  -site $site_nm
make_tracks

puts "INFO: Hard-SRAM macro keepout halo = 6.0 um (256x128 & 128x64 macros)"
set_macro_extension 2
rtl_macro_placer -halo {6.0 6.0}

puts "=== STAGE: PIN_PLACEMENT ==="
place_pins -hor_layers {MET3} -ver_layers {MET4} -corner_avoidance 10.0

puts "=== STAGE: PDN (1.2V Core + SRAM Ring) ==="
source /work/pdn_icsprout55.tcl

puts "=== STAGE: GLOBAL_PLACEMENT ==="
global_placement -density 0.50 -timing_driven -routability_driven -pad_left 2 -pad_right 2
detailed_placement
check_placement -verbose

puts "=== STAGE: GLOBAL_ROUTE_AND_CONGESTION ==="
set_routing_layers -signal MET2-T4M2 -clock MET3-T4M2
global_route -congestion_iterations 60 -congestion_report_file /tmp/out/congestion.rpt
estimate_parasitics -global_routing

puts "=== STAGE: POST_GRT_STA ==="
set fp [open /tmp/out/sta_setup.rpt w]
set out [with_output_to_variable rpt_s {report_checks -path_delay max -fields {slew cap input_pins fanout} -digits 3}]
puts $fp $rpt_s
close $fp

set fp [open /tmp/out/sta_hold.rpt w]
set out [with_output_to_variable rpt_h {report_checks -path_delay min -digits 3}]
puts $fp $rpt_h
close $fp

set fp [open /tmp/out/area.rpt w]
set out [with_output_to_variable rpt_a {report_design_area}]
puts $fp $rpt_a
close $fp

puts "=== STAGE: VCD_SAIF_POWER ==="
set ::env(ACTIVITY_FILE) ""
set ::env(ACTIVITY_SCOPE) ""
set ::env(POWER_RPT_OUT) "/tmp/out/power_vcd.rpt"
source /work/vcd_power_flow.tcl

set wns_s [sta::worst_slack -max]
set tns_s [sta::total_negative_slack -max]
set wns_h [sta::worst_slack -min]
puts [format "W4_TOP_PNR_SUMMARY %s|icsprout55_v2|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f" w4_chimera_mpu_top $wns_s $tns_s $wns_h]
write_def /tmp/out/w4_chimera_mpu_top_icsprout55_fp_grt.def
