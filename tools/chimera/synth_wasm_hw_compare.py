#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""MosaicRV Wave 16B: Same-PDK Hardware WebAssembly Synthesis & OpenROAD STA Comparison.

Synthesizes MosaicRV Chimera v2 frontends alongside unmodified external open-source
hardware WebAssembly RTL implementations under the EXACT SAME Yosys 0.69 + read_slang +
Liberty + OpenROAD STA flow across 4 targets:
  1. Nangate45        (45nm Open Cell Library, 1.10V TT 25C, NAND2 = 0.798 um^2)
  2. IHP SG13G2       (130nm 7M BiCMOS, 1.20V TT 25C, NAND2 = 7.2576 um^2)
  3. IHP SG13CMOS5L   (130nm 5M Pure CMOS, 1.20V TT 25C, NAND2 = 7.2576 um^2)
  4. Gowin GW5A       (Tang Mega 138K GW5AST-LV138FPG676A: 138,240 LUT4, 340 BSRAM, 298 DSP)

Designs evaluated:
  * mosaic_chimera_v2_fe     : W4-Chimera-MPU 4-wide Chimera v2 frontend (256-DuC, 256-LUT, 32-CAM)
  * mosaic_chimera_pod_fe_w2 : W2 Pod symmetric 1+1 split/fuse Chimera v2 frontend
  * mosaic_chimera_v2_fe_mcu : Single-slice compact MCU Chimera v2 frontend (2-wide, 64-DuC)
  * wasmetal_core            : Millillion/wasmetal (MIT, SHA f03043ae, Wasm Core 3.0 + HardFloat + SIMD128)
                               On ASIC, internal $mem_v2 arrays (188.3 KiB) are cleanly cut &
                               exposed as SRAM macro ports (reporting pure standard-cell logic kGE
                               + exact SRAM macro bits); on GW5A, natively mapped to BSRAM/LUT4/DSP.
  * the_web                  : DavidVentura/the-web (SHA 040ea93c, minimal 12-opcode Wasm FSM soft-core)
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import pathlib
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SLANG_SO = os.environ.get("YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")
EXT_ROOT = pathlib.Path(os.environ.get("WASM_HW_EVAL_DIR", "/tmp/wasm_hw_eval"))
PDK_CACHE = pathlib.Path.home() / ".cache" / "mosaic_130nm_pdk"
LIMA_VM = os.environ.get("MOSAIC_LIMA_VM", "mosaic-rosetta")
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")

# Cached Liberty paths (matching products/w4_chimera_mpu/pnr/scripts/run_130nm_pnr.py)
ASIC_PDKS = {
    "nangate45": {
        "display": "Nangate45 (45nm TT 1.10V 25C)",
        "host_lib": str(PDK_CACHE / "NangateOpenCellLibrary_typical.dontuse_0cffe1a219de.lib"),
        "orfs_lib": "/OpenROAD-flow-scripts/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib",
        "orfs_lefs": [
            "/OpenROAD-flow-scripts/flow/platforms/nangate45/lef/NangateOpenCellLibrary.tech.lef",
            "/OpenROAD-flow-scripts/flow/platforms/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef",
        ],
        "nand2_um2": 0.798,
        "abc_d_ps": 1800,
        "clk_period_ns": 5.0,
    },
    "ihp_sg13g2": {
        "display": "IHP SG13G2 (130nm 7M TT 1.20V 25C)",
        "host_lib": str(PDK_CACHE / "sg13g2_stdcell_typ_1p20V_25C.dontuse_c04edc50aa75.lib"),
        "orfs_lib": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lib/sg13g2_stdcell_typ_1p20V_25C.lib",
        "orfs_lefs": [
            "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lef/sg13g2_tech.lef",
            "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lef/sg13g2_stdcell.lef",
        ],
        "nand2_um2": 7.2576,
        "abc_d_ps": 3500,
        "clk_period_ns": 10.0,
    },
    "ihp_sg13cmos5l": {
        "display": "IHP SG13CMOS5L (130nm 5M TT 1.20V 25C)",
        "host_lib": str(PDK_CACHE / "sg13cmos5l_stdcell_typ_1p20V_25C.dontuse_52e91de47e2d.lib"),
        "orfs_lib": "/pdk/sg13cmos5l_stdcell_typ_1p20V_25C.lib",
        "orfs_lefs": [
            "/pdk/sg13cmos5l_tech.lef",
            "/pdk/sg13cmos5l_stdcell.lef",
        ],
        "mount_pdk": str(PDK_CACHE / "ihp_sg13cmos5l_pdk"),
        "nand2_um2": 7.2576,
        "abc_d_ps": 3500,
        "clk_period_ns": 10.0,
    },
}

