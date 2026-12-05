#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
MosaicRV Wave 22 Track 22-D -- Synchronous Open-Source Full-Flow PnR Showcase
for 4 Flagship Wave 21 Cluster Innovation & SoC Macros:
  1. `mosaic_coh_sentinel`      (NUM_BANKS=4, WDG_W=12)
  2. `mosaic_cluster_xver_ras`  (NUM_CORES=6, MAX_SKEW=4)
  3. `mosaic_l2_xor_comp`       (NUM_DOMAINS=4, QUANTA_PER_SET=8, STRICT_DOM_ISO=1, CONST_LAT_EN=1)
  4. `mosaic_aclint`            (NUM_HARTS=6, ASYNC_RTC=0)

Targets:
  - IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, 1.20V TT 25C, 7-metal M1-M5+TM1-TM2)
  - Nangate45 (`nangate45`, 1.10V TT 25C, 10-metal metal1-metal10)

Modes:
  - `--stage synth-only`: Host-only pre-PnR elaboration + Yosys `read_slang`
    (strictly single-threaded `workers=1`, asserts zero `$dlatch`/`$mod`/`$div`),
    generates per-macro SDC + `pin_order.cfg` + `synth_precheck.json` WITHOUT
    launching Docker / OpenROAD.
  - `--stage full`: Complete sequential OpenROAD + OpenRCX SPEF flow (1 macro
    at a time, `THREADS=4` default) reusing the canonical PDK recipes from
    `products/w4_chimera_mpu/pnr/scripts/run_130nm_pnr.py` with automatic
    pin-perimeter die-floorplan sizing, 0-DRC TritonRoute closure, post-route
    OpenRCX SPEF hold ECO, and compact `.def.xz` / `_post_route.v.xz` packaging
    (< 12 MB total committed footprint).
"""

from __future__ import annotations

import argparse
import gzip
import json
import lzma
import math
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

WAVE22_DIR = Path(__file__).resolve().parent
PNR_ROOT = WAVE22_DIR.parent
PRODUCT_ROOT = PNR_ROOT.parent
REPO_ROOT = PRODUCT_ROOT.parent.parent

sys.path.insert(0, str(PNR_ROOT / "scripts"))
import run_130nm_pnr as base_pnr  # noqa: E402

STAGE_ROOT = Path(
    os.environ.get("MOSAIC_W22_PNR_STAGE", str(Path.home() / ".cache" / "mosaic_w22_pnr_stage"))
)

WAVE22_PDKS = ("ihp_sg13g2", "nangate45")

WAVE22_MACROS: dict[str, dict] = {
    "mosaic_coh_sentinel": {
        "module": "mosaic_coh_sentinel",
        "role": "Dual-Rail Live Coherence & MSHR Watchdog Safety Sentinel (NUM_BANKS=4, WDG_W=12)",
        "clk": "clk_i",
        "rst_false_path": "safety_rst_n_i",
        "sources": ["rtl/core/mosaic_coh_sentinel.sv"],
        "params": ["-GNUM_BANKS=4", "-GWDG_W=12"],
        "util": {"ihp_sg13g2": 32.0, "nangate45": 38.0},
        "place_density": {"ihp_sg13g2": 0.48, "nangate45": 0.50},
        "period_ns_per_pdk": {"ihp_sg13g2": 3.333, "nangate45": 1.250},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 1800, "nangate45": 550},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.200},
        "pin_rules": {
            "left": ["^bank_"],
            "right": ["^sentinel_fault_o$", "^bus_clamp_o$", "^err_dr_o", "^fault_"],
            "top": ["^inj_"],
            "bottom": ["^clk_i$", "^safety_rst_n_i$", "^sentinel_en_i$", "^wdg_limit_i"],
        },
        "timeout_s": 600,
    },
    "mosaic_cluster_xver_ras": {
        "module": "mosaic_cluster_xver_ras",
        "role": "4-Tier Cluster Cross-Verification, 2-of-3 Temporal-Skew TMR Voter & MISR-64 Peer Audit (NUM_CORES=6, MAX_SKEW=4)",
        "clk": "clk_i",
        "rst_false_path": "safety_rst_n_i",
        "sources": ["rtl/core/mosaic_cluster_xver_ras.sv"],
        "params": ["-GNUM_CORES=6", "-GMAX_SKEW=4"],
        "no_abc_buf": True,
        "singleton_hilo": True,
        "max_fanout": 16,
        "util": {"ihp_sg13g2": 30.0, "nangate45": 34.0},
        "place_density": {"ihp_sg13g2": 0.46, "nangate45": 0.48},
        "period_ns_per_pdk": {"ihp_sg13g2": 6.000, "nangate45": 2.222},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 2200, "nangate45": 650},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.320},
        "pin_rules": {
            "left": ["^core_pc_i", "^core_val_i"],
            "top": ["^core_addr_i", "^core_data_i", "^core_strb_i", "^core_valid_i", "^core_we_i", "^core_rd_i"],
            "right": ["^vote_", "^core_misr_flat_o", "^core_fenced_o", "^core_bus_en_o", "^active_core_mask_o"],
            "bottom": ["^clk_i$", "^safety_rst_n_i$", "^xver_mode_i", "^skew_sel_i", "^sentinel_fault_i$", "^audit_", "^scrub_ack_i$", "^tmr_", "^dcls_", "^bus_clamp_o$", "^ras_log_"],
        },
        "timeout_s": 1800,
    },
    "mosaic_l2_xor_comp": {
        "module": "mosaic_l2_xor_comp",
        "role": "16B-Quantum Zero-Adder MoXOR Compression, Domain-Private Templates & MoXOR-RAS Self-Healing Engine (4D/8Q)",
        "clk": "clk_i",
        "rst_false_path": None,
        "rst_sync": "rst_i",
        "rst_sync_rtl_ref": "rtl/core/mosaic_l2_xor_comp.sv:326,455,1092",
        "sources": ["rtl/core/mosaic_l2_xor_comp.sv"],
        "params": [
            "-GNUM_DOMAINS=4",
            "-GQUANTA_PER_SET=8",
            "-GSTRICT_DOM_ISO=1",
            "-GCONST_LAT_EN=1",
        ],
        "no_abc_buf": True,
        "singleton_hilo": True,
        "max_fanout": 16,
        "util": {"ihp_sg13g2": 15.0, "nangate45": 30.0},
        "place_density": {"ihp_sg13g2": 0.25, "nangate45": 0.35},
        "period_ns_per_pdk": {"ihp_sg13g2": 10.000, "nangate45": 3.000},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 2200, "nangate45": 700},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.250},
        "pin_rules": {
            "left": ["^enc_"],
            "right": ["^dec_valid", "^dec_dom", "^dec_mode", "^dec_meta", "^dec_dirty", "^dec_ras", "^dec_stored_line_i", "^dec_h0_", "^dec_h1_", "^dec_line_o", "^dec_link_"],
            "top": ["^tpl512_", "^tpl64_", "^tpl_wr_", "^dom_flush_", "^dom_epoch_", "^shadow_"],
            "bottom": ["^clk_i$", "^rst_i$", "^ras_mode_i", "^strict_dom_iso_i$", "^const_lat_en_i$", "^opt_local_tpl_en_i$", "^dec_buddy_", "^q_"],
        },
        "timeout_s": 5400,
    },
    "mosaic_aclint": {
        "module": "mosaic_aclint",
        "role": "Multi-Hart RISC-V ACLINT v1.0 MSWI/MTIMER/SSWI Interrupt Controller (NUM_HARTS=6)",
        "clk": "clk_i",
        "rst_false_path": "rst_ni",
        "sources": ["rtl/soc/mosaic_aclint.sv"],
        "params": ["-GNUM_HARTS=6", "-GASYNC_RTC=0"],
        "util": {"ihp_sg13g2": 34.0, "nangate45": 40.0},
        "place_density": {"ihp_sg13g2": 0.48, "nangate45": 0.50},
        "period_ns_per_pdk": {"ihp_sg13g2": 3.333, "nangate45": 1.250},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 1800, "nangate45": 550},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.200},
        "pin_rules": {
            "left": ["^mmio_req_"],
            "right": ["^mmio_rsp_"],
            "top": ["^irq_", "^mtime_o", "^ssip_clr_i"],
            "bottom": ["^clk_i$", "^rst_ni$", "^rtc_"],
        },
        "timeout_s": 600,
    },
}


def resolve_timing(
    macro_name: str,
    pdk_name: str,
    period_override: float | None = None,
    abc_d_override: int | None = None,
    io_override: float | None = None,
) -> dict:
    macro = WAVE22_MACROS[macro_name]
    pdk = base_pnr.PDKS[pdk_name]
    per = period_override if period_override is not None else macro["period_ns_per_pdk"][pdk_name]
    abc_d = abc_d_override if abc_d_override is not None else macro["abc_d_ps_per_pdk"][pdk_name]
    iod = io_override if io_override is not None else macro["io_ns_per_pdk"][pdk_name]
    return {
        "period_ns": float(per),
        "abc_d_ps": int(abc_d),
        "io_ns": float(iod),
        "setup_margin_ns": float(pdk["setup_margin_ns"]),
        "hold_margin_ns": float(pdk["hold_margin_ns"]),
        "hold_min_ns": float(pdk.get("hold_min_ns", 0.105)),
        "hold_cts_check_ns": float(pdk.get("hold_cts_check_ns", 0.140)),
    }


def make_sdc_text(macro_name: str, pdk_name: str, timing: dict) -> str:
    macro = WAVE22_MACROS[macro_name]
    pdk = base_pnr.PDKS[pdk_name]
    clk = macro["clk"]
    rst_async = macro.get("rst_false_path")
    rst_sync = macro.get("rst_sync")
    per = timing["period_ns"]
    iod = timing["io_ns"]
    max_fo = macro.get("max_fanout", pdk["max_fanout"])
    if rst_sync:
        ref = macro.get("rst_sync_rtl_ref", "synchronous always_ff")
        rst_delay = macro.get("rst_sync_io_ns_per_pdk", {}).get(pdk_name, iod)
        io_block = (
            f"set non_clk_inputs [all_inputs -no_clocks]\n"
            f"set data_inputs [remove_from_collection $non_clk_inputs [get_ports {rst_sync}]]\n"
            f"set_input_delay  {iod:.3f} -clock clk $data_inputs\n"
            f"# Synchronous active-high reset ({ref}):\n"
            f"# Constrained to clock budget (never false-pathed).\n"
            f"set_input_delay  {rst_delay:.3f} -clock clk [get_ports {rst_sync}]\n"
            f"set_output_delay {iod:.3f} -clock clk [all_outputs]"
        )
    elif rst_async:
        io_block = (
            f"set non_clk_inputs [all_inputs -no_clocks]\n"
            f"set_input_delay  {iod:.3f} -clock clk $non_clk_inputs\n"
            f"set_output_delay {iod:.3f} -clock clk [all_outputs]\n\n"
            f"set_false_path -from [get_ports {rst_async}]"
        )
    else:
        io_block = (
            f"set non_clk_inputs [all_inputs -no_clocks]\n"
            f"set_input_delay  {iod:.3f} -clock clk $non_clk_inputs\n"
            f"set_output_delay {iod:.3f} -clock clk [all_outputs]"
        )
    return f"""# ============================================================================
