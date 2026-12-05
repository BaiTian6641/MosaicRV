set_thread_count 4
read_lef /pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef
read_lef /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef
read_lef /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/lef/ics55_ecos_sram_64x128_m4.lef
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib
read_liberty /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/lib/ics55_ecos_sram_64x128_m4_tt1p2v25cctyp.lib
read_verilog /work/mosaic_tile_l0_bank_synth.v
link_design mosaic_tile_l0_bank
read_sdc /work/mosaic_tile_l0_bank.sdc

set_dont_use {BENC* G* SDFF* SEDFF* LAT* GLAT* TBUF* CMPR42* BHD* DFFN* DFFK* DFFX* EDFF* CKGT*}

initialize_floorplan -die_area {0 0 720.00 576.00} -core_area {20.00 21.60 700.00 554.40} -site SC9T_site

make_tracks MET1 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET2 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET3 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET4 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET5 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks T4M2 -x_offset 0.1 -x_pitch 0.8 -y_offset 0.1 -y_pitch 0.8

# Estimated wire/layer RC directly from N551P6M_ecos.lef (nominal, NOT signoff RCX)
set_layer_rc -layer MET1 -resistance 1.2467e-3 -capacitance 1.3647e-4
set_layer_rc -layer MET2 -resistance 0.9140e-3 -capacitance 1.8889e-4
set_layer_rc -layer MET3 -resistance 0.9140e-3 -capacitance 1.9249e-4
set_layer_rc -layer MET4 -resistance 0.9140e-3 -capacitance 1.9249e-4
set_layer_rc -layer MET5 -resistance 0.9140e-3 -capacitance 1.3139e-4
set_layer_rc -layer T4M2 -resistance 0.0598e-3 -capacitance 1.2556e-4
set_layer_rc -via VIA1 -resistance 2.5e-3
set_layer_rc -via VIA2 -resistance 2.5e-3
set_layer_rc -via VIA3 -resistance 2.5e-3
set_layer_rc -via VIA4 -resistance 2.5e-3
set_layer_rc -via T4V2 -resistance 2.5e-3

set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET5


puts "=== STAGE: PLACE_HARD_SRAM_MACROS ==="
proc place_sram_by_norm {norm_name x_um y_um orient} {
  set block [ord::get_db_block]
  set dbu [$block getDbUnitsPerMicron]
  foreach inst [$block getInsts] {
    regsub -all {\\} [$inst getName] "" clean
    if {$clean eq $norm_name} {
      $inst setOrient $orient
      $inst setLocation [expr {int(round($x_um * $dbu))}] [expr {int(round($y_um * $dbu))}]
      $inst setPlacementStatus FIRM
      return
    }
  }
  error "Macro instance not found in OpenDB: $norm_name"
}
place_sram_by_norm {g_ics55_hard_sram.u_ics55_data.g_slice[0].u_sram_64x128} 76.000 57.600 R0
place_sram_by_norm {g_ics55_hard_sram.u_ics55_data.g_slice[1].u_sram_64x128} 76.000 104.400 MX
place_sram_by_norm {g_ics55_hard_sram.u_ics55_data.g_slice[2].u_sram_64x128} 76.000 435.600 R0
place_sram_by_norm {g_ics55_hard_sram.u_ics55_data.g_slice[3].u_sram_64x128} 76.000 482.400 MX
cut_rows -halo_width_x 4.0 -halo_width_y 5.4
tapcell -distance 25 -tapcell_master TAPX1_9TSVT -halo_width_x 4.0 -halo_width_y 5.4

puts "=== STAGE: PDN_GENERATION ==="
add_global_connection -net VDD -pin_pattern {^VDD$} -power
add_global_connection -net VSS -pin_pattern {^VSS$} -ground
add_global_connection -net VDD -pin_pattern {^VNW$} -power
add_global_connection -net VSS -pin_pattern {^VPW$} -ground
global_connect
set_voltage_domain -name CORE -power VDD -ground VSS

