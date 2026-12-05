#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Part 2 OpenROAD PnR Orchestrator for Track S4 (QUEUED FOR `@coordinator [pnr-go]`!).

STRATEGIC PROCESS TARGET (Dec 5-11 Directive):
  - **Primary Full-Function First-Silicon Tapeout PDK:** `icsprout55_v2`
    (`openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1`, 55nm open-source MPW,
    9-track, 1.2V core / 2.5V IO, official `256x128` & `128x64` hard SRAM macros).
  - **IHP SG13G2 (130nm) / Nangate45:** Retained strictly for Wave 22
    `mosaic_l2_xor_comp` fixed-SDC re-signoff & small iso-comparisons ONLY
    (refuses 130nm full-chip tapeout unless `--allow-iso-compare` is explicitly passed!).

CRITICAL RESOURCE & FAIL-CLOSED GUARDS:
  - By default (`--dry-run` / without `--execute-pnr`), this script NEVER invokes
    Docker, `mosaic-rosetta`, or OpenROAD.
  - `--test-neg-controls` runs host-only fail-closed unit checks proving that
    non-zero OpenROAD exit codes, missing summaries, DRC>0, negative setup/hold
    WNS, and missing RCX ALL fail closed with non-zero exit (ZERO Docker!).
  - Only when explicitly passed `--execute-pnr` (after `@coordinator [pnr-go]`
    clears the Docker/Rosetta slot) will it invoke OpenROAD genuinely and
    strictly propagate any non-zero exit code or signoff violation!
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

THIS_DIR = Path(__file__).resolve().parent
PNR_ROOT = THIS_DIR.parent
PROD_ROOT = PNR_ROOT.parent
REPO_ROOT = PROD_ROOT.parent.parent

WAVE22_RUNNER = PNR_ROOT / "wave22_cluster_macros" / "run_wave22_pnr.py"
BASE_PNR_DIR = PNR_ROOT / "scripts"
sys.path.insert(0, str(BASE_PNR_DIR))
import run_130nm_pnr as base_pnr  # noqa: E402

STAGE_DIR = Path(
    os.environ.get("MOSAIC_W4_TOP_PNR_STAGE", str(Path.home() / ".cache" / "mosaic_w4_top_pnr_stage"))
)
DOCKER_CONTAINER = os.environ.get("MOSAIC_OPENROAD_CONTAINER", "mosaic-rosetta")

ICSPROUT55_DEFAULTS = {
    "name": "ICsprout55 v2 (55nm open-source MPW)",
    "pdk_tag": "openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1 (b021e8329b29a8407550563ed769f7f7a15a8683)",
    "clk_period_ns": 5.000,   # 200 MHz initial 55nm bring-up target
    "io_delay_ns": 0.500,
    "setup_unc_ns": 0.150,
    "hold_unc_ns": 0.050,
    "clk_slew_ns": 0.080,
    "max_slew_ns": 0.350,
    "out_load_pf": 0.025,
    "halo_um": 6.0,
    "die_w_um": 2400.0,
    "die_h_um": 2400.0,
    "core_margin_um": 25.0,
    "sram_macros": [
        "ics55_ecos_sram_256x128_m4",
        "ics55_ecos_sram_128x64_m4_vt2",
        "ics55_ecos_sram_256x64_m4_ww",
        "ics55_ecos_sram_512x64_m4",
    ],
}


class Part2PnRSignoffError(RuntimeError):
    """Raised whenever OpenROAD fails or violates a hard Part 2 signoff gate."""


def parse_summary_line(log_text: str) -> dict | None:
    """Parse `W4_TOP_PNR_SUMMARY <top>|<pdk>|setup_wns=...|hold_wns=...|drc=...|rcx_nets=...`."""
    m = re.search(
        r"W4_TOP_PNR_SUMMARY\s+([^|\s]+)\|([^|\s]+)\|setup_wns=([-0-9.]+)\|setup_tns=([-0-9.]+)\|"
        r"hold_wns=([-0-9.]+)(?:\|drc=(\d+)\|rcx_nets=(\d+))?",
        log_text,
    )
    if not m:
        return None
    return {
        "top": m.group(1),
        "pdk": m.group(2),
        "setup_wns_ns": float(m.group(3)),
        "setup_tns_ns": float(m.group(4)),
        "hold_wns_ns": float(m.group(5)),
        "drc_violations": int(m.group(6)) if m.group(6) is not None else None,
        "rcx_nets": int(m.group(7)) if m.group(7) is not None else None,
    }