DEV_GW5A_LUT4 = 138_240
DEV_GW5A_DFF = 138_240
DEV_GW5A_BSRAM = 340
DEV_GW5A_DSP = 298

CHIMERA_CORE_SRCS = [
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv"),
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_cbc.sv"),
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv"),
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv"),
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv"),
]

CHIMERA_POD_SRCS = CHIMERA_CORE_SRCS + [
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_pod_fe.sv"),
]

CHIMERA_V25_UOC_SRCS = [
    str(REPO_ROOT / "rtl/core/chimera/mosaic_chimera_uop_cache.sv"),
]

CHIMERA_V25_SRCS = CHIMERA_CORE_SRCS + [
    str(REPO_ROOT / "rtl/core/chimera/mosaic_chimera_uop_cache.sv"),
    str(REPO_ROOT / "rtl/core/chimera/mosaic_chimera_l2_uoc.sv"),
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_peephole.sv"),
    str(REPO_ROOT / "archive/rtl_legacy_chimera/mosaic_chimera_v25_fe.sv"),
]

CHIMERA_INCS = [
    str(REPO_ROOT / "build/p3/rtl"),
    str(REPO_ROOT / "rtl/common"),
    str(REPO_ROOT / "rtl/core"),
]


def get_designs() -> list[dict]:
    wm_root = EXT_ROOT / "wasmetal"
    wm_sv = sorted(glob.glob(str(wm_root / "rtl/*.sv")))
    wm_hf = sorted(glob.glob(str(wm_root / "third_party/hardfloat/source/*.v"))) + [
        str(wm_root / "third_party/hardfloat/source/RISCV/HardFloat_specialize.v")
    ]
    tw_root = EXT_ROOT / "the-web"
    tw_v = [
        str(tw_root / "src/cpu.v"),
        str(tw_root / "src/wasm.v"),
        str(tw_root / "src/memory.v"),
        str(tw_root / "src/control.v"),
    ]

    return [
        {
            "id": "mosaic_chimera_v25_fe",
            "label": "MosaicRV Chimera v2.5 (W4-MPU, 4W, 256-UOC 4-Way + 128-CBC)",
            "origin": "MosaicRV (Apache-2.0)",
            "top": "mosaic_chimera_v25_fe",
            "clk_port": "clk_i",
            "frontend": "slang",
            "files": CHIMERA_V25_SRCS,
            "incs": CHIMERA_INCS,
            "params": ["EMIT_W=4", "UOC_ENTRIES=256", "UOC_WAYS=4", "CBC_ENTRIES=128", "FRAME_WIN=8", "LOCAL_DEPTH=24"],
            "cut_large_mems": True,
        },
        {
            "id": "mosaic_chimera_v25_fe_512",
            "label": "MosaicRV Chimera v2.5 (W4-MPU, 4W, 512-UOC 4-Way + 128-CBC)",
            "origin": "MosaicRV (Apache-2.0)",
            "top": "mosaic_chimera_v25_fe",
            "clk_port": "clk_i",
            "frontend": "slang",
            "files": CHIMERA_V25_SRCS,
            "incs": CHIMERA_INCS,
            "params": ["EMIT_W=4", "UOC_ENTRIES=512", "UOC_WAYS=4", "CBC_ENTRIES=128", "FRAME_WIN=8", "LOCAL_DEPTH=24"],
            "cut_large_mems": True,
        },
        {
            "id": "mosaic_chimera_uop_cache",
            "label": "MosaicRV Chimera v2.5 Uop-Cache Standalone (256-UOC 4-Way, 8-Win)",
            "origin": "MosaicRV (Apache-2.0)",
            "top": "mosaic_chimera_uop_cache",
            "clk_port": "clk_i",
            "frontend": "slang",
            "files": CHIMERA_V25_UOC_SRCS,
            "incs": CHIMERA_INCS,
            "params": ["ENTRIES=256", "WAYS=4", "EMIT_W=4", "FRAME_WIN=8"],
            "cut_large_mems": True,
        },
        {
            "id": "mosaic_chimera_v2_fe",
            "label": "MosaicRV Chimera v2 (W4-MPU, 4W, 256-DuC)",
            "origin": "MosaicRV (Apache-2.0)",
            "top": "mosaic_chimera_v2_fe",
            "clk_port": "clk_i",
            "frontend": "slang",
            "files": CHIMERA_CORE_SRCS,
            "incs": CHIMERA_INCS,
            "params": ["EMIT_W=4", "CBC_ENTRIES=256", "LOCAL_DEPTH=24"],
            "cut_large_mems": True,
        },
        {
            "id": "mosaic_chimera_v2_fe_mcu",
            "label": "MosaicRV Chimera v2 Compact (MCU, 2W, 64-DuC)",
            "origin": "MosaicRV (Apache-2.0)",
            "top": "mosaic_chimera_v2_fe",
            "clk_port": "clk_i",
            "frontend": "slang",
            "files": CHIMERA_CORE_SRCS,
            "incs": CHIMERA_INCS,
            "params": ["EMIT_W=2", "CBC_ENTRIES=64", "CAM_ENTRIES=8", "CSTACK_DEPTH=16", "LOCAL_DEPTH=24"],
            "cut_large_mems": True,
        },
        {
            "id": "mosaic_chimera_pod_fe_w2",
            "label": "MosaicRV Chimera v2 W2 Pod (1+1 Split/Fuse)",
            "origin": "MosaicRV (Apache-2.0)",
            "top": "mosaic_chimera_pod_fe",
            "clk_port": "clk_i",
            "frontend": "slang",
            "files": CHIMERA_POD_SRCS,
            "incs": CHIMERA_INCS,
            "params": ["SLICE_EMIT_W=1", "LOCAL_DEPTH=24"],
            "cut_large_mems": True,
        },
        {
            "id": "wasmetal_core",
            "label": "Millillion/wasmetal (Wasm Core 3.0 + FPU + SIMD)",
            "origin": "Millillion/wasmetal (MIT, SHA f03043ae)",
            "top": "wasmetal_core",
            "clk_port": "clk",
            "frontend": "slang",
            "files": wm_sv + wm_hf,
            "incs": [
                str(wm_root / "third_party/hardfloat/source"),
                str(wm_root / "third_party/hardfloat/source/RISCV"),
            ],
            "params": [],
            "cut_large_mems": True,
        },
        {
            "id": "the_web",
            "label": "DavidVentura/the-web (12-op Minimal FSM)",
            "origin": "DavidVentura/the-web (SHA 040ea93c)",
            "top": "control",
            "clk_port": "clk",
            "frontend": "verilog",
            "files": tw_v,
            "incs": [str(tw_root)],
            "params": [],
            "cut_large_mems": True,
        },
    ]