define_pdn_grid -name stdcell_grid -voltage_domains CORE
add_pdn_stripe -grid stdcell_grid -layer MET1 -width 0.30 -followpins
add_pdn_stripe -grid stdcell_grid -layer MET4 -width 0.80 -spacing 2.0 -pitch 36.0 -offset 8.0
add_pdn_stripe -grid stdcell_grid -layer MET5 -width 1.20 -spacing 2.4 -pitch 32.4 -offset 5.4
add_pdn_stripe -grid stdcell_grid -layer T4M2 -width 2.00 -spacing 4.0 -pitch 96.0 -offset 16.0
add_pdn_connect -grid stdcell_grid -layers {MET1 MET4}
add_pdn_connect -grid stdcell_grid -layers {MET4 MET5}
add_pdn_connect -grid stdcell_grid -layers {MET5 T4M2}

define_pdn_grid -macro -default -name sram_grid -voltage_domains CORE -orient {R0 R180 MX MY} -halo {2.0 2.0 2.0 2.0}
add_pdn_connect -grid sram_grid -layers {MET4 MET5}
pdngen

puts "=== STAGE: IO_PINS ==="
place_pins -hor_layers {MET3 MET5} -ver_layers {MET2 MET4}

puts "=== STAGE: PLACEMENT ==="
global_placement -density 0.40 -routability_driven -timing_driven -pad_left 2 -pad_right 2
catch {repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}
catch {repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}
repair_design -slew_margin 10 -cap_margin 10
detailed_placement
check_placement -verbose

puts "=== STAGE: CTS ==="
set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET5
clock_tree_synthesis -root_buf CLKBUFX8_9TSVT -buf_list {CLKBUFX1_9TSVT CLKBUFX2_9TSVT CLKBUFX4_9TSVT CLKBUFX8_9TSVT CLKBUFX12_9TSVT CLKBUFX16_9TSVT} -sink_clustering_enable
set_propagated_clock [all_clocks]
repair_clock_nets
detailed_placement

puts "=== STAGE: POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.080
repair_timing -hold  -hold_margin  0.080 -allow_setup_violations
detailed_placement

puts "=== STAGE: GLOBAL_ROUTE ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.50
set_global_routing_layer_adjustment MET2 0.20
set_global_routing_layer_adjustment MET3 0.15
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 25 -allow_congestion -verbose
estimate_parasitics -global_routing

# Post-GRT convergence loop: repair post-route slew/cap detours BEFORE setup/hold
# so weak X0P5 drivers on long around-macro routes cannot degrade WNS after re-GRT.
for {set grt_it 1} {$grt_it <= 3} {incr grt_it} {
  set cur_wns  [sta::worst_slack -max]
  set cur_hwns [sta::worst_slack -min]
  puts [format "POST_GRT_CHECK iter=%d setup_wns=%.3f hold_wns=%.3f" $grt_it $cur_wns $cur_hwns]
  if {$grt_it > 1 && $cur_wns >= 0.050 && $cur_hwns >= 0.050} {
    break
  }
  repair_design -slew_margin 15 -cap_margin 15
  if {[sta::worst_slack -max] < 0.120} {
    repair_timing -setup -setup_margin 0.150
  }
  if {[sta::worst_slack -min] < 0.060} {
    repair_timing -hold -hold_margin 0.080
  }
  detailed_placement
  global_route -congestion_iterations 25 -allow_congestion
  estimate_parasitics -global_routing
}
puts [format "PRE_DRT_TIMING setup_wns=%.3f setup_tns=%.3f hold_wns=%.3f" [sta::worst_slack -max] [sta::total_negative_slack -max] [sta::worst_slack -min]]

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

filler_placement {FILL32_9TSVT FILL16_9TSVT FILL8_9TSVT FILL4_9TSVT FILL2_9TSVT FILL1_9TSVT}
check_placement -verbose

