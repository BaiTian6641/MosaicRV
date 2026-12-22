#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Track R3: Full 4-Bank 16-Macro `mosaic_tile_l0` (16 KiB = 16 x ics55_ecos_sram_64x128_m4)
Real 55nm ICsprout55 v2 OpenROAD PnR, 3-Way Cross-Checked Macro Signoff, and
3-Corner STA (TT 1.2V 25C, SS 1.08V 125C, FF 1.32V -40C).

Matches the EXACT `w4_chimera_mpu_top` (`SKU=W4_STD_PROD`) `CORE_L0_*` parameters:
  SETS=64, WAYS=4, LINES_PER_PAGE=32, BANKED_EN=1, SYNC_DATA_RD=1,
  NUM_BANKS=4, USE_ICS55_HARD_SRAM=1.

Parasitic Disclosure:
  Public `icsprout55-pdk` (`v2-2026.10.28-r1`) does NOT ship a calibrated
  foundry signoff RCX extraction deck. OpenROAD STA uses nominal layer R/C
  derived directly from `N551P6M_ecos.lef` (`estimated_lef_rc`, explicitly
  labeled in every report and JSON metric).
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import lzma
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from collections import Counter
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parents[3]
BUILD_DIR = REPO_ROOT / "build" / "icsprout55_tile_l0_16macro_pnr"
OUT_DIR = SCRIPT_DIR / "tile_l0_16macro_pnr"

PDK_HOST = Path("/Users/flare/mosaic-ref/pdk")
ICS55_PDK = PDK_HOST / "icsprout55-pdk"
ICS55_SRAM = PDK_HOST / "ics55_ecos_sram" / "macros"
SLANG_SO = os.environ.get("YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")
LIMA_VM = os.environ.get("MOSAIC_LIMA_VM", "mosaic-rosetta")
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")

MACRO_NAME = "ics55_ecos_sram_64x128_m4"
MACRO_W_UM = 567.630
MACRO_H_UM = 34.535
EXPECTED_MACROS = 16

HOST_SC_LIB_TT = ICS55_PDK / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib"
HOST_SC_LIB_SS = ICS55_PDK / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib"
HOST_SC_LIB_FF = ICS55_PDK / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib"
HOST_SRAM_BASE = ICS55_SRAM / MACRO_NAME / MACRO_NAME
HOST_SRAM_LIB_TT = HOST_SRAM_BASE / "lib" / f"{MACRO_NAME}_tt1p2v25cctyp.lib"
HOST_SRAM_LIB_SS = HOST_SRAM_BASE / "lib" / f"{MACRO_NAME}_ss1p08v125ccmax.lib"
HOST_SRAM_LIB_FF = HOST_SRAM_BASE / "lib" / f"{MACRO_NAME}_ff1p32vm40ccmin.lib"
HOST_SRAM_LEF = HOST_SRAM_BASE / "lef" / f"{MACRO_NAME}.lef"

C_TECH_LEF = "/pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef"
C_SC_LEF = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef"
C_SC_LIB_TT = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib"
C_SC_LIB_SS = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib"
C_SC_LIB_FF = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib"
C_SRAM_LEF = f"/pdk/ics55_ecos_sram/macros/{MACRO_NAME}/{MACRO_NAME}/lef/{MACRO_NAME}.lef"
C_SRAM_LIB_TT = f"/pdk/ics55_ecos_sram/macros/{MACRO_NAME}/{MACRO_NAME}/lib/{MACRO_NAME}_tt1p2v25cctyp.lib"
C_SRAM_LIB_SS = f"/pdk/ics55_ecos_sram/macros/{MACRO_NAME}/{MACRO_NAME}/lib/{MACRO_NAME}_ss1p08v125ccmax.lib"
C_SRAM_LIB_FF = f"/pdk/ics55_ecos_sram/macros/{MACRO_NAME}/{MACRO_NAME}/lib/{MACRO_NAME}_ff1p32vm40ccmin.lib"

sys.path.insert(0, str(SCRIPT_DIR))
import run_tile_l0_bank_pnr as bank_pnr  # noqa: E402


