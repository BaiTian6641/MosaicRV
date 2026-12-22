#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Host Yosys `ICsprout55_9TSVT` Before-vs-After Synthesis & Liberty
Energy Quantification for `mosaic_tile_l0` (16 KiB, 4-bank W4_STD_PROD) and
`mosaic_tile_l0_bank` (4 KiB single-bank PnR target).

Runs strictly on host (`OMP_NUM_THREADS=1`, workers=1, NO Docker/OpenROAD):
  1. Before (`USE_ICS55_HARD_SRAM=0`): behavioral 1R1W `$mem_v2` data arrays
  2. After  (`USE_ICS55_HARD_SRAM=1`): 16 x `ics55_ecos_sram_64x128_m4` hard macros
  3. Bank   (`mosaic_tile_l0_bank`, `USE_ICS55_HARD_SRAM=1`): 4 x `64x128_m4` netlist
     staged for OpenROAD PnR upon `[pnr-go]`
  4. Official Liberty power/energy extraction for 64x128 Tile-L0 slice vs 64-macro L1D
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "../../../.."))
OUT_DIR = os.path.join(REPO_ROOT, "build", "icsprout55_tile_l0_synth")

STDCELL_LIB = os.environ.get(
    "ICS55_STDCELL_LIB",
    "/Users/flare/mosaic-ref/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib",
)
SRAM_64X128_LIB = os.environ.get(
    "ICS55_SRAM_64X128_LIB",
    "/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/lib/ics55_ecos_sram_64x128_m4_tt1p2v25cctyp.lib",
)
SRAM_128X64_LIB = os.environ.get(
    "ICS55_SRAM_128X64_LIB",
    "/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/ics55_ecos_sram_128x64_m4_vt2/ics55_ecos_sram_128x64_m4_vt2/lib/ics55_ecos_sram_128x64_m4_vt2_tt1p2v25cctyp.lib",
)
SRAM_64X128_V = os.environ.get(
    "ICS55_SRAM_64X128_V",
    "/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/verilog/ics55_ecos_sram_64x128_m4.v",
)
SRAM_64X128_LEF = os.environ.get(
    "ICS55_SRAM_64X128_LEF",
    "/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros/ics55_ecos_sram_64x128_m4/ics55_ecos_sram_64x128_m4/lef/ics55_ecos_sram_64x128_m4.lef",
)


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_sram_lib_metrics(lib_path: str) -> dict:
    with open(lib_path, "r", encoding="utf-8") as fh:
        txt = fh.read()
    area_m = re.search(r"area\s*:\s*([0-9.]+)\s*;", txt)
    area_um2 = float(area_m.group(1)) if area_m else 0.0

    # Leakage power (in pW per header leakage_power_unit: "1pW")
    leak_ceb1_m = re.search(
        r'leakage_power\(\)\s*\{[^}]*when\s*:\s*"CEB"\s*;[^}]*value\s*:\s*([0-9.eE+-]+)\s*;',
        txt, re.S,
    )
    leak_ceb0_m = re.search(
        r'leakage_power\(\)\s*\{[^}]*when\s*:\s*"!CEB"\s*;[^}]*value\s*:\s*([0-9.eE+-]+)\s*;',
        txt, re.S,
    )
    leak_ceb1_uw = (float(leak_ceb1_m.group(1)) * 1e-6) if leak_ceb1_m else 0.0
    leak_ceb0_uw = (float(leak_ceb0_m.group(1)) * 1e-6) if leak_ceb0_m else 0.0

    # CLK internal_power (unit = 1V * 1mA * 1ns = 1 pJ)
    rd_m = re.search(
        r'internal_power\s*\(\)\s*\{[^}]*when\s*:\s*"!MARE\s*&\s*!CEB\s*&\s*GWEB"\s*;[^}]*rise_power\(POWER\)\s*\{\s*values\(\s*"([0-9.]+)',
        txt, re.S,
    )
    wr_m = re.search(
        r'internal_power\s*\(\)\s*\{[^}]*when\s*:\s*"!MARE\s*&\s*!CEB\s*&\s*!GWEB"\s*;[^}]*rise_power\(POWER\)\s*\{\s*values\(\s*"([0-9.]+)',
        txt, re.S,
    )
    rd_pj = float(rd_m.group(1)) if rd_m else 0.0
    wr_pj = float(wr_m.group(1)) if wr_m else 0.0
    return {
        "lib": lib_path,
        "sha256": sha256_file(lib_path),
        "area_um2": round(area_um2, 5),
        "read_energy_pj": round(rd_pj, 4),
        "write_energy_pj": round(wr_pj, 4),
        "standby_leakage_ceb1_uw": round(leak_ceb1_uw, 4),
        "active_leakage_ceb0_uw": round(leak_ceb0_uw, 4),
    }


