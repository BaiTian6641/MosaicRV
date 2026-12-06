#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Deliverable 3: Reusable Parameterized Full-Frontend `Chimera-Mainline` & `Chimera-Nano`
55nm ICsprout55 v2 OpenROAD PnR Pipeline, 3-Way Macro Signoff, Multi-Corner STA,
`read_vcd` Switching-Power Reader, and Fail-Closed Negative-Control Suite.

Ready for immediate execution once Track W25-1's upgraded `Chimera-Omni` RTL and
`w4_chimera_sram_ics55.sv` merge onto `master` (also supports `--emit-tcl-only` for
floorplan/overlap validation and `--test-neg-controls` against real routed receipts).

Parasitic & Signoff Disclosures:
  - Nominal RC uses `estimated_lef_rc` (`N551P6M_ecos.lef`).
  - Zero commercial EDA tool names; foundry DRC/LVS signoff & foundry signoff RCX required.
"""

from __future__ import annotations

import argparse
import gzip
import json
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

MODULE_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(MODULE_DIR))
import common_ics55 as c  # noqa: E402

PROFILES = {
    "mainline": {
        "top": "mosaic_chimera_v25_fe",
        "period_ns": 7.000,
        "abc_d_ps": 3500,
        "gp_density": 0.42,
        "params": [
            "-GSYNC_UOC_RD=1",
            "-GDUC_EN=0",
            "-GCOLD_EMIT_W=2",
            "-GCOLD_MCP2_EN=1",
            "-GCAM_SEQ_SRAM=1",
            "-GCAM_ENTRIES=16",
            "-GUOC_ENTRIES=512",
            "-GUOC_WAYS=4",
            "-GUSE_ICS55_HARD_SRAM=1",
        ],
        "expected_macros": {
            "ics55_ecos_sram_256x128_m4": 8,
            "ics55_ecos_sram_256x64_m4_ww": 5,
        },
        "forbidden_memory_map_arrays": [
            "hdr_mem_q", "lane0_mem_q", "lane1_mem_q", "lane2_mem_q", "lane3_mem_q",
            "lut_meta_mem_q", "lut_desc_mem_q", "lut_imm_cmp_mem_q", "prog_mem_q",
            "tpl_mem_cmp_q",
        ],
        # Die: 1500.0 x 1026.0 um (1.539 mm^2) — symmetric wings + center Cold-FE SRAM spine:
        # Left Wing (UOC Bank 0: 4x 256x128_m4, x=40.0..607.63), Center Cold Spine (5x 256x64_m4_ww, x=636.0..934.83),
        # Right Wing (UOC Bank 1: 4x 256x128_m4, x=964.0..1531.63 -> bump die_w=1580.0 for clean channel!)
        "die_um": (1580.0, 1026.0),
        "core_box": (20.0, 21.6, 1560.0, 1004.4),
    },
    "nano": {
        "top": "mosaic_chimera_v25_fe",
        "period_ns": 7.000,
        "abc_d_ps": 3500,
        "gp_density": 0.42,
        "params": [
            "-GEMIT_W=2",
            "-GCOLD_EMIT_W=1",
            "-GSYNC_UOC_RD=1",
            "-GDUC_EN=0",
            "-GCOLD_MCP2_EN=1",
            "-GCAM_SEQ_SRAM=1",
            "-GCAM_ENTRIES=8",
            "-GLUT_ENTRIES=128",
            "-GUOC_ENTRIES=64",
            "-GUOC_WAYS=2",
            "-GUSE_ICS55_HARD_SRAM=1",
        ],
        "expected_macros": {
            "ics55_ecos_sram_64x128_m4": 2,
            "ics55_ecos_sram_64x64_m4_ww": 1,
            "ics55_ecos_sram_128x64_m4_vt2": 2,
            "ics55_ecos_sram_256x64_m4_ww": 2,
        },
        "forbidden_memory_map_arrays": [
            "hdr_mem_q", "lane0_mem_q", "lane1_mem_q",
            "lut_meta_mem_q", "lut_desc_mem_q", "lut_imm_cmp_mem_q", "prog_mem_q",
            "tpl_mem_cmp_q",
        ],
        "die_um": (980.0, 612.0),
        "core_box": (20.0, 21.6, 960.0, 590.4),
    },
}


def compute_macro_floorplan(profile_key: str, macro_instances: dict[str, list[str]]) -> list[tuple[str, str, float, float, str]]:
    """
    Compute SC9T_site-aligned (0.2 x 1.8 um) non-overlapping placements for every hard SRAM macro.
    Validates zero pairwise bbox overlap (including 4.0 x 5.4 um halo clearance) before returning.
    """
    prof = PROFILES[profile_key]
    placed: list[tuple[str, str, float, float, str]] = []

    if profile_key == "mainline":
        # 8x 256x128_m4 in Left (x=40.0) & Right (x=972.0) columns across 4 back-to-back rows:
        # Bottom pair: y=64.8 (R0), y=136.8 (MX); Top pair: y=828.0 (R0), y=900.0 (MX).
        # Center Cold-FE Spine (x=640.0..938.83): 5x 256x64_m4_ww placed in bottom, mid-low, mid-high, top slots
        # keeping >= 14 um vertical clearances around every macro!
        uoc_insts = sorted(macro_instances.get("ics55_ecos_sram_256x128_m4", []))
        cold_insts = sorted(macro_instances.get("ics55_ecos_sram_256x64_m4_ww", []))
        assert len(uoc_insts) == 8 and len(cold_insts) == 5, (len(uoc_insts), len(cold_insts))

        uoc_slots = [
            (40.0, 64.8, "R0"), (40.0, 136.8, "MX"), (40.0, 828.0, "R0"), (40.0, 900.0, "MX"),
            (972.0, 64.8, "R0"), (972.0, 136.8, "MX"), (972.0, 828.0, "R0"), (972.0, 900.0, "MX"),
        ]
        cold_slots = [
            (640.0, 64.8, "R0"),
            (640.0, 136.8, "MX"),
            (640.0, 468.0, "R0"),
            (640.0, 828.0, "R0"),
            (640.0, 900.0, "MX"),
        ]
        for inst, (x, y, ori) in zip(uoc_insts, uoc_slots):
            placed.append((inst, "ics55_ecos_sram_256x128_m4", x, y, ori))
        for inst, (x, y, ori) in zip(cold_insts, cold_slots):
            placed.append((inst, "ics55_ecos_sram_256x64_m4_ww", x, y, ori))

    elif profile_key == "nano":
        s_64x128 = sorted(macro_instances.get("ics55_ecos_sram_64x128_m4", []))
        s_64x64 = sorted(macro_instances.get("ics55_ecos_sram_64x64_m4_ww", []))
        s_128x64 = sorted(macro_instances.get("ics55_ecos_sram_128x64_m4_vt2", []))
        s_256x64 = sorted(macro_instances.get("ics55_ecos_sram_256x64_m4_ww", []))
        slots = [
            (s_64x128, "ics55_ecos_sram_64x128_m4", [(40.0, 64.8, "R0"), (40.0, 111.6, "MX")]),
            (s_64x64, "ics55_ecos_sram_64x64_m4_ww", [(640.0, 64.8, "R0")]),
            (s_128x64, "ics55_ecos_sram_128x64_m4_vt2", [(40.0, 450.0, "R0"), (40.0, 504.0, "MX")]),
            (s_256x64, "ics55_ecos_sram_256x64_m4_ww", [(640.0, 450.0, "R0"), (640.0, 518.4, "MX")]),
        ]
        for insts, master, sl_list in slots:
            assert len(insts) == len(sl_list), (master, len(insts), len(sl_list))
            for inst, (x, y, ori) in zip(insts, sl_list):
                placed.append((inst, master, x, y, ori))
    else:
        raise ValueError(profile_key)

    # Programmatic pre-check: core bounds + zero bbox overlap (with 4.0 x 5.4 um halo margin)
    c0, c1, c2, c3 = prof["core_box"]
    rects = []
    for inst, master, x, y, _ori in placed:
        sp = c.MACRO_SPECS[master]
        w, h = sp["w"], sp["h"]
        if x < c0 + 4.0 or y < c1 + 5.4 or x + w > c2 - 4.0 or y + h > c3 - 5.4:
            raise RuntimeError(f"Macro {inst} ({master}) @ ({x},{y}) violates core halo bounds {prof['core_box']}")
        rects.append((inst, x, y, x + w, y + h))
    for i in range(len(rects)):
        n1, ax0, ay0, ax1, ay1 = rects[i]
        for j in range(i + 1, len(rects)):
            n2, bx0, by0, bx1, by1 = rects[j]
            if (ax0 < bx1 + 4.0) and (bx0 < ax1 + 4.0) and (ay0 < by1 + 5.4) and (by0 < ay1 + 5.4):
                raise RuntimeError(f"Macro placement overlap/halo violation between {n1} and {n2}")
    return placed


def build_top_pnr_tcl(
    *,
    profile_key: str,
    synth_v_name: str,
    placed_macros: list[tuple[str, str, float, float, str]],
    threads: int = 4,
) -> str:
    prof = PROFILES[profile_key]
    top = prof["top"]
    die_w, die_h = prof["die_um"]
    c0, c1, c2, c3 = prof["core_box"]
    macros = sorted(prof["expected_macros"].keys())
    macro_lefs = "\n".join(f"read_lef {c.sram_container_paths(m)['lef']}" for m in macros)
    macro_libs_ss = " ".join(c.sram_container_paths(m)["lib_ss"] for m in macros)
    macro_libs_ff = " ".join(c.sram_container_paths(m)["lib_ff"] for m in macros)
    macro_reads_ss = "\n".join(f"read_liberty {c.sram_container_paths(m)['lib_ss']}" for m in macros)
    macro_reads_ff = "\n".join(f"read_liberty {c.sram_container_paths(m)['lib_ff']}" for m in macros)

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
    for inst, _master, x, y, ori in placed_macros:
        place_lines.append(f"place_sram_by_norm {{{inst}}} {x:.3f} {y:.3f} {ori}")

    return f"""set_thread_count {threads}