puts "=== STAGE: MACRO_SIGNOFF_AUDIT ==="
set block [ord::get_db_block]
set dbu [$block getDbUnitsPerMicron]
set fp_m [open /tmp/out/macro_signoff.rpt w]
foreach inst [$block getInsts] {
  set master [$inst getMaster]
  if {[$master getType] eq "BLOCK"} {
    set bbox [$inst getBBox]
    set x [expr {[$bbox xMin] / double($dbu)}]
    set y [expr {[$bbox yMin] / double($dbu)}]
    set w [expr {([$bbox xMax] - [$bbox xMin]) / double($dbu)}]
    set h [expr {([$bbox yMax] - [$bbox yMin]) / double($dbu)}]
    set vdd_ok 0
    set vss_ok 0
    foreach it [$inst getITerms] {
      set net [$it getNet]
      if {$net ne "NULL"} {
        set nname [$net getName]
        if {$nname eq "VDD"} { set vdd_ok 1 }
        if {$nname eq "VSS"} { set vss_ok 1 }
      }
    }
    regsub -all {\\} [$inst getName] "" clean_name
    puts $fp_m [format "MACRO_INST %s %s %.3f %.3f %.3f %.3f %s %s %d %d" \
      $clean_name [$master getName] $x $y $w $h [$inst getOrient] [$inst getPlacementStatus] $vdd_ok $vss_ok]
  }
}
set vdd_net [$block findNet VDD]
set vss_net [$block findNet VSS]
set vdd_sw [expr {$vdd_net ne "NULL" ? [llength [$vdd_net getSWires]] : 0}]
set vss_sw [expr {$vss_net ne "NULL" ? [llength [$vss_net getSWires]] : 0}]
puts $fp_m [format "PDN_SPECIALNETS VDD_swires=%d VSS_swires=%d" $vdd_sw $vss_sw]
close $fp_m

puts "=== STAGE: EXPORT_AND_REPORTS ==="
catch {write_guides /tmp/out/mosaic_tile_l0_bank.guide}
write_db /tmp/out/mosaic_tile_l0_bank.odb
write_def /tmp/out/mosaic_tile_l0_bank.def
write_verilog /tmp/out/mosaic_tile_l0_bank_post_route.v

estimate_parasitics -global_routing

set fp [open /tmp/out/timing_setup_tt.rpt w]
with_output_to_variable rpt_max {report_checks -path_delay max -group_path_count 5 -fields {slew cap input_pins fanout} -digits 3}
puts $fp $rpt_max
puts $fp "
=== REG2REG MAX (TT) ==="
with_output_to_variable rpt_r2r_max {report_checks -from [all_registers] -to [all_registers] -path_delay max -fields {slew cap input_pins fanout} -digits 3}
puts $fp $rpt_r2r_max
close $fp

set fp [open /tmp/out/timing_hold_tt.rpt w]
with_output_to_variable rpt_min {report_checks -path_delay min -group_path_count 5 -digits 3}
puts $fp $rpt_min
puts $fp "
=== REG2REG MIN (TT HOLD) ==="
with_output_to_variable rpt_r2r_min {report_checks -from [all_registers] -to [all_registers] -path_delay min -digits 3}
puts $fp $rpt_r2r_min
close $fp

set fp [open /tmp/out/clock_skew_tt.rpt w]
with_output_to_variable rpt_skew {report_clock_skew}
puts $fp $rpt_skew
close $fp

set fp [open /tmp/out/area.rpt w]
with_output_to_variable rpt_area {report_design_area}
puts $fp $rpt_area
set ninst [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  Instances: %d  FFs: %d  Nets: %d" 720.0 576.0 [expr {720.0*576.0/1e6}] $ninst $nff $nnets]
close $fp

set fp [open /tmp/out/power_tt.rpt w]
with_output_to_variable rpt_pwr {report_power}
puts $fp $rpt_pwr
close $fp

set setup_wns [sta::worst_slack -max]
set setup_tns [sta::total_negative_slack -max]
set hold_wns  [sta::worst_slack -min]
set hold_tns  [sta::total_negative_slack -min]

puts [format "ICS55_SUMMARY design=mosaic_tile_l0_bank|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" \
  $ninst $nff $nnets [expr {720.0*576.0}] $setup_wns $setup_tns $hold_wns $hold_tns]