# {pdk['display']} Signoff Timing Constraints ({pdk['corner']})
# Wave 22 Cluster Macro: {macro_name} ({' '.join(macro['params'])})
# Signoff Clock: {1000.0/per:.1f} MHz ({per:.3f} ns period)
# ============================================================================

create_clock -name clk -period {per:.3f} [get_ports {clk}]
set_clock_uncertainty -setup {pdk['clk_unc_setup_ns']:.3f} [get_clocks clk]
set_clock_uncertainty -hold  {pdk['clk_unc_hold_ns']:.3f} [get_clocks clk]
set_clock_transition {pdk['clk_slew_ns']:.3f} [get_clocks clk]

{io_block}

set_driving_cell -lib_cell {pdk['drive_cell']} -pin {pdk['drive_pin']} $non_clk_inputs
set_load {pdk['out_load_pf']:.3f} [all_outputs]
set_max_fanout {max_fo} [current_design]
set_max_transition {pdk['max_slew_ns']:.2f} [current_design]
"""


def make_pin_order_text(macro_name: str) -> str:
    macro = WAVE22_MACROS[macro_name]
    rules = macro["pin_rules"]
    edge_labels = [("left", "#W"), ("right", "#E"), ("top", "#N"), ("bottom", "#S")]
    lines = [
        f"# 4-Edge Perimeter Pin Order Specification -- {macro_name}",
        f"# Role: {macro['role']}",
        f"# Parameters: {' '.join(macro['params'])}",
        "",
    ]
    for edge, tag in edge_labels:
        lines.append(tag)
        for pat in rules.get(edge, []):
            lines.append(pat.lstrip("^").rstrip("$") if pat.endswith("$") else pat.lstrip("^") + ".*")
        lines.append("")
    return "\n".join(lines)


def build_pin_constraint_tcl(macro_name: str) -> str:
    rules = WAVE22_MACROS[macro_name]["pin_rules"]
    lines = []
    for edge in ("left", "right", "top", "bottom"):
        pats = rules.get(edge, [])
        if not pats:
            lines.append(f"set edge_{edge} {{}}")
            continue
        rx = "|".join(f"({p if p.endswith('$') else p + '.*'})" for p in pats)
        lines.append(f"set edge_{edge} [get_ports -quiet -regexp {{{rx}}}]")
    lines += [
        'puts [format "PIN_GROUPS left=%d right=%d top=%d bottom=%d" [llength $edge_left] [llength $edge_right] [llength $edge_top] [llength $edge_bottom]]',
        'if {[llength $edge_left] > 0}   { set_io_pin_constraint -region left:*   -pin_names $edge_left }',
        'if {[llength $edge_right] > 0}  { set_io_pin_constraint -region right:*  -pin_names $edge_right }',
        'if {[llength $edge_top] > 0}    { set_io_pin_constraint -region top:*    -pin_names $edge_top }',
        'if {[llength $edge_bottom] > 0} { set_io_pin_constraint -region bottom:* -pin_names $edge_bottom }',
    ]
    return "\n".join(lines)


def ensure_local_host_lib(pdk_name: str) -> Path:
    """Resolve cached host Liberty file WITHOUT invoking Docker."""
    pdk = base_pnr.PDKS[pdk_name]
    hint = Path(pdk["host_lib_hint"])
    if hint.is_file():
        return hint
    cached = base_pnr.PDK_CACHE_DIR / Path(pdk["lib"]).name
    if cached.is_file():
        return cached
    raise FileNotFoundError(
        f"Cached host Liberty missing for {pdk_name}: expected {hint} or {cached}."
    )


def ensure_local_lcu_ks() -> Path:
    cached = base_pnr.PDK_CACHE_DIR / "lcu_kogge_stone.v"
    if cached.is_file():
        return cached
    raise FileNotFoundError(f"Cached Kogge-Stone adder map missing: {cached}")


def run_yosys_synth(
    macro_name: str,
    pdk_name: str,
    work_dir: Path,
    host_lib: Path,
    lcu_ks: Path,
    timing: dict,
) -> dict:
    """Strictly single-threaded (workers=1) host Yosys read_slang synthesis & hygiene check."""
    macro = WAVE22_MACROS[macro_name]
    pdk = base_pnr.PDKS[pdk_name]
    mod = macro["module"]
    srcs = " ".join(str(REPO_ROOT / s) for s in macro["sources"])
    params = " ".join(macro["params"])
    tied_v = work_dir / f"{macro_name}_synth_tied.v"
    abc_scr = work_dir / "abc_speed.script"
    synth_tcl = work_dir / "synth.tcl"
    yosys_log = work_dir / "yosys.log"

    abc_scr.write_text(
        base_pnr.ABC_NOBUF_SCRIPT if macro.get("no_abc_buf") else base_pnr.ABC_SPEED_SCRIPT
    )
    hilo_opt = "-singleton " if macro.get("singleton_hilo") else ""

    tcl = f"""yosys read_slang --single-unit --unroll-limit=65536 -DSYNTHESIS --top {mod} {params} \\
  -I{REPO_ROOT}/rtl/common -I{REPO_ROOT}/rtl/core -I{REPO_ROOT}/rtl/soc {srcs}