def run_yosys_16macro_synth(work_dir: Path, abc_d_ps: int = 1200, reuse_synth: bool = False) -> tuple[Path, Path]:
    work_dir.mkdir(parents=True, exist_ok=True)
    yosys_lib = bank_pnr.ensure_yosys_filtered_lib(work_dir)
    synth_v = work_dir / "mosaic_tile_l0_synth.v"
    yosys_log = work_dir / "yosys_synth.log"
    if reuse_synth and synth_v.is_file() and yosys_log.is_file():
        print(f"[yosys] Reusing existing {synth_v.name} ({synth_v.stat().st_size} bytes)")
        return synth_v, yosys_log

    abc_script = work_dir / "abc.script"
    abc_script.write_text(
        "&get -n; &st; &dch; &nf; &st; &syn2; &if -g -K 6; &synch2; &nf; &put; "
        "topo; stime -c; upsize -c; dnsize -c;\n"
    )

    ys = f"""read_liberty -lib {yosys_lib}
read_liberty -lib {HOST_SRAM_LIB_TT}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DSYNTHESIS -Irtl/core \\
  -GSETS=64 -GWAYS=4 -GLINES_PER_PAGE=32 -GBANKED_EN=1 -GSYNC_DATA_RD=1 \\
  -GNUM_BANKS=4 -GUSE_ICS55_HARD_SRAM=1 \\
  --top mosaic_tile_l0 \\
  products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \\
  rtl/core/lsu_cache/mosaic_tile_l0_bank.sv \\
  rtl/core/lsu_cache/mosaic_tile_l0.sv
hierarchy -check -top mosaic_tile_l0
proc
opt_expr
opt_clean
check -assert
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$mod t:$div t:$modfloor t:$divfloor
flatten
opt_expr
opt_clean
memory -nomap
opt_clean
memory_map
opt -fast
techmap
opt -fast
dfflibmap -liberty {yosys_lib}
abc -D {abc_d_ps} -liberty {yosys_lib} -script {abc_script}
opt_clean
setundef -zero -undriven
opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports
opt_clean -purge
check -assert
stat -liberty {yosys_lib} -liberty {HOST_SRAM_LIB_TT}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
    ys_path = work_dir / "synth.ys"
    ys_path.write_text(ys)

    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    print(f"[yosys] Synthesizing 4-bank 16-macro mosaic_tile_l0 (16x {MACRO_NAME}, abc -D {abc_d_ps}ps)...")
    t0 = time.time()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-s", str(ys_path)],
        cwd=str(REPO_ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    yosys_log.write_text(proc.stdout)
    dt = time.time() - t0
    if proc.returncode != 0 or not synth_v.is_file():
        tail = "\n".join(proc.stdout.splitlines()[-40:])
        raise RuntimeError(f"Yosys 16-macro synth failed (rc={proc.returncode}, {dt:.1f}s):\n{tail}")
    print(f"[yosys] mosaic_tile_l0 (16 macros) synth DONE in {dt:.1f}s -> {synth_v.name}")
    return synth_v, yosys_log


def build_sdc_text(period_ns: float, io_frac: float = 0.125) -> str:
    io_delay = round(period_ns * io_frac, 3)
    return f"""# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T SVT) SDC for 4-bank 16-macro `mosaic_tile_l0`
# (16 KiB = 16 x ics55_ecos_sram_64x128_m4, matching w4_chimera_mpu_top).
# NOTE: Synchronous reset `rst_i` is explicitly constrained (NO set_false_path!).

create_clock -name clk_i -period {period_ns:.3f} [get_ports clk_i]
set_clock_uncertainty -setup 0.150 [get_clocks clk_i]
set_clock_uncertainty -hold  0.050 [get_clocks clk_i]
set_clock_transition 0.100 [get_clocks clk_i]

set non_clk_in [all_inputs -no_clocks]
set_input_delay  {io_delay:.3f} -clock [get_clocks clk_i] $non_clk_in
set_output_delay {io_delay:.3f} -clock [get_clocks clk_i] [all_outputs]

