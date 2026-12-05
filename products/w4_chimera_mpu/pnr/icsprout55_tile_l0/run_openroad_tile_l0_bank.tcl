# SPDX-License-Identifier: Apache-2.0
# Staged OpenROAD PnR Script for `mosaic_tile_l0_bank` (4 KiB = 4 x ics55_ecos_sram_64x128_m4)
# on ICsprout55 v2 (55nm 1P6M, 9T SVT tt_v1p2_25c).
#
# DO NOT RUN until @coordinator issues [pnr-go] (exclusive OpenROAD lock!).

set PDK_ROOT  [expr {[info exists ::env(ICS55_PDK_ROOT)] ? $::env(ICS55_PDK_ROOT) : "/Users/flare/mosaic-ref/pdk/icsprout55-pdk"}]
set SRAM_ROOT [expr {[info exists ::env(ICS55_SRAM_ROOT)] ? $::env(ICS55_SRAM_ROOT) : "/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4"}]
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set REPO_ROOT  [file normalize "$SCRIPT_DIR/../../../.."]
set SYNTH_NET  [expr {[info exists ::env(SYNTH_NETLIST)] ? $::env(SYNTH_NETLIST) : "$REPO_ROOT/build/icsprout55_tile_l0_synth/mosaic_tile_l0_bank_ics55_synth.v"}]
set OUT_DIR    [expr {[info exists ::env(PNR_OUT_DIR)] ? $::env(PNR_OUT_DIR) : "$REPO_ROOT/build/icsprout55_tile_l0_pnr"}]
file mkdir $OUT_DIR

set TECH_LEF    "$PDK_ROOT/prtech/techLEF/N551P6M_ecos.lef"
set STD_LEF     "$PDK_ROOT/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef"
set STD_LIB     "$PDK_ROOT/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib"
set SRAM_LEF    "$SRAM_ROOT/lef/ics55_ecos_sram_64x128_m4.lef"
set SRAM_LIB    "$SRAM_ROOT/lib/ics55_ecos_sram_64x128_m4_tt1p2v25cctyp.lib"
set SDC_FILE    "$SCRIPT_DIR/mosaic_tile_l0_bank.sdc"

puts "=== OpenROAD ICsprout55 v2 PnR: mosaic_tile_l0_bank (4x 64x128_m4) ==="
read_lef $TECH_LEF
read_lef $STD_LEF
read_lef $SRAM_LEF
read_liberty $STD_LIB
read_liberty $SRAM_LIB
read_verilog $SYNTH_NET
link_design mosaic_tile_l0_bank
read_sdc $SDC_FILE

# Floorplan: 4 x ics55_ecos_sram_64x128_m4 (each 567.630 x 34.535 um, pins on bottom edge,
# OBS on MET1-MET4, MET5/T4M2 open for PDN/over-macro routing; SC9T_site = 0.2 x 1.8 um).
# Die: 640 x 468 um (0.2995 mm^2), Core: 620 x 446.4 um (all coordinates exact SC9T_site multiples!)
#   - Slice 0 & 1 stacked at bottom (MX orientation -> signal pins face UP into stdcell core)
#   - Slice 2 & 3 stacked at top    (R0 orientation -> signal pins face DOWN into stdcell core)
#   - >= 19.4 um pin-access routing channel between stacked macros & generous central stdcell core (~64% util)
initialize_floorplan -die_area {0 0 640.0 468.0} -core_area {10.0 10.8 630.0 457.2} -site SC9T_site

make_tracks MET1 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET2 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET3 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET4 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET5 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks T4M2 -x_offset 0.1 -x_pitch 0.8 -y_offset 0.1 -y_pitch 0.8