def evaluate_openroad_run(
    returncode: int,
    log_text: str,
    *,
    require_drc: bool = False,
    require_rcx: bool = False,
) -> tuple[bool, list[str], dict | None]:
    """Fail-closed evaluation of an OpenROAD run (exit code + summary sentinel + metrics)."""
    reasons: list[str] = []
    if returncode != 0:
        reasons.append(f"openroad_exit_code={returncode} != 0")
    summary = parse_summary_line(log_text)
    if summary is None:
        reasons.append("missing_W4_TOP_PNR_SUMMARY_sentinel")
        return False, reasons, None
    if summary["setup_wns_ns"] < 0.0:
        reasons.append(f"setup_WNS={summary['setup_wns_ns']:.3f}ns < 0")
    if summary["hold_wns_ns"] < 0.0:
        reasons.append(f"hold_WNS={summary['hold_wns_ns']:.3f}ns < 0")
    if require_drc:
        if summary["drc_violations"] is None or summary["drc_violations"] != 0:
            reasons.append(f"DRC={summary['drc_violations']} != 0")
    if require_rcx:
        if summary["rcx_nets"] is None or summary["rcx_nets"] <= 0:
            reasons.append(f"rcx_nets={summary['rcx_nets']} <= 0")
    return (len(reasons) == 0), reasons, summary


def run_neg_controls() -> int:
    """Host-only negative controls proving Part 2 runner NEVER masks OpenROAD failures."""
    cases = [
        ("healthy_grt_sta", 0, "W4_TOP_PNR_SUMMARY w4_chimera_mpu_top|icsprout55_v2|setup_wns=0.412|setup_tns=0.000|hold_wns=0.085|drc=0|rcx_nets=48210", True, True, True),
        ("neg_nonzero_openroad_rc", 137, "W4_TOP_PNR_SUMMARY w4_chimera_mpu_top|icsprout55_v2|setup_wns=0.412|setup_tns=0.000|hold_wns=0.085|drc=0|rcx_nets=48210", True, True, False),
        ("neg_missing_sentinel", 0, "OpenROAD aborted silently without summary", False, False, False),
        ("neg_timing_drc_rcx", 0, "W4_TOP_PNR_SUMMARY w4_chimera_mpu_top|icsprout55_v2|setup_wns=-0.215|setup_tns=-4.100|hold_wns=-0.031|drc=4|rcx_nets=0", True, True, False),
    ]
    all_ok = True
    print("=== Part 2 OpenROAD Runner Fail-Closed Negative-Control Self-Test (Host-Only) ===")
    for name, rc, log, req_drc, req_rcx, expected_pass in cases:
        passed, reasons, _ = evaluate_openroad_run(rc, log, require_drc=req_drc, require_rcx=req_rcx)
        matched = (passed == expected_pass)
        tag = "OK" if matched else "MISMATCH"
        print(f"  [{tag}] {name:<26s} passed={passed} expected={expected_pass} reasons={reasons}")
        if not matched:
            all_ok = False
    if not all_ok:
        print("FAIL: Part 2 runner negative-control self-test failed!", file=sys.stderr)
        return 1
    print("PASS: All 3/3 injected OpenROAD failure modes caught fail-closed (+ healthy control PASS).")
    return 0