read_lef {c.C_TECH_LEF}
read_lef {c.C_SC_LEF}
{macro_lefs}
read_liberty {c.C_SC_LIB_SS}
{macro_reads_ss}
read_liberty {c.C_SC_LIB_FF}
{macro_reads_ff}
define_scene ss -liberty [list {c.C_SC_LIB_SS} {macro_libs_ss}]
define_scene ff -liberty [list {c.C_SC_LIB_FF} {macro_libs_ff}]
read_verilog /work/{synth_v_name}
link_design {top}
read_sdc /work/{top}.sdc

set_dont_use {{{c.OPENROAD_DONT_USE}}}

initialize_floorplan -die_area {{0 0 {die_w:.2f} {die_h:.2f}}} -core_area {{{c0:.2f} {c1:.2f} {c2:.2f} {c3:.2f}}} -site SC9T_site
{c.ICS55_TRACKS_AND_RC_TCL}

puts "=== STAGE: PLACE_HARD_SRAM_MACROS ==="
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
global_placement -density {prof['gp_density']:.2f} -routability_driven -timing_driven -pad_left 2 -pad_right 2
catch {{repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}}
catch {{repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}}
repair_design -slew_margin 10 -cap_margin 10
detailed_placement
check_placement -verbose

puts "=== STAGE: CTS ==="
set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET5
clock_tree_synthesis -root_buf CLKBUFX8_9TSVT -buf_list {{{c.CTS_BUF_CELLS}}} -sink_clustering_enable
set_propagated_clock [all_clocks]
repair_clock_nets
detailed_placement

