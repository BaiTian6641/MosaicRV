# Auto-generated Part 2 OpenROAD Iso-Comparison Recipe (nangate45)
set_thread_count 4

read_lef /OpenROAD-flow-scripts/flow/platforms/nangate45/lef/NangateOpenCellLibrary.tech.lef
read_lef /OpenROAD-flow-scripts/flow/platforms/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef
read_liberty /OpenROAD-flow-scripts/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib
read_verilog /work/w4_std_prod_top_nangate45.v
link_design w4_chimera_mpu_top

set ::env(CLK_PERIOD_NS) 3.000
set ::env(IO_DELAY_NS)   0.300
set ::env(SETUP_UNC_NS)  0.080
set ::env(HOLD_UNC_NS)   0.030
set ::env(CLK_SLEW_NS)   0.050
set ::env(DRIVE_CELL)    "BUF_X4"
set ::env(DRIVE_PIN)     "Z"
set ::env(OUT_LOAD)      15.000
set ::env(MAX_SLEW)      0.250
read_sdc /work/w4_std_prod_top.sdc
set_dont_use {TAPCELL_X1 FILLCELL_* AOI211_X1 OAI211_X1 DLH_* DLL_* SDFF* TBUF_* TINV_* CLKGATE* OR4_* NOR4_* AND4_* NAND4_*}

initialize_floorplan -die_area {0 0 1800.0 1800.0} \
  -core_area {20.0 20.0 1780.0 1780.0} \
  -site FreePDK45_38x28_10R_NP_162NW_34O
source /OpenROAD-flow-scripts/flow/platforms/nangate45/make_tracks.tcl
puts "INFO: Macro halo configured = 5.0 um"
place_pins -hor_layers {metal5} -ver_layers {metal6} -corner_avoidance 12.0
source /work/pdn_nangate45.tcl
source /OpenROAD-flow-scripts/flow/platforms/nangate45/setRC.tcl
global_placement -density 0.45 -timing_driven -routability_driven -pad_left 2 -pad_right 2
detailed_placement
check_placement -verbose
set_global_routing_layer_adjustment metal2-metal3 0.5
set_global_routing_layer_adjustment metal4-metal10 0.25
set_routing_layers -signal metal2-metal10 -clock metal4-metal10
global_route -congestion_iterations 60 -congestion_report_file /tmp/out/congestion.rpt
estimate_parasitics -global_routing

set ::env(ACTIVITY_FILE) ""
set ::env(ACTIVITY_SCOPE) ""
set ::env(POWER_RPT_OUT) "/tmp/out/power_vcd.rpt"
source /work/vcd_power_flow.tcl

set wns_s [sta::worst_slack -max]
set tns_s [sta::total_negative_slack -max]
set wns_h [sta::worst_slack -min]
puts [format "W4_TOP_PNR_SUMMARY %s|%s|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f" w4_chimera_mpu_top nangate45 $wns_s $tns_s $wns_h]
write_def /tmp/out/w4_chimera_mpu_top_fp_grt.def
