#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
MosaicRV Wave 23 Track 23-C -- Synchronous Open-Source Full-Flow PnR Showcase
for 4 Brand-New Wave 22 Flagship RTL Macros:
  1. `mosaic_chimera_vm_fetch`  (BEAT_BYTES=8, QUEUE_BYTES=32)
  2. `mosaic_aux6_rename`       (NUM_THREADS=2, PHYS_AUX_N=16, BR_CKPTS=8)
  3. `mosaic_smt_shared_ctrl`   (NUM_THREADS=2, OCC_W=8, STARVE_MAX=4, BPU_IDX_W=10)
  4. `mosaic_cfi_unit`          (XLEN=64, SS_DEPTH=16 -- Zicfilp + memory-backed Zicfiss)

Targets:
  - IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, 1.20V TT 25C, 7-metal M1-M5+TM1-TM2)
  - Nangate45 (`nangate45`, 1.10V TT 25C, 10-metal metal1-metal10)

Modes:
  - `--stage synth-only`: Host-only pre-PnR elaboration + Yosys `read_slang`
    (strictly single-threaded `workers=1`, asserts zero `$dlatch`/`$mod`/`$div`),
    verifies 0 unmatched and 0 overlapping perimeter pin assignments across all
    scalar port bits, and generates per-macro `.sdc` + `pin_order.cfg` +
    `synth_precheck.json` WITHOUT launching Docker / OpenROAD.
  - `--stage full`: Complete sequential OpenROAD + OpenRCX SPEF flow (1 macro
    at a time, `THREADS=4` default) reusing the canonical PDK recipes from
    `products/w4_chimera_mpu/pnr/scripts/run_130nm_pnr.py` with automatic
    pin-perimeter die-floorplan sizing, 0-DRC TritonRoute closure, post-route
    OpenRCX SPEF hold ECO, and compact `.def.xz` / `_post_route.v.xz` packaging
    (< 10 MiB total committed footprint).