def parse_yosys_stat(log_text: str) -> dict:
    # Take the LAST stat block in the log (post-mapping)
    blocks = list(re.finditer(r"===\s+\S+\s+===(.*?)(?=\n\d+\.\s|\nEnd of script|\Z)", log_text, re.S))
    last = blocks[-1].group(1) if blocks else log_text

    cells: dict[str, int] = {}
    # Yosys 0.69+ format: "<count> <area-or-dash>   <cell_name>"
    for m in re.finditer(r"^\s+(\d+)\s+(?:[0-9.eE+-]+|-)\s{2,}(\S+)\s*$", last, re.M):
        cnt, cname = int(m.group(1)), m.group(2)
        if cname not in ("wires", "wire", "public", "ports", "port", "memories", "memory", "processes", "cells"):
            cells[cname] = cnt
    # Legacy Yosys format fallback: "<cell_name> <count>"
    if not cells:
        for m in re.finditer(r"^\s+(\S+)\s+(\d+)\s*$", last, re.M):
            cname, cnt = m.group(1), int(m.group(2))
            if cname not in ("wires", "bits", "memories", "processes", "cells"):
                cells[cname] = cnt

    num_cells_m = re.search(r"^\s+(\d+)\s+(?:[0-9.eE+-]+|-)\s+cells\s*$", last, re.M)
    if not num_cells_m:
        num_cells_m = re.search(r"Number of cells:\s+(\d+)", last)
    total_cells = int(num_cells_m.group(1)) if num_cells_m else sum(cells.values())

    chip_area_m = re.search(r"Chip area for module[^:]*:\s+([0-9.]+)", last)
    chip_area_um2 = float(chip_area_m.group(1)) if chip_area_m else 0.0

    seq_area_m = re.search(r"of which used for sequential elements:\s+([0-9.]+)", last)
    seq_area_um2 = float(seq_area_m.group(1)) if seq_area_m else 0.0

    # Count FFs (all mapped DFF* / EDFF* / SDFF* / LDFF* / $_DFF* / $dff / $sdff cells)
    ff_count = sum(
        cnt for cname, cnt in cells.items()
        if re.match(r"^(E?DFF|SDFF|LDFF|\$dff|\$sdff|\$_DFF|\$_SDFF)", cname, re.I)
    )
    latch_count = sum(
        cnt for cname, cnt in cells.items()
        if re.search(r"(dlatch|adlatch|latch|^LAT)", cname, re.I)
    )
    mod_div_count = sum(
        cnt for cname, cnt in cells.items()
        if cname in ("$mod", "$div", "$modfloor", "$divfloor")
    )
    sram_64x128_count = cells.get("ics55_ecos_sram_64x128_m4", 0)

    # Check memory_map log lines for data_mem_q fallback vs tag memory_map
    data_mem_map_hits = re.findall(r"Mapping memory .*data_mem_q.*", log_text)
    all_mem_map_hits = re.findall(r"Mapping memory .*", log_text)
    mem_v2_pre = re.findall(r"^\s+(\d+)\s+-\s+\$mem_v2\b", log_text, re.M)
    if not mem_v2_pre:
        mem_v2_pre = re.findall(r"^\s+\$mem_v2\s+(\d+)", log_text, re.M)

    return {
        "total_cells": total_cells,
        "ff_count": ff_count,
        "sram_64x128_count": sram_64x128_count,
        "latch_count": latch_count,
        "mod_div_count": mod_div_count,
        "chip_area_um2": round(chip_area_um2, 3),
        "chip_area_mm2": round(chip_area_um2 / 1e6, 6),
        "seq_area_um2": round(seq_area_um2, 3),
        "data_mem_q_memory_map_count": len(data_mem_map_hits),
        "all_memory_map_count": len(all_mem_map_hits),
        "mem_v2_counts_seen": [int(x) for x in mem_v2_pre],
    }