yosys hierarchy -check -top {mod}
yosys proc
yosys opt_expr
yosys opt_clean
yosys check -assert
yosys select -assert-none t:\\$dlatch t:\\$mod t:\\$div
yosys synth -flatten -top {mod} -noabc -extra-map {lcu_ks}
yosys dfflibmap -liberty {host_lib}
yosys abc -liberty {host_lib} -D {timing['abc_d_ps']} -script {abc_scr}
yosys setundef -zero
yosys opt_clean -purge
yosys hilomap {hilo_opt}-hicell {pdk['hi_cell']} -locell {pdk['lo_cell']}
yosys opt_clean -purge
yosys stat -liberty {host_lib}
yosys write_verilog -noattr {tied_v}
"""
    synth_tcl.write_text(tcl)

    env = dict(os.environ)
    env["OMP_NUM_THREADS"] = "1"
    t0 = time.time()
    res = subprocess.run(
        ["yosys", "-m", base_pnr.DEFAULT_SLANG_SO, "-c", str(synth_tcl)],
        cwd=REPO_ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=300,
    )
    dt = time.time() - t0
    yosys_log.write_text(res.stdout)
    if res.returncode != 0 or not tied_v.is_file():
        err = "\n".join(
            l for l in res.stdout.splitlines() if "ERROR" in l or "error:" in l
        )[-600:]
        raise RuntimeError(f"Yosys synth failed for {macro_name} [{pdk_name}]: {err}")

    idx = res.stdout.rfind("Printing statistics.")
    tail = res.stdout[idx:] if idx >= 0 else res.stdout
    m_cells = re.search(r"^\s*(\d+)\s+\S+\s+cells\s*$", tail, re.MULTILINE)
    if not m_cells:
        m_cells = re.search(
            r"(?:Number of cells:\s*(\d+)|^\s*(\d+)\s+cells\s*$)", tail, re.MULTILINE
        )
    m_area = re.search(r"Chip area for module[^:]*:\s*([0-9.]+)", tail)
    m_seq = re.search(
        r"of which used for sequential elements:\s*([0-9.]+)\s*\(([0-9.]+)%\)", tail
    )
    m_ports = re.search(r"^\s*Number of wire bits:\s*(\d+)", tail, re.MULTILINE)

    # Count exact scalar I/O port bits from synthesized netlist header for pin-perimeter sizing
    io_bits = _count_verilog_io_bits(tied_v)

    cells_val = (
        int(
            m_cells.group(1)
            or (m_cells.group(2) if m_cells.lastindex and m_cells.lastindex >= 2 else 0)
        )
        if m_cells
        else 0
    )
    area_um2 = round(float(m_area.group(1)), 2) if m_area else 0.0
    kge = round(area_um2 / (pdk["nand2_um2"] * 1000.0), 2)
    return {
        "macro": macro_name,
        "module": mod,
        "pdk": pdk_name,
        "params": macro["params"],
        "synth_time_s": round(dt, 2),
        "synth_cells": cells_val,
        "synth_area_um2": area_um2,
        "synth_kge": kge,
        "synth_seq_pct": float(m_seq.group(2)) if m_seq else 0.0,
        "io_port_bits": io_bits,
        "wire_bits": int(m_ports.group(1)) if m_ports else 0,
        "zero_dlatch_mod_div": True,
        "tied_v": str(tied_v),
    }


def _count_verilog_io_bits(v_path: Path) -> int:
    total = 0
    for line in v_path.read_text(errors="replace").splitlines():
        s = line.strip()
        if s.startswith(("input ", "output ", "inout ")):
            m = re.search(r"\[\s*(\d+)\s*:\s*(\d+)\s*\]", s)
            if m:
                hi, lo = int(m.group(1)), int(m.group(2))
                total += abs(hi - lo) + 1
            else:
                total += 1
        elif s.startswith("endmodule"):
            break
    return total


def compute_safe_util(
    macro_name: str,
    pdk_name: str,
    synth_area_um2: float,
    io_port_bits: int,
    util_override: float | None = None,
) -> float:
    """Compute floorplan utilization guaranteeing ample perimeter pin tracks on every edge."""
    macro = WAVE22_MACROS[macro_name]
    target_util = util_override if util_override is not None else macro["util"][pdk_name]
    # Conservative max single-edge share = 40% of total pins, effective pitch per edge:
    # IHP SG13G2 uses 2 layers per axis (0.48um/2 = 0.24um -> 0.55um comfortable spacing)
    # Nangate45 uses 1 layer per axis (0.28um -> 0.50um comfortable spacing)
    pitch_um = 0.55 if pdk_name == "ihp_sg13g2" else 0.50
    max_edge_pins = max(32.0, io_port_bits * 0.42)
    min_core_side_um = max(80.0, max_edge_pins * pitch_um + 32.0)
    min_core_area_um2 = min_core_side_um * min_core_side_um
    pin_limited_util = (synth_area_um2 / min_core_area_um2) * 100.0
    eff_util = min(target_util, max(5.0, round(pin_limited_util, 1)))
    return eff_util


def run_openroad_pnr(
    macro_name: str,
    pdk_name: str,
    tied_v: Path,
    sdc_path: Path,
    out_dir: Path,
    timing: dict,
    eff_util: float,
    threads: int = 4,
) -> dict:
    macro = WAVE22_MACROS[macro_name]
    pdk = base_pnr.PDKS[pdk_name]
    mod = macro["module"]
    dens = macro["place_density"][pdk_name]
    per = timing["period_ns"]
    setup_m = timing["setup_margin_ns"]
    hold_m = timing["hold_margin_ns"]
    hold_min = timing["hold_min_ns"]
    hold_cts = timing["hold_cts_check_ns"]
    pin_tcl = build_pin_constraint_tcl(macro_name)
    suppress_cmd = f"source {pdk['suppress_tcl']}" if pdk["suppress_tcl"] else ""

    tie_repair_cmds = ""
    if macro.get("singleton_hilo"):
        hi_c, hi_p = pdk["hi_cell"].split()
        lo_c, lo_p = pdk["lo_cell"].split()
        tie_repair_cmds = (
            f"repair_tie_fanout {hi_c}/{hi_p} -separation 40 -max_fanout 16\n"
            f"repair_tie_fanout {lo_c}/{lo_p} -separation 40 -max_fanout 16\n"
        )

    # For very low pin-dominated utilization, ensure global_placement density stays valid
    eff_dens = max(dens, min(0.65, (eff_util / 100.0) + 0.15))

    tcl = f"""
set_thread_count {threads}
{suppress_cmd}
read_lef {pdk['tlef']}
read_lef {pdk['mlef']}
read_liberty {pdk['lib']}
read_verilog /work/{tied_v.name}
link_design {mod}
read_sdc /work/{sdc_path.name}
set_dont_use {{{pdk['dont_use']}}}