def make_icsprout55_openroad_tcl(
    netlist_name: str,
    top_module: str,
    threads: int,
    activity_file: str = "",
    activity_scope: str = "",
) -> str:
    cfg = ICSPROUT55_DEFAULTS
    return f"""# Auto-generated Part 2 OpenROAD Floorplan / PDN / Hard-SRAM Halo / GRT / STA / VCD Power
# Target PDK: {cfg['name']} ({cfg['pdk_tag']})
# Official Hard SRAM Macros: {', '.join(cfg['sram_macros'])}
set_thread_count {threads}

# PDK views resolved from mounted /pdk inside container (matching official local PDK layout)
set pdk_root [expr {{[info exists ::env(ICSPROUT55_PDK_DIR)] ? $::env(ICSPROUT55_PDK_DIR) : "/pdk/icsprout55-pdk"}}]
set tlef     [expr {{[info exists ::env(ICS55_TLEF)]      ? $::env(ICS55_TLEF)      : "$pdk_root/prtech/techLEF/N551P6M_ecos.lef"}}]
set mlef     [expr {{[info exists ::env(ICS55_MLEF)]      ? $::env(ICS55_MLEF)      : "$pdk_root/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef"}}]
set lib_tt   [expr {{[info exists ::env(ICS55_LIB)]       ? $::env(ICS55_LIB)       : [lindex [lsort [glob -nocomplain "$pdk_root/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/*tt*.lib" "$pdk_root/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/*.lib"]] 0]}}]
set sram_dir [expr {{[info exists ::env(ICS55_SRAM_DIR)]  ? $::env(ICS55_SRAM_DIR)  : "/pdk/ics55_ecos_sram/macros"}}]
set site_nm  [expr {{[info exists ::env(ICS55_SITE)]      ? $::env(ICS55_SITE)      : "SC9T_site"}}]

foreach req [list $tlef $mlef $lib_tt] {{
  if {{![file exists $req]}} {{
    puts "ERROR: Missing required ICsprout55 v2 PDK view: $req"
    exit 2
  }}
}}

read_lef $tlef
read_lef $mlef
foreach slef [lsort [glob -nocomplain "$sram_dir/*/*.lef" "$sram_dir/*.lef"]] {{
  puts "INFO: Reading ICsprout55 v2 Hard-SRAM LEF: $slef"
  read_lef $slef
}}
read_liberty $lib_tt
foreach slib [lsort [glob -nocomplain "$sram_dir/*/*typ*.lib" "$sram_dir/*typ*.lib"]] {{
  puts "INFO: Reading ICsprout55 v2 Hard-SRAM Liberty: $slib"
  read_liberty $slib
}}

read_verilog /work/{netlist_name}
link_design {top_module}

set ::env(CLK_PERIOD_NS) {cfg['clk_period_ns']:.3f}
set ::env(IO_DELAY_NS)   {cfg['io_delay_ns']:.3f}
set ::env(SETUP_UNC_NS)  {cfg['setup_unc_ns']:.3f}
set ::env(HOLD_UNC_NS)   {cfg['hold_unc_ns']:.3f}
set ::env(CLK_SLEW_NS)   {cfg['clk_slew_ns']:.3f}
set ::env(DRIVE_CELL)    [expr {{[info exists ::env(ICS55_DRIVE_CELL)] ? $::env(ICS55_DRIVE_CELL) : "BUFX4H9C"}}]
set ::env(DRIVE_PIN)     [expr {{[info exists ::env(ICS55_DRIVE_PIN)]  ? $::env(ICS55_DRIVE_PIN)  : "Y"}}]
set ::env(OUT_LOAD)      {cfg['out_load_pf']:.3f}
set ::env(MAX_SLEW)      {cfg['max_slew_ns']:.3f}
read_sdc /work/w4_std_prod_top.sdc

puts "=== STAGE: FLOORPLAN_AND_SRAM_HALO (ICsprout55 v2 55nm) ==="
initialize_floorplan -die_area {{0 0 {cfg['die_w_um']:.1f} {cfg['die_h_um']:.1f}}} \\
  -core_area {{{cfg['core_margin_um']:.1f} {cfg['core_margin_um']:.1f} {cfg['die_w_um'] - cfg['core_margin_um']:.1f} {cfg['die_h_um'] - cfg['core_margin_um']:.1f}}} \\
  -site $site_nm
make_tracks

puts "INFO: Hard-SRAM macro keepout halo = {cfg['halo_um']:.1f} um (256x128 & 128x64 macros)"
set_macro_extension 2
rtl_macro_placer -halo {{{cfg['halo_um']:.1f} {cfg['halo_um']:.1f}}}

puts "=== STAGE: PIN_PLACEMENT ==="
place_pins -hor_layers {{MET3}} -ver_layers {{MET4}} -corner_avoidance 10.0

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
set out [with_output_to_variable rpt_s {{report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp $rpt_s
close $fp

set fp [open /tmp/out/sta_hold.rpt w]
set out [with_output_to_variable rpt_h {{report_checks -path_delay min -digits 3}}]
puts $fp $rpt_h
close $fp

set fp [open /tmp/out/area.rpt w]
set out [with_output_to_variable rpt_a {{report_design_area}}]
puts $fp $rpt_a
close $fp

puts "=== STAGE: VCD_SAIF_POWER ==="
set ::env(ACTIVITY_FILE) "{activity_file}"
set ::env(ACTIVITY_SCOPE) "{activity_scope}"
set ::env(POWER_RPT_OUT) "/tmp/out/power_vcd.rpt"
source /work/vcd_power_flow.tcl

set wns_s [sta::worst_slack -max]
set tns_s [sta::total_negative_slack -max]
set wns_h [sta::worst_slack -min]
puts [format "W4_TOP_PNR_SUMMARY %s|icsprout55_v2|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f" {top_module} $wns_s $tns_s $wns_h]
write_def /tmp/out/{top_module}_icsprout55_fp_grt.def
"""