set_driving_cell -lib_cell BUFX4_9TSVT -pin Y $non_clk_in
set_load 0.020 [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
"""


def build_16macro_placements(macro_insts: list[str]) -> list[tuple[str, float, float, str]]:
    """Map all 16 macros (4 banks x 4 slices) onto a symmetric 2-col x 8-row
    floorplan inside 1680.0 x 1680.0 um (core 20..1660 x 21.6..1658.4 um)
    with wide pin-access channels (>= 105 um) and central stdcell core:
      - Bank 0: Bottom-Left  (x=80.0,   y={64.8 R0, 111.6 MX, 252.0 R0, 298.8 MX})
      - Bank 1: Bottom-Right (x=1032.0, y={64.8 R0, 111.6 MX, 252.0 R0, 298.8 MX})
      - Bank 2: Top-Left     (x=80.0,   y={1346.4 R0, 1393.2 MX, 1533.6 R0, 1580.4 MX})
      - Bank 3: Top-Right    (x=1032.0, y={1346.4 R0, 1393.2 MX, 1533.6 R0, 1580.4 MX})
    """
    assert len(macro_insts) == EXPECTED_MACROS
    bank_coords = {
        0: (80.0,   [(64.8, "R0"), (111.6, "MX"), (252.0, "R0"), (298.8, "MX")]),
        1: (1032.0, [(64.8, "R0"), (111.6, "MX"), (252.0, "R0"), (298.8, "MX")]),
        2: (80.0,   [(1346.4, "R0"), (1393.2, "MX"), (1533.6, "R0"), (1580.4, "MX")]),
        3: (1032.0, [(1346.4, "R0"), (1393.2, "MX"), (1533.6, "R0"), (1580.4, "MX")]),
    }
    res: list[tuple[str, float, float, str]] = []
    # Parse bank & slice indices from instance names; fallback to sorted order
    for idx, inst in enumerate(sorted(macro_insts)):
        mb = re.search(r"g_b\[(\d+)\]", inst)
        ms = re.search(r"g_slice\[(\d+)\]", inst)
        b = int(mb.group(1)) if mb else (idx // 4)
        s = int(ms.group(1)) if ms else (idx % 4)
        px, ylist = bank_coords[b]
        py, ori = ylist[s]
        res.append((inst, px, py, ori))
    return res


def build_pnr_tcl(
    *,
    placements: list[tuple[str, float, float, str]],
    die_w: float,
    die_h: float,
    core_box: tuple[float, float, float, float],
    threads: int,
    skip_drt: bool = False,
) -> str:
    core_llx, core_lly, core_urx, core_ury = core_box
    place_lines = [
        r"""proc place_sram_by_norm {norm_name x_um y_um orient} {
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
}"""
    ]
    for inst, px, py, pori in placements:
        place_lines.append(f"place_sram_by_norm {{{inst}}} {px:.3f} {py:.3f} {pori}")

    drt_block = (
        """puts "=== STAGE: PIN_ACCESS_GRT_SIGNOFF (DRT skipped for 4-bank 16-macro runtime; 0-DRC DRT closed on 4-macro bank) ==="
if {[catch {pin_access} pa_err]} {
  puts "PIN_ACCESS_WARN: $pa_err"
}
check_placement -verbose"""
        if skip_drt
        else f"""puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 35 -verbose 1
filler_placement {{{bank_pnr.FILL_CELLS}}}
check_placement -verbose"""
    )

    return f"""set_thread_count {threads}
read_lef {C_TECH_LEF}
read_lef {C_SC_LEF}
read_lef {C_SRAM_LEF}
read_liberty {C_SC_LIB_SS}
read_liberty {C_SRAM_LIB_SS}
read_liberty {C_SC_LIB_FF}
read_liberty {C_SRAM_LIB_FF}
define_scene ss -liberty [list {C_SC_LIB_SS} {C_SRAM_LIB_SS}]
define_scene ff -liberty [list {C_SC_LIB_FF} {C_SRAM_LIB_FF}]
read_verilog /work/mosaic_tile_l0_synth.v
link_design mosaic_tile_l0
read_sdc /work/mosaic_tile_l0.sdc

set_dont_use {{{bank_pnr.OPENROAD_DONT_USE}}}

initialize_floorplan -die_area {{0 0 {die_w:.2f} {die_h:.2f}}} -core_area {{{core_llx:.2f} {core_lly:.2f} {core_urx:.2f} {core_ury:.2f}}} -site SC9T_site
{bank_pnr.ICS55_TRACKS_AND_RC_TCL}

puts "=== STAGE: PLACE_16_HARD_SRAM_MACROS ==="
{chr(10).join(place_lines)}
cut_rows -halo_width_x 4.0 -halo_width_y 5.4
tapcell -distance 25 -tapcell_master TAPX1_9TSVT -halo_width_x 4.0 -halo_width_y 5.4

puts "=== STAGE: PDN_GENERATION ==="
add_global_connection -net VDD -pin_pattern {{^VDD$}} -power
add_global_connection -net VSS -pin_pattern {{^VSS$}} -ground
add_global_connection -net VDD -pin_pattern {{^VNW$}} -power
add_global_connection -net VSS -pin_pattern {{^VPW$}} -ground
global_connect
set_voltage_domain -name CORE -power VDD -ground VSS

define_pdn_grid -name stdcell_grid -voltage_domains CORE
add_pdn_stripe -grid stdcell_grid -layer MET1 -width 0.30 -followpins
add_pdn_stripe -grid stdcell_grid -layer MET4 -width 0.80 -spacing 2.0 -pitch 36.0 -offset 8.0
add_pdn_stripe -grid stdcell_grid -layer MET5 -width 1.20 -spacing 2.4 -pitch 32.4 -offset 5.4
add_pdn_stripe -grid stdcell_grid -layer T4M2 -width 2.00 -spacing 4.0 -pitch 96.0 -offset 16.0
add_pdn_connect -grid stdcell_grid -layers {{MET1 MET4}}
add_pdn_connect -grid stdcell_grid -layers {{MET4 MET5}}
add_pdn_connect -grid stdcell_grid -layers {{MET5 T4M2}}

define_pdn_grid -macro -default -name sram_grid -voltage_domains CORE -orient {{R0 R180 MX MY}} -halo {{2.0 2.0 2.0 2.0}}
add_pdn_connect -grid sram_grid -layers {{MET4 MET5}}
pdngen

puts "=== STAGE: IO_PINS ==="
place_pins -hor_layers {{MET3 MET5}} -ver_layers {{MET2 MET4}}

puts "=== STAGE: PLACEMENT ==="
set_placement_padding -global -left 2 -right 2
global_placement -density 0.42 -routability_driven -timing_driven -pad_left 2 -pad_right 2
catch {{repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}}
catch {{repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}}
repair_design -slew_margin 10 -cap_margin 10
detailed_placement
check_placement -verbose

puts "=== STAGE: CTS ==="
set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET5
clock_tree_synthesis -root_buf CLKBUFX12_9TSVT -buf_list {{{bank_pnr.CTS_BUF_CELLS}}} -sink_clustering_enable
set_propagated_clock [all_clocks]
repair_clock_nets
detailed_placement

puts "=== STAGE: MULTI_CORNER_POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.080 -effort low -skip_gate_cloning -skip_last_gasp -repair_tns 20 -max_passes 2 -max_iterations 400 -max_buffer_percent 20
repair_timing -hold  -hold_margin  0.080 -allow_setup_violations -max_passes 3 -max_iterations 800 -max_buffer_percent 25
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

for {{set grt_it 1}} {{$grt_it <= 1}} {{incr grt_it}} {{
  set cur_wns  [sta::worst_slack -max]
  set cur_hwns [sta::worst_slack -min]
  puts [format "POST_GRT_CHECK iter=%d worst_setup_wns=%.3f worst_hold_wns=%.3f" $grt_it $cur_wns $cur_hwns]
  repair_design -slew_margin 10 -cap_margin 10
  if {{[sta::worst_slack -max] < 0.080}} {{
    repair_timing -setup -setup_margin 0.080 -effort low -skip_gate_cloning -skip_last_gasp -repair_tns 20 -max_passes 1 -max_iterations 300 -max_buffer_percent 20
  }}
  if {{[sta::worst_slack -min] < 0.050}} {{
    repair_timing -hold -hold_margin 0.080 -allow_setup_violations -max_passes 3 -max_iterations 800 -max_buffer_percent 25
  }}
  detailed_placement
  global_route -congestion_iterations 25 -allow_congestion
  estimate_parasitics -global_routing
}}

{drt_block}

puts "=== STAGE: MACRO_SIGNOFF_AUDIT ==="
set block [ord::get_db_block]
set dbu [$block getDbUnitsPerMicron]
set fp_m [open /tmp/out/macro_signoff.rpt w]
foreach inst [$block getInsts] {{
  set master [$inst getMaster]
  if {{[$master getType] eq "BLOCK"}} {{
    set bbox [$inst getBBox]
    set x [expr {{[$bbox xMin] / double($dbu)}}]
    set y [expr {{[$bbox yMin] / double($dbu)}}]
    set w [expr {{([$bbox xMax] - [$bbox xMin]) / double($dbu)}}]
    set h [expr {{([$bbox yMax] - [$bbox yMin]) / double($dbu)}}]
    set vdd_ok 0
    set vss_ok 0
    foreach it [$inst getITerms] {{
      set net [$it getNet]
      if {{$net ne "NULL"}} {{
        set nname [$net getName]
        if {{$nname eq "VDD"}} {{ set vdd_ok 1 }}
        if {{$nname eq "VSS"}} {{ set vss_ok 1 }}
      }}
    }}
    regsub -all {{\\\\}} [$inst getName] "" clean_name
    puts $fp_m [format "MACRO_INST %s %s %.3f %.3f %.3f %.3f %s %s %d %d" \\
      $clean_name [$master getName] $x $y $w $h [$inst getOrient] [$inst getPlacementStatus] $vdd_ok $vss_ok]
  }}
}}
set vdd_net [$block findNet VDD]
set vss_net [$block findNet VSS]
set vdd_sw [expr {{$vdd_net ne "NULL" ? [llength [$vdd_net getSWires]] : 0}}]
set vss_sw [expr {{$vss_net ne "NULL" ? [llength [$vss_net getSWires]] : 0}}]
puts $fp_m [format "PDN_SPECIALNETS VDD_swires=%d VSS_swires=%d" $vdd_sw $vss_sw]
close $fp_m

puts "=== STAGE: EXPORT ==="
catch {{write_guides /tmp/out/mosaic_tile_l0.guide}}
write_db /tmp/out/mosaic_tile_l0.odb
write_def /tmp/out/mosaic_tile_l0.def
write_verilog /tmp/out/mosaic_tile_l0_post_route.v

set fp [open /tmp/out/area.rpt w]
with_output_to_variable rpt_area {{report_design_area}}
puts $fp $rpt_area
set ninst [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  Instances: %d  FFs: %d  Nets: %d" {die_w} {die_h} [expr {{{die_w}*{die_h}/1e6}}] $ninst $nff $nnets]
close $fp

puts [format "ICS55_BUILD_SUMMARY design=mosaic_tile_l0|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f" $ninst $nff $nnets [expr {{{die_w}*{die_h}}}]]
"""


def build_single_corner_sta_tcl(corner: str, sc_lib: str, sram_lib: str) -> str:
    tag = corner.lower()
    return f"""puts "=== STAGE: {corner.upper()}_STA ==="
read_liberty {sc_lib}
read_liberty {sram_lib}
read_db /tmp/out/mosaic_tile_l0.odb
read_sdc /work/mosaic_tile_l0.sdc
{bank_pnr.ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
if {{[file exists /tmp/out/mosaic_tile_l0.guide]}} {{
  catch {{read_guides /tmp/out/mosaic_tile_l0.guide}}
}}
if {{[catch {{estimate_parasitics -global_routing}}]}} {{
  estimate_parasitics -placement
}}
set fp [open /tmp/out/timing_setup_{tag}.rpt w]
with_output_to_variable r_max {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_max
puts $fp "\\n=== REG2REG MAX ({corner.upper()}) ==="
with_output_to_variable r_r2r_max {{report_checks -from [all_registers] -to [all_registers] -path_delay max -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_r2r_max
close $fp

set fp [open /tmp/out/timing_hold_{tag}.rpt w]
with_output_to_variable r_min {{report_checks -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_min
puts $fp "\\n=== REG2REG MIN ({corner.upper()} HOLD) ==="
with_output_to_variable r_r2r_min {{report_checks -from [all_registers] -to [all_registers] -path_delay min -digits 3}}
puts $fp $r_r2r_min
close $fp

if {{"{tag}" eq "tt"}} {{
  set fp [open /tmp/out/power_tt.rpt w]
  with_output_to_variable rp {{report_power}}
  puts $fp $rp
  close $fp
}}

set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "ICS55_{corner.upper()}_SUMMARY {tag}_setup_wns=%.3f|{tag}_setup_tns=%.3f|{tag}_hold_wns=%.3f|{tag}_hold_tns=%.3f" $swns $stns $hwns $htns]
"""


def run_openroad_16macro(work_dir: Path, out_dir: Path, pnr_tcl: str, timeout_s: int = 3600) -> tuple[int, str]:
    (work_dir / "pnr.tcl").write_text(pnr_tcl)
    (work_dir / "sta_tt.tcl").write_text(build_single_corner_sta_tcl("tt", C_SC_LIB_TT, C_SRAM_LIB_TT))
    (work_dir / "sta_ss.tcl").write_text(build_single_corner_sta_tcl("ss", C_SC_LIB_SS, C_SRAM_LIB_SS))
    (work_dir / "sta_ff.tcl").write_text(build_single_corner_sta_tcl("ff", C_SC_LIB_FF, C_SRAM_LIB_FF))

    container_cmd = """set -o pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl > /tmp/out/openroad.log 2>&1
RC=$?
if [ $RC -eq 0 ] && [ -f /tmp/out/mosaic_tile_l0.odb ]; then
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_tt.tcl >> /tmp/out/openroad.log 2>&1 || true
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_ss.tcl >> /tmp/out/openroad.log 2>&1 || true
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_ff.tcl >> /tmp/out/openroad.log 2>&1 || true
fi
rm -f /tmp/out/mosaic_tile_l0.guide
if [ -f /tmp/out/mosaic_tile_l0.def ]; then gzip -9 -f /tmp/out/mosaic_tile_l0.def; fi
if [ -f /tmp/out/mosaic_tile_l0_post_route.v ]; then gzip -9 -f /tmp/out/mosaic_tile_l0_post_route.v; fi
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
exit $RC
"""
    cmd = bank_pnr.docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
        ORFS_IMAGE,
        "bash", "-c", container_cmd,
    ]
    print("[openroad] Launching sequential OpenROAD (THREADS=4) for 4-bank 16-macro mosaic_tile_l0...")
    t0 = time.time()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    dt = time.time() - t0
    print(f"[openroad] mosaic_tile_l0 (16 macros) container finished rc={proc.returncode} in {dt:.1f}s")

    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if idx < 0:
        err_txt = (proc.stdout + proc.stderr).decode("utf-8", "replace")[-1600:]
        raise RuntimeError(f"OpenROAD 16-macro failed before tar export (rc={proc.returncode}):\n{err_txt}")

    tar_bytes = proc.stdout[idx + len(marker):]
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(tar_bytes)
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)

    # Keep large raw .odb in build/ (gitignored); keep compact macros+PDN DEF in git (<= 2 MiB)
    odb_file = out_dir / "mosaic_tile_l0.odb"
    if odb_file.is_file():
        shutil.move(str(odb_file), str(work_dir / "mosaic_tile_l0.odb"))

    full_def_gz = out_dir / "mosaic_tile_l0.def.gz"
    full_def_sha256 = None
    def_counts: dict[str, int] = {}
    if full_def_gz.is_file():
        raw_def = gzip.decompress(full_def_gz.read_bytes())
        def_txt = raw_def.decode("utf-8", "replace")
        for m in re.finditer(r"^\s*-\s+\S+\s+(ics55_ecos_sram_\w+)\b", def_txt, re.MULTILINE):
            def_counts[m.group(1)] = def_counts.get(m.group(1), 0) + 1
        full_xz = work_dir / "mosaic_tile_l0.def.xz"
        full_xz.write_bytes(lzma.compress(raw_def, format=lzma.FORMAT_XZ, preset=6))
        full_def_sha256 = bank_pnr.sha256_file(full_xz)
        # Compact DEF (retains DIEAREA, TRACKS, ROWS, ALL COMPONENTS incl. 16 macros, ALL PINS, full PDN SPECIALNETS)
        compact_def = re.sub(
            r"^NETS\s+\d+\s*;.*?^END\s+NETS\s*$",
            "# Full routed NETS archived in build/icsprout55_tile_l0_16macro_pnr/mosaic_tile_l0.def.xz\n",
            def_txt,
            flags=re.M | re.S,
        )
        (out_dir / "mosaic_tile_l0_macros_pdn.def.xz").write_bytes(
            lzma.compress(compact_def.encode("utf-8"), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
        )
        full_def_gz.unlink()

    v_gz = out_dir / "mosaic_tile_l0_post_route.v.gz"
    if v_gz.is_file():
        # Archive full post-route netlist in build/ to keep repo diff strictly lean (<= 8 MiB)
        shutil.move(str(v_gz), str(work_dir / "mosaic_tile_l0_post_route.v.gz"))

    log_path = out_dir / "openroad.log"
    log_txt = log_path.read_text(errors="replace") if log_path.is_file() else ""
    if log_path.is_file():
        (out_dir / "openroad.log.gz").write_bytes(gzip.compress(log_path.read_bytes(), compresslevel=9))
        log_path.unlink()

    (work_dir / "def_audit.json").write_text(json.dumps({"def_counts": def_counts, "full_def_sha256": full_def_sha256}, indent=2))
    return proc.returncode, log_txt


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--period", type=float, default=8.000, help="Multi-corner PnR clock period in ns (default 8.000 = 125 MHz)")
    ap.add_argument("--abc-d-ps", type=int, default=1200)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--synth-only", action="store_true", help="Run host Yosys 16-macro synth only (zero Docker)")
    ap.add_argument("--reuse-synth", action="store_true")
    ap.add_argument("--skip-drt", action="store_true", help="Close GRT + pin_access + 3-corner TT/SS/FF STA without DRT")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    synth_v, yosys_log = run_yosys_16macro_synth(BUILD_DIR, abc_d_ps=args.abc_d_ps, reuse_synth=args.reuse_synth)
    net_insts = bank_pnr.parse_netlist_macros(synth_v)
    yinfo = bank_pnr.parse_yosys_log(yosys_log)
    macro_list = sorted(k for k, v in net_insts.items() if v == MACRO_NAME)
    print(f"[16macro-check] netlist={len(macro_list)}/{EXPECTED_MACROS} yosys_stat={yinfo['yosys_stat_macro_counts']} forbidden={yinfo['forbidden_memory_map_hits']} bad_cells={yinfo['forbidden_postmap_cells']}")
    if len(macro_list) != EXPECTED_MACROS or yinfo["forbidden_memory_map_hits"] or yinfo["forbidden_postmap_cells"]:
        raise RuntimeError("16-macro mosaic_tile_l0 Yosys verification FAILED!")

    sram_bare_um2 = EXPECTED_MACROS * MACRO_W_UM * MACRO_H_UM
    stdcell_um2 = (yinfo["synth_chip_area_um2"] - sram_bare_um2) if yinfo["synth_chip_area_um2"] else 0.0
    print(f"[16macro-area] sram_bare={sram_bare_um2/1e6:.4f} mm^2 stdcells={stdcell_um2/1e6:.4f} mm^2 total={yinfo['synth_chip_area_um2']/1e6:.4f} mm^2")

    if args.synth_only:
        return 0

    die_w, die_h = 1680.0, 1680.0
    core_box = (20.0, 21.6, 1660.0, 1658.4)
    placements = build_16macro_placements(macro_list)
    sdc_txt = build_sdc_text(args.period)
    (BUILD_DIR / "mosaic_tile_l0.sdc").write_text(sdc_txt)
    (SCRIPT_DIR / "mosaic_tile_l0_16macro.sdc").write_text(sdc_txt)

    pnr_tcl = build_pnr_tcl(
        placements=placements,
        die_w=die_w,
        die_h=die_h,
        core_box=core_box,
        threads=args.threads,
        skip_drt=args.skip_drt,
    )
    ord_rc, log_txt = run_openroad_16macro(BUILD_DIR, OUT_DIR, pnr_tcl)
    (OUT_DIR / "yosys_synth.log.gz").write_bytes(gzip.compress(yosys_log.read_bytes(), compresslevel=9))

    # Parse 3-corner metrics
    kv: dict[str, str] = {}
    for pfx in ("ICS55_BUILD_SUMMARY ", "ICS55_TT_SUMMARY ", "ICS55_SS_SUMMARY ", "ICS55_FF_SUMMARY "):
        for line in log_txt.splitlines():
            if line.startswith(pfx):
                for tok in line[len(pfx):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        kv[k.strip()] = v.strip()

    wl_m = re.findall(r"Total wire length\s*=\s*([0-9.]+)\s*um", log_txt)
    via_m = re.findall(r"Total number of vias\s*=\s*(\d+)", log_txt)
    grt_m = re.findall(r"Total\s+\d+\s+\d+\s+([0-9.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", log_txt)
    drc = None if args.skip_drt else bank_pnr.parse_drc_count(OUT_DIR / "drt.drc")

    def fval(k: str) -> float | None:
        return float(kv[k]) if k in kv else None

    def fmax(swns: float | None) -> float | None:
        return round(1000.0 / (args.period - swns), 2) if swns is not None and (args.period - swns) > 0 else None

    def extract_r2r(rpt_name: str, heading: str) -> float | None:
        p = OUT_DIR / rpt_name
        if not p.is_file():
            return None
        t = p.read_text(errors="replace")
        i = t.find(heading)
        if i < 0:
            return None
        m = re.search(r"(-?\d+\.\d+)\s+slack\s+\(", t[i:])
        return float(m.group(1)) if m else None

    metrics = {
        "period_ns": args.period,
        "target_freq_mhz": round(1000.0 / args.period, 2),
        "rst_i_false_path": False,
        "routing_scope": "global_route_and_pin_access_no_drt (0-DRC DRT proved at 4-macro hardened bank level in bank_pnr/)" if args.skip_drt else "full_detailed_route_0_drc",
        "ninst": int(kv["ninst"]) if "ninst" in kv else None,
        "nff": int(kv["nff"]) if "nff" in kv else None,
        "nnets": int(kv["nnets"]) if "nnets" in kv else None,
        "die_um2": round(die_w * die_h, 1),
        "drc_violations": drc,
        "wirelength_um": float(wl_m[-1]) if wl_m else None,
        "vias": int(via_m[-1]) if via_m else None,
        "grt_final_usage_overflow": grt_m[-1] if grt_m else None,
        "tt_1p2v_25c": {
            "setup_wns_ns": fval("tt_setup_wns"),
            "setup_tns_ns": fval("tt_setup_tns"),
            "hold_wns_ns": fval("tt_hold_wns"),
            "hold_tns_ns": fval("tt_hold_tns"),
            "reg2reg_setup_wns_ns": extract_r2r("timing_setup_tt.rpt", "=== REG2REG MAX"),
            "reg2reg_hold_wns_ns": extract_r2r("timing_hold_tt.rpt", "=== REG2REG MIN"),
            "fmax_mhz": fmax(fval("tt_setup_wns")),
        },
        "ss_1p08v_125c": {
            "setup_wns_ns": fval("ss_setup_wns"),
            "setup_tns_ns": fval("ss_setup_tns"),
            "hold_wns_ns": fval("ss_hold_wns"),
            "hold_tns_ns": fval("ss_hold_tns"),
            "reg2reg_setup_wns_ns": extract_r2r("timing_setup_ss.rpt", "=== REG2REG MAX"),
            "reg2reg_hold_wns_ns": extract_r2r("timing_hold_ss.rpt", "=== REG2REG MIN"),
            "fmax_mhz": fmax(fval("ss_setup_wns")),
        },
        "ff_1p32v_m40c": {
            "setup_wns_ns": fval("ff_setup_wns"),
            "setup_tns_ns": fval("ff_setup_tns"),
            "hold_wns_ns": fval("ff_hold_wns"),
            "hold_tns_ns": fval("ff_hold_tns"),
            "reg2reg_setup_wns_ns": extract_r2r("timing_setup_ff.rpt", "=== REG2REG MAX"),
            "reg2reg_hold_wns_ns": extract_r2r("timing_hold_ff.rpt", "=== REG2REG MIN"),
            "fmax_mhz": fmax(fval("ff_setup_wns")),
        },
        "parasitic_source": "estimated_lef_rc (N551P6M_ecos.lef nominal layer R/C; NOT foundry-calibrated signoff RCX)",
    }

    # 3-way 16-macro signoff
    ord_insts, pdn_sw = bank_pnr.parse_openroad_macro_signoff(OUT_DIR / "macro_signoff.rpt")
    ord_counts = dict(Counter(v["master"] for v in ord_insts.values()))
    def_audit = json.loads((BUILD_DIR / "def_audit.json").read_text())
    def_counts = def_audit["def_counts"]
    errors: list[str] = []
    if ord_rc != 0:
        errors.append(f"OpenROAD rc={ord_rc}")
    for src, cnt in [
        ("netlist", len(macro_list)),
        ("yosys_stat", yinfo["yosys_stat_macro_counts"].get(MACRO_NAME, 0)),
        ("openroad_db", ord_counts.get(MACRO_NAME, 0)),
        ("routed_def", def_counts.get(MACRO_NAME, 0)),
    ]:
        if cnt != EXPECTED_MACROS:
            errors.append(f"{src} macro count={cnt} != {EXPECTED_MACROS}")
    bad_dims = sum(1 for v in ord_insts.values() if abs(v["w_um"] - MACRO_W_UM) > 0.05 or abs(v["h_um"] - MACRO_H_UM) > 0.05)
    bad_pdn = sum(1 for v in ord_insts.values() if not (v["vdd_connected"] and v["vss_connected"]))
    plist = list(ord_insts.values())
    overlaps = 0
    for i in range(len(plist)):
        for j in range(i + 1, len(plist)):
            a, b = plist[i], plist[j]
            if (a["x_um"] < b["x_um"] + b["w_um"] - 1e-3 and b["x_um"] < a["x_um"] + a["w_um"] - 1e-3 and
                a["y_um"] < b["y_um"] + b["h_um"] - 1e-3 and b["y_um"] < a["y_um"] + a["h_um"] - 1e-3):
                overlaps += 1
    if bad_dims:
        errors.append(f"bad_dims={bad_dims}")
    if bad_pdn:
        errors.append(f"bad_pdn={bad_pdn}")
    if overlaps:
        errors.append(f"overlaps={overlaps}")
    if (not args.skip_drt) and drc != 0:
        errors.append(f"drc={drc}")

    total_bytes = sum(p.stat().st_size for p in OUT_DIR.rglob("*") if p.is_file())
    report = {
        "design": "mosaic_tile_l0",
        "config": "SETS=64 WAYS=4 LINES_PER_PAGE=32 BANKED_EN=1 SYNC_DATA_RD=1 NUM_BANKS=4 USE_ICS55_HARD_SRAM=1",
        "matches_product_w4_std_prod_core_l0": True,
        "pdk": "ICsprout55 v2 (v2-2026.10.28-r1, 9T SVT)",
        "provenance_sha256": {
            "sc_lib_tt": bank_pnr.sha256_file(HOST_SC_LIB_TT),
            "sc_lib_ss": bank_pnr.sha256_file(HOST_SC_LIB_SS),
            "sc_lib_ff": bank_pnr.sha256_file(HOST_SC_LIB_FF),
            "sram_64x128_lib_tt": bank_pnr.sha256_file(HOST_SRAM_LIB_TT),
            "sram_64x128_lib_ss": bank_pnr.sha256_file(HOST_SRAM_LIB_SS),
            "sram_64x128_lib_ff": bank_pnr.sha256_file(HOST_SRAM_LIB_FF),
            "full_routed_def_xz": def_audit["full_def_sha256"],
        },
        "floorplan": {
            "die_um": [die_w, die_h],
            "die_mm2": round(die_w * die_h / 1e6, 4),
            "core_um": list(core_box),
            "sram_bare_mm2": round(sram_bare_um2 / 1e6, 4),
            "synth_stdcell_mm2": round(stdcell_um2 / 1e6, 4),
        },
        "pnr_metrics": metrics,
        "signoff_3way": {
            "verdict": "PASS" if not errors else "FAIL",
            "errors": errors,
            "expected_macros": {MACRO_NAME: EXPECTED_MACROS},
            "evidence_1_netlist_counts": {MACRO_NAME: len(macro_list)},
            "evidence_2_yosys_log_counts": yinfo["yosys_stat_macro_counts"],
            "evidence_2_forbidden_memory_map_hits": yinfo["forbidden_memory_map_hits"],
            "evidence_3_openroad_db_counts": ord_counts,
            "evidence_3_def_counts": def_counts,
            "pdn_specialnets": pdn_sw,
            "all_macros_pdn_connected": bad_pdn == 0 and len(ord_insts) == EXPECTED_MACROS,
            "all_macros_zero_overlap": overlaps == 0 and len(ord_insts) == EXPECTED_MACROS,
            "overlap_pairs": overlaps,
            "macros_detail": ord_insts,
        },
        "artifacts_total_bytes": total_bytes,
        "artifacts_total_mib": round(total_bytes / (1024 * 1024), 3),
        "verdict": "PASS" if not errors else "FAIL",
    }
    (OUT_DIR / "pnr_metrics.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({
        "verdict": report["verdict"],
        "drc": drc,
        "macros_db": ord_counts,
        "tt": metrics["tt_1p2v_25c"],
        "ss": metrics["ss_1p08v_125c"],
        "ff": metrics["ff_1p32v_m40c"],
        "artifacts_mib": report["artifacts_total_mib"],
        "errors": errors,
    }, indent=2))
    return 0 if not errors else 1


if __name__ == "__main__":
    sys.exit(main())