def build_read_cmd(d: dict) -> str:
    incs = " ".join(f"-I {i}" for i in d["incs"])
    files = " ".join(d["files"])
    if d["frontend"] == "slang":
        prms = " ".join(f"-G {p}" for p in d["params"])
        return (
            f"read_slang --std 1800-2017 --single-unit --unroll-limit 65536 -D SYNTHESIS "
            f"{incs} {prms} --top {d['top']} {files}"
        )
    else:
        return f"read_verilog -DSYNTHESIS {incs} {files}"


def parse_asic_stat(log: str, nand2_um2: float) -> dict:
    # Parse pre-cut memory bits from the PRE_CUT_MEM_STAT block (before delete t:$mem_v2)
    mem_bits = 0
    mem_cnt = 0
    pre_m = re.search(r"PRE_CUT_MEM_STAT(.*?)MEMORY_COLLECT", log, re.S)
    if pre_m:
        pre_blk = pre_m.group(1)
        m_cnt = re.search(r"^\s*(\d+)\s+memories\s*$", pre_blk, re.M)
        m_bits = re.search(r"^\s*(\d+)\s+memory bits\s*$", pre_blk, re.M)
        if m_cnt:
            mem_cnt = int(m_cnt.group(1))
        if m_bits:
            mem_bits = int(m_bits.group(1))

    # Extract final stat block
    blocks = re.split(r"=== [^\n]+ ===", log)
    tail = blocks[-1] if blocks else log
    tail = tail.split("End of script")[0]

    area_m = re.search(r"Chip area for module[^\n]*:\s+([0-9.]+)", tail)
    area_um2 = float(area_m.group(1)) if area_m else 0.0
    cells_m = re.search(r"^\s*(\d+)\s+[0-9.E+\-]+\s+cells\s*$", tail, re.M)
    if not cells_m:
        cells_m = re.search(r"^\s*(\d+)\s+cells\s*$", tail, re.M)
    total_cells = int(cells_m.group(1)) if cells_m else 0

    seq_m = re.search(r"of which used for sequential elements:\s+[0-9.]+\s+\(([0-9.]+)%\)", tail)
    seq_area_pct = float(seq_m.group(1)) if seq_m else 0.0

    # Count sequential FF cells from `stat -liberty` table: `<count> <area> <cell_name>`
    ff_cells = 0
    for m in re.finditer(r"^\s*(\d+)\s+[0-9.E+\-]+\s+([A-Za-z0-9_$\-]+)\s*$", tail, re.M):
        cnt = int(m.group(1))
        cname = m.group(2)
        u = cname.upper()
        if any(k in u for k in ("DFF", "DFR", "DFB", "DFQ", "DFX", "SDFF", "DLH", "DLL")):
            ff_cells += cnt

    kge = area_um2 / nand2_um2 / 1000.0 if area_um2 > 0 else 0.0
    return {
        "area_um2": round(area_um2, 2),
        "kge": round(kge, 2),
        "total_cells": total_cells,
        "ff_cells": ff_cells,
        "seq_area_pct": round(seq_area_pct, 2),
        "ext_sram_arrays": mem_cnt,
        "ext_sram_bits": mem_bits,
        "ext_sram_kib": round(mem_bits / 8192.0, 2),
    }