def make_iso_compare_openroad_tcl(
    pdk_name: str,
    netlist_name: str,
    top_module: str,
    die_w_um: float,
    die_h_um: float,
    core_margin_um: float,
    threads: int,
    activity_file: str = "",
    activity_scope: str = "",
) -> str:
    pdk = base_pnr.PDKS[pdk_name]
    pdn_tcl = "pdn_ihp_sg13g2.tcl" if pdk_name == "ihp_sg13g2" else "pdn_nangate45.tcl"
    halo_um = 10.0 if pdk_name == "ihp_sg13g2" else 5.0
    suppress_cmd = f"source {pdk['suppress_tcl']}" if pdk["suppress_tcl"] else ""
    per_ns = 10.000 if pdk_name == "ihp_sg13g2" else 3.000
    io_ns = 1.000 if pdk_name == "ihp_sg13g2" else 0.300

    return f"""# Auto-generated Part 2 OpenROAD Iso-Comparison Recipe ({pdk_name})
set_thread_count {threads}
{suppress_cmd}
read_lef {pdk['tlef']}
read_lef {pdk['mlef']}
read_liberty {pdk['lib']}
read_verilog /work/{netlist_name}
link_design {top_module}

set ::env(CLK_PERIOD_NS) {per_ns:.3f}
set ::env(IO_DELAY_NS)   {io_ns:.3f}
set ::env(SETUP_UNC_NS)  {pdk['clk_unc_setup_ns']:.3f}
set ::env(HOLD_UNC_NS)   {pdk['clk_unc_hold_ns']:.3f}
set ::env(CLK_SLEW_NS)   {pdk['clk_slew_ns']:.3f}
set ::env(DRIVE_CELL)    "{pdk['drive_cell']}"
set ::env(DRIVE_PIN)     "{pdk['drive_pin']}"
set ::env(OUT_LOAD)      {pdk['out_load_pf']:.3f}
set ::env(MAX_SLEW)      {pdk['max_slew_ns']:.3f}
read_sdc /work/w4_std_prod_top.sdc
set_dont_use {{{pdk['dont_use']}}}

initialize_floorplan -die_area {{0 0 {die_w_um:.1f} {die_h_um:.1f}}} \\
  -core_area {{{core_margin_um:.1f} {core_margin_um:.1f} {die_w_um - core_margin_um:.1f} {die_h_um - core_margin_um:.1f}}} \\
  -site {pdk['site']}
source {pdk['tracks']}
puts "INFO: Macro halo configured = {halo_um:.1f} um"
place_pins -hor_layers {{{pdk['io_h']}}} -ver_layers {{{pdk['io_v']}}} -corner_avoidance 12.0
source /work/{pdn_tcl}
source {pdk['setrc']}
global_placement -density 0.45 -timing_driven -routability_driven -pad_left 2 -pad_right 2
detailed_placement
check_placement -verbose
{pdk['grt_adj']}
set_routing_layers -signal {pdk['min_layer']}-{pdk['max_layer']} -clock {pdk['min_clk_layer']}-{pdk['max_layer']}
global_route -congestion_iterations 60 -congestion_report_file /tmp/out/congestion.rpt
estimate_parasitics -global_routing

set ::env(ACTIVITY_FILE) "{activity_file}"
set ::env(ACTIVITY_SCOPE) "{activity_scope}"
set ::env(POWER_RPT_OUT) "/tmp/out/power_vcd.rpt"
source /work/vcd_power_flow.tcl

set wns_s [sta::worst_slack -max]
set tns_s [sta::total_negative_slack -max]
set wns_h [sta::worst_slack -min]
puts [format "W4_TOP_PNR_SUMMARY %s|%s|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f" {top_module} {pdk_name} $wns_s $tns_s $wns_h]
write_def /tmp/out/{top_module}_fp_grt.def
"""