"""

from __future__ import annotations

import argparse
import gzip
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
from pathlib import Path

WAVE23_DIR = Path(__file__).resolve().parent
PNR_ROOT = WAVE23_DIR.parent
PRODUCT_ROOT = PNR_ROOT.parent
REPO_ROOT = PRODUCT_ROOT.parent.parent

sys.path.insert(0, str(PNR_ROOT / "scripts"))
import run_130nm_pnr as base_pnr  # noqa: E402

STAGE_ROOT = Path(
    os.environ.get("MOSAIC_W23_PNR_STAGE", str(Path.home() / ".cache" / "mosaic_w23_pnr_stage"))
)

WAVE23_PDKS = ("ihp_sg13g2", "nangate45")

WAVE23_MACROS: dict[str, dict] = {
    "mosaic_chimera_vm_fetch": {
        "module": "mosaic_chimera_vm_fetch",
        "role": "L1I + I-TLB 16B Sliding Byte-Window Virtual-Memory Chimera Bridge (BEAT_BYTES=8, QUEUE_BYTES=32)",
        "clk": "clk_i",
        "rst_port": "rst_n_i",
        "rst_sync": True,
        "rst_false_path": None,
        "sources": ["archive/rtl_legacy_chimera/mosaic_chimera_vm_fetch.sv"],
        "params": [],
        "no_abc_buf": True,
        "singleton_hilo": True,
        "max_fanout": 16,
        "util": {"ihp_sg13g2": 32.0, "nangate45": 36.0},
        "place_density": {"ihp_sg13g2": 0.48, "nangate45": 0.48},
        "period_ns_per_pdk": {"ihp_sg13g2": 4.000, "nangate45": 1.428},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 2000, "nangate45": 600},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.220},
        "pin_rules": {
            "left": ["^l1i_", "^rsp_", "^page_fault_i$", "^pte_x_ok_i$", "^fault_"],
            "right": ["^native_bypass_o$", "^win_", "^consume_", "^need_more_bytes_i$"],
            "top": ["^nat_", "^flush_i$", "^fence_i_i$", "^smc_inv_"],
            "bottom": [
                "^clk_i$",
                "^rst_n_i$",
                "^mode_key_i",
                "^fetch_en_i$",
                "^pg16k_en_i$",
                "^redirect_",
                "^bpu_",
                "^q_count_o",
                "^inflight_cnt_o",
                "^o_",
            ],
        },
        "timeout_s": 1800,
    },
    "mosaic_aux6_rename": {
        "module": "mosaic_aux6_rename",
        "role": "2-Thread SMT Speculatively Renamed aux6 Condition-Flag Register File (NUM_THREADS=2, PHYS_AUX_N=16, BR_CKPTS=8)",
        "clk": "clk_i",
        "rst_port": "rst_n_i",
        "rst_sync": True,
        "rst_false_path": None,
        "sources": ["rtl/core/backend/mosaic_aux6_rename.sv"],
        "params": ["-GNUM_THREADS=2", "-GPHYS_AUX_N=16", "-GBR_CKPTS=8"],
        "no_abc_buf": True,
        "singleton_hilo": True,
        "max_fanout": 16,
        "util": {"ihp_sg13g2": 32.0, "nangate45": 38.0},
        "place_density": {"ihp_sg13g2": 0.48, "nangate45": 0.50},
        "period_ns_per_pdk": {"ihp_sg13g2": 6.000, "nangate45": 2.000},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 2200, "nangate45": 650},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.220},
        "pin_rules": {
            "left": ["^alloc_"],
            "right": ["^wb_", "^exec_", "^ret_"],
            "top": ["^arch_", "^spec_tag_o", "^free_", "^thread_spec_mask_o"],
            "bottom": ["^clk_i$", "^rst_n_i$", "^ckpt_", "^flush_", "^csr_saux6_"],
        },
        "timeout_s": 1200,
    },
    "mosaic_smt_shared_ctrl": {
        "module": "mosaic_smt_shared_ctrl",
        "role": "2-Way SMT ICOUNT / Anti-Starvation / 0-Cycle RT-Borrow / BPU-XOR Shared Scheduler",
        "clk": "clk_i",
        "rst_port": "rst_n_i",
        "rst_sync": True,
        "rst_false_path": None,
        "sources": ["rtl/core/backend/mosaic_smt_shared_ctrl.sv"],
        "params": [],
        "util": {"ihp_sg13g2": 32.0, "nangate45": 38.0},
        "place_density": {"ihp_sg13g2": 0.48, "nangate45": 0.50},
        "period_ns_per_pdk": {"ihp_sg13g2": 3.600, "nangate45": 1.250},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 1800, "nangate45": 550},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.200},
        "pin_rules": {
            "left": [
                "^t[01]_req_i$",
                "^t[01]_rob_",
                "^t[01]_iq_",
                "^t[01]_grant_i$",
                "^t[01]_trap_",
                "^t[01]_br_",
                "^t[01]_misp_",
                "^global_flush_i$",
                "^grant_fb_en_i$",
            ],
            "right": ["^ren_", "^rob_", "^iq_", "^sq_"],
            "top": ["^bpu_"],
            "bottom": [
                "^clk_i$",
                "^rst_n_i$",
                "^fetch_",
                "^fe_",
                "^rt_",
                "^starve_",
                "^pend_squash_valid_o$",
                "^t[01]_icount_o",
                "^t[01]_starve_cnt_o",
            ],
        },
        "timeout_s": 600,
    },
    "mosaic_cfi_unit": {
        "module": "mosaic_cfi_unit",
        "role": "Control-Flow Integrity Unit: Zicfilp Landing Pad & Memory-Backed Zicfiss Shadow Stack Bus FSM (XLEN=64, SS_DEPTH=16)",
        "clk": "clk",
        "rst_port": "rst_n",
        "rst_sync": False,
        "rst_false_path": "rst_n",
        "sources": ["rtl/core/backend/mosaic_cfi_unit.sv"],
        "params": [],
        "no_abc_buf": True,
        "singleton_hilo": True,
        "max_fanout": 16,
        "util": {"ihp_sg13g2": 32.0, "nangate45": 36.0},
        "place_density": {"ihp_sg13g2": 0.48, "nangate45": 0.48},
        "period_ns_per_pdk": {"ihp_sg13g2": 4.600, "nangate45": 1.500},
        "abc_d_ps_per_pdk": {"ihp_sg13g2": 1800, "nangate45": 550},
        "io_ns_per_pdk": {"ihp_sg13g2": 0.800, "nangate45": 0.200},
        "pin_rules": {
            "left": [
                "^insn_",
                "^lpad_",
                "^reg_x7_",
                "^trap_",
                "^elp_state_o$",
                "^saved_pelp_o$",
                "^ss_amoswap_",
            ],
            "right": ["^ss_bus_en_i$", "^ss_busy_o$", "^ss_op_done_o$", "^ss_mem_"],
            "top": ["^ss_push_", "^ss_popchk_", "^ss_rdp_", "^ss_csr_"],
            "bottom": [
                "^clk$",
                "^rst_n$",
                "^priv_mode_i",
                "^lpe_en_i$",
                "^sse_en_i$",
                "^ssp_o",
                "^mem_access_",
                "^pte_is_shadow_stack_i$",
                "^cfi_exc_",
            ],
        },
        "timeout_s": 1800,
    },
}


def resolve_timing(
    macro_name: str,
    pdk_name: str,
    period_override: float | None = None,
    abc_d_override: int | None = None,
    io_override: float | None = None,
) -> dict:
    macro = WAVE23_MACROS[macro_name]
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
    macro = WAVE23_MACROS[macro_name]
    pdk = base_pnr.PDKS[pdk_name]
    clk = macro["clk"]
    rst = macro.get("rst_false_path")
    rst_port = macro.get("rst_port", rst or "")
    rst_sync = bool(macro.get("rst_sync", False))
    per = timing["period_ns"]
    iod = timing["io_ns"]
    max_fo = macro.get("max_fanout", pdk["max_fanout"])
    param_str = " ".join(macro["params"]) if macro["params"] else "default"
    if rst_sync or not rst:
        rst_line = (
            f"# Synchronous reset ({rst_port}) is fully timing-constrained via set_input_delay above "
            f"(ZERO set_false_path)."
        )
    else:
        rst_line = (
            f"# Asynchronous active-low reset ({rst_port}) via always_ff @(posedge {clk} or negedge {rst_port})\n"
            f"set_false_path -from [get_ports {rst}]"
        )
    return f"""# ============================================================================