puts "=== STAGE: FLOORPLAN ==="
initialize_floorplan -utilization {eff_util:.1f} -aspect_ratio 1.0 -core_space {pdk['core_margin_um']} -site {pdk['site']}
source {pdk['tracks']}

puts "=== STAGE: PIN_PLACEMENT ==="
{pin_tcl}
place_pins -hor_layers {{{pdk['io_h']}}} -ver_layers {{{pdk['io_v']}}} -corner_avoidance 8.0

set pfp [open /tmp/out/pins.rpt w]
set block [ord::get_db_block]
set die [$block getDieArea]
set dbu [$block getDbUnitsPerMicron]
set die_xmin [expr {{[$die xMin] / double($dbu)}}]
set die_ymin [expr {{[$die yMin] / double($dbu)}}]
set die_xmax [expr {{[$die xMax] / double($dbu)}}]
set die_ymax [expr {{[$die yMax] / double($dbu)}}]
puts $pfp [format "# Perimeter Pin Placement Report -- %s (%s)" {macro_name} {pdk_name}]
puts $pfp [format "# Die BBox (um): (%.3f, %.3f) -> (%.3f, %.3f) | Width=%.3f um Height=%.3f um" $die_xmin $die_ymin $die_xmax $die_ymax [expr {{$die_xmax-$die_xmin}}] [expr {{$die_ymax-$die_ymin}}]]
set cnt_w 0; set cnt_e 0; set cnt_n 0; set cnt_s 0
set pin_rows {{}}
foreach bt [$block getBTerms] {{
  set pn [$bt getName]
  set dir [$bt getIoType]
  set bp [lindex [$bt getBPins] 0]
  set bx [lindex [$bp getBoxes] 0]
  set lyr [[$bx getTechLayer] getName]
  set cx [expr {{(([$bx xMin] + [$bx xMax]) * 0.5) / double($dbu)}}]
  set cy [expr {{(([$bx yMin] + [$bx yMax]) * 0.5) / double($dbu)}}]
  set dw [expr {{abs($cx - $die_xmin)}}]
  set de [expr {{abs($cx - $die_xmax)}}]
  set ds [expr {{abs($cy - $die_ymin)}}]
  set dn [expr {{abs($cy - $die_ymax)}}]
  set edge "SOUTH"
  set best $ds
  if {{$dn < $best}} {{ set best $dn; set edge "NORTH" }}
  if {{$dw < $best}} {{ set best $dw; set edge "WEST" }}
  if {{$de < $best}} {{ set best $de; set edge "EAST" }}
  if {{$edge eq "WEST"}}  {{ incr cnt_w }}
  if {{$edge eq "EAST"}}  {{ incr cnt_e }}
  if {{$edge eq "NORTH"}} {{ incr cnt_n }}
  if {{$edge eq "SOUTH"}} {{ incr cnt_s }}
  lappend pin_rows [format "%-6s %-6s %-8s (%8.3f, %8.3f)  %s" $edge $dir $lyr $cx $cy $pn]
}}
puts $pfp [format "# Edge Counts: WEST=%d EAST=%d NORTH=%d SOUTH=%d TOTAL=%d" $cnt_w $cnt_e $cnt_n $cnt_s [expr {{$cnt_w+$cnt_e+$cnt_n+$cnt_s}}]]
puts $pfp "# EDGE   DIR    LAYER       X_um      Y_um    PIN_NAME"
foreach row [lsort $pin_rows] {{ puts $pfp $row }}
close $pfp
puts [format "PIN_PLACED WEST=%d EAST=%d NORTH=%d SOUTH=%d TOTAL=%d" $cnt_w $cnt_e $cnt_n $cnt_s [expr {{$cnt_w+$cnt_e+$cnt_n+$cnt_s}}]]

puts "=== STAGE: PRE_ROUTE_STA ==="
source {pdk['setrc']}
estimate_parasitics -placement
set pre_wns [sta::worst_slack -max]

puts "=== STAGE: GLOBAL_PLACEMENT ==="
global_placement -density {eff_dens:.2f} -timing_driven -routability_driven -pad_left 2 -pad_right 2
{tie_repair_cmds}estimate_parasitics -placement
repair_design -max_utilization 80
detailed_placement
check_placement -verbose

puts "=== STAGE: CTS ==="
clock_tree_synthesis -buf_list {{{pdk['cts_bufs']}}} -root_buf {pdk['root_buf']} -sink_clustering_enable -sink_clustering_max_diameter 60
set_propagated_clock [all_clocks]
repair_clock_nets
detailed_placement
estimate_parasitics -placement
repair_timing -setup -setup_margin {setup_m:.3f} -repair_tns 100
repair_timing -hold -hold_margin {hold_m:.3f} -max_buffer_percent 50
if {{[sta::worst_slack -min] < {hold_cts:.3f}}} {{
  repair_timing -hold -hold_margin {hold_m:.3f} -max_buffer_percent 50 -allow_setup_violations
}}
detailed_placement
check_placement -verbose

puts "=== STAGE: GLOBAL_ROUTE ==="
{pdk['grt_adj']}
set_routing_layers -signal {pdk['min_layer']}-{pdk['max_layer']} -clock {pdk['min_clk_layer']}-{pdk['max_layer']}
global_route -congestion_iterations 80 -allow_congestion
estimate_parasitics -global_routing

puts "=== STAGE: POST_GRT_TIMING_REPAIR ==="
repair_design -max_utilization 80
global_route -start_incremental -allow_congestion
detailed_placement
global_route -end_incremental -allow_congestion
estimate_parasitics -global_routing

repair_timing -setup -setup_margin {setup_m:.3f} -repair_tns 100
repair_timing -hold -hold_margin {hold_m:.3f} -max_buffer_percent 50
if {{[sta::worst_slack -min] < {hold_cts:.3f}}} {{
  repair_timing -hold -hold_margin {hold_m:.3f} -max_buffer_percent 50 -allow_setup_violations
}}
global_route -start_incremental -allow_congestion
detailed_placement
check_placement -verbose
global_route -end_incremental -allow_congestion
estimate_parasitics -global_routing

set grt_r2r "N/A"
set out [with_output_to_variable rpt {{report_checks -path_delay max -from [all_registers] -to [all_registers] -digits 3}}]
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt -> rslk]}} {{
  set grt_r2r [format "%.3f" [expr {{{per} - $rslk}}]]
}}

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

puts "=== STAGE: RCX ==="
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file {pdk['rcx_rules']}
write_spef /tmp/design.spef
read_spef /tmp/design.spef

set rcx_setup_init [sta::worst_slack -max]
set rcx_hold_init [sta::worst_slack -min]
set rcx_hold_r2r_init $rcx_hold_init
set out [with_output_to_variable rpt_hi {{report_checks -path_delay min -from [all_registers] -to [all_registers] -digits 3}}]
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt_hi -> hrslk]}} {{
  set rcx_hold_r2r_init $hrslk
}}
puts [format "RCX_INITIAL_STA setup_wns=%.3f hold_wns=%.3f hold_r2r=%.3f" $rcx_setup_init $rcx_hold_init $rcx_hold_r2r_init]
if {{$rcx_hold_init < {hold_min:.3f} || $rcx_hold_r2r_init < {hold_min:.3f}}} {{
  puts "=== STAGE: POST_ROUTE_ECO_HOLD ==="
  repair_timing -hold -hold_margin {hold_m:.3f} -max_buffer_percent 50 -allow_setup_violations
  global_route -start_incremental -allow_congestion
  detailed_placement
  check_placement -verbose
  global_route -end_incremental -allow_congestion
  detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1
  extract_parasitics -ext_model_file {pdk['rcx_rules']}
  write_spef /tmp/design.spef
  read_spef /tmp/design.spef
}}

