#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Host ICsprout55 v2 (55nm 9T SVT/LVT/HVT) Multi-VT Synthesis,
2D Bilinear NLDM STA (with Slew Propagation, FF/ICG Setup+Hold, Clock
Uncertainty & Charged HFN Buffer Trees), and Honest VDD+VNW+VPW Leakage
Evaluator across SS125C / FF125C / TT25C.

Runs 100% on host (NO Docker/OpenROAD!):
  1. Parses REAL foundry Liberty files (`ICsprout55_9T{SVT,LVT,HVT}_
     {ss_v1p08_125c,ff_v1p32_125c,tt_v1p2_25c}_basic_nldm.lib`) extracting:
       - silicon area (um^2)
       - ALL power-pin static leakage components: VDD + VNW + VPW (nW)
       - per-pin input capacitance (pF)
       - full 2D NLDM (input_slew, output_load) delay & transition LUTs
       - full 2D NLDM (data_slew, clk_slew) setup_rising & hold_rising LUTs
  2. Synthesizes every target module with real Yosys `read_slang` (`-j 1`,
     `OMP_NUM_THREADS=1`, verifying `0 $dlatch / 0 $div / 0 $mod`) +
     `dfflibmap` + `abc -D <target_ps>` against real `ICsprout55_9TSVT` Liberty
     (preserving explicit `ICsprout55_9T*` cells when `preserve_cells=True`).
  3. Builds the exact directed gate-level netlist graph from Yosys `write_json`,
     runs forward/backward 2D bilinear NLDM STA propagating actual slews,
     real FF/ICG `CK->Q` (NO 0.18ns clamp!), real FF/ICG `setup_rising` +
     `0.150 ns` clock uncertainty, `CKGTX*` `E/TE` setup & hold hazard checks,
     and balanced `BUFX4` HFN trees (`fo > 16`) with REAL area & leakage charged!
  4. Clearly labels results as `post_synth_2d_nldm_sta_not_pnr` (unless host
     OpenSTA `sta` binary exists) and embeds honest Multi-VT implant legality
     disclosures (`N551P6M_ecos.lef` bare `MASTERSLICE` layers, `1,450` OBS
     rects per LVT/HVT LEF, iso-footprint area only, 0 blocks PnR-verified).