def run_yosys(label: str, ys_script: str, log_path: str) -> dict:
    env = dict(os.environ)
    env["OMP_NUM_THREADS"] = "1"
    ys_path = os.path.join(OUT_DIR, f"{label}.ys")
    with open(ys_path, "w", encoding="utf-8") as fh:
        fh.write(ys_script)

    t0 = time.monotonic()
    print(f"=== Yosys ICsprout55_9TSVT synth: {label} (OMP_NUM_THREADS=1) ===", flush=True)
    proc = subprocess.run(
        ["yosys", "-s", ys_path],
        cwd=REPO_ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True,
    )
    elapsed = round(time.monotonic() - t0, 2)
    with open(log_path, "w", encoding="utf-8") as fh:
        fh.write(proc.stdout)
    if proc.returncode != 0:
        print(f"ERROR: Yosys {label} failed (rc={proc.returncode}); tail of {log_path}:", file=sys.stderr)
        print("\n".join(proc.stdout.splitlines()[-40:]), file=sys.stderr)
        sys.exit(proc.returncode)
    st = parse_yosys_stat(proc.stdout)
    st["wall_seconds"] = elapsed
    st["log"] = os.path.relpath(log_path, REPO_ROOT)
    print(
        f"  [{label}] wall={elapsed}s cells={st['total_cells']} FFs={st['ff_count']} "
        f"64x128_macros={st['sram_64x128_count']} chip_area={st['chip_area_mm2']:.4f}mm2 "
        f"data_mem_map={st['data_mem_q_memory_map_count']} latches={st['latch_count']} mod/div={st['mod_div_count']}",
        flush=True,
    )
    return st


def make_synth_script(
    top_mod: str,
    chparam_str: str,
    sv_files: list[str],
    out_netlist: str,
    opt_ports: bool,
    with_sram_lib: bool,
    map_abc: bool = True,
) -> str:
    defines = "-DSYNTHESIS" + (" -DMOSAIC_TILE_L0_OPT_PORTS" if opt_ports else "")
    lines = [
        f"read_liberty -lib {STDCELL_LIB}",
    ]
    if with_sram_lib:
        lines.append(f"read_liberty -lib {SRAM_64X128_LIB}")
    for f in sv_files:
        lines.append(f"read_verilog -sv {defines} {f}")
    lines += [
        f"chparam {chparam_str} {top_mod}",
        f"hierarchy -check -top {top_mod}",
        "proc",
        "flatten",
        "opt_expr",
        "opt_clean",
        "check",
        "opt -nodffe -nosdff",
        "fsm",
        "opt",
        "wreduce",
        "peepopt",
        "opt_clean",
        "alumacc",
        "share",
        "opt",
        "memory -nomap",
        "opt_clean",
        "stat",
        "memory_map",
        "opt -full",
        "techmap",
        "opt -fast",
        f"dfflibmap -liberty {STDCELL_LIB}",
    ]
    if map_abc:
        lines += [
            f"abc -liberty {STDCELL_LIB} -D 2500",
            "setundef -zero",
            "hilomap -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y",
            "opt_clean -purge",
        ]
    else:
        lines += ["opt_clean -purge"]
    stat_libs = f"-liberty {STDCELL_LIB}" + (f" -liberty {SRAM_64X128_LIB}" if with_sram_lib else "")
    lines += [
        "check -noinit",
        f"stat {stat_libs}",
        f"write_verilog -noattr -noexpr {out_netlist}",
    ]
    return "\n".join(lines) + "\n"