# Deterministic SC9T_site-aligned placement of the 4 x 64x128_m4 macros
set sram_insts [lsort [get_cells -hierarchical -filter "ref_name == ics55_ecos_sram_64x128_m4"]]
if {[llength $sram_insts] != 4} {
    error "Expected 4 ics55_ecos_sram_64x128_m4 instances, found [llength $sram_insts]"
}
set placements {
    {36.0  18.0 MX}
    {36.0  72.0 MX}
    {36.0 360.0 R0}
    {36.0 414.0 R0}
}
for {set i 0} {$i < 4} {incr i} {
    set inst [lindex $sram_insts $i]
    set iname [get_full_name $inst]
    lassign [lindex $placements $i] px py porient
    puts "Placing SRAM #$i ($iname) at ($px, $py) orient=$porient"
    place_macro -macro_name $iname -location [list $px $py] -orientation $porient -exact
}
cut_rows -halo_width_x 5.4 -halo_width_y 5.4

# Tap cells
tapcell -tapcell_master TAPX1_9TSVT -distance 30

# Power distribution network (MET1 stdcell rails + MET4 macro rails + MET5/T4M2 stripes)
add_global_connection -net VDD -pin_pattern {^VDD$} -power
add_global_connection -net VSS -pin_pattern {^VSS$} -ground
add_global_connection -net VDD -pin_pattern {^VNW$} -power
add_global_connection -net VSS -pin_pattern {^VPW$} -ground
global_connect

set_voltage_domain -name CORE -power VDD -ground VSS
define_pdn_grid -name stdcell_grid -voltage_domains CORE
add_pdn_stripe -grid stdcell_grid -layer MET1 -width 0.30 -followpins
add_pdn_stripe -grid stdcell_grid -layer MET5 -width 1.60 -pitch 40.0 -offset 15.0
add_pdn_stripe -grid stdcell_grid -layer T4M2 -width 2.40 -pitch 50.0 -offset 20.0
add_pdn_connect -grid stdcell_grid -layers {MET1 MET5}
add_pdn_connect -grid stdcell_grid -layers {MET5 T4M2}

define_pdn_grid -macro -name sram_grid -voltage_domains CORE -halo {4.0 4.0}
add_pdn_connect -grid sram_grid -layers {MET4 MET5}
pdngen

# Pin placement on MET3 (H) / MET4 (V)
place_pins -hor_layers MET3 -ver_layers MET4

# Global + detailed placement
set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET4
global_placement -density 0.55 -pad_left 2 -pad_right 2
estimate_parasitics -placement
repair_design
detailed_placement
check_placement -verbose

# CTS
clock_tree_synthesis -root_buf CLKBUFX8_9TSVT -buf_list {CLKBUFX2_9TSVT CLKBUFX4_9TSVT CLKBUFX8_9TSVT CLKBUFX12_9TSVT} -sink_clustering_enable
set_propagated_clock [all_clocks]
estimate_parasitics -placement
repair_timing -setup -hold
detailed_placement

# Routing (MET1..T4M2)
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
global_route -congestion_iterations 40 -allow_congestion
detailed_route -output_drc "$OUT_DIR/drc.rpt" -bottom_routing_layer MET1 -top_routing_layer T4M2

# Fillers & final signoff reports
filler_placement {FILL32_9TSVT FILL16_9TSVT FILL8_9TSVT FILL4_9TSVT FILL2_9TSVT FILL1_9TSVT}
check_placement -verbose
estimate_parasitics -global_routing

report_checks -path_delay max -fields {slew cap input_pins nets fanout} -digits 4 > "$OUT_DIR/timing_setup.rpt"
report_checks -path_delay min -fields {slew cap input_pins nets fanout} -digits 4 > "$OUT_DIR/timing_hold.rpt"
report_tns   > "$OUT_DIR/tns_wns.rpt"
report_wns  >> "$OUT_DIR/tns_wns.rpt"
report_design_area > "$OUT_DIR/area.rpt"
report_power       > "$OUT_DIR/power.rpt"
report_clock_skew  > "$OUT_DIR/clock_skew.rpt"

write_def     "$OUT_DIR/mosaic_tile_l0_bank.def"
write_verilog "$OUT_DIR/mosaic_tile_l0_bank_post_route.v"
puts "=== OpenROAD PnR COMPLETE: $OUT_DIR ==="