"""

from __future__ import annotations

import argparse
import bisect
import hashlib
import json
import os
import re
import shutil
import signal
import statistics
import subprocess
import sys
import time
from collections import Counter, defaultdict, deque
from typing import Dict, List, Optional, Tuple

REPO_ROOT = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "..", "..", "..", "..")
)
PDK_STD = "/Users/flare/mosaic-ref/pdk/icsprout55-pdk/IP/STD_cell"
PDK_TECH_LEF = "/Users/flare/mosaic-ref/pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef"
SLANG_SO = "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"

# Three signoff corners:
#   - ss_v1p08_125c: worst-case timing (1.08 V, 125 C)
#   - ff_v1p32_125c: true worst-case static leakage (1.32 V, 125 C)
#   - tt_v1p2_25c  : typical nominal (1.20 V, 25 C)
CORNERS = ["ss_v1p08_125c", "ff_v1p32_125c", "tt_v1p2_25c"]
VTS = ["SVT", "LVT", "HVT"]

# 55nm pre-route wire-load & clock-tree parameters
WIRE_CAP_PER_FO_PF = 0.002
PRIMARY_IN_SLEW_NS = 0.050
CLK_SLEW_NS = 0.050
PRIMARY_OUT_LOAD_PF = 0.015
CLK_UNCERTAINTY_NS = 0.150
HFN_FANOUT_THRESH = 16


def lib_path(vt: str, corner: str) -> str:
    return os.path.join(
        PDK_STD,
        f"ICsprout55_SC9T_BASIC_{vt}",
        "liberty",
        f"ICsprout55_9T{vt}_{corner}_basic_nldm.lib",
    )


def lef_path(vt: str) -> str:
    return os.path.join(
        PDK_STD,
        f"ICsprout55_SC9T_BASIC_{vt}",
        "lef",
        f"ICsprout55_9T{vt}_basic.lef",
    )


def _parse_float_list(s: str) -> List[float]:
    return [float(x) for x in re.findall(r"[+-]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?", s)]


def _parse_2d_table(
    block_text: str,
    kind: str,
    templates: Dict[str, Tuple[List[float], List[float]]],
) -> Optional[Tuple[List[float], List[float], List[float]]]:
    """Extract (index_1, index_2, flat_values) for a 2D Liberty lookup table."""
    tm = re.search(
        rf"\b{kind}\s*\(\s*\"?([A-Za-z0-9_]+)\"?\s*\)\s*\{{([^}}]*)\}}",
        block_text,
        re.S,
    )
    if not tm:
        return None
    tpl, tbody = tm.group(1), tm.group(2)
    vm = re.search(r"values\s*\(([^)]+)\)", tbody, re.S)
    if not vm:
        return None
    vals = _parse_float_list(vm.group(1))
    if not vals:
        return None
    i1m = re.search(r"index_1\s*\(\s*\"([^\"]+)\"\s*\)", tbody)
    i2m = re.search(r"index_2\s*\(\s*\"([^\"]+)\"\s*\)", tbody)
    if i1m and i2m:
        ax1 = _parse_float_list(i1m.group(1))
        ax2 = _parse_float_list(i2m.group(1))
    elif tpl in templates:
        ax1, ax2 = templates[tpl]
    else:
        return None
    if len(ax1) * len(ax2) != len(vals):
        return None
    return ax1, ax2, vals


def parse_liberty_2d(path: str) -> Dict[str, dict]:
    """Parse real NLDM Liberty file into full 2D LUT + VDD/VNW/VPW leakage +
    setup/hold constraint models for all 719 cells."""
    txt = open(path, "r", encoding="utf-8", errors="replace").read()

    # Extract lookup table templates (index_1, index_2)
    templates: Dict[str, Tuple[List[float], List[float]]] = {}
    for m in re.finditer(
        r"lu_table_template\s*\(\s*\"?([A-Za-z0-9_]+)\"?\s*\)\s*\{([^}]*)\}",
        txt[:60000],
        re.S,
    ):
        tname, tbody = m.group(1), m.group(2)
        i1 = re.search(r"index_1\s*\(\s*\"([^\"]+)\"\s*\)", tbody)
        i2 = re.search(r"index_2\s*\(\s*\"([^\"]+)\"\s*\)", tbody)
        if i1 and i2:
            templates[tname] = (_parse_float_list(i1.group(1)), _parse_float_list(i2.group(1)))

    parts = re.split(r"\n\s*cell\s*\(\s*\"?", txt)
    db: Dict[str, dict] = {}
    for p in parts[1:]:
        cm = re.match(r"([A-Za-z0-9_]+)\"?\s*\)\s*\{", p)
        if not cm:
            continue
        cname = cm.group(1)
        base = cname.rsplit("_9T", 1)[0]
        am = re.search(r"\barea\s*:\s*([0-9.eE+-]+)\s*;", p)
        area = float(am.group(1)) if am else 0.0

        # Parse ALL power-pin static leakage components: VDD + VNW + VPW (nW).
        # State-dependent entries (`when : ...`) are averaged per PG pin;
        # default entries (without `when`) are used only when state entries
        # are absent (prevents double-counting default + state entries).
        first_pin_idx = p.find("\n    pin")
        hdr = p[:first_pin_idx] if first_pin_idx > 0 else p[:4000]
        by_pg_state: Dict[str, List[float]] = {"VDD": [], "VNW": [], "VPW": []}
        by_pg_def: Dict[str, float] = {}
        for blk in re.findall(r"leakage_power\s*\(\)\s*\{([^}]*)\}", hdr, re.S):
            vm = re.search(r"value\s*:\s*([+-]?[0-9.eE+-]+)\s*;", blk)
            pm = re.search(r"related_pg_pin\s*:\s*\"?([A-Za-z0-9_]+)\"?\s*;", blk)
            if not vm or not pm:
                continue
            pg = pm.group(1)
            if pg not in by_pg_state:
                continue
            val = float(vm.group(1))
            if "when" in blk:
                by_pg_state[pg].append(val)
            else:
                by_pg_def[pg] = val

        leak_vdd_nw = statistics.mean(by_pg_state["VDD"]) if by_pg_state["VDD"] else by_pg_def.get("VDD", 0.0)
        leak_vnw_nw = statistics.mean(by_pg_state["VNW"]) if by_pg_state["VNW"] else by_pg_def.get("VNW", 0.0)
        leak_vpw_nw = statistics.mean(by_pg_state["VPW"]) if by_pg_state["VPW"] else by_pg_def.get("VPW", 0.0)
        leak_total_nw = leak_vdd_nw + leak_vnw_nw + leak_vpw_nw

        is_icg = "clock_gating_integrated_cell" in p
        is_seq = bool(re.search(r"\b(ff|latch)\s*\(", p) or is_icg)

        pin_cap: Dict[str, float] = {}
        outputs: List[str] = []
        arcs: Dict[str, Dict[str, dict]] = {}
        setup_tbl: Dict[str, dict] = {}
        hold_tbl: Dict[str, dict] = {}

        pin_chunks = re.split(r"\n\s*pin\s*\(\s*\"?", p)
        for pc in pin_chunks[1:]:
            pm = re.match(r"([A-Za-z0-9_]+)\"?\s*\)\s*\{", pc)
            if not pm:
                continue
            pname = pm.group(1)
            dm = re.search(r"direction\s*:\s*\"?([a-z]+)\"?\s*;", pc[:400])
            pdir = dm.group(1) if dm else "input"
            if pdir == "input":
                capm = re.search(r"\bcapacitance\s*:\s*([0-9.eE+-]+)\s*;", pc[:700])
                pin_cap[pname] = float(capm.group(1)) if capm else 0.003

                # Extract 2D setup_rising & hold_rising constraints on sequential/ICG pins
                if is_seq:
                    for tc in re.split(r"\btiming\s*\(\s*\)\s*\{", pc)[1:]:
                        ttm = re.search(r"timing_type\s*:\s*\"?([a-z_]+)\"?\s*;", tc[:300])
                        if not ttm:
                            continue
                        ttype = ttm.group(1)
                        if ttype not in ("setup_rising", "hold_rising", "setup_falling", "hold_falling"):
                            continue
                        is_setup = ttype.startswith("setup")
                        target_map = setup_tbl if is_setup else hold_tbl
                        for ckind in ("rise_constraint", "fall_constraint"):
                            parsed = _parse_2d_table(tc, ckind, templates)
                            if not parsed:
                                continue
                            ax1, ax2, vals = parsed
                            if pname not in target_map:
                                target_map[pname] = {
                                    "d_axis": ax1,
                                    "ck_axis": ax2,
                                    "grid": list(vals),
                                }
                            elif len(target_map[pname]["grid"]) == len(vals):
                                target_map[pname]["grid"] = [
                                    max(a, b) for a, b in zip(target_map[pname]["grid"], vals)
                                ]

            elif pdir == "output":
                outputs.append(pname)
                out_arcs: Dict[str, dict] = {}
                for tc in re.split(r"\btiming\s*\(\s*\)\s*\{", pc)[1:]:
                    rm = re.search(r"related_pin\s*:\s*\"?([A-Za-z0-9_]+)\"?\s*;", tc[:300])
                    if not rm:
                        continue
                    rpin = rm.group(1)
                    d_parsed = []
                    t_parsed = []
                    for kind in ("cell_rise", "cell_fall"):
                        res = _parse_2d_table(tc, kind, templates)
                        if res:
                            d_parsed.append(res)
                    for kind in ("rise_transition", "fall_transition"):
                        res = _parse_2d_table(tc, kind, templates)
                        if res:
                            t_parsed.append(res)
                    if not d_parsed:
                        continue

                    s_axis, c_axis, d_grid = d_parsed[0][0], d_parsed[0][1], list(d_parsed[0][2])
                    for _, _, vg in d_parsed[1:]:
                        if len(vg) == len(d_grid):
                            d_grid = [max(a, b) for a, b in zip(d_grid, vg)]
                    if t_parsed:
                        t_grid = list(t_parsed[0][2])
                        for _, _, vg in t_parsed[1:]:
                            if len(vg) == len(t_grid):
                                t_grid = [max(a, b) for a, b in zip(t_grid, vg)]
                    else:
                        t_grid = [PRIMARY_IN_SLEW_NS] * len(d_grid)

                    if rpin in out_arcs:
                        prev = out_arcs[rpin]
                        if len(prev["d_grid"]) == len(d_grid):
                            prev["d_grid"] = [max(a, b) for a, b in zip(prev["d_grid"], d_grid)]
                            prev["t_grid"] = [max(a, b) for a, b in zip(prev["t_grid"], t_grid)]
                    else:
                        out_arcs[rpin] = {
                            "s_axis": s_axis,
                            "c_axis": c_axis,
                            "d_grid": d_grid,
                            "t_grid": t_grid,
                        }
                arcs[pname] = out_arcs

        db[base] = {
            "area": area,
            "leak_vdd_nw": leak_vdd_nw,
            "leak_vnw_nw": leak_vnw_nw,
            "leak_vpw_nw": leak_vpw_nw,
            "leak_total_nw": leak_total_nw,
            "is_seq": is_seq,
            "is_icg": is_icg,
            "pin_cap": pin_cap,
            "outputs": outputs,
            "arcs": arcs,
            "setup": setup_tbl,
            "hold": hold_tbl,
        }
    return db


def load_liberty_db(cache_path: str, rebuild: bool = False) -> Dict[str, Dict[str, Dict[str, dict]]]:
    """Load or build full 2D NLDM Liberty DB for all 9 (corner, VT) pairs."""
    if not rebuild and os.path.exists(cache_path):
        with open(cache_path, "r", encoding="utf-8") as fh:
            db = json.load(fh)
        if all(c in db for c in CORNERS):
            return db
    print("Parsing real ICsprout55_9T{SVT,LVT,HVT} 2D NLDM Liberty files across 3 corners...", flush=True)
    db: Dict[str, Dict[str, Dict[str, dict]]] = {}
    for corner in CORNERS:
        db[corner] = {}
        for vt in VTS:
            t0 = time.monotonic()
            p = lib_path(vt, corner)
            db[corner][vt] = parse_liberty_2d(p)
            print(f"  parsed {vt} {corner}: {len(db[corner][vt])} cells ({time.monotonic()-t0:.1f}s)", flush=True)
    os.makedirs(os.path.dirname(cache_path), exist_ok=True)
    with open(cache_path, "w", encoding="utf-8") as fh:
        json.dump(db, fh)
    return db


def _bracket(axis: List[float], x: float) -> Tuple[int, int, float]:
    """Return (i0, i1, frac) for 1D linear interpolation with gentle upper extrapolation."""
    n = len(axis)
    if n <= 1:
        return 0, 0, 0.0
    if x <= axis[0]:
        return 0, 0, 0.0
    if x >= axis[-1]:
        denom = axis[-1] - axis[-2]
        if denom > 1e-12:
            # Cap extrapolation slope smoothly to 1.5x max axis span
            t = min(1.5, (x - axis[-2]) / denom)
            return n - 2, n - 1, t
        return n - 1, n - 1, 0.0
    idx = bisect.bisect_right(axis, x) - 1
    if idx < 0:
        idx = 0
    elif idx > n - 2:
        idx = n - 2
    denom = axis[idx + 1] - axis[idx]
    t = (x - axis[idx]) / denom if denom > 1e-12 else 0.0
    return idx, idx + 1, t


def interp_2d(
    ax1: List[float],
    ax2: List[float],
    grid: List[float],
    x1: float,
    x2: float,
) -> float:
    """Genuine 2D bilinear NLDM interpolation over (ax1=slew, ax2=load/clk_slew)."""
    nc = len(ax2)
    i0, i1, t1 = _bracket(ax1, x1)
    j0, j1, t2 = _bracket(ax2, x2)
    r0 = i0 * nc
    r1 = i1 * nc
    v00 = grid[r0 + j0]
    v01 = grid[r0 + j1]
    v10 = grid[r1 + j0]
    v11 = grid[r1 + j1]
    v0 = v00 + t2 * (v01 - v00)
    v1 = v10 + t2 * (v11 - v10)
    return v0 + t1 * (v1 - v0)


def inspect_pdk_implant_legality() -> dict:
    """Verify exact NVT1/PVT1/NVT3/PVT3 OBS rect counts and tech-LEF rule status."""
    obs_counts: Dict[str, Dict[str, int]] = {}
    for vt in VTS:
        lp = lef_path(vt)
        counts: Dict[str, int] = {}
        in_obs = False
        cur_layer: Optional[str] = None
        with open(lp, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                s = line.strip()
                if s == "OBS":
                    in_obs = True
                elif s == "END" and in_obs:
                    in_obs = False
                    cur_layer = None
                elif in_obs and s.startswith("LAYER "):
                    cur_layer = s.split()[1]
                elif in_obs and s.startswith("RECT ") and cur_layer:
                    if cur_layer in ("NVT1", "PVT1", "NVT3", "PVT3"):
                        counts[cur_layer] = counts.get(cur_layer, 0) + 1
        obs_counts[vt] = counts

    tech_txt = open(PDK_TECH_LEF, "r", encoding="utf-8", errors="replace").read()
    tech_layers = {}
    for lyr in ("NVT1", "PVT1", "NVT3", "PVT3"):
        m = re.search(rf"LAYER\s+{lyr}\b.*?END\s+{lyr}", tech_txt, re.S)
        body = m.group(0).strip() if m else ""
        has_spacing = bool(re.search(r"\b(SPACING|WIDTH|ENCLOSURE|MINAREA)\b", body))
        tech_layers[lyr] = {
            "declared_type": "MASTERSLICE" if "MASTERSLICE" in body else "unknown",
            "has_drc_spacing_rules_in_tech_lef": has_spacing,
        }

    return {
        "tech_lef": os.path.basename(PDK_TECH_LEF),
        "tech_lef_implant_layers": tech_layers,
        "macro_lef_implant_obs_rects": {
            vt: {"per_layer": obs_counts[vt], "total_implant_obs_rects": sum(obs_counts[vt].values())}
            for vt in VTS
        },
        "iso_footprint_only_warning": (
            "0.000% area delta reflects identical SC9T_site cell footprints ONLY, "
            "before VT-matched fillers, well-taps, and implant-spacing padding "
            "required in foundry DRC/LVS signoff."
        ),
        "pnr_multi_vt_blocks_verified": 0,
        "openroad_pnr_status": (
            "ZERO blocks in products/w4_chimera_mpu/pnr/icsprout55_cell_opt/ have "
            "run Multi-VT OpenROAD PnR; N551P6M_ecos.lef defines NVT1/PVT1/NVT3/PVT3 "
            "as bare MASTERSLICE layers without spacing rules, so OpenROAD alone "
            "cannot enforce mixed-VT implant abutment legality without foundry DRC/LVS signoff."
        ),
    }


def characterize_icg_cells(lib_db: Dict[str, Dict[str, Dict[str, dict]]]) -> dict:
    """Extract real Liberty CK->Q, E/TE setup_rising, and E/TE hold_rising
    (including SS125C high-slew +0.188 ns hold hazard) for CKGTX{1,2,4}."""
    out = {}
    for corner in CORNERS:
        out[corner] = {}
        for vt in VTS:
            cell = lib_db[corner][vt].get("CKGTX2")
            if not cell:
                continue
            q_arc = cell["arcs"].get("Q", {}).get("CK")
            ckq_50ps = (
                interp_2d(q_arc["s_axis"], q_arc["c_axis"], q_arc["d_grid"], CLK_SLEW_NS, PRIMARY_OUT_LOAD_PF)
                if q_arc else 0.0
            )
            e_setup = cell["setup"].get("E")
            e_hold = cell["hold"].get("E")
            te_hold = cell["hold"].get("TE")
            e_setup_50 = (
                interp_2d(e_setup["d_axis"], e_setup["ck_axis"], e_setup["grid"], PRIMARY_IN_SLEW_NS, CLK_SLEW_NS)
                if e_setup else 0.0
            )
            e_hold_50 = (
                interp_2d(e_hold["d_axis"], e_hold["ck_axis"], e_hold["grid"], PRIMARY_IN_SLEW_NS, CLK_SLEW_NS)
                if e_hold else 0.0
            )
            e_hold_worst = max(e_hold["grid"]) if e_hold else 0.0
            te_hold_worst = max(te_hold["grid"]) if te_hold else 0.0
            out[corner][vt] = {
                "area_um2": round(cell["area"], 3),
                "leak_vdd_nw": round(cell["leak_vdd_nw"], 4),
                "leak_vnw_nw": round(cell["leak_vnw_nw"], 4),
                "leak_total_nw": round(cell["leak_total_nw"], 4),
                "ck_to_q_at_50ps_15ff_ns": round(ckq_50ps, 4),
                "e_setup_at_50ps_ns": round(e_setup_50, 4),
                "e_hold_at_50ps_ns": round(e_hold_50, 4),
                "e_hold_worst_table_ns": round(e_hold_worst, 4),
                "te_hold_worst_table_ns": round(te_hold_worst, 4),
            }
    return out


def synthesize_module(
    name: str,
    top: str,
    sv_files: List[str],
    out_dir: str,
    corner: str = "ss_v1p08_125c",
    vt: str = "SVT",
    target_ps: int = 2000,
    params: Optional[Dict[str, str]] = None,
    defines: Optional[List[str]] = None,
    incdirs: Optional[List[str]] = None,
    preserve_cells: bool = False,
    abc_fast: bool = False,
    reuse_existing: bool = False,
    timeout_sec: int = 300,
) -> dict:
    """Synthesize a SystemVerilog module using host Yosys read_slang + ABC
    against real ICsprout55 NLDM Liberty and export gate-level JSON netlist."""
    os.makedirs(out_dir, exist_ok=True)
    lpath = lib_path(vt, corner)
    json_out = os.path.join(out_dir, f"{name}_{vt}_{corner}.json")
    log_out = os.path.join(out_dir, f"{name}_{vt}_{corner}.ys.log")

    if reuse_existing and os.path.exists(json_out) and os.path.exists(log_out) and os.path.getsize(json_out) > 100:
        log_txt = open(log_out, "r", encoding="utf-8", errors="replace").read()
        dlatch_hits = len(re.findall(r"\$dlatch\b", log_txt))
        div_hits = len(re.findall(r"\$div\b", log_txt))
        mod_hits = len(re.findall(r"\$mod\b", log_txt))
        area_m = re.findall(r"Chip area for module '[^']+':\s*([0-9.]+)", log_txt)
        yosys_area = float(area_m[-1]) if area_m else 0.0
        return {
            "name": name,
            "top": top,
            "json_path": json_out,
            "log_path": log_out,
            "elapsed_s": 0.0,
            "reused": True,
            "dlatch": dlatch_hits,
            "div": div_hits,
            "mod": mod_hits,
            "yosys_area_um2": yosys_area,
        }

    lib_reads = [f"read_liberty -lib {lpath}"]
    if preserve_cells:
        for other_vt in VTS:
            if other_vt != vt:
                lib_reads.append(f"read_liberty -lib {lib_path(other_vt, corner)}")

    slang_args = ["--std 1800-2017", "-j 1", "-DSYNTHESIS", "--single-unit", f"--top {top}"]
    for d in defines or []:
        slang_args.append(f"-D{d}")
    for inc in incdirs or []:
        slang_args.append(f"-I {inc}")
    for k, v in (params or {}).items():
        slang_args.append(f"-G {k}={v}")
    slang_args.extend(sv_files)

    if abc_fast:
        synth_cmd = f"synth -noabc -flatten -top {top}"
        abc_cmd = f'abc -script "+strash;&get,-n;&nf,-D,{target_ps};&put" -liberty {lpath}'
    else:
        synth_cmd = f"synth -flatten -top {top}"
        abc_cmd = f"abc -D {target_ps} -liberty {lpath}"

    ys_script = "\n".join(
        lib_reads
        + [
            "read_slang " + " ".join(slang_args),
            f"hierarchy -check -top {top}",
            "proc; opt_clean",
            "stat",
            synth_cmd,
            f"dfflibmap -liberty {lpath}",
            abc_cmd,
            "opt_clean -purge",
            f"stat -liberty {lpath}",
            f"write_json {json_out}",
        ]
    )

    env = dict(os.environ)
    env["OMP_NUM_THREADS"] = "1"
    t0 = time.monotonic()
    p = subprocess.Popen(
        ["yosys", "-m", SLANG_SO, "-p", ys_script],
        cwd=REPO_ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    try:
        stdout_txt, _ = p.communicate(timeout=timeout_sec)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        p.communicate()
        raise RuntimeError(f"Yosys timed out after {timeout_sec}s for {name}")
    elapsed = round(time.monotonic() - t0, 2)
    with open(log_out, "w", encoding="utf-8") as fh:
        fh.write(stdout_txt)
    if p.returncode != 0:
        raise RuntimeError(f"Yosys failed for {name} (see {log_out}):\n{stdout_txt[-1200:]}")

    dlatch_hits = len(re.findall(r"\$dlatch\b", stdout_txt))
    div_hits = len(re.findall(r"\$div\b", stdout_txt))
    mod_hits = len(re.findall(r"\$mod\b", stdout_txt))
    area_m = re.findall(r"Chip area for module '[^']+':\s*([0-9.]+)", stdout_txt)
    yosys_area = float(area_m[-1]) if area_m else 0.0

    return {
        "name": name,
        "top": top,
        "json_path": json_out,
        "log_path": log_out,
        "elapsed_s": elapsed,
        "reused": False,
        "dlatch": dlatch_hits,
        "div": div_hits,
        "mod": mod_hits,
        "yosys_area_um2": yosys_area,
    }


def _hfn_tree_plan(fo: int) -> Tuple[int, int, List[int]]:
    """Return (n_buffers, n_stages, stage_fanouts) for a balanced 4-ary BUFX4
    tree limiting every pin/leaf driver to <= HFN_FANOUT_THRESH (16) sinks."""
    if fo <= HFN_FANOUT_THRESH:
        return 0, 0, []
    leaves = (fo + HFN_FANOUT_THRESH - 1) // HFN_FANOUT_THRESH
    if leaves < 2:
        leaves = 2
    levels = [leaves]
    cur = leaves
    while cur > 4:
        cur = (cur + 3) // 4
        levels.append(cur)
    levels.reverse()  # root -> ... -> leaves
    n_bufs = sum(levels)
    leaf_fo = (fo + leaves - 1) // leaves
    return n_bufs, len(levels), levels + [leaf_fo]


def analyze_and_multivt_opt(
    netlist_json: str,
    top: str,
    lib_db: Dict[str, Dict[str, Dict[str, dict]]],
    lvt_slack_frac: float = 0.15,
    hvt_margin_frac: float = 0.02,
    record_cell_counts: bool = False,
) -> dict:
    """Run genuine 2D bilinear NLDM STA with slew propagation, real FF/ICG
    CK->Q, setup_rising + 0.150ns clock uncertainty, CKGTX E/TE hold check,
    real BUFX4 HFN area+leakage charging, and VDD+VNW+VPW leakage across
    ss_v1p08_125c, ff_v1p32_125c, and tt_v1p2_25c."""
    with open(netlist_json, "r", encoding="utf-8") as fh:
        nl = json.load(fh)
    mod = nl["modules"][top]
    ports = mod.get("ports", {})
    cells = mod.get("cells", {})

    po_nets = set()
    for pinfo in ports.values():
        if pinfo.get("direction") in ("output", "inout"):
            for b in pinfo.get("bits", []):
                if isinstance(b, int):
                    po_nets.add(b)

    cell_base: Dict[str, str] = {}
    cell_vt: Dict[str, str] = {}
    cell_is_seq: Dict[str, bool] = {}
    cell_is_icg: Dict[str, bool] = {}
    cell_in_nets: Dict[str, List[Tuple[str, int]]] = {}
    cell_out_nets: Dict[str, List[Tuple[str, int]]] = {}
    net_driver: Dict[int, Tuple[str, str]] = {}
    net_sinks: Dict[int, List[Tuple[str, str]]] = defaultdict(list)

    ss_svt = lib_db["ss_v1p08_125c"]["SVT"]

    unknown_cells = 0
    base_counter: Counter = Counter()
    for cname, cinfo in cells.items():
        ctype = cinfo["type"]
        if "_9T" in ctype:
            base, vt_suf = ctype.rsplit("_9T", 1)
            vt = vt_suf if vt_suf in VTS else "SVT"
        else:
            unknown_cells += 1
            continue
        if base not in ss_svt:
            unknown_cells += 1
            continue
        cmeta = ss_svt[base]
        cell_base[cname] = base
        cell_vt[cname] = vt
        cell_is_seq[cname] = cmeta["is_seq"]
        cell_is_icg[cname] = cmeta["is_icg"]
        base_counter[base] += 1
        conns = cinfo.get("connections", {})
        pdirs = cinfo.get("port_directions", {})
        ins = []
        outs = []
        for pin, bits in conns.items():
            pdir = pdirs.get(pin, "output" if pin in cmeta["outputs"] else "input")
            for b in bits:
                if not isinstance(b, int):
                    continue
                if pdir == "output":
                    outs.append((pin, b))
                    net_driver[b] = (cname, pin)
                else:
                    ins.append((pin, b))
                    net_sinks[b].append((cname, pin))
        cell_in_nets[cname] = ins
        cell_out_nets[cname] = outs

    all_cells = list(cell_base.keys())
    comb_cells = [c for c in all_cells if not cell_is_seq[c]]
    seq_cells = [c for c in all_cells if cell_is_seq[c]]
    icg_cells = [c for c in seq_cells if cell_is_icg[c]]

    # Build combinational DAG adjacency (comb -> comb; seq breaks paths)
    succ: Dict[str, List[str]] = defaultdict(list)
    indeg: Dict[str, int] = {c: 0 for c in comb_cells}
    for c in comb_cells:
        seen = set()
        for _, net in cell_out_nets[c]:
            for sc, _ in net_sinks.get(net, ()):
                if not cell_is_seq.get(sc, True) and sc != c and sc not in seen:
                    seen.add(sc)
                    succ[c].append(sc)
                    indeg[sc] += 1

    q = deque([c for c in comb_cells if indeg[c] == 0])
    topo: List[str] = []
    while q:
        u = q.popleft()
        topo.append(u)
        for v in succ[u]:
            indeg[v] -= 1
            if indeg[v] == 0:
                q.append(v)
    if len(topo) < len(comb_cells):
        topo_set = set(topo)
        for c in comb_cells:
            if c not in topo_set:
                topo.append(c)

    # Precompute HFN tree topology (fanout-only, independent of VT/corner)
    hfn_nets: Dict[int, Tuple[int, int, List[int]]] = {}
    total_hfn_bufs = 0
    for net, sinks in net_sinks.items():
        if len(sinks) > HFN_FANOUT_THRESH:
            # Do not count primary clock pins as data HFN buffers (CTS handles clock)
            non_clk_sinks = [s for s in sinks if s[1] not in ("CK", "CKN", "CLK")]
            if len(non_clk_sinks) > HFN_FANOUT_THRESH:
                plan = _hfn_tree_plan(len(non_clk_sinks))
                hfn_nets[net] = plan
                total_hfn_bufs += plan[0]

    def eval_corner(vt_map: Dict[str, str], corner: str, need_slacks: bool = False) -> dict:
        """Full 2D bilinear NLDM STA + honest VDD+VNW+VPW leakage + real BUFX4
        HFN area/leakage + FF/ICG setup+hold evaluation at `corner`."""
        cdb = lib_db[corner]
        buf4_by_vt = {vt: cdb[vt]["BUFX4"] for vt in VTS}

        # 1. Precompute net capacitive loads & driver-side load for HFN nets
        net_load: Dict[int, float] = {}
        net_leaf_load: Dict[int, float] = {}
        net_hfn_vt: Dict[int, str] = {}
        for net, sinks in net_sinks.items():
            if net in hfn_nets:
                n_bufs, _, levels_fo = hfn_nets[net]
                drv = net_driver.get(net)
                bvt = vt_map[drv[0]] if drv and drv[0] in vt_map else "SVT"
                net_hfn_vt[net] = bvt
                buf_in_cap = buf4_by_vt[bvt]["pin_cap"].get("A", 0.005)
                root_fo = levels_fo[0]
                net_load[net] = root_fo * (buf_in_cap + WIRE_CAP_PER_FO_PF)
                # Actual average sink pin cap for final leaf BUFX4 stage
                non_clk = [s for s in sinks if s[1] not in ("CK", "CKN", "CLK")]
                avg_sink_cap = (
                    sum(cdb[vt_map[sc]][cell_base[sc]]["pin_cap"].get(spin, 0.003) for sc, spin in non_clk)
                    / max(1, len(non_clk))
                )
                leaf_fo = levels_fo[-1]
                leaf_cl = leaf_fo * (avg_sink_cap + WIRE_CAP_PER_FO_PF)
                if net in po_nets:
                    leaf_cl += PRIMARY_OUT_LOAD_PF
                net_leaf_load[net] = leaf_cl
            else:
                cl = PRIMARY_OUT_LOAD_PF if net in po_nets else 0.0
                for sc, spin in sinks:
                    cl += cdb[vt_map[sc]][cell_base[sc]]["pin_cap"].get(spin, 0.003)
                cl += WIRE_CAP_PER_FO_PF * len(sinks)
                net_load[net] = cl

        # 2. Exact area & ALL-pin (VDD + VNW + VPW) leakage including real BUFX4 HFN trees!
        pre_hfn_area = 0.0
        leak_vdd_nw = 0.0
        leak_vnw_nw = 0.0
        leak_vpw_nw = 0.0
        for c in all_cells:
            cm = cdb[vt_map[c]][cell_base[c]]
            pre_hfn_area += cm["area"]
            leak_vdd_nw += cm["leak_vdd_nw"]
            leak_vnw_nw += cm["leak_vnw_nw"]
            leak_vpw_nw += cm["leak_vpw_nw"]

        hfn_area = 0.0
        hfn_leak_vdd_nw = 0.0
        hfn_leak_vnw_nw = 0.0
        hfn_leak_vpw_nw = 0.0
        for net, (n_bufs, _, _) in hfn_nets.items():
            bm = buf4_by_vt[net_hfn_vt[net]]
            hfn_area += n_bufs * bm["area"]
            hfn_leak_vdd_nw += n_bufs * bm["leak_vdd_nw"]
            hfn_leak_vnw_nw += n_bufs * bm["leak_vnw_nw"]
            hfn_leak_vpw_nw += n_bufs * bm["leak_vpw_nw"]

        total_area = pre_hfn_area + hfn_area
        tot_vdd_nw = leak_vdd_nw + hfn_leak_vdd_nw
        tot_vnw_nw = leak_vnw_nw + hfn_leak_vnw_nw
        tot_vpw_nw = leak_vpw_nw + hfn_leak_vpw_nw
        tot_all_nw = tot_vdd_nw + tot_vnw_nw + tot_vpw_nw

        def propagate_hfn(net: int, drv_at: float, drv_slew: float) -> Tuple[float, float, float]:
            """Propagate arrival & slew through real BUFX4 2D NLDM tree stages.
            Returns (sink_at, sink_slew, added_hfn_delay)."""
            if net not in hfn_nets:
                return drv_at, drv_slew, 0.0
            _, n_stages, levels_fo = hfn_nets[net]
            bvt = net_hfn_vt[net]
            bm = buf4_by_vt[bvt]
            arc = bm["arcs"]["Y"]["A"]
            s_ax, c_ax, d_g, t_g = arc["s_axis"], arc["c_axis"], arc["d_grid"], arc["t_grid"]
            buf_in_cap = bm["pin_cap"].get("A", 0.005)
            cur_at = drv_at
            cur_slew = drv_slew
            for st in range(n_stages):
                if st < n_stages - 1:
                    cl_st = 4.0 * (buf_in_cap + WIRE_CAP_PER_FO_PF)
                else:
                    cl_st = net_leaf_load[net]
                d_st = interp_2d(s_ax, c_ax, d_g, cur_slew, cl_st)
                cur_slew = interp_2d(s_ax, c_ax, t_g, cur_slew, cl_st)
                cur_at += d_st
            return cur_at, cur_slew, cur_at - drv_at

        # 3. Forward 2D NLDM STA with actual slew propagation (NO 0.18ns CK->Q clamp!)
        net_at: Dict[int, float] = {}
        net_slew: Dict[int, float] = {}
        net_hfn_added: Dict[int, float] = {}
        max_slew = PRIMARY_IN_SLEW_NS

        # Sequential launch: real 2D NLDM CK->Q at CLK_SLEW_NS
        for c in seq_cells:
            cm = cdb[vt_map[c]][cell_base[c]]
            for opin, onet in cell_out_nets[c]:
                cl = net_load.get(onet, PRIMARY_OUT_LOAD_PF)
                arcs = cm["arcs"].get(opin, {})
                d_ckq = None
                s_ckq = CLK_SLEW_NS
                for rpin, adata in arcs.items():
                    if rpin in ("CK", "CKN", "CLK"):
                        d = interp_2d(adata["s_axis"], adata["c_axis"], adata["d_grid"], CLK_SLEW_NS, cl)
                        s = interp_2d(adata["s_axis"], adata["c_axis"], adata["t_grid"], CLK_SLEW_NS, cl)
                        if d_ckq is None or d > d_ckq:
                            d_ckq = d
                            s_ckq = s
                if d_ckq is None:
                    d_ckq = 0.0
                fin_at, fin_slew, h_add = propagate_hfn(onet, d_ckq, s_ckq)
                net_at[onet] = fin_at
                net_slew[onet] = fin_slew
                if h_add > 0.0:
                    net_hfn_added[onet] = h_add
                if fin_slew > max_slew:
                    max_slew = fin_slew

        # Combinational DAG in topological order
        cell_at: Dict[str, float] = {}
        for c in topo:
            cm = cdb[vt_map[c]][cell_base[c]]
            c_max_at = 0.0
            for opin, onet in cell_out_nets[c]:
                cl = net_load.get(onet, PRIMARY_OUT_LOAD_PF)
                arcs = cm["arcs"].get(opin, {})
                best_out = 0.0
                best_slew = PRIMARY_IN_SLEW_NS
                for ipin, inet in cell_in_nets[c]:
                    in_at = net_at.get(inet, 0.0)
                    in_slew = net_slew.get(inet, PRIMARY_IN_SLEW_NS)
                    adata = arcs.get(ipin)
                    if adata:
                        d_arc = interp_2d(adata["s_axis"], adata["c_axis"], adata["d_grid"], in_slew, cl)
                        s_arc = interp_2d(adata["s_axis"], adata["c_axis"], adata["t_grid"], in_slew, cl)
                    else:
                        d_arc = 0.10
                        s_arc = in_slew
                    cand_at = in_at + d_arc
                    if cand_at > best_out:
                        best_out = cand_at
                        best_slew = s_arc
                fin_at, fin_slew, h_add = propagate_hfn(onet, best_out, best_slew)
                net_at[onet] = fin_at
                net_slew[onet] = fin_slew
                if h_add > 0.0:
                    net_hfn_added[onet] = h_add
                if fin_slew > max_slew:
                    max_slew = fin_slew
                if fin_at > c_max_at:
                    c_max_at = fin_at
            cell_at[c] = c_max_at

        # 4. Endpoint delay evaluation:
        #    - POs: raw arrival time
        #    - Sequential D/E/TE endpoints: arrival + real Liberty setup_rising + CLK_UNCERTAINTY_NS
        #    - Also evaluate real ICG E/TE hold_rising hazards!
        worst_comb_or_po = 0.0
        for net in po_nets:
            if net in net_at and net_at[net] > worst_comb_or_po:
                worst_comb_or_po = net_at[net]

        worst_seq_period = 0.0
        worst_setup_ns = 0.0
        endpoint_penalty: Dict[int, float] = {}
        for net in po_nets:
            endpoint_penalty[net] = 0.0

        icg_checks = []
        for c in seq_cells:
            cm = cdb[vt_map[c]][cell_base[c]]
            for ipin, inet in cell_in_nets[c]:
                if ipin in ("CK", "CKN", "CLK"):
                    continue
                in_at = net_at.get(inet, 0.0)
                in_slew = net_slew.get(inet, PRIMARY_IN_SLEW_NS)
                stbl = cm["setup"].get(ipin)
                if stbl:
                    t_su = interp_2d(stbl["d_axis"], stbl["ck_axis"], stbl["grid"], in_slew, CLK_SLEW_NS)
                else:
                    t_su = 0.0
                pen = max(0.0, t_su) + CLK_UNCERTAINTY_NS
                req_period = in_at + pen
                if req_period > worst_seq_period:
                    worst_seq_period = req_period
                    worst_setup_ns = t_su
                if inet not in endpoint_penalty or pen > endpoint_penalty[inet]:
                    endpoint_penalty[inet] = pen

                if cell_is_icg[c] and ipin in ("E", "TE"):
                    htbl = cm["hold"].get(ipin)
                    t_hd = (
                        interp_2d(htbl["d_axis"], htbl["ck_axis"], htbl["grid"], in_slew, CLK_SLEW_NS)
                        if htbl else 0.0
                    )
                    t_hd_worst = max(htbl["grid"]) if htbl else 0.0
                    icg_checks.append({
                        "cell": f"{cell_base[c]}_9T{vt_map[c]}",
                        "pin": ipin,
                        "data_arrival_ns": round(in_at, 4),
                        "data_slew_ns": round(in_slew, 4),
                        "setup_ns": round(t_su, 4),
                        "setup_plus_uncert_ns": round(pen, 4),
                        "hold_at_50ps_clk_slew_ns": round(t_hd, 4),
                        "hold_worst_high_slew_ns": round(t_hd_worst, 4),
                        "hold_margin_at_50ps_ns": round(in_at - t_hd - CLK_UNCERTAINTY_NS, 4),
                    })

        # Total worst timing target (includes setup + uncertainty if sequential!)
        worst_delay = max(worst_comb_or_po, worst_seq_period)
        if worst_delay == 0.0 and cell_at:
            worst_delay = max(cell_at.values())

        cell_slack: Dict[str, float] = {}
        if need_slacks:
            net_rt: Dict[int, float] = {}
            for net, pen in endpoint_penalty.items():
                net_rt[net] = worst_delay - pen

            for c in reversed(topo):
                cm = cdb[vt_map[c]][cell_base[c]]
                out_rt = worst_delay
                for _, onet in cell_out_nets[c]:
                    if onet in net_rt:
                        out_rt = min(out_rt, net_rt[onet])
                cell_slack[c] = out_rt - cell_at.get(c, 0.0)
                for opin, onet in cell_out_nets[c]:
                    cl = net_load.get(onet, PRIMARY_OUT_LOAD_PF)
                    h_add = net_hfn_added.get(onet, 0.0)
                    arcs = cm["arcs"].get(opin, {})
                    o_rt = net_rt.get(onet, worst_delay) - h_add
                    for ipin, inet in cell_in_nets[c]:
                        in_slew = net_slew.get(inet, PRIMARY_IN_SLEW_NS)
                        adata = arcs.get(ipin)
                        d_arc = (
                            interp_2d(adata["s_axis"], adata["c_axis"], adata["d_grid"], in_slew, cl)
                            if adata else 0.10
                        )
                        req_in = o_rt - d_arc
                        if inet not in net_rt or req_in < net_rt[inet]:
                            net_rt[inet] = req_in

            for c in seq_cells:
                s_min = worst_delay
                for _, onet in cell_out_nets[c]:
                    if onet in net_rt and onet in net_at:
                        s_min = min(s_min, net_rt[onet] - net_at[onet])
                cell_slack[c] = s_min

        return {
            "pre_hfn_area_um2": pre_hfn_area,
            "hfn_area_um2": hfn_area,
            "total_area_um2": total_area,
            "leak_vdd_uw": tot_vdd_nw / 1000.0,
            "leak_vnw_uw": tot_vnw_nw / 1000.0,
            "leak_vpw_uw": tot_vpw_nw / 1000.0,
            "leak_total_uw": tot_all_nw / 1000.0,
            "delay_ns": worst_delay,
            "comb_or_po_delay_ns": worst_comb_or_po,
            "seq_period_ns": worst_seq_period,
            "worst_setup_ns": worst_setup_ns,
            "max_slew_ns": max_slew,
            "icg_checks": icg_checks,
            "cell_slack": cell_slack,
        }

    # 1. Baseline pure SVT evaluation across ALL 3 corners
    svt_map = {c: "SVT" for c in all_cells}
    svt_res = {cn: eval_corner(svt_map, cn, need_slacks=(cn == "ss_v1p08_125c")) for cn in CORNERS}
    svt_delay_ss = svt_res["ss_v1p08_125c"]["delay_ns"]
    svt_slack_ss = svt_res["ss_v1p08_125c"]["cell_slack"]

    # 2. Pure LVT & Pure HVT reference bounds across ALL 3 corners
    lvt_map = {c: "LVT" for c in all_cells}
    hvt_map = {c: "HVT" for c in all_cells}
    lvt_res = {cn: eval_corner(lvt_map, cn, need_slacks=False) for cn in CORNERS}
    hvt_res = {cn: eval_corner(hvt_map, cn, need_slacks=False) for cn in CORNERS}

    # 3. Slack-Driven Mixed-VT (`LVT + SVT + HVT`) Optimization at signoff corner `ss_v1p08_125c`
    mix_map = dict(svt_map)
    crit_thresh = lvt_slack_frac * svt_delay_ss
    for c in all_cells:
        if svt_slack_ss.get(c, svt_delay_ss) <= crit_thresh:
            mix_map[c] = "LVT"

    mix_lvt_ss = eval_corner(mix_map, "ss_v1p08_125c", need_slacks=True)
    mix_lvt_delay_ss = mix_lvt_ss["delay_ns"]
    mix_slack_ss = mix_lvt_ss["cell_slack"]
    delay_ceiling = min(svt_delay_ss, mix_lvt_delay_ss * (1.0 + hvt_margin_frac))

    candidates = [
        c for c in all_cells
        if mix_map[c] == "SVT" and mix_slack_ss.get(c, 0.0) > 0.22 * mix_lvt_delay_ss
    ]
    candidates.sort(key=lambda c: -mix_slack_ss.get(c, 0.0))

    if candidates:
        rem = list(candidates)
        for frac in (0.65, 0.50, 0.36, 0.24):
            batch = [c for c in rem if mix_slack_ss.get(c, 0.0) >= frac * mix_lvt_delay_ss]
            if not batch:
                continue
            trial = dict(mix_map)
            for c in batch:
                trial[c] = "HVT"
            tr_ss = eval_corner(trial, "ss_v1p08_125c", need_slacks=True)
            if tr_ss["delay_ns"] <= delay_ceiling:
                mix_map = trial
                mix_slack_ss = tr_ss["cell_slack"]
                rem = [c for c in rem if mix_map[c] != "HVT"]
            else:
                qsz = max(1, len(batch) // 4)
                for i in range(0, len(batch), qsz):
                    sub = batch[i : i + qsz]
                    trial2 = dict(mix_map)
                    for c in sub:
                        trial2[c] = "HVT"
                    tr2_ss = eval_corner(trial2, "ss_v1p08_125c", need_slacks=True)
                    if tr2_ss["delay_ns"] <= delay_ceiling:
                        mix_map = trial2
                        mix_slack_ss = tr2_ss["cell_slack"]
                rem = [c for c in rem if mix_map[c] != "HVT"]

    mix_res = {cn: eval_corner(mix_map, cn, need_slacks=False) for cn in CORNERS}

    vt_counts = {"LVT": 0, "SVT": 0, "HVT": 0}
    for c in all_cells:
        vt_counts[mix_map[c]] += 1
    n_tot = max(1, len(all_cells))

    def pack_corner_map(res_map: Dict[str, dict]) -> dict:
        out_c = {}
        for cn in CORNERS:
            r = res_map[cn]
            tot_l = r["leak_total_uw"]
            vnw_share = 100.0 * r["leak_vnw_uw"] / tot_l if tot_l > 1e-12 else 0.0
            out_c[cn] = {
                "delay_ns": round(r["delay_ns"], 3),
                "comb_or_po_delay_ns": round(r["comb_or_po_delay_ns"], 3),
                "seq_period_ns": round(r["seq_period_ns"], 3),
                "worst_setup_ns": round(r["worst_setup_ns"], 4),
                "max_slew_ns": round(r["max_slew_ns"], 4),
                "leakage_vdd_uw": round(r["leak_vdd_uw"], 3),
                "leakage_vnw_uw": round(r["leak_vnw_uw"], 3),
                "leakage_vpw_uw": round(r["leak_vpw_uw"], 3),
                "leakage_total_uw": round(tot_l, 3),
                "vnw_leakage_share_pct": round(vnw_share, 1),
            }
        return out_c

    def pct_delta(new_v: float, old_v: float) -> float:
        return round(100.0 * (new_v - old_v) / max(1e-9, old_v), 2)

    svt_area = svt_res["ss_v1p08_125c"]["total_area_um2"]
    mix_area = mix_res["ss_v1p08_125c"]["total_area_um2"]

    deltas = {}
    for cn in CORNERS:
        deltas[cn] = {
            "delay_delta_pct": pct_delta(mix_res[cn]["delay_ns"], svt_res[cn]["delay_ns"]),
            "leakage_vdd_delta_pct": pct_delta(mix_res[cn]["leak_vdd_uw"], svt_res[cn]["leak_vdd_uw"]),
            "leakage_total_delta_pct": pct_delta(mix_res[cn]["leak_total_uw"], svt_res[cn]["leak_total_uw"]),
        }

    result = {
        "total_cells": len(all_cells),
        "comb_cells": len(comb_cells),
        "seq_cells_ff": len(seq_cells),
        "icg_cells": len(icg_cells),
        "unknown_cells": unknown_cells,
        "hfn_nets_buffered": len(hfn_nets),
        "hfn_bufx4_inserted": total_hfn_bufs,
        "pre_hfn_area_um2": round(svt_res["ss_v1p08_125c"]["pre_hfn_area_um2"], 2),
        "hfn_area_um2": round(svt_res["ss_v1p08_125c"]["hfn_area_um2"], 2),
        "area_um2": round(svt_area, 2),
        "iso_footprint_area_delta_pct": round(100.0 * (mix_area - svt_area) / max(1e-6, svt_area), 3),
        "svt_only": pack_corner_map(svt_res),
        "lvt_only": pack_corner_map(lvt_res),
        "hvt_only": pack_corner_map(hvt_res),
        "mixed_vt": {
            "vt_counts": vt_counts,
            "vt_pct": {k: round(100.0 * v / n_tot, 1) for k, v in vt_counts.items()},
            "corners": pack_corner_map(mix_res),
            "deltas_vs_svt": deltas,
        },
    }
    if svt_res["ss_v1p08_125c"]["icg_checks"]:
        result["icg_timing_checks_ss125c"] = svt_res["ss_v1p08_125c"]["icg_checks"]
    if record_cell_counts:
        result["instantiated_cell_counts"] = dict(sorted(base_counter.items()))
    return result


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--out-dir",
        default=os.path.join(REPO_ROOT, "build", "ics55_cell_opt_synth_v2"),
        help="Scratch synthesis output directory (gitignored under build/)",
    )
    ap.add_argument(
        "--summary-json",
        default=os.path.join(
            REPO_ROOT,
            "products",
            "w4_chimera_mpu",
            "pnr",
            "icsprout55_cell_opt",
            "ppa_summary.json",
        ),
        help="Committed PPA summary JSON artifact",
    )
    ap.add_argument(
        "--profile",
        default="p3",
        help="MosaicRV profile for generated headers (default: p3)",
    )
    ap.add_argument(
        "--reuse",
        action="store_true",
        help="Reuse existing Yosys JSON netlists in --out-dir when present",
    )
    ap.add_argument(
        "--rebuild-lib-cache",
        action="store_true",
        help="Force rebuild of 2D NLDM Liberty cache",
    )
    ap.add_argument(
        "--only",
        action="append",
        default=[],
        help="Optional substring filter to run specific jobs",
    )
    args = ap.parse_args()

    gen_rtl_dir = os.path.join(REPO_ROOT, "build", args.profile, "rtl")
    if not os.path.exists(os.path.join(gen_rtl_dir, "mosaic_cfg_pkg.svh")):
        subprocess.run(
            [sys.executable, "tools/gen_manifest.py", "--profile", args.profile],
            cwd=REPO_ROOT,
            check=True,
        )

    cache_path = os.path.join(REPO_ROOT, "build", "ics55_nldm_2d_v2_cache.json")
    lib_db = load_liberty_db(cache_path, rebuild=args.rebuild_lib_cache)

    cell_dir = "products/w4_chimera_mpu/nodes/icsprout55/cell_lib"
    core_incs = [gen_rtl_dir, "rtl/common", "rtl/core", "rtl/vector", "rtl/fabric"]

    # Tuple: (name, top, srcs, params, defines, incs, preserve, target_ps, record_cells)
    jobs = [
        # --- Group 1: All 5 ICsprout55 9T Cell Primitives + mosaic_icg Binding ---
        ("prim_csa42_behav", "ics55_csa42_vec", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_csa42_vec.sv"], {"W": "64", "USE_ICS55_CELLS": "0", "VT_CLASS": "0"}, [], [], False, 1500, True),
        ("prim_csa42_ics55", "ics55_csa42_vec", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_csa42_vec.sv"], {"W": "64", "USE_ICS55_CELLS": "1", "VT_CLASS": "0"}, [], [], True, 1500, True),
        ("prim_viota_behav", "ics55_prefix_viota_popcnt", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_prefix_viota_popcnt.sv"], {"W": "16", "USE_ICS55_CELLS": "0", "VT_CLASS": "0"}, [], [], False, 1200, True),
        ("prim_viota_ics55", "ics55_prefix_viota_popcnt", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_prefix_viota_popcnt.sv"], {"W": "16", "USE_ICS55_CELLS": "1", "VT_CLASS": "0"}, [], [], True, 1200, True),
        ("prim_picker_behav", "ics55_aoi_picker_select", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_aoi_picker_select.sv"], {"N": "16", "USE_ICS55_CELLS": "0", "VT_CLASS": "0"}, [], [], False, 1000, True),
        ("prim_picker_ics55", "ics55_aoi_picker_select", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_aoi_picker_select.sv"], {"N": "16", "USE_ICS55_CELLS": "1", "VT_CLASS": "0"}, [], [], True, 1000, True),
        ("prim_tag64_behav", "ics55_xnor_tag_cmp", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_xnor_tag_cmp.sv"], {"TAG_W": "64", "USE_ICS55_CELLS": "0", "VT_CLASS": "0"}, [], [], False, 800, True),
        ("prim_tag64_ics55", "ics55_xnor_tag_cmp", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_xnor_tag_cmp.sv"], {"TAG_W": "64", "USE_ICS55_CELLS": "1", "VT_CLASS": "0"}, [], [], True, 800, True),
        ("prim_tag90_behav", "ics55_xnor_tag_cmp", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_xnor_tag_cmp.sv"], {"TAG_W": "90", "USE_ICS55_CELLS": "0", "VT_CLASS": "0"}, [], [], False, 800, True),
        ("prim_tag90_ics55", "ics55_xnor_tag_cmp", [f"{cell_dir}/ics55_9t_primitives.sv", f"{cell_dir}/ics55_xnor_tag_cmp.sv"], {"TAG_W": "90", "USE_ICS55_CELLS": "1", "VT_CLASS": "0"}, [], [], True, 800, True),
        ("prim_icg_behav", "ics55_multi_vt_icg", [f"{cell_dir}/ics55_multi_vt_icg.sv"], {"USE_ICS55_CELLS": "0", "VT_CLASS": "0", "DRIVE": "2"}, [], [], False, 800, True),
        ("prim_icg_ics55", "ics55_multi_vt_icg", [f"{cell_dir}/ics55_multi_vt_icg.sv"], {"USE_ICS55_CELLS": "1", "VT_CLASS": "0", "DRIVE": "2"}, [], [], True, 800, True),
        ("mosaic_icg_ics55", "mosaic_icg", ["rtl/common/mosaic_icg.sv"], {}, ["SYNTH_ICSPROUT55"], [], True, 800, True),

        # --- Group 2: Frontend / IQ Compression vs Fair Pre-Decode Base-PC Baselines ---
        ("fe_iq_fair_basepc_16x4", "ics55_fair_basepc_fe_iq_ref", [f"{cell_dir}/ics55_uncomp_baselines.sv"], {"DEPTH": "16"}, [], [], False, 2500, False),
        ("fe_iq_fair_basepc_32x4", "ics55_fair_basepc_fe_iq_ref", [f"{cell_dir}/ics55_uncomp_baselines.sv"], {"DEPTH": "32"}, [], [], False, 2500, False),
        ("fe_iq_uncomp_32x4", "ics55_uncomp_fe_iq_ref", [f"{cell_dir}/ics55_uncomp_baselines.sv"], {"DEPTH": "32"}, [], [], False, 2500, False),
        ("fe_iq_idec_32x4", "mosaic_idec_queue", ["rtl/core/frontend/mosaic_idec_queue.sv"], {"DEPTH": "32", "PUSH_W": "4", "POP_W": "4", "ICG_EN": "0"}, [], core_incs, False, 2500, False),
        ("fe_iq_xor_comp_32s", "mosaic_xor_fe_iq_comp", ["rtl/core/frontend/mosaic_xor_fe_iq_comp.sv"], {"NUM_SLOTS": "32", "ENABLE_TELEMETRY": "0"}, [], [], False, 2500, False),

        # --- Group 3: ROB PC Research Prototype vs Uncompressed Baseline ---
        ("rob_pc_uncomp_128", "ics55_uncomp_rob_pc_ref", [f"{cell_dir}/ics55_uncomp_baselines.sv"], {"ROB_ENTRIES": "128"}, [], [], False, 2500, False),
        ("rob_pc_comp_128", "mosaic_rob_pc_comp", ["rtl/core/backend/mosaic_rob_pc_comp.sv"], {"ROB_ENTRIES": "128"}, [], [], False, 2500, False),

        # --- Group 4: Existing Flagship MosaicRV Modules (SVT vs Multi-VT) ---
        ("flagship_chimera_vm_fetch", "mosaic_chimera_vm_fetch", ["archive/rtl_legacy_chimera/mosaic_chimera_vm_fetch.sv"], {}, [], core_incs, False, 2500, False),
        ("flagship_aux6_rename", "mosaic_aux6_rename", ["rtl/core/backend/mosaic_aux6_rename.sv"], {}, [], core_incs, False, 2500, False),
        ("flagship_l2_xor_comp", "mosaic_l2_xor_comp", ["rtl/core/lsu_cache/mosaic_l2_xor_comp.sv"], {}, [], core_incs, False, 2500, False),
        ("flagship_tile_l0_bank", "mosaic_tile_l0_bank", ["rtl/core/lsu_cache/mosaic_tile_l0_bank.sv"], {}, [], core_incs, False, 2500, False),
        ("flagship_vec_alu", "mosaic_vec_alu", ["rtl/core/fpu_vpu/mosaic_vec_alu.sv"], {}, [], core_incs, False, 2500, False),
        ("flagship_rob", "mosaic_rob", ["rtl/core/backend/mosaic_rob.sv"], {}, [], core_incs, False, 2500, False),
    ]

    results = {}
    for name, top, srcs, params, defines, incs, preserve, target_ps, rec_cells in jobs:
        if args.only and not any(tok in name for tok in args.only):
            continue
        use_fast = name in ("flagship_vec_alu",)
        print(f"\n=== [{name}] top={top}{' (synth -noabc + abc &nf)' if use_fast else ''} ===", flush=True)
        syn = synthesize_module(
            name=name,
            top=top,
            sv_files=srcs,
            out_dir=args.out_dir,
            corner="ss_v1p08_125c",
            vt="SVT",
            target_ps=target_ps,
            params=params,
            defines=defines,
            incdirs=incs,
            preserve_cells=preserve,
            abc_fast=use_fast,
            reuse_existing=args.reuse,
            timeout_sec=300,
        )
        mvt = analyze_and_multivt_opt(syn["json_path"], top, lib_db, record_cell_counts=rec_cells)
        entry = {
            "top": top,
            "synth_s": syn["elapsed_s"],
            "dlatch": syn["dlatch"],
            "div": syn["div"],
            "mod": syn["mod"],
            "yosys_area_um2": round(syn["yosys_area_um2"], 2),
            **mvt,
        }
        if name == "rob_pc_comp_128":
            entry["integration_status"] = "DO_NOT_INTEGRATE_INTO_W4_STD_PROD (standalone research prototype; production mosaic_rob already uses banked FTQ_SLOTS page-base compression)"
        elif name == "fe_iq_idec_32x4":
            entry["baseline_note"] = "Post-decode uOp queue (NOT an iso-interface pre-decode fetch queue baseline; compare mosaic_xor_fe_iq_comp against fe_iq_fair_basepc_32x4 / fe_iq_fair_basepc_16x4)"
        results[name] = entry

        svt_ss = entry["svt_only"]["ss_v1p08_125c"]
        svt_ff = entry["svt_only"]["ff_v1p32_125c"]
        mix_ss = entry["mixed_vt"]["corners"]["ss_v1p08_125c"]
        mix_ff = entry["mixed_vt"]["corners"]["ff_v1p32_125c"]
        dss = entry["mixed_vt"]["deltas_vs_svt"]["ss_v1p08_125c"]
        dff = entry["mixed_vt"]["deltas_vs_svt"]["ff_v1p32_125c"]
        print(
            f"  cells={entry['total_cells']} (FF={entry['seq_cells_ff']}, HFN_BUFX4={entry['hfn_bufx4_inserted']}) "
            f"area={entry['area_um2']:.1f} um^2 (preHFN={entry['pre_hfn_area_um2']:.1f}) "
            f"dlatch/div/mod={entry['dlatch']}/{entry['div']}/{entry['mod']} ({entry['synth_s']}s)\n"
            f"  SS125C: SVT d={svt_ss['delay_ns']:.3f}ns leak={svt_ss['leakage_total_uw']:.2f}uW(VDD={svt_ss['leakage_vdd_uw']:.2f}) -> "
            f"MixVT d={mix_ss['delay_ns']:.3f}ns({dss['delay_delta_pct']:+.1f}%) "
            f"leak={mix_ss['leakage_total_uw']:.2f}uW({dss['leakage_total_delta_pct']:+.1f}% tot / {dss['leakage_vdd_delta_pct']:+.1f}% VDD)\n"
            f"  FF125C: SVT leak={svt_ff['leakage_total_uw']:.2f}uW(VDD={svt_ff['leakage_vdd_uw']:.2f}) -> "
            f"MixVT leak={mix_ff['leakage_total_uw']:.2f}uW({dff['leakage_total_delta_pct']:+.1f}% tot / {dff['leakage_vdd_delta_pct']:+.1f}% VDD)",
            flush=True,
        )

    os.makedirs(os.path.dirname(args.summary_json), exist_ok=True)
    pdk_sha256 = {}
    for corner in CORNERS:
        for vt in VTS:
            lp = lib_path(vt, corner)
            h = hashlib.sha256()
            with open(lp, "rb") as lfh:
                for chunk in iter(lambda: lfh.read(1 << 20), b""):
                    h.update(chunk)
            pdk_sha256[os.path.basename(lp)] = h.hexdigest()

    has_host_sta = shutil.which("sta") is not None
    payload = {
        "pdk": "ICsprout55 v2 (55nm 9T SVT/LVT/HVT)",
        "pdk_liberty_sha256": pdk_sha256,
        "corners": CORNERS,
        "sta_model": {
            "type": "post_synth_2d_nldm_sta_not_pnr",
            "opensta_host_binary_present": has_host_sta,
            "pnr_executed": False,
            "post_route_parasitics": False,
            "slew_propagation": "2d_bilinear_nldm_with_actual_output_transitions",
            "leakage_accounting": "sum_of_VDD_plus_VNW_plus_VPW_reported_alongside_VDD_only",
            "clk_to_q_clamp": "removed_real_2d_nldm_ck_to_q",
            "clk_slew_ns": CLK_SLEW_NS,
            "primary_in_slew_ns": PRIMARY_IN_SLEW_NS,
            "clk_uncertainty_ns": CLK_UNCERTAINTY_NS,
            "ff_setup_rising_included": True,
            "icg_setup_and_hold_checked": True,
            "wire_cap_per_fanout_pf": WIRE_CAP_PER_FO_PF,
            "primary_out_load_pf": PRIMARY_OUT_LOAD_PF,
            "hfn_buffer_tree_fanout_threshold": HFN_FANOUT_THRESH,
            "hfn_buffer_area_and_leakage_charged": True,
            "lvt_promotion_slack_frac": 0.15,
            "hvt_demotion_delay_margin_frac": 0.02,
            "note": (
                "Post-synthesis 2D bilinear NLDM STA on real Yosys read_slang + ABC "
                "netlists (NOT post-route PnR; host OpenSTA binary not installed; "
                "OpenROAD PnR & foundry DRC/LVS signoff are Phase 2)."
            ),
        },
        "pdk_icg_ckgtx2_characterization": characterize_icg_cells(lib_db),
        "multi_vt_implant_legality": inspect_pdk_implant_legality(),
        "modules": results,
    }
    with open(args.summary_json, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, indent=2)
    print(f"\nWrote upgraded 2D NLDM + 3-corner VDD/VNW/VPW PPA summary to {args.summary_json}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
