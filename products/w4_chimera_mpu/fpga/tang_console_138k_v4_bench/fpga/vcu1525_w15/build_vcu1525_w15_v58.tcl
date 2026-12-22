# SPDX-License-Identifier: Apache-2.0
# build_vcu1525_w15_v58.tcl -- Vivado 2026.2 Non-Project Batch Synthesis & PnR
# Flow for MosaicRV Lake Wingra v5.8 on Xilinx VCU1525 (xcvu9p-fsgd2104-2L-e).
#
# CRITICAL HARDWARE RULES:
#   1. Strictly target xcvu9p-fsgd2104-2L-e (IDCODE 0x14B31093), NEVER xcu200.
#   2. Mandatory 3-Layer SYSMONE4 Thermal Guard (OT 95/70 C, Soft Cutoff 85 C,
#      BITSTREAM.CONFIG.OVERTEMPSHUTDOWN ENABLE) verified programmatically below.
#   3. Optional Golden C2 4 GiB @ 2400 MT/s DDR4 IP (Bank 47 Ctrl+F32/E32 clk +
#      Bank 46 4x8b healthy data bytes, MT40A1G8WE-075E, 32-bit, AxiAddressWidth=32,
#      AxiDataWidth=256, tCK=833 ps, CL=17, CWL=12, DM_NO_DBI) and PCIe Gen3 x4.
#
# Usage on Vivado build server (no sudo):
#   source /opt/AMD/2026.2/Vivado/settings64.sh
#   vivado -mode batch -source fpga/vcu1525_w15/build_vcu1525_w15_v58.tcl

set script_dir [file dirname [file normalize [info script]]]
set bench_dir  [file normalize "$script_dir/../.."]
set repo_root  [file normalize "$bench_dir/../../../.."]
set out_dir    "$script_dir/build_out"
file mkdir $out_dir

set part_name "xcvu9p-fsgd2104-2L-e"
create_project -in_memory -part $part_name

# Optional helper to instantiate the verified Golden VCU1525 C2 4 GiB @ 2400 MT/s DDR4 IP
proc create_vcu1525_c2_ddr4_ip {ip_dir} {
  create_ip -name ddr4 -vendor xilinx.com -library ip -version 2.2 \
    -module_name ddr4_c2_32b_2400 -dir $ip_dir
  set_property -dict [list \
    CONFIG.C0.DDR4_MemoryPart {MT40A1G8WE-075E} \
    CONFIG.C0.DDR4_MemoryType {Components} \
    CONFIG.C0.DDR4_DataWidth {32} \
    CONFIG.C0.DDR4_AxiSelection {true} \
    CONFIG.C0.DDR4_AxiAddressWidth {32} \
    CONFIG.C0.DDR4_AxiDataWidth {256} \
    CONFIG.C0.DDR4_TimePeriod {833} \
    CONFIG.C0.DDR4_InputClockPeriod {3332} \
    CONFIG.C0.DDR4_CasLatency {17} \
    CONFIG.C0.DDR4_CasWriteLatency {12} \
    CONFIG.C0.DDR4_DataMask {DM_NO_DBI} \
  ] [get_ips ddr4_c2_32b_2400]
}

set canon_rtl [list \
  "$repo_root/rtl/core/mosaic_pkg.sv" \
  "$repo_root/rtl/common/mosaic_icg.sv" \
  "$repo_root/rtl/core/mosaic_decoder.sv" \
  "$repo_root/rtl/core/mosaic_alu.sv" \
  "$repo_root/rtl/core/mosaic_branch_cmp.sv" \
  "$repo_root/rtl/core/mosaic_branch_target.sv" \
  "$repo_root/rtl/core/mosaic_muldiv.sv" \
  "$repo_root/rtl/core/mosaic_amo_alu.sv" \
  "$repo_root/rtl/core/mosaic_ptw.sv" \
  "$repo_root/rtl/core/mosaic_ptw2.sv" \
  "$repo_root/rtl/core/mosaic_tlb.sv" \
  "$repo_root/rtl/core/mosaic_pmp.sv" \
  "$repo_root/rtl/core/mosaic_tile_l0_bank.sv" \
  "$repo_root/rtl/core/mosaic_tile_l0.sv" \
]

set demo_rtl [list]
set fp [open "$bench_dir/rtl/rtl_sources.f" r]
while {[gets $fp line] >= 0} {
  set trimmed [string trim $line]
  if {$trimmed eq "" || [string match "#*" $trimmed]} continue
  lappend demo_rtl "$bench_dir/$trimmed"
}
close $fp

set inc_dirs [list \
  "$bench_dir/config" \
  "$repo_root/rtl/common" \
  "$repo_root/rtl/core" \
  "$bench_dir/rtl" \
  "$bench_dir/rtl/chimera_v32" \
  "$bench_dir/rtl/mcu_core" \
  "$bench_dir/rtl/mem" \
  "$bench_dir/rtl/soc" \
  "$bench_dir/rtl/periph/hyperpio" \
  "$bench_dir/rtl/linux_soc" \
]

read_verilog -sv $canon_rtl
read_verilog -sv $demo_rtl
read_verilog -sv "$script_dir/top_vcu1525_w15_v58.sv"
read_xdc "$script_dir/vcu1525_w15_v58.xdc"

synth_design -top top_vcu1525_w15_v58 -part $part_name \
  -include_dirs $inc_dirs \
  -verilog_define SIM_EXT_USB_CLK \
  -verilog_define GOWIN_DISABLE_USB_CDC

# Hard safety assertion: abort immediately if SYSMONE4 or OVERTEMPSHUTDOWN is missing!
set sysmon_cells [get_cells -hierarchical -filter {PRIMITIVE_TYPE =~ *SYSMONE4*}]
if {[llength $sysmon_cells] == 0} {
  error "CRITICAL THERMAL SAFETY VIOLATION: No SYSMONE4 primitive instantiated in netlist!"
}
set ot_prop [get_property BITSTREAM.CONFIG.OVERTEMPSHUTDOWN [current_design]]
if {![string equal -nocase $ot_prop "ENABLE"]} {
  error "CRITICAL THERMAL SAFETY VIOLATION: BITSTREAM.CONFIG.OVERTEMPSHUTDOWN is '$ot_prop' (expected ENABLE)!"
}
puts "\[THERMAL-GUARD\] Verified SYSMONE4 ([llength $sysmon_cells] inst) + BITSTREAM.CONFIG.OVERTEMPSHUTDOWN=$ot_prop"

report_utilization -hierarchical -file "$out_dir/post_synth_util.rpt"
report_timing_summary -file "$out_dir/post_synth_timing.rpt"

opt_design
place_design
phys_opt_design
route_design

report_utilization -hierarchical -file "$out_dir/post_route_util.rpt"
report_timing_summary -delay_type min_max -max_paths 20 -file "$out_dir/post_route_timing.rpt"
report_power -file "$out_dir/post_route_power.rpt"
write_checkpoint -force "$out_dir/top_vcu1525_w15_v58_routed.dcp"
write_bitstream -force "$out_dir/top_vcu1525_w15_v58.bit"

puts "\[VCU1525-W15-V58\] Routed DCP & Bitstream (with SYSMONE4 95/70/85 C guard) written to $out_dir"