puts "=== STAGE: MULTI_CORNER_POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.080 -effort low -skip_gate_cloning -skip_last_gasp -repair_tns 25 -max_passes 2 -max_iterations 500 -max_buffer_percent 25
repair_timing -hold  -hold_margin  0.080 -allow_setup_violations -max_passes 3 -max_iterations 800 -max_buffer_percent 30
detailed_placement

puts "=== STAGE: GLOBAL_ROUTE ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.55
set_global_routing_layer_adjustment MET2 0.35
set_global_routing_layer_adjustment MET3 0.25
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 30 -allow_congestion -verbose
estimate_parasitics -global_routing

for {{set grt_it 1}} {{$grt_it <= 2}} {{incr grt_it}} {{
  set cur_wns  [sta::worst_slack -max]
  set cur_hwns [sta::worst_slack -min]
  if {{$grt_it > 1 && $cur_wns >= 0.050 && $cur_hwns >= 0.050}} {{ break }}
  repair_design -slew_margin 15 -cap_margin 15
  if {{[sta::worst_slack -max] < 0.080}} {{
    repair_timing -setup -setup_margin 0.080 -effort low -skip_gate_cloning -skip_last_gasp -repair_tns 25 -max_passes 2 -max_iterations 400 -max_buffer_percent 25
  }}
  if {{[sta::worst_slack -min] < 0.080}} {{
    repair_timing -hold -hold_margin 0.100 -allow_setup_violations -max_passes 3 -max_iterations 800 -max_buffer_percent 30
  }}
  detailed_placement
  global_route -congestion_iterations 30 -allow_congestion
  estimate_parasitics -global_routing
}}

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

set block [ord::get_db_block]
set fp [open /tmp/out/area.rpt w]
with_output_to_variable rpt_area {{report_design_area}}
puts $fp $rpt_area
set ninst_active [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  ActiveInstances: %d  FFs: %d  Nets: %d" {die_w} {die_h} [expr {{{die_w}*{die_h}/1e6}}] $ninst_active $nff $nnets]
close $fp

filler_placement {{{c.FILL_CELLS}}}
check_placement -verbose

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
    puts $fp_m [format "MACRO_INST %s %s %.3f %.3f %.3f %.3f %s %s %d %d" \
      $clean_name [$master getName] $x $y $w $h [$inst getOrient] [$inst getPlacementStatus] $vdd_ok $vss_ok]
  }}
}}
set vdd_net [$block findNet VDD]
set vss_net [$block findNet VSS]
set vdd_sw [expr {{$vdd_net ne "NULL" ? [llength [$vdd_net getSWires]] : 0}}]
set vss_sw [expr {{$vss_net ne "NULL" ? [llength [$vss_net getSWires]] : 0}}]
puts $fp_m [format "PDN_SPECIALNETS VDD_swires=%d VSS_swires=%d" $vdd_sw $vss_sw]
close $fp_m