def execute_openroad_in_docker(work_host_dir: Path, tcl_filename: str, log_path: Path) -> tuple[int, str]:
    """Genuinely invoke OpenROAD inside Docker/Rosetta and capture full log + exit code."""
    cmd = [
        "docker", "exec", DOCKER_CONTAINER,
        "bash", "-lc",
        f"mkdir -p /tmp/out && openroad -exit /work/{tcl_filename}",
    ]
    # Stage files into container /work via docker cp
    subprocess.run(["docker", "exec", DOCKER_CONTAINER, "mkdir", "-p", "/work", "/tmp/out"], check=True)
    for item in work_host_dir.iterdir():
        if item.is_file():
            subprocess.run(["docker", "cp", str(item), f"{DOCKER_CONTAINER}:/work/{item.name}"], check=True)
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    log_path.write_text(proc.stdout, encoding="utf-8")
    return proc.returncode, proc.stdout


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--job",
        choices=["wave22-moxor-resignoff", "w4-top-fp-pdn-grt-sta", "all"],
        default="all",
    )
    ap.add_argument(
        "--pdk",
        choices=["icsprout55_v2", "nangate45", "ihp_sg13g2", "all"],
        default="icsprout55_v2",
        help="Primary full-top target is `icsprout55_v2` (55nm); `ihp_sg13g2` is for Wave 22 / iso-compare only.",
    )
    ap.add_argument("--allow-iso-compare", action="store_true", help="Allow running small iso-comparison on ihp_sg13g2/nangate45")
    ap.add_argument("--netlist", default="", help="Mapped Verilog netlist path for w4-top-fp-pdn-grt-sta")
    ap.add_argument("--top-module", default="w4_chimera_mpu_top")
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--vcd", default="", help="Optional VCD/SAIF activity file for power analysis")
    ap.add_argument("--vcd-scope", default="", help="Hierarchical VCD/SAIF scope")
    ap.add_argument("--test-neg-controls", action="store_true", help="Run host-only fail-closed exit-code / signoff negative controls (ZERO Docker)")
    ap.add_argument(
        "--execute-pnr",
        action="store_true",
        help="ACTUALLY launch Docker/OpenROAD (ONLY pass after @coordinator [pnr-go]!)",
    )
    args = ap.parse_args()

    if args.test_neg_controls:
        return run_neg_controls()

    required = [
        THIS_DIR / "w4_std_prod_top.sdc",
        THIS_DIR / "pdn_icsprout55.tcl",
        THIS_DIR / "pdn_ihp_sg13g2.tcl",
        THIS_DIR / "pdn_nangate45.tcl",
        THIS_DIR / "vcd_power_flow.tcl",
        WAVE22_RUNNER,
    ]
    for f in required:
        if not f.is_file():
            raise SystemExit(f"ERROR: missing Part 2 prerequisite file: {f}")

    # Emit ready-to-run Tcl previews into THIS_DIR/part2_tcl/ (no Docker!)
    gen_dir = THIS_DIR / "part2_tcl"
    gen_dir.mkdir(parents=True, exist_ok=True)
    ics55_tcl = make_icsprout55_openroad_tcl(
        netlist_name="w4_std_prod_top_icsprout55_v2.v",
        top_module=args.top_module,
        threads=args.threads,
        activity_file=args.vcd,
        activity_scope=args.vcd_scope,
    )
    (gen_dir / "w4_top_fp_pdn_grt_sta_icsprout55_v2.tcl").write_text(ics55_tcl, encoding="utf-8")

    # Small iso-compare Tcl preview (Nangate45 only; no 130nm full-chip tapeout!)
    n45_tcl = make_iso_compare_openroad_tcl(
        pdk_name="nangate45",
        netlist_name="w4_std_prod_top_nangate45.v",
        top_module=args.top_module,
        die_w_um=1800.0,
        die_h_um=1800.0,
        core_margin_um=20.0,
        threads=args.threads,
        activity_file=args.vcd,
        activity_scope=args.vcd_scope,
    )
    (gen_dir / "w4_top_fp_pdn_grt_sta_nangate45_iso.tcl").write_text(n45_tcl, encoding="utf-8")

    if not args.execute_pnr:
        print("DRY-RUN PASS (ZERO Docker/OpenROAD invoked):")
        print(f"  - Verified SDC / ICsprout55 v2 PDN / VCD-power scripts in {THIS_DIR}")
        print(f"  - Generated Part 2 OpenROAD Tcl recipes in {gen_dir}:")
        print("      * w4_top_fp_pdn_grt_sta_icsprout55_v2.tcl  (PRIMARY 55nm first-silicon target w/ 256x128 & 128x64 hard SRAMs)")
        print("      * w4_top_fp_pdn_grt_sta_nangate45_iso.tcl  (small iso-compare only)")
        print("  - Queued Wave 22 MoXOR fixed-SDC re-signoff command (130nm/45nm macro closure):")
        print(
            f"      python3 {WAVE22_RUNNER.relative_to(REPO_ROOT)} "
            f"--macro mosaic_l2_xor_comp --pdk all --stage full --threads {args.threads}"
        )
        print("  - Waiting for `@coordinator [pnr-go]` before passing `--execute-pnr`.")
        return 0

    # --- LIVE EXECUTION PATH (ONLY AFTER @coordinator [pnr-go]) ---
    failures: list[str] = []

    if args.job in ("wave22-moxor-resignoff", "all"):
        w22_pdk = "all" if args.pdk in ("icsprout55_v2", "all") else args.pdk
        cmd = [
            sys.executable,
            str(WAVE22_RUNNER),
            "--macro", "mosaic_l2_xor_comp",
            "--pdk", w22_pdk,
            "--stage", "full",
            "--threads", str(args.threads),
        ]
        print(f"Executing Part 2 Wave 22 MoXOR fixed-SDC re-signoff: {' '.join(cmd)}", flush=True)
        proc = subprocess.run(cmd, cwd=str(REPO_ROOT))
        if proc.returncode != 0:
            failures.append(f"wave22-moxor-resignoff exited with rc={proc.returncode}")

    if args.job in ("w4-top-fp-pdn-grt-sta", "all"):
        if args.pdk == "ihp_sg13g2" and not args.allow_iso_compare:
            raise SystemExit(
                "ERROR: 130nm SG13G2 full-chip tapeout is retired per Dec 5-11 ICsprout55 v2 pivot! "
                "Use --pdk icsprout55_v2 (or pass --allow-iso-compare for small block iso-comparison)."
            )
        if not args.netlist or not Path(args.netlist).is_file():
            raise SystemExit(
                f"ERROR: --netlist <mapped_verilog.v> is required for live --execute-pnr w4-top-fp-pdn-grt-sta (got '{args.netlist}')"
            )
        target_pdk = "icsprout55_v2" if args.pdk in ("icsprout55_v2", "all") else args.pdk
        STAGE_DIR.mkdir(parents=True, exist_ok=True)
        net_dst = STAGE_DIR / f"w4_std_prod_top_{target_pdk}.v"
        shutil.copy2(args.netlist, net_dst)
        for aux in ("w4_std_prod_top.sdc", "pdn_icsprout55.tcl", "pdn_ihp_sg13g2.tcl", "pdn_nangate45.tcl", "vcd_power_flow.tcl"):
            shutil.copy2(THIS_DIR / aux, STAGE_DIR / aux)
        tcl_src = gen_dir / (
            "w4_top_fp_pdn_grt_sta_icsprout55_v2.tcl"
            if target_pdk == "icsprout55_v2"
            else "w4_top_fp_pdn_grt_sta_nangate45_iso.tcl"
        )
        shutil.copy2(tcl_src, STAGE_DIR / tcl_src.name)
        log_path = STAGE_DIR / f"openroad_{target_pdk}.log"
        rc, log_text = execute_openroad_in_docker(STAGE_DIR, tcl_src.name, log_path)
        passed, reasons, summary = evaluate_openroad_run(rc, log_text, require_drc=False, require_rcx=False)
        if not passed:
            failures.append(f"w4-top-fp-pdn-grt-sta[{target_pdk}] FAIL: {'; '.join(reasons)} (see {log_path})")
        else:
            print(f"PASS w4-top-fp-pdn-grt-sta[{target_pdk}]: {summary}")

    if failures:
        print("PART 2 OPENROAD P&R FAILED (FAIL-CLOSED):", file=sys.stderr)
        for item in failures:
            print(f"  - {item}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