puts "=== STAGE: EXPORT_ARTIFACTS ==="
write_def /tmp/out/{macro_name}.def
write_verilog /tmp/out/{macro_name}_post_route.v

puts "=== STAGE: POST_ROUTE_REPORTS ==="
set fp [open /tmp/out/timing_setup.rpt w]
set out [with_output_to_variable rpt_r2r {{report_checks -path_delay max -from [all_registers] -to [all_registers] -fields {{slew cap input_pins fanout}} -digits 3}}]
set out [with_output_to_variable rpt_all {{report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp "=== REGISTER-TO-REGISTER SETUP CRITICAL PATH ==="
puts $fp $rpt_r2r
puts $fp "\\n=== FULL-DESIGN SETUP CRITICAL PATH ==="
puts $fp $rpt_all
close $fp

set fp [open /tmp/out/timing_hold.rpt w]
set out [with_output_to_variable rpt_hld_r2r {{report_checks -path_delay min -from [all_registers] -to [all_registers] -digits 3}}]
set out [with_output_to_variable rpt_hld_all {{report_checks -path_delay min -digits 3}}]
puts $fp "=== REGISTER-TO-REGISTER HOLD CRITICAL PATH ==="
puts $fp $rpt_hld_r2r
puts $fp "\\n=== FULL-DESIGN HOLD CRITICAL PATH ==="
puts $fp $rpt_hld_all
close $fp

set fp [open /tmp/out/clock_skew.rpt w]
set out [with_output_to_variable rpt_sk_s {{report_clock_skew -setup}}]
set out [with_output_to_variable rpt_sk_h {{report_clock_skew -hold}}]
puts $fp "=== SETUP CLOCK SKEW ==="
puts $fp $rpt_sk_s
puts $fp "\\n=== HOLD CLOCK SKEW ==="
puts $fp $rpt_sk_h
close $fp

set fp [open /tmp/out/area.rpt w]
set out [with_output_to_variable rpt_area {{report_design_area}}]
set die [$block getDieArea]
set core [$block getCoreArea]
set die_w [expr {{([$die xMax] - [$die xMin]) / double($dbu)}}]
set die_h [expr {{([$die yMax] - [$die yMin]) / double($dbu)}}]
set core_w [expr {{([$core xMax] - [$core xMin]) / double($dbu)}}]
set core_h [expr {{([$core yMax] - [$core yMin]) / double($dbu)}}]
set die_um2 [expr {{$die_w * $die_h}}]
set nff [llength [all_registers]]
set ninst [llength [$block getInsts]]
set nnets [llength [$block getNets]]
puts $fp $rpt_area
puts $fp [format "Die dimensions : %.2f um x %.2f um (%.5f mm^2)" $die_w $die_h [expr {{$die_um2/1e6}}]]
puts $fp [format "Core dimensions: %.2f um x %.2f um" $core_w $core_h]
puts $fp [format "Instances      : %d (Registers/FFs: %d)" $ninst $nff]
puts $fp [format "Nets           : %d" $nnets]
close $fp

set fp [open /tmp/out/power.rpt w]
set out [with_output_to_variable rpt_pwr {{report_power}}]
puts $fp $rpt_pwr
close $fp

set post_wns [sta::worst_slack -max]
set post_tns [sta::total_negative_slack -max]
set hold_wns [sta::worst_slack -min]
set hold_tns [sta::total_negative_slack -min]
set hold_r2r "N/A"
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt_hld_r2r -> hr2r]}} {{
  set hold_r2r [format "%.3f" $hr2r]
}}
set post_all [format "%.3f" [expr {{{per} - $post_wns}}]]
set post_r2r "N/A"; set startp "N/A"; set endp "N/A"
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt_r2r -> rslk]}} {{
  set post_r2r [format "%.3f" [expr {{{per} - $rslk}}]]
  regexp {{Startpoint:\\s*(\\S+)}} $rpt_r2r -> startp
  regexp {{Endpoint:\\s*(\\S+)}} $rpt_r2r -> endp
}}
set cell_um2 0; set final_util 0
regexp {{Design area ([0-9.]+) u[m]?\\^2 ([0-9.]+)%}} $rpt_area -> cell_um2 final_util
set pi 0; set ps 0; set pl 0; set pt 0
regexp {{Total\\s+([0-9.eE+-]+)\\s+([0-9.eE+-]+)\\s+([0-9.eE+-]+)\\s+([0-9.eE+-]+)}} $rpt_pwr -> pi ps pl pt
set sk_s "0.00"
regexp {{([0-9.-]+)\\s+setup skew}} $rpt_sk_s -> sk_s
puts [format "PNR_SUMMARY %s|%s|%d|%d|%d|%.1f|%.2f|%.2f|%.1f|%.1f|%.3f|%s|%s|%.3f|%.3f|%.3f|%.3f|%.3f|%s|%.4f|%.4f|%.6f|%.4f|%s->%s|%s" \\
  {macro_name} {pdk_name} $ninst $nff $nnets $cell_um2 $die_w $die_h $die_um2 $final_util \\
  [expr {{{per} - $pre_wns}}] $grt_r2r $post_r2r $post_all $post_wns $post_tns $hold_wns $hold_tns $sk_s \\
  [expr {{$pi*1000.0}}] [expr {{$ps*1000.0}}] [expr {{$pl*1000.0}}] [expr {{$pt*1000.0}}] \\
  $startp $endp $hold_r2r]
"""

    work_dir = tied_v.parent
    (work_dir / "pnr.tcl").write_text(tcl)

    container_cmd = f"""set -o pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl > /tmp/out/openroad.log 2>&1