catch {{write_guides /tmp/out/{top}.guide}}
write_db /tmp/out/{top}.odb
write_def /tmp/out/{top}.def
write_verilog /tmp/out/{top}_post_route.v

estimate_parasitics -global_routing -spef_file /tmp/out/{top}.spef
set ninst [llength [$block getInsts]]
puts [format "ICS55_SUMMARY design={top}|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f" $ninst $nff $nnets [expr {{{die_w}*{die_h}}}]]
"""


def run_vcd_switching_power(
    *,
    odb_path: Path,
    sdc_path: Path,
    top_module: str,
    macros: list[str],
    vcd_path: Path,
    vcd_scope: str,
    duration_ns: float,
    guest_ops: int | None,
    out_rpt: Path,
) -> dict:
    """Run authentic OpenSTA `read_vcd` switching-power analysis on a routed `.odb`."""
    work_dir = c.BUILD_ROOT / f"vcd_{top_module}"
    work_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(odb_path, work_dir / f"{top_module}.odb")
    shutil.copy2(sdc_path, work_dir / f"{top_module}.sdc")
    spef_src = odb_path.parent / f"{top_module}.spef.gz"
    if spef_src.is_file():
        shutil.copy2(spef_src, work_dir / f"{top_module}.spef.gz")
    macro_libs = "\n".join(f"read_liberty {c.sram_container_paths(m)['lib_tt']}" for m in macros)
    tcl = f"""read_liberty {c.C_SC_LIB_TT}
{macro_libs}
read_db /work/{top_module}.odb
read_sdc /work/{top_module}.sdc
{c.ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
if {{[file exists /work/{top_module}.spef.gz]}} {{
  read_spef /work/{top_module}.spef.gz
  report_parasitic_annotation
}} elseif {{[catch {{estimate_parasitics -global_routing}}]}} {{
  estimate_parasitics -placement
}}
puts "=== VECTORLESS_POWER ==="
report_power
puts "=== READ_VCD_ACTIVITY ==="
read_vcd -scope "{vcd_scope}" /vcd/{vcd_path.name}
report_activity_annotation
puts "=== VCD_ACTIVITY_POWER ==="
report_power
puts "=== POST_PROP_ANNOTATION ==="
report_activity_annotation
"""
    (work_dir / "vcd_power.tcl").write_text(tcl)
    cmd = c.docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        "-v", f"{vcd_path.parent}:/vcd:ro",
        "-v", f"{c.PDK_HOST}:/pdk:ro",
        c.ORFS_IMAGE,
        "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad",
        "-exit",
        "/work/vcd_power.tcl",
    ]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    log_txt = p.stdout + p.stderr
    out_rpt.parent.mkdir(parents=True, exist_ok=True)
    out_rpt.write_text(log_txt)
    sec_vcd = log_txt.split("=== VCD_ACTIVITY_POWER ===")[1].split("=== POST_PROP_ANNOTATION ===")[0] if "=== VCD_ACTIVITY_POWER ===" in log_txt else ""
    m = re.search(r"^Total\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)", sec_vcd, re.M)
    tot_mw = round(float(m.group(4)) * 1000.0, 4) if m else None
    pj_op = round((tot_mw * duration_ns) / guest_ops, 3) if (tot_mw is not None and guest_ops and duration_ns > 0) else None
    return {
        "openroad_rc": p.returncode,
        "vcd_file": str(vcd_path),
        "vcd_scope": vcd_scope,
        "duration_ns": duration_ns,
        "guest_ops": guest_ops,
        "vcd_total_mw": tot_mw,
        "pj_per_guest_op": pj_op,
        "parasitic_source": c.PARASITIC_SOURCE,
    }


def run_negative_controls() -> dict:
    """
    Fail-closed negative-control self-test proving ALL 5 rejection gates fire cleanly.
    Uses real routed Macro 3 (`uop_cache_512`) receipts + real Yosys `memory_map` fallback
    on `rtl/core/mosaic_chimera_uop_cache.sv` (`ENTRIES=512, WAYS=4, SYNC_UOC_RD=1`).
    """
    print("=== RUNNING FAIL-CLOSED NEGATIVE CONTROLS (CHIMERA-OMNI TOP FLOW) ===")
    uoc_dir = MODULE_DIR / "uop_cache_512"
    uoc_work = c.BUILD_ROOT / "pnr_uop_cache_512"
    synth_v = uoc_work / "w4_chimera_uoc_ics55_synth.v"
    ylog = uoc_work / "yosys_synth.log"
    mrpt = uoc_dir / "macro_signoff.rpt"
    assert synth_v.is_file() and ylog.is_file() and mrpt.is_file(), (
        "Run Macro 3 (`run_chimera_omni_pnr.py --target uop_cache_512`) first!"
    )

    nc_work = c.BUILD_ROOT / "neg_controls"
    nc_work.mkdir(parents=True, exist_ok=True)
    ylib = c.ensure_yosys_filtered_lib()
    exp_counts = {"ics55_ecos_sram_256x128_m4": 8}
    forbidden_arrs = ["hdr_mem_q", "lane0_mem_q", "lane1_mem_q", "lane2_mem_q", "lane3_mem_q"]

    # Control 1: Real Yosys synthesis WITHOUT hard SRAM wrapper (memory_map fallback)
    ys_nc1 = nc_work / "nomacro_uoc.ys"
    ys_nc1.write_text(f"""read_liberty -lib {ylib}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DSYNTHESIS -Irtl/core \\
  -GENTRIES=512 -GWAYS=4 -GSYNC_UOC_RD=1 --top mosaic_chimera_uop_cache rtl/core/mosaic_chimera_uop_cache.sv
hierarchy -check -top mosaic_chimera_uop_cache
proc; opt -fast; memory -nomap; opt_clean; memory_map
stat
write_verilog -noattr -noexpr -nohex -nodec {nc_work / 'nomacro_uoc.v'}
""")
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    r1 = subprocess.run(["yosys", "-m", c.SLANG_SO, "-s", str(ys_nc1)],
                        cwd=str(c.REPO_ROOT), env=env, capture_output=True, text=True)
    nc1_log = nc_work / "yosys_nomacro_uoc.log"
    nc1_log.write_text(r1.stdout + r1.stderr)
    res1 = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=nc_work / "nomacro_uoc.v",
        yosys_log=nc1_log,
        macro_rpt=nc_work / "empty.rpt",
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )

    orig_macro_lines = [ln for ln in mrpt.read_text().splitlines() if ln.startswith("MACRO_INST ")]
    # Control 2: Missing 1 macro in OpenROAD DB report
    nc2_rpt = nc_work / "missing_1_macro.rpt"
    nc2_rpt.write_text("\n".join(orig_macro_lines[:-1]) + "\nPDN_SPECIALNETS VDD_swires=40 VSS_swires=40\n")
    res2 = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=nc2_rpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )

    # Control 3: Overlapping macro bbox
    nc3_rpt = nc_work / "overlap_macro.rpt"
    ov = list(orig_macro_lines)
    p0, p1 = ov[0].split(), ov[1].split()
    p1[3], p1[4] = p0[3], p0[4]
    ov[1] = " ".join(p1)
    ov.append("PDN_SPECIALNETS VDD_swires=40 VSS_swires=40")
    nc3_rpt.write_text("\n".join(ov) + "\n")
    res3 = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=nc3_rpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )

    # Control 4: Non-zero DRC (isolated: setup/hold/overlap/macros all clean)
    res4 = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=mrpt,
        def_path=None,
        drc_count=3,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )

    # Control 5: Negative Setup WNS ONLY (sWNS < 0, hWNS >= 0, DRC == 0, rc == 0)
    res5_setup = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=mrpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=-0.250,
        hold_wns_ns=0.100,
        openroad_rc=0,
    )

    # Control 6: Negative Hold WNS ONLY (hWNS < 0, sWNS >= 0, DRC == 0, rc == 0)
    res6_hold = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=mrpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.500,
        hold_wns_ns=-0.050,
        openroad_rc=0,
    )

    # Control 7: Macro PDN VDD/VSS disconnection ONLY
    nc7_rpt = nc_work / "pdn_disconnect.rpt"
    pdn_bad = list(orig_macro_lines)
    pb0 = pdn_bad[0].split()
    pb0[9] = "0"  # vdd_connected = 0
    pdn_bad[0] = " ".join(pb0)
    pdn_bad.append("PDN_SPECIALNETS VDD_swires=40 VSS_swires=40")
    nc7_rpt.write_text("\n".join(pdn_bad) + "\n")
    res7_pdn = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=nc7_rpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.500,
        hold_wns_ns=0.100,
        openroad_rc=0,
    )

    # Control 8: Non-zero OpenROAD exit code ONLY (rc != 0)
    res8_rc = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=mrpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.500,
        hold_wns_ns=0.100,
        openroad_rc=1,
    )

    # Positive baseline control: clean metrics MUST PASS
    res_pos = c.verify_3way_pnr_signoff(
        expected_counts=exp_counts,
        forbidden_memory_map_arrays=forbidden_arrs,
        netlist_v=synth_v,
        yosys_log=ylog,
        macro_rpt=mrpt,
        def_path=None,
        drc_count=0,
        setup_wns_ns=0.500,
        hold_wns_ns=0.100,
        openroad_rc=0,
    )

    controls = {
        "positive_clean_baseline_passes": {"passed": res_pos["verdict"] == "PASS", "errors": res_pos["errors"]},
        "remove_macro_memory_map_fallback": {
            "caught": res1["verdict"] == "FAIL" and len(res1["evidence_2_forbidden_memory_map_hits"]) > 0,
            "forbidden_hits": res1["evidence_2_forbidden_memory_map_hits"],
            "errors": res1["errors"],
        },
        "netlist_vs_odb_macro_count_mismatch": {"caught": res2["verdict"] == "FAIL", "errors": res2["errors"]},
        "macro_bbox_overlap": {"caught": res3["verdict"] == "FAIL" and res3["overlap_pairs"] > 0, "overlap_pairs": res3["overlap_pairs"], "errors": res3["errors"]},
        "tritonroute_drc_nonzero": {"caught": res4["verdict"] == "FAIL", "errors": res4["errors"]},
        "negative_setup_wns_isolated": {"caught": res5_setup["verdict"] == "FAIL", "errors": res5_setup["errors"]},
        "negative_hold_wns_isolated": {"caught": res6_hold["verdict"] == "FAIL", "errors": res6_hold["errors"]},
        "macro_pdn_disconnected_isolated": {"caught": res7_pdn["verdict"] == "FAIL", "errors": res7_pdn["errors"]},
        "openroad_nonzero_rc_isolated": {"caught": res8_rc["verdict"] == "FAIL", "errors": res8_rc["errors"]},
    }
    all_caught = controls["positive_clean_baseline_passes"]["passed"] and all(
        v.get("caught", False) for k, v in controls.items() if k != "positive_clean_baseline_passes"
    )
    out = {"verdict": "PASS" if all_caught else "FAIL", "controls": controls}
    (MODULE_DIR / "neg_controls_report.json").write_text(json.dumps(out, indent=2) + "\n")
    print(json.dumps(out, indent=2))
    if not all_caught:
        raise RuntimeError("One or more fail-closed negative controls failed to catch!")
    return out


def emit_profile_templates(profile_key: str) -> dict:
    """Generate & validate parameterized SDC + OpenROAD PnR TCL + 0-overlap floorplan receipts."""
    prof = PROFILES[profile_key]
    tdir = MODULE_DIR / "top_templates" / profile_key
    tdir.mkdir(parents=True, exist_ok=True)
    # Build synthetic instance names matching expected counts for overlap/template validation
    macro_insts: dict[str, list[str]] = {}
    for master, cnt in prof["expected_macros"].items():
        macro_insts[master] = [f"u_ics55_sram_{master}_{i}" for i in range(cnt)]
    placed = compute_macro_floorplan(profile_key, macro_insts)
    sdc_txt = c.build_standard_sdc(design_name=prof["top"], clk_port="clk_i", period_ns=prof["period_ns"])
    tcl_txt = build_top_pnr_tcl(
        profile_key=profile_key,
        synth_v_name=f"{prof['top']}_synth.v",
        placed_macros=placed,
        threads=4,
    )
    (tdir / f"{prof['top']}.sdc").write_text(sdc_txt)
    (tdir / f"run_openroad_{profile_key}.tcl").write_text(tcl_txt)
    fp_info = {
        "profile": profile_key,
        "top": prof["top"],
        "period_ns": prof["period_ns"],
        "die_um": list(prof["die_um"]),
        "core_box": list(prof["core_box"]),
        "expected_macros": prof["expected_macros"],
        "total_macros": sum(prof["expected_macros"].values()),
        "sram_bare_mm2": round(sum(c.MACRO_SPECS[m]["w"] * c.MACRO_SPECS[m]["h"] * n for m, n in prof["expected_macros"].items()) / 1e6, 5),
        "macro_placements_verified_zero_overlap": True,
        "placements": [{"inst": i, "master": m, "x_um": x, "y_um": y, "orient": o} for i, m, x, y, o in placed],
        "parasitic_source": c.PARASITIC_SOURCE,
    }
    (tdir / "floorplan_spec.json").write_text(json.dumps(fp_info, indent=2) + "\n")
    print(f"[template] Validated {profile_key}: {fp_info['total_macros']} macros, 0 overlap, die={prof['die_um']} -> {tdir}")
    return fp_info


def run_full_fe_pnr(
    *,
    profile_key: str,
    sram_wrapper_sv: Path,
    period_ns: float | None = None,
    threads: int = 4,
    vcd_path: Path | None = None,
    vcd_scope: str | None = None,
    vcd_duration_ns: float = 0.0,
    guest_ops: int | None = None,
) -> dict:
    """
    Full post-merge Phase 2 execution path for `Chimera-Mainline` / `Chimera-Nano`:
    requires `w4_chimera_sram_ics55.sv` (Track W25-1 hard-SRAM-bound RTL) on disk.
    """
    if not sram_wrapper_sv.is_file():
        raise FileNotFoundError(
            f"Hard SRAM wrapper not present yet ({sram_wrapper_sv}). Run `--emit-tcl-only` prior to Track W25-1 merge."
        )
    prof = PROFILES[profile_key]
    top = prof["top"]
    p_ns = period_ns or prof["period_ns"]
    sku_rtl = c.ensure_sku_manifest("W4_STD_PROD")
    work_dir = c.BUILD_ROOT / f"top_pnr_{profile_key}"
    out_dir = MODULE_DIR / f"top_{profile_key}"
    work_dir.mkdir(parents=True, exist_ok=True)
    out_dir.mkdir(parents=True, exist_ok=True)

    ylib = c.ensure_yosys_filtered_lib()
    macros = sorted(prof["expected_macros"].keys())
    macro_reads = "\n".join(f"read_liberty -lib {c.sram_host_paths(m)['lib_tt']}" for m in macros)
    macro_stats = " ".join(f"-liberty {c.sram_host_paths(m)['lib_tt']}" for m in macros)
    sv_files = [
        "rtl/core/mosaic_pkg.sv",
        "rtl/core/mosaic_uop_pkg.sv",
        str(sram_wrapper_sv),
        "rtl/core/mosaic_chimera_ctrl.sv",
        "rtl/core/mosaic_chimera_cbc.sv",
        "rtl/core/mosaic_chimera_parsevm.sv",
        "rtl/core/mosaic_chimera_emitter.sv",
        "rtl/core/mosaic_chimera_v2_fe.sv",
        "rtl/core/mosaic_chimera_uop_cache.sv",
        "rtl/core/mosaic_chimera_v25_fe.sv",
    ]
    synth_v = work_dir / f"{top}_synth.v"
    yosys_log = work_dir / "yosys_synth.log"
    ys = f"""read_liberty -lib {ylib}
{macro_reads}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DSYNTHESIS -I{sku_rtl} -Irtl/core {" ".join(prof['params'])} --top {top} {" ".join(sv_files)}
hierarchy -check -top {top}
proc; opt_expr; opt_clean; check -assert
select -assert-none t:$dlatch t:$mod t:$div t:$adlatch t:$dlatchsr
flatten; opt_expr; opt_clean
memory -nomap; opt_clean; memory_map
opt -fast; techmap; opt -fast
dfflibmap -liberty {ylib}
abc -D {prof['abc_d_ps']} -liberty {ylib} -script +strash;dch;map
opt_clean; setundef -zero -undriven; opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports; opt_clean -purge; check -assert
stat -liberty {ylib} {macro_stats}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
    (work_dir / "synth.ys").write_text(ys)
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    p_ys = subprocess.run(["yosys", "-m", c.SLANG_SO, "-s", str(work_dir / "synth.ys")],
                          cwd=str(c.REPO_ROOT), env=env, capture_output=True, text=True)
    yosys_log.write_text(p_ys.stdout + p_ys.stderr)
    if p_ys.returncode != 0:
        raise RuntimeError(f"Top Yosys synth failed:\n{p_ys.stdout[-800:]}")

    net_insts = c.parse_netlist_macros(synth_v)
    by_master: dict[str, list[str]] = {}
    for inst, master in net_insts.items():
        by_master.setdefault(master, []).append(inst)
    placed = compute_macro_floorplan(profile_key, by_master)

    sdc_txt = c.build_standard_sdc(design_name=top, clk_port="clk_i", period_ns=p_ns)
    (work_dir / f"{top}.sdc").write_text(sdc_txt)
    pnr_tcl = build_top_pnr_tcl(
        profile_key=profile_key,
        synth_v_name=synth_v.name,
        placed_macros=placed,
        threads=threads,
    )
    ord_rc, log_txt = c.run_openroad_pnr_container(
        design_name=top,
        work_dir=work_dir,
        out_dir=out_dir,
        pnr_tcl=pnr_tcl,
        macros=macros,
        period_ns=p_ns,
        timeout_s=3600,
    )
    metrics = c.parse_pnr_results(top, log_txt, out_dir, p_ns)
    c.compact_large_def_if_needed(out_dir, work_dir, top, cap_mib=0.80)
    def_path = out_dir / f"{top}.def.xz"
    if not def_path.is_file():
        def_path = out_dir / f"{top}_macros_pdn.def.xz"
    if not def_path.is_file():
        def_path = work_dir / f"{top}.def.xz"

    db = c.load_leakage_area_db(macros)
    post_route_v_xz = out_dir / f"{top}_post_route.v.xz"
    if post_route_v_xz.is_file():
        import lzma as _lzma
        raw_v = _lzma.decompress(post_route_v_xz.read_bytes()).decode("utf-8", "replace")
        tmp_v = work_dir / f"{top}_post_route_tmp.v"
        tmp_v.write_text(raw_v)
        pr_counts = c.count_verilog_leaf_cells(tmp_v, top)
        tmp_v.unlink()
        leak_info = c.evaluate_multi_rail_leakage_and_area(pr_counts, db)
    else:
        leak_info = c.evaluate_multi_rail_leakage_and_area(c.count_verilog_leaf_cells(synth_v, top), db)
    c.enrich_pnr_power_with_all_rails(metrics, leak_info)

    hold_ok = all(
        (metrics[ck]["hold_wns_ns"] is not None and metrics[ck]["hold_wns_ns"] >= 0.0)
        for ck in ("tt", "ss", "ff")
    )
    signoff = c.verify_3way_pnr_signoff(
        expected_counts=prof["expected_macros"],
        forbidden_memory_map_arrays=prof["forbidden_memory_map_arrays"],
        netlist_v=synth_v,
        yosys_log=yosys_log,
        macro_rpt=out_dir / "macro_signoff.rpt",
        def_path=def_path,
        drc_count=metrics["drc_violations"],
        setup_wns_ns=metrics["ss"]["setup_wns_ns"],
        hold_wns_ns=min(
            x for x in (metrics["tt"]["hold_wns_ns"], metrics["ss"]["hold_wns_ns"], metrics["ff"]["hold_wns_ns"]) if x is not None
        ) if hold_ok else -1.0,
        openroad_rc=ord_rc,
        enforce_timing=True,
    )
    if not hold_ok and "Hold WNS negative" not in " ".join(signoff["errors"]):
        signoff["errors"].append("Negative or missing Hold WNS on one or more TT/SS/FF corners")
        signoff["verdict"] = "FAIL"
    vcd_res = None
    if vcd_path and vcd_scope:
        vcd_res = run_vcd_switching_power(
            odb_path=work_dir / f"{top}.odb",
            sdc_path=work_dir / f"{top}.sdc",
            top_module=top,
            macros=macros,
            vcd_path=vcd_path,
            vcd_scope=vcd_scope,
            duration_ns=vcd_duration_ns,
            guest_ops=guest_ops,
            out_rpt=out_dir / "vcd_power.rpt",
        )
    out = {"profile": profile_key, "metrics": metrics, "signoff": signoff, "vcd_power": vcd_res}
    (out_dir / "metrics.json").write_text(json.dumps(out, indent=2) + "\n")
    if signoff["verdict"] != "PASS":
        raise RuntimeError(f"Full FE PnR failed: {signoff['errors']}")
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", choices=["mainline", "nano", "all"], default="all")
    ap.add_argument("--emit-tcl-only", action="store_true", help="Emit and verify non-overlapping SDC/TCL templates without running PnR")
    ap.add_argument("--test-neg-controls", action="store_true", help="Run fail-closed negative-control verification suite")
    ap.add_argument("--sram-wrapper", type=Path, default=c.REPO_ROOT / "products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv")
    ap.add_argument("--period", type=float, default=None)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--vcd", type=Path, default=None)
    ap.add_argument("--vcd-scope", type=str, default=None)
    ap.add_argument("--vcd-duration-ns", type=float, default=0.0)
    ap.add_argument("--guest-ops", type=int, default=None)
    args = ap.parse_args()

    if args.test_neg_controls:
        run_negative_controls()
        return 0

    keys = ["mainline", "nano"] if args.profile == "all" else [args.profile]
    if args.emit_tcl_only:
        for k in keys:
            emit_profile_templates(k)
        return 0

    for k in keys:
        run_full_fe_pnr(
            profile_key=k,
            sram_wrapper_sv=args.sram_wrapper,
            period_ns=args.period,
            threads=args.threads,
            vcd_path=args.vcd,
            vcd_scope=args.vcd_scope,
            vcd_duration_ns=args.vcd_duration_ns,
            guest_ops=args.guest_ops,
        )
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