def main() -> int:
    reparse_only = ("--reparse-only" in sys.argv[1:])
    os.makedirs(OUT_DIR, exist_ok=True)
    for p in (STDCELL_LIB, SRAM_64X128_LIB, SRAM_128X64_LIB, SRAM_64X128_V, SRAM_64X128_LEF):
        if not os.path.isfile(p):
            print(f"ERROR: Required PDK/SRAM file missing: {p}", file=sys.stderr)
            return 2

    bank_sv = "rtl/core/lsu_cache/mosaic_tile_l0_bank.sv"
    l0_sv = "rtl/core/lsu_cache/mosaic_tile_l0.sv"
    wrap_sv = "products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv"

    after_net = os.path.join(OUT_DIR, "mosaic_tile_l0_after_ics55.v")
    after_log = os.path.join(OUT_DIR, "yosys_after.log")
    bank_net = os.path.join(OUT_DIR, "mosaic_tile_l0_bank_ics55_synth.v")
    bank_log = os.path.join(OUT_DIR, "yosys_bank_ics55.log")
    before_net = os.path.join(OUT_DIR, "mosaic_tile_l0_before_ics55.v")
    before_log = os.path.join(OUT_DIR, "yosys_before.log")

    def parse_existing(log_p: str) -> dict:
        with open(log_p, "r", encoding="utf-8") as fh:
            txt = fh.read()
        st = parse_yosys_stat(txt)
        tm = re.search(r"time:\s+([0-9.]+)s", txt)
        st["wall_seconds"] = round(float(tm.group(1)), 2) if tm else 0.0
        st["log"] = os.path.relpath(log_p, REPO_ROOT)
        return st

    if reparse_only:
        st_after = parse_existing(after_log)
        st_bank = parse_existing(bank_log)
        st_before = parse_existing(before_log)
    else:
        # 1. AFTER (`USE_ICS55_HARD_SRAM=1`, 16 x 64x128 hard macros)
        after_ys = make_synth_script(
            top_mod="mosaic_tile_l0",
            chparam_str="-set SETS 64 -set WAYS 4 -set LINES_PER_PAGE 32 -set BANKED_EN 1 -set SYNC_DATA_RD 1 -set NUM_BANKS 4 -set USE_ICS55_HARD_SRAM 1",
            sv_files=[wrap_sv, bank_sv, l0_sv],
            out_netlist=after_net,
            opt_ports=True,
            with_sram_lib=True,
            map_abc=True,
        )
        st_after = run_yosys("after_ics55", after_ys, after_log)

        # 2. SINGLE-BANK PnR NETLIST (`mosaic_tile_l0_bank`, 4 x 64x128 hard macros)
        bank_ys = make_synth_script(
            top_mod="mosaic_tile_l0_bank",
            chparam_str="-set BANK_W 2 -set BANK_ID 0 -set BANK_SETS 16 -set WAYS 4 -set LINES_PER_PAGE 32 -set SYNC_DATA_RD 1 -set USE_ICS55_HARD_SRAM 1",
            sv_files=[wrap_sv, bank_sv],
            out_netlist=bank_net,
            opt_ports=False,
            with_sram_lib=True,
            map_abc=True,
        )
        st_bank = run_yosys("bank_ics55", bank_ys, bank_log)

        # 3. BEFORE (`USE_ICS55_HARD_SRAM=0`, behavioral $mem_v2 -> ~131,072+ data DFFs!)
        before_ys = make_synth_script(
            top_mod="mosaic_tile_l0",
            chparam_str="-set SETS 64 -set WAYS 4 -set LINES_PER_PAGE 32 -set BANKED_EN 1 -set SYNC_DATA_RD 1 -set NUM_BANKS 4 -set USE_ICS55_HARD_SRAM 0",
            sv_files=[bank_sv, l0_sv],
            out_netlist=before_net,
            opt_ports=True,
            with_sram_lib=False,
            map_abc=True,
        )
        st_before = run_yosys("before_ics55", before_ys, before_log)

    # 4. Liberty power & energy comparison
    sram64 = parse_sram_lib_metrics(SRAM_64X128_LIB)
    sram128 = parse_sram_lib_metrics(SRAM_128X64_LIB)

    macro_area_16_um2 = round(16 * sram64["area_um2"], 3)
    macro_area_16_mm2 = round(macro_area_16_um2 / 1e6, 6)
    after_stdcell_um2 = round(st_after["chip_area_um2"] - macro_area_16_um2, 3)
    after_stdcell_mm2 = round(after_stdcell_um2 / 1e6, 6)
    before_stdcell_um2 = st_before["chip_area_um2"]
    before_stdcell_mm2 = st_before["chip_area_mm2"]

    ff_delta = st_before["ff_count"] - st_after["ff_count"]
    ff_red_pct = round(100.0 * ff_delta / max(1, st_before["ff_count"]), 2)
    stdcell_area_delta_mm2 = round(before_stdcell_mm2 - after_stdcell_mm2, 6)
    stdcell_area_red_pct = round(100.0 * stdcell_area_delta_mm2 / max(1e-9, before_stdcell_mm2), 2)
    total_area_delta_mm2 = round(before_stdcell_mm2 - st_after["chip_area_mm2"], 6)
    total_area_red_pct = round(100.0 * total_area_delta_mm2 / max(1e-9, before_stdcell_mm2), 2)

    l0_1slice_rd_pj = sram64["read_energy_pj"]
    l0_4slice_bank_rd_pj = round(4 * sram64["read_energy_pj"], 4)
    l0_16slice_all_rd_pj = round(16 * sram64["read_energy_pj"], 4)
    l1d_64macro_rd_pj = round(64 * sram128["read_energy_pj"], 4)
    l1d_16macro_rd_pj = round(16 * sram128["read_energy_pj"], 4)

    metrics = {
        "pdk": "ICsprout55 v2 (v2-2026.10.28-r1, 9T SVT tt_v1p2_25c)",
        "stdcell_lib": STDCELL_LIB,
        "stdcell_lib_sha256": sha256_file(STDCELL_LIB),
        "sram_64x128_m4": {
            **sram64,
            "verilog": SRAM_64X128_V,
            "verilog_sha256": sha256_file(SRAM_64X128_V),
            "lef": SRAM_64X128_LEF,
            "lef_sha256": sha256_file(SRAM_64X128_LEF),
            "dimensions_um": "567.630 x 34.535",
        },
        "sram_128x64_m4_vt2_l1d": sram128,
        "before_behavioral_1r1w": st_before,
        "after_ics55_1rw_16macros": {
            **st_after,
            "bare_sram_macro_area_um2": macro_area_16_um2,
            "bare_sram_macro_area_mm2": macro_area_16_mm2,
            "stdcell_only_area_um2": after_stdcell_um2,
            "stdcell_only_area_mm2": after_stdcell_mm2,
            "netlist": os.path.relpath(after_net, REPO_ROOT),
        },
        "single_bank_pnr_target": {
            **st_bank,
            "bare_sram_macro_area_um2": round(4 * sram64["area_um2"], 3),
            "bare_sram_macro_area_mm2": round(4 * sram64["area_um2"] / 1e6, 6),
            "stdcell_only_area_um2": round(st_bank["chip_area_um2"] - 4 * sram64["area_um2"], 3),
            "stdcell_only_area_mm2": round((st_bank["chip_area_um2"] - 4 * sram64["area_um2"]) / 1e6, 6),
            "netlist": os.path.relpath(bank_net, REPO_ROOT),
        },
        "delta_before_vs_after": {
            "ff_reduction_count": ff_delta,
            "ff_reduction_pct": ff_red_pct,
            "stdcell_area_reduction_mm2": stdcell_area_delta_mm2,
            "stdcell_area_reduction_pct": stdcell_area_red_pct,
            "total_area_reduction_mm2": total_area_delta_mm2,
            "total_area_reduction_pct": total_area_red_pct,
        },
        "liberty_energy_comparison_tt1p2v25c": {
            "l0_1slice_scalar_read_pj": l0_1slice_rd_pj,
            "l0_4slice_ungated_bank_read_pj": l0_4slice_bank_rd_pj,
            "l0_16slice_ungated_array_read_pj": l0_16slice_all_rd_pj,
            "l0_bank_slice_gating_saving_pct": round(100.0 * (1.0 - l0_1slice_rd_pj / l0_4slice_bank_rd_pj), 2),
            "l0_array_slice_gating_saving_pct": round(100.0 * (1.0 - l0_1slice_rd_pj / l0_16slice_all_rd_pj), 2),
            "l1d_64macro_full_lookup_read_pj": l1d_64macro_rd_pj,
            "l1d_16macro_4way_bank_read_pj": l1d_16macro_rd_pj,
            "l0_1slice_vs_l1d_64macro_ratio": round(l1d_64macro_rd_pj / l0_1slice_rd_pj, 2),
            "l0_1slice_vs_l1d_64macro_saving_pct": round(100.0 * (1.0 - l0_1slice_rd_pj / l1d_64macro_rd_pj), 2),
            "l0_1slice_vs_l1d_16macro_ratio": round(l1d_16macro_rd_pj / l0_1slice_rd_pj, 2),
            "l0_1slice_vs_l1d_16macro_saving_pct": round(100.0 * (1.0 - l0_1slice_rd_pj / l1d_16macro_rd_pj), 2),
            "l0_16macro_standby_leakage_ceb1_uw": round(16 * sram64["standby_leakage_ceb1_uw"], 3),
            "l1d_64macro_standby_leakage_ceb1_uw": round(64 * sram128["standby_leakage_ceb1_uw"], 3),
        },
    }

    metrics_path = os.path.join(SCRIPT_DIR, "metrics_ics55_tile_l0.json")
    with open(metrics_path, "w", encoding="utf-8") as fh:
        json.dump(metrics, fh, indent=2)
        fh.write("\n")

    print("========================================================================")
    print(f"Wrote verified 55nm metrics -> {os.path.relpath(metrics_path, REPO_ROOT)}")
    print(f"  FFs     : {st_before['ff_count']} -> {st_after['ff_count']} (-{ff_delta}, -{ff_red_pct}%)")
    print(f"  StdCell : {before_stdcell_mm2:.4f} mm2 -> {after_stdcell_mm2:.4f} mm2 (-{stdcell_area_delta_mm2:.4f} mm2, -{stdcell_area_red_pct}%)")
    print(f"  Total   : {before_stdcell_mm2:.4f} mm2 -> {st_after['chip_area_mm2']:.4f} mm2 (incl. {macro_area_16_mm2:.4f} mm2 16x 64x128 SRAM; -{total_area_red_pct}%)")
    print(f"  Energy  : 1-slice L0 hit = {l0_1slice_rd_pj:.3f} pJ vs 4-slice bank = {l0_4slice_bank_rd_pj:.3f} pJ (-75.0%) vs 64-macro L1D = {l1d_64macro_rd_pj:.3f} pJ ({metrics['liberty_energy_comparison_tt1p2v25c']['l0_1slice_vs_l1d_64macro_ratio']}x lower, -{metrics['liberty_energy_comparison_tt1p2v25c']['l0_1slice_vs_l1d_64macro_saving_pct']}%)")
    print("========================================================================")
    return 0


if __name__ == "__main__":
    sys.exit(main())