def parse_gowin_stat(log: str) -> dict:
    blocks = re.split(r"=== [^\n]+ ===", log)
    tail = blocks[-1] if blocks else log
    tail = tail.split("End of script")[0]
    counts = {"lut4": 0, "alu": 0, "mux": 0, "dff": 0, "bsram": 0, "dsp": 0, "total": 0}
    for m in re.finditer(r"^\s*(\d+)\s+([A-Za-z0-9_$\-]+)\s*$", tail, re.M):
        cnt = int(m.group(1))
        cell = m.group(2)
        if cell in ("cells", "wires", "wire", "public", "memories", "memory", "processes", "ports"):
            continue
        u = cell.upper()
        if u in ("LUT1", "LUT2", "LUT3", "LUT4", "ROM16"):
            counts["lut4"] += cnt
        elif u == "ALU":
            counts["alu"] += cnt
        elif u.startswith("MUX2_LUT"):
            counts["mux"] += cnt
        elif u.startswith("DFF"):
            counts["dff"] += cnt
        elif u in ("SP", "SPX9", "DP", "DPX9", "SDP", "SDPX9", "SPB", "DPB", "SDPB",
                   "SPX9B", "DPX9B", "SDPX9B", "PROM"):
            counts["bsram"] += cnt
        elif u.startswith(("MULT", "PADD", "ALU54", "DSP")):
            counts["dsp"] += cnt
        counts["total"] += cnt
    counts["lut4_alu_equiv"] = counts["lut4"] + counts["alu"]
    counts["lut_pct_138k"] = round(100.0 * counts["lut4_alu_equiv"] / DEV_GW5A_LUT4, 2)
    counts["bsram_pct_138k"] = round(100.0 * counts["bsram"] / DEV_GW5A_BSRAM, 2)
    counts["dsp_pct_138k"] = round(100.0 * counts["dsp"] / DEV_GW5A_DSP, 2)
    return counts


