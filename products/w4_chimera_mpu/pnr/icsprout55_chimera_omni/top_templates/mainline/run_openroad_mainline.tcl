set_thread_count 4
read_lef /pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef
read_lef /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef
read_lef /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/lef/ICsprout55_9TLVT_basic.lef
read_lef /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/lef/ICsprout55_9THVT_basic.lef
read_lef /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/lef/ics55_ecos_sram_256x128_m4.lef
read_lef /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/lef/ics55_ecos_sram_256x64_m4_ww.lef
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/liberty/ICsprout55_9TLVT_ss_v1p08_125c_basic_nldm.lib
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/liberty/ICsprout55_9THVT_ss_v1p08_125c_basic_nldm.lib
read_liberty /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/lib/ics55_ecos_sram_256x128_m4_ss1p08v125ccmax.lib
read_liberty /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/lib/ics55_ecos_sram_256x64_m4_ww_ss1p08v125ccmax.lib
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/liberty/ICsprout55_9TLVT_ff_v1p32_-40c_basic_nldm.lib
read_liberty /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/liberty/ICsprout55_9THVT_ff_v1p32_-40c_basic_nldm.lib
read_liberty /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/lib/ics55_ecos_sram_256x128_m4_ff1p32vm40ccmin.lib
read_liberty /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/lib/ics55_ecos_sram_256x64_m4_ww_ff1p32vm40ccmin.lib
define_scene ss -liberty [list /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/liberty/ICsprout55_9TLVT_ss_v1p08_125c_basic_nldm.lib /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/liberty/ICsprout55_9THVT_ss_v1p08_125c_basic_nldm.lib /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/lib/ics55_ecos_sram_256x128_m4_ss1p08v125ccmax.lib /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/lib/ics55_ecos_sram_256x64_m4_ww_ss1p08v125ccmax.lib]
define_scene ff -liberty [list /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/liberty/ICsprout55_9TLVT_ff_v1p32_-40c_basic_nldm.lib /pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/liberty/ICsprout55_9THVT_ff_v1p32_-40c_basic_nldm.lib /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x128_m4/ics55_ecos_sram_256x128_m4/lib/ics55_ecos_sram_256x128_m4_ff1p32vm40ccmin.lib /pdk/ics55_ecos_sram/macros/ics55_ecos_sram_256x64_m4_ww/ics55_ecos_sram_256x64_m4_ww/lib/ics55_ecos_sram_256x64_m4_ww_ff1p32vm40ccmin.lib]
read_verilog /work/mosaic_chimera_v25_fe_synth.v
link_design mosaic_chimera_v25_fe
read_sdc /work/mosaic_chimera_v25_fe.sdc

set_dont_use {BENC* G* SDFF* SEDFF* LAT* GLAT* TBUF* CMPR42* BHD* DFFN* DFFK* DFFX* EDFF* CKGT* XNOR4* XOR4*}

initialize_floorplan -die_area {0 0 3000.00 2250.00} -core_area {20.00 21.60 2980.00 2228.40} -site SC9T_site

make_tracks MET1 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET2 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET3 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET4 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET5 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks T4M2 -x_offset 0.1 -x_pitch 0.8 -y_offset 0.1 -y_pitch 0.8

# Estimated wire/layer RC directly from N551P6M_ecos.lef (nominal, NOT calibrated foundry signoff RCX)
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
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_0} 40.000 111.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_1} 40.000 178.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_2} 40.000 2010.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_3} 40.000 2077.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_4} 2392.000 111.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_5} 2392.000 178.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_6} 2392.000 2010.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x128_m4_7} 2392.000 2077.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_0} 830.000 111.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_1} 830.000 178.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_10} 1350.000 111.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_11} 1350.000 178.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_2} 1870.000 111.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_3} 1870.000 178.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_4} 830.000 2010.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_5} 830.000 2077.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_6} 1350.000 2010.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_7} 1350.000 2077.200 MX
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_8} 1870.000 2010.600 R0
place_sram_by_norm {u_ics55_sram_ics55_ecos_sram_256x64_m4_ww_9} 1870.000 2077.200 MX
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
global_placement -density 0.33 -routability_driven -timing_driven -pad_left 2 -pad_right 2
catch {repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}
catch {repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}
estimate_parasitics -placement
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

puts "=== STAGE: MULTI_CORNER_POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.200 -effort medium -repair_tns 60 -max_passes 2 -max_iterations 350 -max_buffer_percent 30
repair_timing -hold  -hold_margin  0.150 -allow_setup_violations -max_passes 5 -max_iterations 2000 -max_buffer_percent 35
if {[sta::worst_slack -max] < 0.080} {
  repair_timing -setup -setup_margin 0.100 -effort medium -repair_tns 60 -max_passes 2 -max_iterations 300 -max_buffer_percent 35
}
detailed_placement

puts "=== STAGE: GLOBAL_ROUTE ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.55
set_global_routing_layer_adjustment MET2 0.25
set_global_routing_layer_adjustment MET3 0.20
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 30 -allow_congestion -verbose
estimate_parasitics -global_routing