# {pdk['display']} Signoff Timing Constraints ({pdk['corner']})
# Wave 23 Showcase Macro (Wave 22 RTL): {macro_name} ({param_str})
# Signoff Clock: {1000.0/per:.1f} MHz ({per:.3f} ns period)
# ============================================================================

create_clock -name clk -period {per:.3f} [get_ports {clk}]
set_clock_uncertainty -setup {pdk['clk_unc_setup_ns']:.3f} [get_clocks clk]
set_clock_uncertainty -hold  {pdk['clk_unc_hold_ns']:.3f} [get_clocks clk]
set_clock_transition {pdk['clk_slew_ns']:.3f} [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  {iod:.3f} -clock clk $non_clk_inputs
set_output_delay {iod:.3f} -clock clk [all_outputs]

{rst_line}

set_driving_cell -lib_cell {pdk['drive_cell']} -pin {pdk['drive_pin']} $non_clk_inputs
set_load {pdk['out_load_pf']:.3f} [all_outputs]
set_max_fanout {max_fo} [current_design]
set_max_transition {pdk['max_slew_ns']:.2f} [current_design]
"""


def make_pin_order_text(macro_name: str) -> str:
    macro = WAVE23_MACROS[macro_name]
    rules = macro["pin_rules"]
    param_str = " ".join(macro["params"]) if macro["params"] else "default"
    edge_labels = [("left", "#W"), ("right", "#E"), ("top", "#N"), ("bottom", "#S")]
    lines = [
        f"# 4-Edge Perimeter Pin Order Specification -- {macro_name}",
        f"# Role: {macro['role']}",
        f"# Parameters: {param_str}",
        "",
    ]
    for edge, tag in edge_labels:
        lines.append(tag)
        for pat in rules.get(edge, []):
            lines.append(pat.lstrip("^").rstrip("$") if pat.endswith("$") else pat.lstrip("^") + ".*")
        lines.append("")
    return "\n".join(lines)


def _edge_regex_pattern(pats: list[str]) -> str:
    return "|".join(f"({p if p.endswith('$') else p + '.*'})" for p in pats)


def build_pin_constraint_tcl(macro_name: str) -> str:
    rules = WAVE23_MACROS[macro_name]["pin_rules"]
    lines = []
    for edge in ("left", "right", "top", "bottom"):
        pats = rules.get(edge, [])
        if not pats:
            lines.append(f"set edge_{edge} {{}}")
            continue
        rx = _edge_regex_pattern(pats)
        lines.append(f"set edge_{edge} [get_ports -quiet -regexp {{{rx}}}]")
    lines += [
        "set total_ports [llength [get_ports *]]",
        "set assigned_ports [expr {[llength $edge_left] + [llength $edge_right] + [llength $edge_top] + [llength $edge_bottom]}]",
        "set unmatched_ports [expr {$total_ports - $assigned_ports}]",
        'puts [format "PIN_GROUPS left=%d right=%d top=%d bottom=%d total=%d unmatched=%d" [llength $edge_left] [llength $edge_right] [llength $edge_top] [llength $edge_bottom] $total_ports $unmatched_ports]',
        'if {$unmatched_ports != 0} { error "Pin order mismatch: unmatched_ports=$unmatched_ports (total=$total_ports assigned=$assigned_ports)" }',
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


def _extract_verilog_scalar_ports(v_path: Path) -> list[str]:
    """Expand top-level Verilog port declarations into exact OpenROAD BTerm scalar names."""
    scalar_ports: list[str] = []
    for line in v_path.read_text(errors="replace").splitlines():
        s = line.strip()
        if s.startswith(("input ", "output ", "inout ")):
            m_bus = re.match(
                r"^(?:input|output|inout)\s+\[\s*(\d+)\s*:\s*(\d+)\s*\]\s+(\S+?)\s*;\s*$",
                s,
            )
            if m_bus:
                hi, lo, name = int(m_bus.group(1)), int(m_bus.group(2)), m_bus.group(3)
                step = 1 if lo <= hi else -1
                for idx in range(lo, hi + step, step):
                    scalar_ports.append(f"{name}[{idx}]")
                continue
            m_bit = re.match(r"^(?:input|output|inout)\s+(\S+?)\s*;\s*$", s)
            if m_bit:
                scalar_ports.append(m_bit.group(1))
        elif s.startswith("endmodule"):
            break
    return scalar_ports


def verify_pin_order(macro_name: str, v_path: Path) -> dict:
    """Assert every scalar port bit matches exactly one edge (0 unmatched, 0 multi-matched)."""
    rules = WAVE23_MACROS[macro_name]["pin_rules"]
    edge_re = {
        edge: re.compile(_edge_regex_pattern(pats)) if pats else None
        for edge, pats in rules.items()
    }
    scalar_ports = _extract_verilog_scalar_ports(v_path)
    counts = {"west": 0, "east": 0, "north": 0, "south": 0}
    edge_map = {"left": "west", "right": "east", "top": "north", "bottom": "south"}
    unmatched: list[str] = []
    multi: list[tuple[str, list[str]]] = []

    for pname in scalar_ports:
        hits = [edge for edge, rx in edge_re.items() if rx is not None and rx.search(pname)]
        if len(hits) == 0:
            unmatched.append(pname)
        elif len(hits) > 1:
            multi.append((pname, hits))
        else:
            counts[edge_map[hits[0]]] += 1

    if unmatched or multi:
        msg = [f"Pin-order verification failed for {macro_name}:"]
        if unmatched:
            msg.append(f"  unmatched ({len(unmatched)}): {unmatched[:12]}")
        if multi:
            msg.append(f"  multi-matched ({len(multi)}): {multi[:12]}")
        raise RuntimeError("\n".join(msg))

    return {
        "west": counts["west"],
        "east": counts["east"],
        "north": counts["north"],
        "south": counts["south"],
        "total": len(scalar_ports),
        "unmatched_pins": 0,
        "multi_matched_pins": 0,
    }


def run_yosys_synth(
    macro_name: str,
    pdk_name: str,
    work_dir: Path,
    host_lib: Path,
    lcu_ks: Path,
    timing: dict,
) -> dict:
    """Strictly single-threaded (workers=1) host Yosys read_slang synthesis & hygiene check."""
    macro = WAVE23_MACROS[macro_name]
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
    m_ports = re.search(
        r"(?:Number of wire bits:\s*(\d+)|^\s*(\d+)\s+(?:-\s+)?wire bits\s*$)",
        tail,
        re.MULTILINE,
    )

    pin_check = verify_pin_order(macro_name, tied_v)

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
        "io_port_bits": pin_check["total"],
        "pin_order_check": pin_check,
        "wire_bits": (
            int(m_ports.group(1) or m_ports.group(2)) if m_ports else 0
        ),
        "zero_dlatch_mod_div": True,
        "tied_v": str(tied_v),
    }


def compute_safe_util(
    macro_name: str,
    pdk_name: str,
    synth_area_um2: float,
    io_port_bits: int,
    pin_order_check: dict | None = None,
    util_override: float | None = None,
) -> float:
    """Compute floorplan utilization guaranteeing ample perimeter pin tracks on every edge."""
    macro = WAVE23_MACROS[macro_name]
    target_util = util_override if util_override is not None else macro["util"][pdk_name]
    pitch_um = 0.65 if pdk_name == "ihp_sg13g2" else 0.55
    if pin_order_check:
        max_edge_pins = float(
            max(
                32,
                pin_order_check["west"],
                pin_order_check["east"],
                pin_order_check["north"],
                pin_order_check["south"],
            )
        )
    else:
        max_edge_pins = max(32.0, io_port_bits * 0.42)
    min_core_side_um = max(80.0, max_edge_pins * pitch_um + 32.0)
    min_core_area_um2 = min_core_side_um * min_core_side_um
    pin_limited_util = (synth_area_um2 / min_core_area_um2) * 100.0
    eff_util = min(target_util, max(3.0, round(pin_limited_util, 1)))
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
    macro = WAVE23_MACROS[macro_name]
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

puts "=== STAGE: OPENRCX ==="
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

    for rpt_file in out_dir.glob("*.rpt"):
        cleaned = "\n".join(line.rstrip() for line in rpt_file.read_text(errors="replace").splitlines()).rstrip("\n")
        rpt_file.write_text(cleaned + "\n")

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
        "power_activity_model": "OpenSTA default vectorless switching activity (0.10 toggle/period, no VCD/SAIF)",
        "internal_mw": round(float(pi), 3),
        "switching_mw": round(float(ps), 3),
        "leakage_mw": round(float(pl), 5),
        "total_mw": round(float(pt), 3),
        "worst_r2r_path": crit_path,
    }


def check_pnr_signoff_gate(metrics: dict) -> list[str]:
    """Hardened Astra §5 signoff gate: fail loudly on any DRC, timing, or OpenRCX defect."""
    errs: list[str] = []
    drc = metrics.get("drc_violations")
    if drc is None or drc > 0:
        errs.append(f"drc_violations={drc} (required == 0)")
    swns = metrics.get("setup_wns_ns")
    stns = metrics.get("setup_tns_ns")
    if swns is None or swns < 0.0:
        errs.append(f"setup_wns_ns={swns} (required >= 0.0)")
    if stns is None or stns < 0.0:
        errs.append(f"setup_tns_ns={stns} (required >= 0.0)")
    hwns = metrics.get("hold_wns_ns")
    htns = metrics.get("hold_tns_ns")
    if hwns is None or hwns < 0.0:
        errs.append(f"hold_wns_ns={hwns} (required >= 0.0)")
    if htns is None or htns < 0.0:
        errs.append(f"hold_tns_ns={htns} (required >= 0.0)")
    rcx_nets = metrics.get("rcx_nets")
    if rcx_nets is None or rcx_nets <= 0:
        errs.append(f"rcx_nets={rcx_nets} (required > 0, OpenRCX SPEF extraction mandatory)")
    return errs


def run_neg_controls() -> int:
    """Self-test Astra §5 fail-closed signoff gate via real CLI invocations + SDC sync-reset audit."""
    base_pass = {
        "macro": "synthetic_control",
        "pdk": "ihp_sg13g2",
        "drc_violations": 0,
        "setup_wns_ns": 0.125,
        "setup_tns_ns": 0.0,
        "hold_wns_ns": 0.085,
        "hold_tns_ns": 0.0,
        "rcx_nets": 1024,
    }
    cases = [
        ("POS_CLEAN", base_pass, 0),
        ("NEG_DRC_GT_0", {**base_pass, "drc_violations": 3}, 1),
        ("NEG_SETUP_WNS_LT_0", {**base_pass, "setup_wns_ns": -0.045, "setup_tns_ns": -0.120}, 1),
        ("NEG_HOLD_WNS_LT_0", {**base_pass, "hold_wns_ns": -0.015, "hold_tns_ns": -0.030}, 1),
        ("NEG_RCX_NETS_EQ_0", {**base_pass, "rcx_nets": 0}, 1),
    ]

    caught = 0
    neg_total = 0
    with tempfile.TemporaryDirectory(prefix="w23_pnr_negctl_") as td:
        for name, payload, expected_rc in cases:
            jp = Path(td) / f"{name}.json"
            jp.write_text(json.dumps(payload, indent=2) + "\n")
            proc = subprocess.run(
                [sys.executable, str(Path(__file__).resolve()), "--check-metrics-json", str(jp)],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            ok = (proc.returncode == expected_rc)
            if expected_rc != 0:
                neg_total += 1
                if proc.returncode != 0:
                    caught += 1
            status = "PASS" if ok else "FAIL"
            print(
                f"  [{status}] {name}: rc={proc.returncode} (expected {expected_rc}) | {proc.stdout.strip()}",
                flush=True,
            )
            if not ok:
                return 1

    # Audit every generated SDC for synchronous-reset macros: ZERO bogus set_false_path allowed.
    sdc_checked = 0
    for pdk_name in WAVE23_PDKS:
        for mname, macro in WAVE23_MACROS.items():
            timing = resolve_timing(mname, pdk_name)
            sdc_txt = make_sdc_text(mname, pdk_name, timing)
            non_comment = [
                ln.strip()
                for ln in sdc_txt.splitlines()
                if ln.strip() and not ln.strip().startswith("#")
            ]
            has_fp = any("set_false_path" in ln for ln in non_comment)
            if macro.get("rst_sync"):
                if has_fp:
                    print(
                        f"  [FAIL] SDC_SYNC_RST_AUDIT: {pdk_name}/{mname} has bogus set_false_path on sync reset!",
                        flush=True,
                    )
                    return 1
            else:
                if not has_fp:
                    print(
                        f"  [FAIL] SDC_ASYNC_RST_AUDIT: {pdk_name}/{mname} missing async-reset false path!",
                        flush=True,
                    )
                    return 1
            sdc_checked += 1

    print(
        f"NEG_CONTROLS PASS: 1/1 positive control passed, {caught}/{neg_total} failure injections caught (non-zero exit), "
        f"{sdc_checked}/{sdc_checked} SDC reset constraints audited clean.",
        flush=True,
    )
    return 0


def rebuild_summary(pdk_name: str, stage: str) -> None:
    pdk_dir = WAVE23_DIR / pdk_name
    pdk_dir.mkdir(parents=True, exist_ok=True)
    if stage == "synth-only":
        rows = []
        for mname in WAVE23_MACROS:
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
        for mname in WAVE23_MACROS:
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

    out_dir = WAVE23_DIR / pdk_name / macro_name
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
            macro_name,
            pdk_name,
            syn["synth_area_um2"],
            syn["io_port_bits"],
            syn.get("pin_order_check"),
            util_override,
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
        print(
            "  1) Host Yosys read_slang (workers=1, 0 $dlatch/$mod/$div) + Kogge-Stone LCU + abc + hilomap + pin check...",
            flush=True,
        )
        syn = run_yosys_synth(macro_name, pdk_name, stage_dir, host_lib, lcu_ks, timing)
        eff_util = compute_safe_util(
            macro_name,
            pdk_name,
            syn["synth_area_um2"],
            syn["io_port_bits"],
            syn.get("pin_order_check"),
            util_override,
        )
        syn["recommended_util_pct"] = eff_util
        syn_pub = {k: v for k, v in syn.items() if k != "tied_v"}
        (out_dir / "synth_precheck.json").write_text(json.dumps(syn_pub, indent=2) + "\n")
        pc = syn["pin_order_check"]
        print(
            f"     synth OK ({syn['synth_time_s']}s): {syn['synth_cells']} cells, "
            f"{syn['synth_area_um2']:.1f} um^2 ({syn['synth_kge']} kGE, {syn['synth_seq_pct']}% seq), "
            f"pins={pc['total']} (W={pc['west']}/E={pc['east']}/N={pc['north']}/S={pc['south']}, "
            f"unmatched={pc['unmatched_pins']}), safe_util={eff_util:.1f}%",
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
    gate_errs = check_pnr_signoff_gate(metrics)
    metrics["signoff_gate_pass"] = len(gate_errs) == 0
    metrics["signoff_gate_errors"] = gate_errs
    (out_dir / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    if gate_errs:
        err_summary = "; ".join(gate_errs)
        print(
            f"     P&R FAILED SIGNOFF GATE ({metrics['pnr_time_s']}s): {err_summary} | "
            f"die={metrics['die_w_um']}x{metrics['die_h_um']}um, util={metrics['final_util_pct']}%, "
            f"DRC={metrics['drc_violations']}, setup_WNS={metrics['setup_wns_ns']}ns, "
            f"hold_WNS={metrics['hold_wns_ns']}ns, rcx_nets={metrics['rcx_nets']}",
            flush=True,
        )
        raise RuntimeError(
            f"PnR signoff gate FAILED for {pdk_name}/{macro_name}: {err_summary}"
        )
    print(
        f"     P&R OK ({metrics['pnr_time_s']}s): die={metrics['die_w_um']}x{metrics['die_h_um']}um "
        f"({metrics['die_area_mm2']}mm2), util={metrics['final_util_pct']}%, kGE={metrics['cell_kge']}, "
        f"DRC={metrics['drc_violations']}, WL={metrics['wirelength_mm']}mm, "
        f"post_r2r={metrics['post_r2r_ns']}ns (Fmax={metrics['post_fmax_mhz']}MHz), "
        f"setup_WNS={metrics['setup_wns_ns']}ns, hold_WNS={metrics['hold_wns_ns']}ns, "
        f"P={metrics['total_mw']}mW @{metrics['power_ref_mhz']}MHz [vectorless]",
        flush=True,
    )
    return metrics


def main() -> int:
    ap = argparse.ArgumentParser(
        description="MosaicRV Wave 23 Showcase PnR Runner for Wave 22 Flagship Macros (IHP SG13G2 & Nangate45)"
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
        "--check-metrics-json",
        type=str,
        default=None,
        help="Validate a metrics.json file against the Astra §5 signoff gate (exits 0 on PASS, 1 on FAIL)",
    )
    ap.add_argument(
        "--test-neg-controls",
        action="store_true",
        help="Run self-test proving DRC>0, setup_WNS<0, hold_WNS<0, and rcx_nets<=0 all fail non-zero",
    )
    args = ap.parse_args()

    if args.test_neg_controls:
        return run_neg_controls()

    if args.check_metrics_json:
        data = json.loads(Path(args.check_metrics_json).read_text())
        errs = check_pnr_signoff_gate(data)
        if errs:
            print(f"SIGNOFF_GATE FAIL: {'; '.join(errs)}")
            return 1
        print(
            f"SIGNOFF_GATE PASS: DRC={data['drc_violations']} "
            f"setup_WNS={data['setup_wns_ns']}ns hold_WNS={data['hold_wns_ns']}ns rcx_nets={data['rcx_nets']}"
        )
        return 0

    pdks = list(WAVE23_PDKS) if args.pdk == "all" else [args.pdk]
    if args.macro == "all":
        macros = list(WAVE23_MACROS.keys())
    else:
        macros = [m.strip() for m in args.macro.split(",") if m.strip()]
        for m in macros:
            if m not in WAVE23_MACROS:
                raise SystemExit(f"Unknown Wave 23 macro: {m!r} (valid: {list(WAVE23_MACROS)})")

    for pdk_name in pdks:
        for mname in macros:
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
            rebuild_summary(pdk_name, args.stage)
    return 0


if __name__ == "__main__":
    sys.exit(main())