def run_asic_synth(d: dict, pdk_key: str, out_dir: pathlib.Path) -> dict:
    pdk = ASIC_PDKS[pdk_key]
    lib = pdk["host_lib"]
    tag = f"{d['id']}__{pdk_key}"
    netlist = out_dir / f"{tag}.v"
    log_path = out_dir / f"{tag}.yosys.log"

    read_cmd = build_read_cmd(d)
    if d["cut_large_mems"]:
        # Symmetric SRAM-macro externalization across ALL designs:
        # Record exact pre-cut SRAM inventory, then cut $mem_v2 arrays cleanly into top-level
        # SRAM-macro boundary ports so zero combinational/control logic is pruned!
        clk_w = d["clk_port"]
        mem_pass = (
            "memory_dff; memory_share; opt_mem; "
            "log PRE_CUT_MEM_STAT; stat; "
            "memory_collect; "
            "expose -cut t:$mem_v2 %co1; "
            f"expose t:$mem_v2 %ci1 w:{clk_w} %d; "
            "delete t:$mem_v2; "
            "opt_clean; "
        )
    else:
        mem_pass = "memory; opt; "

    abc_scr = out_dir / f"{tag}.abc.scr"
    abc_scr.write_text(
        f"strash; &get -n; &st; &dch -f; &nf -D {pdk['abc_d_ps']}; &put; buffer -N 16 -c; topo; upsize -c; dnsize -c; stime -c\n",
        encoding="utf-8",
    )

    script = (
        f"{read_cmd}; "
        f"hierarchy -check -top {d['top']}; "
        f"flatten; proc; opt -fast; fsm; opt -fast; "
        f"chformal -remove; delete t:$print; "
        f"{mem_pass}"
        f"techmap; opt -fast; "
        f"dfflibmap -liberty {lib}; "
        f"abc -liberty {lib} -script {abc_scr}; "
        f"opt_clean -purge; "
        f"stat -liberty {lib}; "
        f"write_verilog -noattr -noexpr {netlist}"
    )

    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-p", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt = time.monotonic() - t0
    log_path.write_text(proc.stdout, encoding="utf-8")
    if proc.returncode != 0:
        tail = "\n".join(proc.stdout.splitlines()[-20:])
        return {"status": "FAIL", "elapsed_s": round(dt, 1), "error": tail}

    stats = parse_asic_stat(proc.stdout, pdk["nand2_um2"])
    stats["status"] = "PASS"
    stats["synth_s"] = round(dt, 1)
    stats["netlist"] = str(netlist)
    return stats


def parse_openroad_sta_log(text: str, period: float, sta_rc: int, dt: float) -> dict:
    def parse_section(sec_name: str) -> dict:
        m = re.search(rf"=== {sec_name} ===(.*?)(?:=== STA_|\Z)", text, re.S)
        if not m:
            return {}
        blk = m.group(1)
        arr = re.search(r"([0-9.\-]+)\s+data arrival time", blk)
        req = re.search(r"([0-9.\-]+)\s+data required time", blk)
        slk = re.search(r"([0-9.\-]+)\s+slack", blk)
        if not arr or not req or not slk:
            return {}
        arrival = float(arr.group(1))
        required = float(req.group(1))
        slack = float(slk.group(1))
        is_half_cycle = abs(required - period / 2.0) < abs(required - period)
        if is_half_cycle:
            min_period = 2.0 * (required - slack)
        else:
            min_period = period - slack
        fmax = (1000.0 / min_period) if min_period > 0.01 else 0.0
        return {
            "arrival_ns": round(arrival, 4),
            "required_ns": round(required, 4),
            "slack_ns": round(slack, 4),
            "half_cycle": is_half_cycle,
            "min_period_ns": round(min_period, 4),
            "fmax_mhz": round(fmax, 2),
        }

    return {
        "sta_rc": sta_rc,
        "sta_s": round(dt, 1),
        "r2r": parse_section("STA_R2R_FULL"),
        "all_max": parse_section("STA_ALL_MAX"),
        "posedge_to_posedge": parse_section("STA_POSE_TO_POSE"),
    }