RC=$?
if [ -f /tmp/out/{macro_name}.def ]; then gzip -9 -f /tmp/out/{macro_name}.def; fi
if [ -f /tmp/out/{macro_name}_post_route.v ]; then gzip -9 -f /tmp/out/{macro_name}_post_route.v; fi
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
exit $RC
"""
    cmd = base_pnr.docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        base_pnr.ORFS_IMAGE,
        "bash", "-c", container_cmd,
    ]

    t0 = time.time()
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=macro["timeout_s"],
    )
    dt = time.time() - t0

    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if idx < 0:
        err_txt = (proc.stdout + proc.stderr).decode("utf-8", "replace")[-1000:]
        raise RuntimeError(f"OpenROAD failed before export ({macro_name}/{pdk_name}): {err_txt}")

    tar_bytes = proc.stdout[idx + len(marker) :]
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(tar_bytes)
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)

    for gz_name in (f"{macro_name}.def.gz", f"{macro_name}_post_route.v.gz"):
        gz_path = out_dir / gz_name
        if gz_path.is_file():
            raw = gzip.decompress(gz_path.read_bytes())
            xz_path = gz_path.with_suffix(".xz")
            xz_path.write_bytes(
                lzma.compress(raw, format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
            )
            gz_path.unlink()

    log_path = out_dir / "openroad.log"
    log = log_path.read_text(errors="replace") if log_path.is_file() else ""
    m = re.search(r"^PNR_SUMMARY (.+)$", log, re.MULTILINE)
    if not m:
        err = "\n".join(l for l in log.splitlines() if "ERROR" in l or "Error" in l)[-600:]
        raise RuntimeError(f"OpenROAD did not reach PNR_SUMMARY ({macro_name}/{pdk_name}): {err}")

    parts = m.group(1).split("|")
    (
        _, _, ninst, nff, nnets, cell_um2, die_w, die_h, die_um2, util_pct,
        pre_ns, grt_r2r, post_r2r, post_all, post_wns, post_tns,
        hold_wns, hold_tns, skew_s, pi, ps, pl, pt, crit_path,
    ) = parts[:24]
    hold_r2r = parts[24] if len(parts) > 24 else "N/A"

    m_wl = re.findall(r"Total wire length = (\d+) um", log)
    wl_um = int(m_wl[-1]) if m_wl else None
    wl_by_layer: dict[str, int] = {}
    last_drt_idx = log.rfind("[INFO DRT-0198] Complete detail routing.")
    drt_tail = log[last_drt_idx:] if last_drt_idx >= 0 else log
    for lyr_m in re.finditer(r"Total wire length on LAYER (\S+) = (\d+) um", drt_tail):
        wl_by_layer[lyr_m.group(1)] = int(lyr_m.group(2))
    m_vias = re.findall(r"Total number of vias = (\d+)", log)
    vias = int(m_vias[-1]) if m_vias else None
    m_drc = re.findall(r"Number of violations = (\d+)", log)
    drc_cnt = int(m_drc[-1]) if m_drc else None
    m_rcx = re.findall(r"Extract (\d+) nets, (\d+) rsegs, (\d+) caps, (\d+) ccs", log)
    rcx_last = m_rcx[-1] if m_rcx else None
    m_pins = re.search(
        r"PIN_PLACED WEST=(\d+) EAST=(\d+) NORTH=(\d+) SOUTH=(\d+) TOTAL=(\d+)", log
    )

    drt_drc_file = out_dir / "drt.drc"
    drt_drc_txt = drt_drc_file.read_text(errors="replace").strip() if drt_drc_file.is_file() else ""
    drc_lines = [
        f"# TritonRoute Detailed Route DRC Signoff -- {macro_name} ({pdk['display']})",
        f"Routing layers       : {pdk['min_layer']}-{pdk['max_layer']} (clock: {pdk['min_clk_layer']}-{pdk['max_layer']})",
        f"Final DRC violations : {drc_cnt}",
        f"Total wire length    : {wl_um} um ({wl_um/1000.0:.3f} mm)" if wl_um is not None else "Total wire length    : N/A",
        f"Total vias           : {vias}" if vias is not None else "Total vias           : N/A",
    ]
    if wl_by_layer:
        drc_lines.append("Wirelength by layer  : " + ", ".join(f"{k}={v} um" for k, v in wl_by_layer.items()))
    drc_lines.append(
        f"DRT violation log    : {'CLEAN (0 violations)' if (drc_cnt == 0 and not drt_drc_txt) else drt_drc_txt[:400]}"
    )
    (out_dir / "drc.rpt").write_text("\n".join(drc_lines) + "\n")
    if drt_drc_file.is_file():
        drt_drc_file.unlink()

    rcx_lines = [
        f"# OpenRCX Parasitic Extraction Summary -- {macro_name} ({pdk['display']})",
        f"Extraction rules file: {pdk['rcx_rules']}",
    ]
    if rcx_last:
        rcx_lines.append(
            f"Extracted parasitics : {rcx_last[0]} nets, {rcx_last[1]} rsegs, "
            f"{rcx_last[2]} ground caps, {rcx_last[3]} coupling caps"
        )
    (out_dir / "rcx_summary.rpt").write_text("\n".join(rcx_lines) + "\n")

    with gzip.open(out_dir / "openroad.log.gz", "wb") as gz:
        gz.write(log.encode("utf-8"))
    log_path.unlink()

    pins_rpt = out_dir / "pins.rpt"
    if pins_rpt.is_file():
        with gzip.open(out_dir / "pins.rpt.gz", "wb") as gz:
            gz.write(pins_rpt.read_bytes())
        pins_rpt.unlink()

    post_r2r_f = float(post_r2r) if post_r2r != "N/A" else None
    grt_r2r_f = float(grt_r2r) if grt_r2r != "N/A" else None
    post_all_f = float(post_all)
    crit_ns = post_r2r_f if post_r2r_f is not None else post_all_f
    fmax_mhz = round(1000.0 / crit_ns, 1) if (crit_ns and crit_ns > 0) else None
    pin_counts = (
        {
            "west": int(m_pins.group(1)),
            "east": int(m_pins.group(2)),
            "north": int(m_pins.group(3)),
            "south": int(m_pins.group(4)),
            "total": int(m_pins.group(5)),
        }
        if m_pins
        else {}
    )

    return {
        "macro": macro_name,
        "module": mod,
        "params": macro["params"],
        "role": macro["role"],
        "pdk": pdk_name,
        "pdk_display": pdk["display"],
        "corner": pdk["corner"],
        "vdd_v": pdk["vdd_v"],
        "nand2_cell": pdk["nand2_cell"],
        "nand2_um2": pdk["nand2_um2"],
        "pnr_time_s": round(dt, 1),
        "instances": int(ninst),
        "ff_count": int(nff),
        "nets": int(nnets),
        "cell_area_um2": round(float(cell_um2), 1),
        "cell_kge": round(float(cell_um2) / (pdk["nand2_um2"] * 1000.0), 2),
        "die_w_um": round(float(die_w), 2),
        "die_h_um": round(float(die_h), 2),
        "die_area_um2": round(float(die_um2), 1),
        "die_area_mm2": round(float(die_um2) / 1e6, 5),
        "final_util_pct": round(float(util_pct), 1),
        "pins": pin_counts,
        "sdc_period_ns": per,
        "sdc_freq_mhz": round(1000.0 / per, 1),
        "pre_route_ns": round(float(pre_ns), 3),
        "grt_r2r_ns": grt_r2r_f,
        "post_r2r_ns": post_r2r_f,
        "post_all_ns": post_all_f,
        "post_fmax_mhz": fmax_mhz,
        "setup_wns_ns": round(float(post_wns), 3),
        "setup_tns_ns": round(float(post_tns), 3),
        "hold_wns_ns": round(float(hold_wns), 3),
        "hold_r2r_wns_ns": round(float(hold_r2r), 3) if hold_r2r != "N/A" else None,
        "hold_tns_ns": round(float(hold_tns), 3),
        "clk_skew_setup_ns": round(float(skew_s), 3),
        "wirelength_um": wl_um,
        "wirelength_mm": round(wl_um / 1000.0, 3) if wl_um is not None else None,
        "wirelength_by_layer_um": wl_by_layer,
        "routing_layers": f"{pdk['min_layer']}-{pdk['max_layer']}",
        "total_vias": vias,
        "drc_violations": drc_cnt,
        "rcx_nets": int(rcx_last[0]) if rcx_last else None,
        "rcx_rsegs": int(rcx_last[1]) if rcx_last else None,
        "rcx_caps": int(rcx_last[2]) if rcx_last else None,
        "rcx_coupling_caps": int(rcx_last[3]) if rcx_last else None,
        "power_ref_mhz": round(1000.0 / per, 1),
        "internal_mw": round(float(pi), 3),
        "switching_mw": round(float(ps), 3),
        "leakage_mw": round(float(pl), 5),
        "total_mw": round(float(pt), 3),
        "worst_r2r_path": crit_path,
    }


def rebuild_summary(pdk_name: str, stage: str) -> None:
    pdk_dir = WAVE22_DIR / pdk_name
    pdk_dir.mkdir(parents=True, exist_ok=True)
    if stage == "synth-only":
        rows = []
        for mname in WAVE22_MACROS:
            sp = pdk_dir / mname / "synth_precheck.json"
            if sp.is_file():
                rows.append(json.loads(sp.read_text()))
        (pdk_dir / "synth_precheck.json").write_text(
            json.dumps(
                {
                    "pdk": pdk_name,
                    "pdk_display": base_pnr.PDKS[pdk_name]["display"],
                    "corner": base_pnr.PDKS[pdk_name]["corner"],
                    "stage": "yosys_read_slang_precheck",
                    "macros": rows,
                },
                indent=2,
            )
            + "\n"
        )
    else:
        rows = []
        for mname in WAVE22_MACROS:
            mp = pdk_dir / mname / "metrics.json"
            if mp.is_file():
                rows.append(json.loads(mp.read_text()))
        (pdk_dir / "metrics.json").write_text(
            json.dumps(
                {
                    "pdk": pdk_name,
                    "pdk_display": base_pnr.PDKS[pdk_name]["display"],
                    "process": base_pnr.PDKS[pdk_name]["process"],
                    "corner": base_pnr.PDKS[pdk_name]["corner"],
                    "vdd_v": base_pnr.PDKS[pdk_name]["vdd_v"],
                    "nand2_cell": base_pnr.PDKS[pdk_name]["nand2_cell"],
                    "nand2_um2": base_pnr.PDKS[pdk_name]["nand2_um2"],
                    "macros": rows,
                },
                indent=2,
            )
            + "\n"
        )


class PnRSignoffError(RuntimeError):
    """Raised when a post-route PnR run fails fail-closed signoff gates."""

    def __init__(self, message: str, failures: list[str], metrics: dict):
        super().__init__(message)
        self.failures = failures
        self.metrics = metrics


def evaluate_pnr_signoff(metrics: dict) -> list[str]:
    """Fail-closed physical signoff check for OpenROAD + OpenRCX results.

    Returns an empty list on PASS, or a non-empty list of violation strings if
    any gate fails:
      - `drc_violations != 0` (or missing)
      - `setup_wns_ns < 0.0` (or missing)
      - `hold_wns_ns < 0.0` (or missing) or `hold_r2r_wns_ns < 0.0`
      - `rcx_nets <= 0` (or missing)
    """
    failures: list[str] = []

    drc = metrics.get("drc_violations")
    if drc is None or isinstance(drc, bool) or not isinstance(drc, (int, float)) or int(drc) != 0:
        failures.append(f"DRC={drc} (must be 0)")

    s_wns = metrics.get("setup_wns_ns")
    if s_wns is None or isinstance(s_wns, bool) or not isinstance(s_wns, (int, float)) or float(s_wns) < 0.0:
        failures.append(f"setup_WNS={s_wns}ns (must be >= 0.0ns)")

    h_wns = metrics.get("hold_wns_ns")
    if h_wns is None or isinstance(h_wns, bool) or not isinstance(h_wns, (int, float)) or float(h_wns) < 0.0:
        failures.append(f"hold_WNS={h_wns}ns (must be >= 0.0ns)")

    h_r2r = metrics.get("hold_r2r_wns_ns")
    if h_r2r is not None and (isinstance(h_r2r, bool) or not isinstance(h_r2r, (int, float)) or float(h_r2r) < 0.0):
        failures.append(f"hold_r2r_WNS={h_r2r}ns (must be >= 0.0ns)")

    rcx_nets = metrics.get("rcx_nets")
    if rcx_nets is None or isinstance(rcx_nets, bool) or not isinstance(rcx_nets, (int, float)) or int(rcx_nets) <= 0:
        failures.append(f"rcx_nets={rcx_nets} (must be > 0)")

    return failures


def finalize_pnr_metrics(metrics: dict, out_dir: Path | None = None) -> tuple[bool, str, list[str]]:
    """Evaluate signoff, persist metrics.json if out_dir is set, and format status line.

    NEVER formats `P&R OK` when any signoff violation is present.
    """
    failures = evaluate_pnr_signoff(metrics)
    passed = len(failures) == 0
    metrics["signoff_pass"] = passed
    metrics["signoff_failures"] = failures

    if out_dir is not None:
        (out_dir / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")

    status_tag = "P&R OK" if passed else "P&R FAIL"
    line = (
        f"     {status_tag} ({metrics.get('pnr_time_s')}s): die={metrics.get('die_w_um')}x{metrics.get('die_h_um')}um "
        f"({metrics.get('die_area_mm2')}mm2), util={metrics.get('final_util_pct')}%, kGE={metrics.get('cell_kge')}, "
        f"DRC={metrics.get('drc_violations')}, WL={metrics.get('wirelength_mm')}mm, "
        f"rcx_nets={metrics.get('rcx_nets')}, "
        f"post_r2r={metrics.get('post_r2r_ns')}ns (Fmax={metrics.get('post_fmax_mhz')}MHz), "
        f"setup_WNS={metrics.get('setup_wns_ns')}ns, hold_WNS={metrics.get('hold_wns_ns')}ns, "
        f"P={metrics.get('total_mw')}mW @{metrics.get('power_ref_mhz')}MHz"
    )
    if failures:
        line += f" | SIGNOFF_FAILURES: {'; '.join(failures)}"
    return passed, line, failures


def run_neg_controls() -> int:
    """Self-test fail-closed signoff gate against 1 healthy control + 3 injected failure records."""
    healthy_base = {
        "macro": "mosaic_l2_xor_comp",
        "pdk": "ihp_sg13g2",
        "pnr_time_s": 120.0,
        "die_w_um": 2357.95,
        "die_h_um": 2357.95,
        "die_area_mm2": 5.55993,
        "final_util_pct": 22.0,
        "cell_kge": 162.5,
        "drc_violations": 0,
        "wirelength_mm": 11465.793,
        "rcx_nets": 81511,
        "post_r2r_ns": 4.391,
        "post_fmax_mhz": 227.7,
        "setup_wns_ns": 0.284,
        "hold_wns_ns": 0.227,
        "hold_r2r_wns_ns": 0.227,
        "total_mw": 89.1,
        "power_ref_mhz": 100.0,
    }

    print("=== Wave 22 PnR Fail-Closed Signoff Negative-Control Self-Test ===")

    # Positive control: clean signoff record must pass and print P&R OK
    ok_pass, ok_line, ok_fails = finalize_pnr_metrics(dict(healthy_base), out_dir=None)
    if not ok_pass or "P&R OK" not in ok_line or ok_fails:
        print(f"FAIL: healthy control did not pass: {ok_line}", file=sys.stderr)
        return 1
    print(f"  [PASS] healthy_control: {ok_line.strip()}")

    # Three mandatory injected failure records (+ isolated rcx_nets=0 sub-check)
    neg_cases = [
        ("neg1_drc_gt_0", {**healthy_base, "drc_violations": 3}, ["DRC=3"]),
        ("neg2_setup_wns_lt_0", {**healthy_base, "setup_wns_ns": -0.145}, ["setup_WNS=-0.145ns"]),
        (
            "neg3_hold_wns_lt_0_and_rcx_0",
            {**healthy_base, "hold_wns_ns": -0.042, "rcx_nets": 0},
            ["hold_WNS=-0.042ns", "rcx_nets=0"],
        ),
    ]

    caught = 0
    for name, rec, expected_tokens in neg_cases:
        passed, line, fails = finalize_pnr_metrics(dict(rec), out_dir=None)
        joined = " ; ".join(fails)
        tokens_ok = all(tok in joined for tok in expected_tokens)
        if passed or ("P&R OK" in line) or ("P&R FAIL" not in line) or not tokens_ok:
            print(
                f"FAIL: negative control {name!r} escaped signoff gate! passed={passed} line={line}",
                file=sys.stderr,
            )
            return 1
        caught += 1
        print(f"  [CAUGHT {caught}/{len(neg_cases)}] {name}: {line.strip()}")

    # Extra isolated verification that missing/zero RCX alone triggers failure even if DRC/timing pass
    for rcx_val in (0, None):
        rcx_pass, rcx_line, rcx_fails = finalize_pnr_metrics(
            {**healthy_base, "rcx_nets": rcx_val}, out_dir=None
        )
        if rcx_pass or ("P&R OK" in rcx_line) or not any("rcx_nets" in f for f in rcx_fails):
            print(f"FAIL: isolated rcx_nets={rcx_val!r} escaped gate!", file=sys.stderr)
            return 1
    print("  [CAUGHT extra] isolated rcx_nets=0 and rcx_nets=None both rejected (no 'P&R OK')")
    print(
        f"RESULT: {caught}/{len(neg_cases)} injected failure records caught + healthy control PASS (fail-closed verified)."
    )
    return 0


def run_one(
    macro_name: str,
    pdk_name: str,
    stage: str,
    threads: int,
    period_override: float | None = None,
    abc_d_override: int | None = None,
    io_override: float | None = None,
    util_override: float | None = None,
    reuse_synth: bool = False,
) -> dict:
    raw_lib = ensure_local_host_lib(pdk_name)
    host_lib = base_pnr.ensure_filtered_yosys_lib(pdk_name, raw_lib)
    lcu_ks = ensure_local_lcu_ks()
    timing = resolve_timing(
        macro_name,
        pdk_name,
        period_override=period_override,
        abc_d_override=abc_d_override,
        io_override=io_override,
    )

    out_dir = WAVE22_DIR / pdk_name / macro_name
    out_dir.mkdir(parents=True, exist_ok=True)
    sdc_path = out_dir / f"{macro_name}.sdc"
    sdc_path.write_text(make_sdc_text(macro_name, pdk_name, timing))
    (out_dir / "pin_order.cfg").write_text(make_pin_order_text(macro_name))

    stage_dir = STAGE_ROOT / pdk_name / macro_name
    cached_v = stage_dir / f"{macro_name}_synth_tied.v"
    cached_json = out_dir / "synth_precheck.json"
    can_reuse = (
        reuse_synth
        and stage == "full"
        and abc_d_override is None
        and cached_v.is_file()
        and cached_json.is_file()
    )

    print(
        f"\n[{pdk_name}] === {macro_name} (stage={stage}, target={1000.0/timing['period_ns']:.1f}MHz / "
        f"{timing['period_ns']:.3f}ns, abc -D {timing['abc_d_ps']}ps) ===",
        flush=True,
    )
    if can_reuse:
        shutil.copy2(sdc_path, stage_dir / sdc_path.name)
        syn = json.loads(cached_json.read_text())
        syn["tied_v"] = str(cached_v)
        eff_util = compute_safe_util(
            macro_name, pdk_name, syn["synth_area_um2"], syn["io_port_bits"], util_override
        )
        syn["recommended_util_pct"] = eff_util
        print(
            f"  1) Reusing staged Yosys netlist ({cached_v.name}): {syn['synth_cells']} cells, "
            f"{syn['synth_area_um2']:.1f} um^2 ({syn['synth_kge']} kGE), io_bits={syn['io_port_bits']}, safe_util={eff_util:.1f}%",
            flush=True,
        )
    else:
        if stage_dir.exists():
            shutil.rmtree(stage_dir)
        stage_dir.mkdir(parents=True, exist_ok=True)
        shutil.copy2(sdc_path, stage_dir / sdc_path.name)
        print("  1) Host Yosys read_slang (workers=1, 0 $dlatch/$mod/$div) + Kogge-Stone LCU + abc + hilomap...", flush=True)
        syn = run_yosys_synth(macro_name, pdk_name, stage_dir, host_lib, lcu_ks, timing)
        eff_util = compute_safe_util(
            macro_name, pdk_name, syn["synth_area_um2"], syn["io_port_bits"], util_override
        )
        syn["recommended_util_pct"] = eff_util
        syn_pub = {k: v for k, v in syn.items() if k != "tied_v"}
        (out_dir / "synth_precheck.json").write_text(json.dumps(syn_pub, indent=2) + "\n")
        print(
            f"     synth OK ({syn['synth_time_s']}s): {syn['synth_cells']} cells, "
            f"{syn['synth_area_um2']:.1f} um^2 ({syn['synth_kge']} kGE, {syn['synth_seq_pct']}% seq), "
            f"io_bits={syn['io_port_bits']}, safe_util={eff_util:.1f}%",
            flush=True,
        )

    if stage == "synth-only":
        return {k: v for k, v in syn.items() if k != "tied_v"}

    print(
        f"  2) OpenROAD + OpenRCX SPEF P&R (THREADS={threads}, util={eff_util:.1f}%)...",
        flush=True,
    )
    metrics = run_openroad_pnr(
        macro_name=macro_name,
        pdk_name=pdk_name,
        tied_v=Path(syn["tied_v"]),
        sdc_path=stage_dir / sdc_path.name,
        out_dir=out_dir,
        timing=timing,
        eff_util=eff_util,
        threads=threads,
    )
    metrics["synth_time_s"] = syn["synth_time_s"]
    metrics["synth_cells"] = syn["synth_cells"]
    metrics["synth_area_um2"] = syn["synth_area_um2"]
    metrics["synth_seq_pct"] = syn["synth_seq_pct"]

    passed, status_line, failures = finalize_pnr_metrics(metrics, out_dir=out_dir)
    print(status_line, flush=True)
    if not passed:
        raise PnRSignoffError(
            f"Signoff FAILED for {macro_name} [{pdk_name}]: {'; '.join(failures)}",
            failures=failures,
            metrics=metrics,
        )
    return metrics


def main() -> int:
    ap = argparse.ArgumentParser(
        description="MosaicRV Wave 22 Cluster Macro PnR Runner (IHP SG13G2 & Nangate45)"
    )
    ap.add_argument("--pdk", choices=["ihp_sg13g2", "nangate45", "all"], default="all")
    ap.add_argument("--macro", default="all", help="Macro name, comma-separated list, or 'all'")
    ap.add_argument(
        "--stage",
        choices=["synth-only", "full"],
        default="synth-only",
        help="synth-only = host Yosys pre-PnR check only (zero Docker); full = complete OpenROAD+OpenRCX PnR",
    )
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--period", type=float, default=None)
    ap.add_argument("--abc-d", type=int, default=None)
    ap.add_argument("--io", type=float, default=None)
    ap.add_argument("--util", type=float, default=None)
    ap.add_argument("--reuse-synth", action="store_true", help="Reuse staged Yosys netlist if present")
    ap.add_argument(
        "--test-neg-controls",
        action="store_true",
        help="Run fail-closed signoff negative controls (DRC>0, setup_WNS<0, hold_WNS<0/missing RCX) without Docker",
    )
    args = ap.parse_args()

    if args.test_neg_controls:
        return run_neg_controls()

    pdks = list(WAVE22_PDKS) if args.pdk == "all" else [args.pdk]
    if args.macro == "all":
        macros = list(WAVE22_MACROS.keys())
    else:
        macros = [m.strip() for m in args.macro.split(",") if m.strip()]
        for m in macros:
            if m not in WAVE22_MACROS:
                raise SystemExit(f"Unknown Wave 22 macro: {m!r} (valid: {list(WAVE22_MACROS)})")

    signoff_errors: list[str] = []
    for pdk_name in pdks:
        for mname in macros:
            try:
                run_one(
                    macro_name=mname,
                    pdk_name=pdk_name,
                    stage=args.stage,
                    threads=args.threads,
                    period_override=args.period,
                    abc_d_override=args.abc_d,
                    io_override=args.io,
                    util_override=args.util,
                    reuse_synth=args.reuse_synth,
                )
            except PnRSignoffError as exc:
                signoff_errors.append(str(exc))
                print(f"ERROR: {exc}", file=sys.stderr, flush=True)
            finally:
                rebuild_summary(pdk_name, args.stage)
    if signoff_errors:
        print(
            f"\nFAIL-CLOSED: {len(signoff_errors)} macro signoff run(s) failed; refusing exit 0.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