for {set grt_it 1} {$grt_it <= 2} {incr grt_it} {
  set cur_wns  [sta::worst_slack -max]
  set cur_hwns [sta::worst_slack -min]
  puts [format "POST_GRT_CHECK iter=%d setup_wns=%.3f hold_wns=%.3f" $grt_it $cur_wns $cur_hwns]
  if {$cur_wns >= 0.080 && $cur_hwns >= 0.100} { break }
  if {$grt_it > 1 && $cur_wns >= 0.050 && $cur_hwns >= 0.060} { break }
  repair_design -slew_margin 15 -cap_margin 15
  if {[sta::worst_slack -max] < 0.080} {
    repair_timing -setup -setup_margin 0.080 -effort medium -repair_tns 60 -max_passes 2 -max_iterations 350 -max_buffer_percent 30
  }
  if {[sta::worst_slack -min] < 0.120} {
    repair_timing -hold -hold_margin 0.170 -allow_setup_violations -max_passes 5 -max_iterations 2000 -max_buffer_percent 35
    if {[sta::worst_slack -max] < 0.050} {
      repair_timing -setup -setup_margin 0.060 -effort medium -repair_tns 60 -max_passes 2 -max_iterations 250 -max_buffer_percent 35
    }
  }
  detailed_placement
  global_route -congestion_iterations 30 -allow_congestion
  estimate_parasitics -global_routing
}

puts "=== STAGE: MULTIVT_HVT_LEAKAGE_RECOVERY ==="
set db [ord::get_db]
set block [ord::get_db_block]
array unset _mvt_min
foreach _p [get_pins -hierarchical *] {
  set _pn [get_property $_p name]
  if {$_pn eq "CK" || $_pn eq "CKN" || $_pn eq "CLK"} { continue }
  set _pfn [string map {"\\" ""} [get_property $_p full_name]]
  set _sl [string last "/" $_pfn]
  if {$_sl <= 0} { continue }
  set _in [string range $_pfn 0 [expr {$_sl - 1}]]
  set _s [get_property $_p slack_max]
  if {[string is double -strict $_s]} {
    if {![info exists _mvt_min($_in)] || $_s < $_mvt_min($_in)} {
      set _mvt_min($_in) $_s
    }
  }
}
set hvt_swapped 0
foreach inst [$block getInsts] {
  set mname [[$inst getMaster] getName]
  if {![string match "*_9TSVT" $mname]} { continue }
  if {[string match "CLK*" $mname] || [string match "CKGT*" $mname] || [string match "TIE*" $mname] || [string match "TAP*" $mname] || [string match "FILL*" $mname]} { continue }
  set hvt_name "[string range $mname 0 end-5]9THVT"
  set hvt_master [$db findMaster $hvt_name]
  if {$hvt_master eq "NULL"} { continue }
  regsub -all {\\} [$inst getName] "" clean_iname
  if {[info exists _mvt_min($clean_iname)] && $_mvt_min($clean_iname) >= 10.600 && $_mvt_min($clean_iname) < 1e8} {
    $inst swapMaster $hvt_master
    incr hvt_swapped
  }
}
array unset _mvt_min
puts "MULTIVT_HVT_SWAPPED count=$hvt_swapped"

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

set block [ord::get_db_block]
set fp [open /tmp/out/area.rpt w]
with_output_to_variable rpt_area {report_design_area}
puts $fp $rpt_area
set ninst_active [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  ActiveInstances: %d  FFs: %d  Nets: %d" 3000.0 2250.0 [expr {3000.0*2250.0/1e6}] $ninst_active $nff $nnets]
close $fp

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
    puts $fp_m [format "MACRO_INST %s %s %.3f %.3f %.3f %.3f %s %s %d %d"       $clean_name [$master getName] $x $y $w $h [$inst getOrient] [$inst getPlacementStatus] $vdd_ok $vss_ok]
  }
}
set vdd_net [$block findNet VDD]
set vss_net [$block findNet VSS]
set vdd_sw [expr {$vdd_net ne "NULL" ? [llength [$vdd_net getSWires]] : 0}]
set vss_sw [expr {$vss_net ne "NULL" ? [llength [$vss_net getSWires]] : 0}]
puts $fp_m [format "PDN_SPECIALNETS VDD_swires=%d VSS_swires=%d" $vdd_sw $vss_sw]
close $fp_m

catch {write_guides /tmp/out/mosaic_chimera_v25_fe.guide}
write_db /tmp/out/mosaic_chimera_v25_fe.odb
write_def /tmp/out/mosaic_chimera_v25_fe.def
write_verilog /tmp/out/mosaic_chimera_v25_fe_post_route.v

estimate_parasitics -global_routing -spef_file /tmp/out/mosaic_chimera_v25_fe.spef
set ninst [llength [$block getInsts]]
puts [format "ICS55_SUMMARY design=mosaic_chimera_v25_fe|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f" $ninst $nff $nnets [expr {3000.0*2250.0}]]