def run_openroad_sta(d: dict, pdk_key: str, netlist_path: str, out_dir: pathlib.Path, reuse: bool = False) -> dict:
    """Run real OpenROAD STA on synthesized standard-cell netlist inside mosaic-rosetta."""
    pdk = ASIC_PDKS[pdk_key]
    tag = f"{d['id']}__{pdk_key}"
    tcl_path = out_dir / f"{tag}.sta.tcl"
    sta_log = out_dir / f"{tag}.sta.log"
    period = pdk["clk_period_ns"]
    clk = d["clk_port"]

    if reuse and sta_log.is_file():
        txt = sta_log.read_text(encoding="utf-8")
        if "=== STA_POSE_TO_POSE ===" in txt:
            return parse_openroad_sta_log(txt, period, 0, 0.0)

    lef_cmds = "\n".join(f"read_lef {lef}" for lef in pdk["orfs_lefs"])
    tcl = f"""
{lef_cmds}
read_liberty {pdk['orfs_lib']}
read_verilog /work/{pathlib.Path(netlist_path).name}
link_design {d['top']}
create_clock -name core_clk -period {period} [get_ports {clk}]
set_input_delay 0.0 -clock core_clk [all_inputs]
set_output_delay 0.0 -clock core_clk [all_outputs]
puts "=== STA_R2R_FULL ==="
report_checks -path_delay max -from [all_registers] -to [all_registers] -digits 4
puts "=== STA_ALL_MAX ==="
report_checks -path_delay max -digits 4
puts "=== STA_POSE_TO_POSE ==="
report_checks -path_delay max -rise_from [all_registers] -rise_to [all_registers] -digits 4
exit
"""
    tcl_path.write_text(tcl, encoding="utf-8")

    mounts = [f"-v {out_dir}:/work"]
    if "mount_pdk" in pdk:
        mounts.append(f"-v {pdk['mount_pdk']}:/pdk:ro")
    mount_str = " ".join(mounts)
    inner_cmd = (
        f"docker run --rm {mount_str} {ORFS_IMAGE} "
        f"bash -lc 'export PATH=/OpenROAD-flow-scripts/tools/install/OpenROAD/bin:$PATH; openroad -exit /work/{tcl_path.name}'"
    )
    t0 = time.monotonic()
    proc = subprocess.run(
        ["limactl", "shell", LIMA_VM, "--", "bash", "-lc", inner_cmd],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt = time.monotonic() - t0
    sta_log.write_text(proc.stdout, encoding="utf-8")
    return parse_openroad_sta_log(proc.stdout, period, proc.returncode, dt)


def run_gowin_synth(d: dict, out_dir: pathlib.Path) -> dict:
    tag = f"{d['id']}__gowin_gw5a"
    log_path = out_dir / f"{tag}.yosys.log"
    read_cmd = build_read_cmd(d)
    unset_cam = (
        "setattr -unset ram_style */m:* */c:*; "
        if d["id"].startswith("mosaic_chimera")
        else ""
    )
    script = (
        f"{read_cmd}; "
        f"{unset_cam}"
        f"synth_gowin -family gw5a -nowidelut -top {d['top']} -noiopads -run begin:map_ffs; "
        f"abc -lut 4; clean; "
        f"synth_gowin -family gw5a -nowidelut -top {d['top']} -noiopads -run map_cells:"
    )
    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-p", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt = time.monotonic() - t0
    log_path.write_text(proc.stdout, encoding="utf-8")
    if proc.returncode != 0:
        return {"status": "FAIL", "elapsed_s": round(dt, 1), "error": "\n".join(proc.stdout.splitlines()[-20:])}
    res = parse_gowin_stat(proc.stdout)
    res["status"] = "PASS"
    res["synth_s"] = round(dt, 1)
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", default=str(REPO_ROOT / "build/wave16b_synth"))
    ap.add_argument("--jobs", type=int, default=3)
    ap.add_argument("--skip-sta", action="store_true")
    ap.add_argument("--reuse-asic", action="store_true",
                    help="Reuse existing passing ASIC netlists/logs and only run missing targets + OpenROAD STA")
    ap.add_argument("--only", default="",
                    help="Comma-separated list of design IDs to run fresh (reusing others if --reuse-asic)")
    args = ap.parse_args()

    out_dir = pathlib.Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    designs = get_designs()
    only_set = {s.strip() for s in args.only.split(",") if s.strip()}

    results: dict = {
        "schema_version": 1,
        "yosys_version": subprocess.run(["yosys", "-V"], capture_output=True, text=True).stdout.strip(),
        "pdks": {k: {"display": v["display"], "nand2_um2": v["nand2_um2"]} for k, v in ASIC_PDKS.items()},
        "gowin_device": "GW5AST-LV138FPG676A (Tang Mega 138K: 138240 LUT4, 340 BSRAM, 298 DSP)",
        "designs": {},
    }
    for d in designs:
        results["designs"][d["id"]] = {
            "label": d["label"],
            "origin": d["origin"],
            "top": d["top"],
            "cut_large_mems_on_asic": d["cut_large_mems"],
            "asic": {},
            "gowin_gw5a": {},
        }

    # 1) Parallel Yosys synthesis across all designs x (3 ASIC PDKs + GW5A)
    jobs = []
    with ThreadPoolExecutor(max_workers=args.jobs) as ex:
        for d in designs:
            for pdk_key in ASIC_PDKS:
                tag = f"{d['id']}__{pdk_key}"
                net = out_dir / f"{tag}.v"
                lg = out_dir / f"{tag}.yosys.log"
                if args.reuse_asic and (d["id"] not in only_set) and net.is_file() and lg.is_file():
                    res = parse_asic_stat(lg.read_text(encoding="utf-8"), ASIC_PDKS[pdk_key]["nand2_um2"])
                    res["status"] = "PASS"
                    res["synth_s"] = 0.0
                    res["netlist"] = str(net)
                    results["designs"][d["id"]]["asic"][pdk_key] = res
                    print(
                        f"[REUSE {pdk_key:13s}] {d['id']:26s} -> PASS "
                        f"kGE={res['kge']} FFs={res['ff_cells']} SRAM={res['ext_sram_kib']}KiB",
                        flush=True,
                    )
                else:
                    jobs.append(("asic", d, pdk_key, ex.submit(run_asic_synth, d, pdk_key, out_dir)))
            gw_lg = out_dir / f"{d['id']}__gowin_gw5a.yosys.log"
            if args.reuse_asic and (d["id"] not in only_set) and gw_lg.is_file() and "End of script." in gw_lg.read_text(encoding="utf-8"):
                res = parse_gowin_stat(gw_lg.read_text(encoding="utf-8"))
                res["status"] = "PASS"
                res["synth_s"] = 0.0
                results["designs"][d["id"]]["gowin_gw5a"] = res
                print(
                    f"[REUSE gowin_gw5a   ] {d['id']:26s} -> PASS "
                    f"LUT+ALU={res['lut4_alu_equiv']} ({res['lut_pct_138k']}%) "
                    f"DFF={res['dff']} BSRAM={res['bsram']} DSP={res['dsp']}",
                    flush=True,
                )
            else:
                jobs.append(("gw5a", d, "gowin_gw5a", ex.submit(run_gowin_synth, d, out_dir)))

        for kind, d, pdk_key, fut in jobs:
            res = fut.result()
            if kind == "asic":
                results["designs"][d["id"]]["asic"][pdk_key] = res
                print(
                    f"[SYNTH {pdk_key:14s}] {d['id']:26s} -> {res['status']} "
                    f"kGE={res.get('kge', '-')} FFs={res.get('ff_cells', '-')} "
                    f"SRAM={res.get('ext_sram_kib', 0)}KiB ({res.get('synth_s', res.get('elapsed_s'))}s)",
                    flush=True,
                )
            else:
                results["designs"][d["id"]]["gowin_gw5a"] = res
                print(
                    f"[SYNTH gowin_gw5a    ] {d['id']:26s} -> {res['status']} "
                    f"LUT+ALU={res.get('lut4_alu_equiv', '-')} ({res.get('lut_pct_138k', '-')}%) "
                    f"DFF={res.get('dff', '-')} BSRAM={res.get('bsram', '-')} DSP={res.get('dsp', '-')} "
                    f"({res.get('synth_s', res.get('elapsed_s'))}s)",
                    flush=True,
                )

    # 2) Run real OpenROAD STA on every passing ASIC netlist
    if not args.skip_sta:
        for d in designs:
            for pdk_key in ASIC_PDKS:
                entry = results["designs"][d["id"]]["asic"][pdk_key]
                if entry.get("status") != "PASS":
                    continue
                sta = run_openroad_sta(d, pdk_key, entry["netlist"], out_dir, reuse=(args.reuse_asic and (d["id"] not in only_set)))
                entry["sta"] = sta
                r2r_fmax = sta.get("r2r", {}).get("fmax_mhz", "-")
                p2p_fmax = sta.get("posedge_to_posedge", {}).get("fmax_mhz", "-")
                hc = sta.get("r2r", {}).get("half_cycle", False)
                print(
                    f"[OR-STA {pdk_key:13s}] {d['id']:26s} -> R2R_Fmax={r2r_fmax} MHz "
                    f"(half_cyc={hc}, posedge_Fmax={p2p_fmax} MHz, {sta['sta_s']}s)",
                    flush=True,
                )

    out_json = out_dir / "synth_compare.json"
    out_json.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {out_json}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
