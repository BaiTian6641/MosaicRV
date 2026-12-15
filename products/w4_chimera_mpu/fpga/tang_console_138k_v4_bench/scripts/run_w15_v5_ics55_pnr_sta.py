#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
W1.5-v5.5 Dedicated ICsprout55 55 nm ASIC Optimization, Synthesis, 4-Corner STA,
Tight 63-Macro OpenROAD Physical PnR (Pure SVT + Selective <=12% LVT / HVT),
Post-PnR Native-Only Diagnostic Timing Ablation & 3-Rail (VDD+VNW+VPW) Signoff.

Strictly scoped inside products/w4_chimera_mpu/fpga/tang_console_138k_v4_bench/
under pnr/icsprout55_v5_asic/ (does NOT touch v4.6 pnr/icsprout55/ or GW5A rtl/).

Honesty & Signoff Disclosures:
  - parasitic_source: "estimated_lef_rc (N551P6M_ecos.lef nominal layer R/C;
    NOT calibrated foundry signoff RCX/DRC/LVS)"
  - Multi-VT implant disclosure included whenever LVT/HVT cells are used.
  - Synchronous rst_i is explicitly constrained (ZERO set_false_path on all
    functional STA runs!).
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
import statistics
import subprocess
import sys
import tarfile
import tempfile
import time
from collections import Counter
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
BENCH_DIR = SCRIPT_DIR.parent
REPO_ROOT = BENCH_DIR.parents[3]
PNR_DIR = BENCH_DIR / "pnr" / "icsprout55_v5_asic"
OVERRIDE_DIR = PNR_DIR / "rtl_asic_overrides"
EVIDENCE_DIR = BENCH_DIR / "results" / "evidence"
BUILD_ROOT = BENCH_DIR / "build" / "ics55_v5_asic"

PDK_HOST = Path(os.environ.get("MOSAIC_PDK_ROOT", "/Users/flare/mosaic-ref/pdk"))
ICS55_PDK = PDK_HOST / "icsprout55-pdk"
ICS55_SRAM = PDK_HOST / "ics55_ecos_sram" / "macros"
SLANG_SO = os.environ.get("YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")
LIMA_VM = os.environ.get("MOSAIC_LIMA_VM", "mosaic-rosetta")
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")

TOP_MODULE = "mcu_core_top"
NAND2_UM2 = 1.44
PARASITIC_SOURCE = (
    "estimated_lef_rc (N551P6M_ecos.lef nominal layer R/C; "
    "NOT calibrated foundry signoff RCX/DRC/LVS)"
)
MULTIVT_IMPLANT_DISCLOSURE = (
    "ICsprout55_9T{SVT,LVT,HVT} share identical SC9T_site (0.20x1.80 um) footprints, while "
    "N551P6M_ecos.lef declares NVT1/PVT1/NVT3/PVT3 as bare MASTERSLICE layers with zero "
    "spacing/enclosure DRC rules (1,450 OBS implant rects in LVT and HVT macro LEFs vs 0 in SVT). "
    "Reported Multi-VT area parity is iso-footprint pending foundry DRC/LVS signoff."
)

VTS = ("SVT", "LVT", "HVT")
CORNER_ORDER = ("tt", "ss", "ff", "ff_hot")
STD_CORNERS = {
    "tt": "tt_v1p2_25c",
    "ss": "ss_v1p08_125c",
    "ff": "ff_v1p32_-40c",
    "ff_hot": "ff_v1p32_125c",
}
CORNER_LABELS = {
    "tt": "TT (1.20V, 25C)",
    "ss": "SS (1.08V, 125C)",
    "ff": "FF (1.32V, -40C)",
    "ff_hot": "FF_HOT (1.32V, 125C)",
}
SRAM_CORNER_SUF = {
    "tt": "tt1p2v25cctyp",
    "ss": "ss1p08v125ccmax",
    "ff": "ff1p32vm40ccmin",
    "ff_hot": "ff1p32v125ccmin",
}

C_TECH_LEF = "/pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef"

# Exact expected 63 official ECOS hard SRAM macros in W1.5-v5.5 Dedicated ICS55 ASIC (mcu_core_top)
EXPECTED_MACROS: dict[str, int] = {
    "ics55_ecos_sram_512x64_m4": 39,      # 24x 4K UOC (2W x 4B x 3S) + 9x 32K L1 I$ + 5x 16K L1D + 1x Cold GPR
    "ics55_ecos_sram_32x128_m4_vt2": 9,   # 8x Hybrid 2+2K L0/DTCM + 1x VRF 32x128b
    "ics55_ecos_sram_256x64_m4_ww": 5,    # 2x u_chimera_nano (lut+tpl) + 1x ostack + 2x BTB ways
    "ics55_ecos_sram_256x32_m4_lp": 4,    # 3x BPU TAGE (T0/T1/T2) + 1x vsubop
    "ics55_ecos_sram_64x64_m4_ww": 3,     # 2x dual-bank gcstk (even/odd) + 1x BPU iBTB
    "ics55_ecos_sram_128x32_m4_ww": 2,    # 1x fe_aux (br_table/ret_stk) + 1x itbl
    "ics55_ecos_sram_128x64_m4_vt2": 1,   # 1x ftbl
}

# Verified directly from official vendor LEFs
MACRO_SPECS: dict[str, dict[str, float | int]] = {
    "ics55_ecos_sram_512x64_m4":     {"w": 298.830, "h": 90.535, "depth": 512, "bits": 64},
    "ics55_ecos_sram_32x128_m4_vt2": {"w": 567.630, "h": 30.535, "depth": 32,  "bits": 128},
    "ics55_ecos_sram_256x64_m4_ww":  {"w": 298.830, "h": 58.535, "depth": 256, "bits": 64},
    "ics55_ecos_sram_256x32_m4_lp":  {"w": 167.430, "h": 62.360, "depth": 256, "bits": 32},
    "ics55_ecos_sram_64x64_m4_ww":   {"w": 298.830, "h": 34.535, "depth": 64,  "bits": 64},
    "ics55_ecos_sram_128x32_m4_ww":  {"w": 164.430, "h": 42.535, "depth": 128, "bits": 32},
    "ics55_ecos_sram_128x64_m4_vt2": {"w": 298.830, "h": 42.535, "depth": 128, "bits": 64},
}

FORBIDDEN_MEMORY_MAP_ARRAYS = [
    "dat_h0_mem", "dat_h1_mem", "dat_h2_mem", "dat_h3_mem", "tag_mem",
    "tag_w0_mem", "tag_w1_mem", "dat_b0_mem", "dat_b1_mem", "dat_b2_mem", "dat_b3_mem",
    "w0_b0_mem", "w0_b1_mem", "w0_b2_mem", "w0_b3_mem", "w0_b4_mem",
    "w1_b0_mem", "w1_b1_mem", "w1_b2_mem", "w1_b3_mem", "w1_b4_mem",
    "regs_rs1_mem", "regs_rs2_mem", "p1_w0_r1_mem", "p1_w0_r2_mem",
    "p0_w1_r1_mem", "p0_w1_r2_mem", "p1_w1_r1_mem", "p1_w1_r2_mem",
    "lut_mem_q", "tpl_mem_q", "ostack_mem", "gcstk_even_mem", "gcstk_odd_mem",
    "ftbl_mem", "fe_aux_mem", "itbl_mem", "vsubop_mem",
    "btb_w0_mem", "btb_w1_mem", "t0_mem", "t1_mem", "t2_mem", "ibtb_mem", "vrf_mem",
]

ICS55_DONT_USE_PATTERNS = [
    r"^SDFF", r"^SEDFF", r"^G", r"^LAT", r"^DEL", r"^BHD",
    r"^TBUF", r"^CMPR42", r"^BENC", r"^ANTENNA", r"^FILL",
    r"^TAP", r"^CKGT", r"^DFFN", r"^DFFK", r"^DFFX", r"^EDFF",
    r"^XNOR4", r"^XOR4",
]

OPENROAD_DONT_USE = (
    "BENC* G* SDFF* SEDFF* LAT* GLAT* TBUF* CMPR42* BHD* "
    "DFFN* DFFK* DFFX* EDFF* CKGT* XNOR4* XOR4* *X0P5*"
)

CTS_BUF_CELLS = (
    "CLKBUFX1_9TSVT CLKBUFX2_9TSVT CLKBUFX4_9TSVT "
    "CLKBUFX8_9TSVT CLKBUFX12_9TSVT CLKBUFX16_9TSVT"
)

FILL_CELLS = (
    "FILL32_9TSVT FILL16_9TSVT FILL8_9TSVT "
    "FILL4_9TSVT FILL2_9TSVT FILL1_9TSVT"
)

ICS55_RC_ONLY_TCL = """
# Estimated wire/layer RC directly from N551P6M_ecos.lef (nominal, NOT calibrated foundry signoff RCX)
set_layer_rc -layer MET1 -resistance 1.2467e-3 -capacitance 1.3647e-4
set_layer_rc -layer MET2 -resistance 0.9140e-3 -capacitance 1.8889e-4
set_layer_rc -layer MET3 -resistance 0.9140e-3 -capacitance 1.9249e-4
set_layer_rc -layer MET4 -resistance 0.9140e-3 -capacitance 1.9249e-4
set_layer_rc -layer MET5 -resistance 0.9140e-3 -capacitance 1.3139e-4
set_layer_rc -layer T4M2 -resistance 0.0598e-3 -capacitance 1.2556e-4
set_layer_rc -via VIA1 -resistance 2.5e-3
set_layer_rc -via VIA2 -resistance 2.5e-3
set_layer_rc -via VIA3 -resistance 2.5e-3
set_layer_rc -via VIA4 -resistance 2.5e-3
set_layer_rc -via T4V2 -resistance 2.5e-3

set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET5
"""

ICS55_TRACKS_AND_RC_TCL = """
make_tracks MET1 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET2 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET3 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET4 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks MET5 -x_offset 0.1 -x_pitch 0.2 -y_offset 0.1 -y_pitch 0.2
make_tracks T4M2 -x_offset 0.1 -x_pitch 0.8 -y_offset 0.1 -y_pitch 0.8
""" + ICS55_RC_ONLY_TCL


def std_host_lib(vt: str, corner_key: str) -> Path:
    cstr = STD_CORNERS[corner_key]
    return ICS55_PDK / f"IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/liberty/ICsprout55_9T{vt}_{cstr}_basic_nldm.lib"


def std_container_lef(vt: str) -> str:
    return f"/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/lef/ICsprout55_9T{vt}_basic.lef"


def std_container_lib(vt: str, corner_key: str) -> str:
    cstr = STD_CORNERS[corner_key]
    return f"/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/liberty/ICsprout55_9T{vt}_{cstr}_basic_nldm.lib"


def sram_host_paths(macro_name: str) -> dict[str, Path]:
    base = ICS55_SRAM / macro_name / macro_name
    return {
        "lef": base / "lef" / f"{macro_name}.lef",
        "lib_tt": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['tt']}.lib",
        "lib_ss": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['ss']}.lib",
        "lib_ff": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['ff']}.lib",
        "lib_ff_hot": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['ff_hot']}.lib",
        "stub_v": base / "verilog" / f"{macro_name}_stub.v",
    }


def sram_container_paths(macro_name: str) -> dict[str, str]:
    base = f"/pdk/ics55_ecos_sram/macros/{macro_name}/{macro_name}"
    return {
        "lef": f"{base}/lef/{macro_name}.lef",
        "lib_tt": f"{base}/lib/{macro_name}_{SRAM_CORNER_SUF['tt']}.lib",
        "lib_ss": f"{base}/lib/{macro_name}_{SRAM_CORNER_SUF['ss']}.lib",
        "lib_ff": f"{base}/lib/{macro_name}_{SRAM_CORNER_SUF['ff']}.lib",
        "lib_ff_hot": f"{base}/lib/{macro_name}_{SRAM_CORNER_SUF['ff_hot']}.lib",
    }


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def docker_prefix() -> list[str]:
    if shutil.which("docker"):
        return ["docker"]
    return ["limactl", "shell", LIMA_VM, "--", "docker"]


def git_head_sha() -> str:
    try:
        p = subprocess.run(["git", "rev-parse", "HEAD"], cwd=str(REPO_ROOT), capture_output=True, text=True, check=True)
        return p.stdout.strip()
    except Exception:
        return "unknown"


def get_v5_core_rtl_sources() -> tuple[list[str], list[str]]:
    rel_bench = BENCH_DIR.relative_to(REPO_ROOT)
    rel_ov = OVERRIDE_DIR.relative_to(REPO_ROOT)
    canon = [
        "rtl/core/mosaic_pkg.sv",
        "rtl/common/mosaic_icg.sv",
        "rtl/core/mosaic_decoder.sv",
        "rtl/core/mosaic_alu.sv",
        "rtl/core/mosaic_branch_cmp.sv",
        "rtl/core/mosaic_branch_target.sv",
        "rtl/core/mosaic_muldiv.sv",
        "rtl/core/mosaic_amo_alu.sv",
        "rtl/core/mosaic_ptw.sv",
        "rtl/core/mosaic_ptw2.sv",
        "rtl/core/mosaic_tlb.sv",
        "rtl/core/mosaic_pmp.sv",
        str(rel_ov / "mosaic_chimera_nano_mcu_fe.sv"),
        str(rel_ov / "mosaic_tile_l0_bank.sv"),
        str(rel_ov / "mosaic_tile_l0.sv"),
    ]
    core_asic = [
        str(rel_ov / "ics55_sram_1r1w_helpers.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_core_pkg.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_amo_alu.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_muldiv_dsp.sv"),
        str(rel_ov / "mcu_bsram_uoc.sv"),
        str(rel_ov / "mcu_bpu.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_fp_lane.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_fp_divsqrt.sv"),
        str(rel_ov / "mcu_fpr_rf.sv"),
        str(rel_ov / "mcu_vpu_128.sv"),
        str(rel_ov / "mcu_icache_32k.sv"),
        str(rel_ov / "mcu_if_stage.sv"),
        str(rel_ov / "mcu_id_rf_stage.sv"),
        str(rel_ov / "mcu_ex_stage.sv"),
        str(rel_ov / "w4_tile_l0_data_ics55.sv"),
        str(rel_ov / "mcu_lsu_1p5.sv"),
        str(rel_ov / "mcu_l1d_cache_16k.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_mmu_wrap.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_csr_pmu_trap.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_chimera_ucode_seq.sv"),
        str(rel_bench / "rtl/mcu_core/mcu_chimera_fillopt.sv"),
        str(rel_ov / "mcu_chimera_fe.sv"),
        str(rel_ov / "mcu_core_top.sv"),
    ]
    incs = [
        f"-I{rel_bench}/config",
        "-Irtl/common",
        "-Irtl/core",
        f"-I{rel_bench}/rtl",
        f"-I{rel_ov}",
        f"-I{rel_bench}/rtl/mcu_core",
        f"-I{rel_bench}/rtl/mem",
    ]
    return canon + core_asic, incs


def ensure_yosys_filtered_lib(cache_dir: Path, corner: str = "ss", ban_x0p5: bool = True) -> Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    tag = f"{corner}_nox0p5" if ban_x0p5 else corner
    out_lib = cache_dir / f"ics55_9tsvt_{tag}_yosys_filtered.lib"
    if out_lib.is_file() and out_lib.stat().st_size > 1_000_000:
        return out_lib

    pats = [re.compile(p) for p in ICS55_DONT_USE_PATTERNS]
    x0p5_re = re.compile(r"X0P5_9T") if ban_x0p5 else None
    kept = dropped = 0
    lines_out: list[str] = []
    skip_depth = 0
    in_skip = False
    cell_re = re.compile(r'^\s*cell\s*\(\s*"?([A-Za-z0-9_]+)"?\s*\)\s*\{')
    host_lib = std_host_lib("SVT", corner)

    with host_lib.open("r", errors="replace") as fh:
        for line in fh:
            if in_skip:
                skip_depth += line.count("{") - line.count("}")
                if skip_depth <= 0:
                    in_skip = False
                continue
            m = cell_re.match(line)
            if m:
                cname = m.group(1)
                if any(p.match(cname) for p in pats) or (x0p5_re and x0p5_re.search(cname)):
                    in_skip = True
                    skip_depth = line.count("{") - line.count("}")
                    if skip_depth <= 0:
                        in_skip = False
                    dropped += 1
                    continue
                kept += 1
            lines_out.append(line)

    out_lib.write_text("".join(lines_out))
    print(f"[lib] Filtered {host_lib.name} (ban_x0p5={ban_x0p5}): {kept} kept, {dropped} stripped", flush=True)
    return out_lib


def _leak_unit_to_nw_factor(lib_header: str) -> float:
    m = re.search(r'leakage_power_unit\s*:\s*"([^"]+)"', lib_header)
    if not m:
        return 1.0
    unit = m.group(1).strip().lower()
    if "pw" in unit:
        return 1e-3
    if "nw" in unit:
        return 1.0
    if "uw" in unit:
        return 1e3
    if "mw" in unit:
        return 1e6
    if "w" in unit:
        return 1e9
    return 1.0


def parse_liberty_leakage_area(path: Path) -> dict[str, dict[str, float]]:
    txt = path.read_text(errors="replace")
    unit_scale = _leak_unit_to_nw_factor(txt[:16000])
    parts = re.split(r"\n\s*cell\s*\(\s*\"?", txt)
    out: dict[str, dict[str, float]] = {}
    for chunk in parts[1:]:
        cm = re.match(r"([A-Za-z0-9_]+)\"?\s*\)\s*\{", chunk)
        if not cm:
            continue
        cname = cm.group(1)
        am = re.search(r"\barea\s*:\s*([0-9.eE+-]+)\s*;", chunk[:4000])
        area = float(am.group(1)) if am else 0.0
        first_pin = re.search(r"^[ \t]*(?:pin|bus)\s*\(", chunk, re.MULTILINE)
        hdr = chunk[:first_pin.start()] if first_pin else chunk

        by_state: dict[str, list[float]] = {"VDD": [], "VNW": [], "VPW": []}
        by_def: dict[str, float] = {}
        for blk in re.findall(r"leakage_power\s*\(\s*\)\s*\{([^}]*)\}", hdr, re.S):
            vm = re.search(r"value\s*:\s*([+-]?[0-9.eE+-]+)\s*;", blk)
            if not vm:
                continue
            pm = re.search(r'related_pg_pin\s*:\s*"?([A-Za-z0-9_]+)"?\s*;', blk)
            pg = pm.group(1) if pm else "VDD"
            if pg not in by_state:
                continue
            val_nw = float(vm.group(1)) * unit_scale
            if "when" in blk:
                by_state[pg].append(val_nw)
            else:
                by_def[pg] = val_nw

        vdd = statistics.mean(by_state["VDD"]) if by_state["VDD"] else by_def.get("VDD", 0.0)
        vnw = statistics.mean(by_state["VNW"]) if by_state["VNW"] else by_def.get("VNW", 0.0)
        vpw = statistics.mean(by_state["VPW"]) if by_state["VPW"] else by_def.get("VPW", 0.0)
        if vdd == 0.0 and vnw == 0.0 and vpw == 0.0:
            clm = re.search(r"cell_leakage_power\s*:\s*([+-]?[0-9.eE+-]+)\s*;", hdr)
            if clm:
                vdd = float(clm.group(1)) * unit_scale
        out[cname] = {
            "area": area,
            "vdd_nw": vdd,
            "vnw_nw": vnw,
            "vpw_nw": vpw,
            "total_nw": vdd + vnw + vpw,
        }
    return out


def load_leakage_area_db(cache_dir: Path, rebuild: bool = False) -> dict[str, dict[str, dict[str, float]]]:
    cache_dir.mkdir(parents=True, exist_ok=True)
    cache_file = cache_dir / "leakage_area_db_4corner_v5.json"
    macros = list(EXPECTED_MACROS.keys())
    if cache_file.is_file() and not rebuild:
        db = json.loads(cache_file.read_text())
        if all(ck in db and all(m in db[ck] for m in macros) for ck in CORNER_ORDER):
            return db

    print("[lib] Building 4-corner full-header 3-rail (VDD+VNW+VPW) Liberty DB...", flush=True)
    db: dict[str, dict[str, dict[str, float]]] = {}
    for ckey in CORNER_ORDER:
        cdata: dict[str, dict[str, float]] = {}
        for vt in VTS:
            lib = std_host_lib(vt, ckey)
            if lib.is_file():
                cdata.update(parse_liberty_leakage_area(lib))
        for m in macros:
            slib = sram_host_paths(m)[f"lib_{ckey}"]
            if slib.is_file():
                cdata.update(parse_liberty_leakage_area(slib))
        db[ckey] = cdata

    with tempfile.NamedTemporaryFile(mode="w", dir=cache_dir, delete=False) as fp:
        json.dump(db, fp)
        pending = Path(fp.name)
    pending.replace(cache_file)
    return db


def count_verilog_leaf_cells(verilog_path: Path, top_module: str) -> Counter:
    txt = verilog_path.read_text(errors="replace")
    mod_blocks: dict[str, Counter] = {}
    mod_re = re.compile(r"^\s*module\s+(\\?\S+)\s*\(", re.MULTILINE)
    inst_re = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_$]*|\\[^\s(]+)\s+(?:\\?\S+)\s*\(", re.MULTILINE)
    keywords = {"module", "wire", "input", "output", "inout", "assign", "parameter", "localparam", "reg", "logic"}

    matches = list(mod_re.finditer(txt))
    for i, mm in enumerate(matches):
        mname = mm.group(1).lstrip("\\")
        start = mm.end()
        end = matches[i + 1].start() if i + 1 < len(matches) else len(txt)
        body = txt[start:end]
        counts: Counter = Counter()
        for im in inst_re.finditer(body):
            ctype = im.group(1).lstrip("\\")
            if ctype in keywords:
                continue
            counts[ctype] += 1
        mod_blocks[mname] = counts

    if top_module not in mod_blocks:
        raise KeyError(f"Top module {top_module} not found in {verilog_path}")

    cache: dict[str, Counter] = {}

    def expand(mname: str) -> Counter:
        if mname in cache:
            return cache[mname]
        res: Counter = Counter()
        for ctype, cnt in mod_blocks[mname].items():
            if ctype in mod_blocks:
                sub = expand(ctype)
                for leaf, lcnt in sub.items():
                    res[leaf] += cnt * lcnt
            else:
                res[ctype] += cnt
        cache[mname] = res
        return res

    return expand(top_module)


def parse_netlist_macros(verilog_path: Path) -> dict[str, str]:
    """Extract all ECOS hard-SRAM instances with canonical dot-separated hierarchy (works flat OR keep_hierarchy!)."""
    txt = verilog_path.read_text(errors="replace")
    mod_re = re.compile(r"^\s*module\s+(\\?\S+)\s*\(", re.MULTILINE)
    sram_re = re.compile(r"^\s*(ics55_ecos_sram_[A-Za-z0-9_]+)\s+(\\?\S+)\s*\(", re.MULTILINE)
    sub_re = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_$]*|\\[^\s(]+)\s+(\\?\S+)\s*\(", re.MULTILINE)
    keywords = {"module", "wire", "input", "output", "inout", "assign", "parameter", "localparam", "reg", "logic"}

    matches = list(mod_re.finditer(txt))
    mod_srams: dict[str, list[tuple[str, str]]] = {}
    mod_subs: dict[str, list[tuple[str, str]]] = {}
    for i, mm in enumerate(matches):
        mname = mm.group(1).lstrip("\\")
        body = txt[mm.end():(matches[i + 1].start() if i + 1 < len(matches) else len(txt))]
        mod_srams[mname] = [(m.group(2).lstrip("\\"), m.group(1)) for m in sram_re.finditer(body)]
        subs = []
        for sm in sub_re.finditer(body):
            ct = sm.group(1).lstrip("\\")
            if ct in keywords or ct.startswith("ics55_ecos_sram_"):
                continue
            subs.append((ct, sm.group(2).lstrip("\\")))
        mod_subs[mname] = subs

    out: dict[str, str] = {}

    def walk(mname: str, prefix: str) -> None:
        for inst, master in mod_srams.get(mname, []):
            out[f"{prefix}{inst}"] = master
        for ctype, iname in mod_subs.get(mname, []):
            if ctype in mod_srams:
                walk(ctype, f"{prefix}{iname}.")

    if TOP_MODULE in mod_srams:
        walk(TOP_MODULE, "")
    else:
        for m in sram_re.finditer(txt):
            out[m.group(2).lstrip("\\")] = m.group(1)
    return out


def audit_yosys_log(log_path: Path) -> dict:
    txt = log_path.read_text(errors="replace")
    mapped_arrays = re.findall(r"Mapping memory\s+\\?([^\s]+)", txt)
    forbidden_hits = [a for a in mapped_arrays if any(fb in a for fb in FORBIDDEN_MEMORY_MAP_ARRAYS)]

    stat_blocks = txt.split("Printing statistics.")
    stat_tail = stat_blocks[-1] if len(stat_blocks) > 1 else txt
    # When keep_hierarchy=1 is used on mcu_chimera_fe, the final `=== design hierarchy ===`
    # section in stat_tail sums all hierarchical modules cleanly!
    if "=== design hierarchy ===" in stat_tail:
        stat_sum = stat_tail.split("=== design hierarchy ===", 1)[1]
    else:
        stat_sum = stat_tail
    macro_counts: dict[str, int] = {}
    for m in re.finditer(r"^\s*(\d+)\s+[0-9.eE+-]+\s+(ics55_ecos_sram_[A-Za-z0-9_]+)\s*$", stat_sum, re.M):
        macro_counts[m.group(2)] = int(m.group(1))
    icg_m = re.search(r"^\s*(\d+)\s+[0-9.eE+-]+\s+CKGTX2_9TSVT\s*$", stat_sum, re.M)
    icg_cnt = int(icg_m.group(1)) if icg_m else 0
    area_m = re.search(r"Chip area for top module '\\mcu_core_top':\s*([0-9.]+)", stat_sum) or re.search(r"Chip area for module '\\mcu_core_top':\s*([0-9.]+)", stat_tail)

    bad_cells = []
    for pat, label in [
        (r"\$mem\w*\b", "$mem*"),
        (r"(?:\$(?:a?dlatch|dlatchsr)|\bLAT[A-Z0-9_]*9TSVT\b)", "$dlatch/latch"),
        (r"\$(?:mod|div|modfloor|divfloor)\b", "$mod/$div"),
        (r"\$(?:dff|sdff|adff|dffe|sdffe)\b", "unmapped $dff"),
        (r"X0P5_9T", "X0P5"),
    ]:
        if re.search(pat, stat_tail, re.M):
            bad_cells.append(label)

    return {
        "mapped_arrays": mapped_arrays,
        "forbidden_memory_map_hits": forbidden_hits,
        "yosys_stat_macro_counts": dict(sorted(macro_counts.items())),
        "yosys_stat_icg_count": icg_cnt,
        "synth_chip_area_um2": float(area_m.group(1)) if area_m else None,
        "forbidden_postmap_cells": bad_cells,
    }


def evaluate_physical_and_3rail_leakage(
    leaf_counts: Counter,
    db: dict[str, dict[str, dict[str, float]]],
) -> dict:
    stdcell_cnt = filler_cnt = tap_cnt = ff_cnt = icg_cnt = x0p5_cnt = 0
    macro_counts: dict[str, int] = {}
    vt_counts = {"LVT": 0, "SVT": 0, "HVT": 0}
    unknown: Counter = Counter()

    for cell, cnt in leaf_counts.items():
        if "X0P5_9T" in cell:
            x0p5_cnt += cnt
        if cell.startswith("ics55_ecos_sram_"):
            macro_counts[cell] = macro_counts.get(cell, 0) + cnt
        elif cell.startswith("FILL"):
            filler_cnt += cnt
        elif cell.startswith("TAP"):
            tap_cnt += cnt
        else:
            stdcell_cnt += cnt
            if cell.startswith(("DFF", "SDFF", "EDFF", "DFFN", "DFFK")):
                ff_cnt += cnt
            if cell.startswith("CKGT"):
                icg_cnt += cnt
            if cell.endswith("_9TLVT"):
                vt_counts["LVT"] += cnt
            elif cell.endswith("_9THVT"):
                vt_counts["HVT"] += cnt
            elif cell.endswith("_9TSVT"):
                vt_counts["SVT"] += cnt

    corners_out: dict[str, dict] = {}
    stdcell_area_um2 = seq_area_um2 = comb_area_um2 = filler_area_um2 = tap_area_um2 = sram_area_um2 = 0.0

    for ckey in CORNER_ORDER:
        cdb = db[ckey]
        s_area = sq_area = f_area = t_area = m_area = 0.0
        s_vdd = s_vnw = s_vpw = 0.0
        m_vdd = m_vnw = m_vpw = 0.0
        for cell, cnt in leaf_counts.items():
            info = cdb.get(cell)
            if not info:
                if ckey == "ss":
                    unknown[cell] += cnt
                continue
            if cell.startswith("ics55_ecos_sram_"):
                m_area += cnt * info["area"]
                m_vdd += cnt * info["vdd_nw"]
                m_vnw += cnt * info["vnw_nw"]
                m_vpw += cnt * info["vpw_nw"]
            elif cell.startswith("FILL"):
                f_area += cnt * info["area"]
            elif cell.startswith("TAP"):
                t_area += cnt * info["area"]
            else:
                s_area += cnt * info["area"]
                if cell.startswith(("DFF", "SDFF", "EDFF", "DFFN", "DFFK")):
                    sq_area += cnt * info["area"]
                s_vdd += cnt * info["vdd_nw"]
                s_vnw += cnt * info["vnw_nw"]
                s_vpw += cnt * info["vpw_nw"]
        if ckey == "ss":
            stdcell_area_um2 = s_area
            seq_area_um2 = sq_area
            comb_area_um2 = s_area - sq_area
            filler_area_um2 = f_area
            tap_area_um2 = t_area
            sram_area_um2 = m_area
        s_tot = s_vdd + s_vnw + s_vpw
        m_tot = m_vdd + m_vnw + m_vpw
        tot_all = s_tot + m_tot
        corners_out[ckey] = {
            "corner": STD_CORNERS[ckey],
            "stdcell_leak_vdd_uw": round(s_vdd / 1000.0, 3),
            "stdcell_leak_vnw_uw": round(s_vnw / 1000.0, 3),
            "stdcell_leak_vpw_uw": round(s_vpw / 1000.0, 3),
            "stdcell_leak_total_uw": round(s_tot / 1000.0, 3),
            "sram_leak_vdd_uw": round(m_vdd / 1000.0, 3),
            "sram_leak_vnw_uw": round(m_vnw / 1000.0, 3),
            "sram_leak_vpw_uw": round(m_vpw / 1000.0, 3),
            "sram_leak_total_uw": round(m_tot / 1000.0, 3),
            "total_leak_vdd_uw": round((s_vdd + m_vdd) / 1000.0, 3),
            "total_leak_all_rails_uw": round(tot_all / 1000.0, 3),
            "total_leak_all_rails_mw": round(tot_all / 1_000_000.0, 5),
            "vnw_share_of_stdcell_pct": round(100.0 * s_vnw / s_tot, 1) if s_tot > 1e-9 else 0.0,
        }

    vt_tot = max(1, sum(vt_counts.values()))
    return {
        "stdcells": stdcell_cnt,
        "filler_cells": filler_cnt,
        "tap_cells": tap_cnt,
        "ffs": ff_cnt,
        "icg_ckgtx2_cells": icg_cnt,
        "x0p5_cells": x0p5_cnt,
        "stdcell_area_um2": round(stdcell_area_um2, 2),
        "stdcell_seq_area_um2": round(seq_area_um2, 2),
        "stdcell_comb_area_um2": round(comb_area_um2, 2),
        "filler_area_um2": round(filler_area_um2, 2),
        "tap_area_um2": round(tap_area_um2, 2),
        "stdcell_kge": round(stdcell_area_um2 / (NAND2_UM2 * 1000.0), 3),
        "stdcell_mm2": round(stdcell_area_um2 / 1e6, 5),
        "sram_macros": dict(sorted(macro_counts.items())),
        "sram_macro_count": sum(macro_counts.values()),
        "sram_bare_area_um2": round(sram_area_um2, 2),
        "sram_bare_mm2": round(sram_area_um2 / 1e6, 5),
        "total_silicon_um2": round(stdcell_area_um2 + sram_area_um2, 2),
        "total_silicon_mm2": round((stdcell_area_um2 + sram_area_um2) / 1e6, 5),
        "vt_counts": vt_counts,
        "vt_pct": {k: round(100.0 * v / vt_tot, 2) for k, v in vt_counts.items()},
        "unknown_cells": dict(unknown),
        "leakage_by_corner": corners_out,
    }


def build_sdc(period_ns: float, io_frac: float = 0.20) -> str:
    io_delay = round(period_ns * io_frac, 3)
    return f"""# SPDX-License-Identifier: Apache-2.0
# ICsprout55 55nm (SC9T) Signoff SDC for `{TOP_MODULE}` (W1.5-v5 Dedicated ICS55 ASIC)
# Synchronous `rst_i` is explicitly constrained (ZERO `set_false_path`!).

create_clock -name core_clk -period {period_ns:.3f} [get_ports clk_i]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.080 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]

set non_clk_in [all_inputs -no_clocks]
if {{[llength $non_clk_in] > 0}} {{
  set_input_delay  {io_delay:.3f} -clock [get_clocks core_clk] $non_clk_in
  set_driving_cell -lib_cell BUFX4_9TSVT -pin Y $non_clk_in
}}
set_output_delay {io_delay:.3f} -clock [get_clocks core_clk] [all_outputs]
set_load 0.020 [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
"""


def parse_timing_paths(rpt_path: Path, limit: int = 5, section: str = "all") -> list[dict]:
    if not rpt_path.is_file():
        return []
    txt = rpt_path.read_text(errors="replace")
    parts = txt.split("=== REG2REG")
    sec_txt = parts[1] if (section == "reg2reg" and len(parts) >= 2) else (parts[0] if section == "all" else "")
    blocks = re.split(r"(?m)^Startpoint:\s+", sec_txt)
    paths: list[dict] = []
    for blk in blocks[1:]:
        lines = blk.splitlines()
        if not lines:
            continue
        sp = lines[0].strip()
        ep = ""
        arr = req = slk = None
        srams = set()
        stages = 0
        for ln in lines[1:]:
            if ln.startswith("Endpoint:"):
                ep = ln.split("Endpoint:", 1)[1].strip()
            elif "data arrival time" in ln and arr is None:
                m = re.search(r"([+-]?[0-9.]+)\s+data arrival time", ln)
                if m:
                    arr = float(m.group(1))
            elif "data required time" in ln:
                m = re.search(r"([+-]?[0-9.]+)\s+data required time", ln)
                if m:
                    req = float(m.group(1))
            elif "slack (" in ln:
                m = re.search(r"([+-]?[0-9.]+)\s+slack\s+\(", ln)
                if m:
                    slk = float(m.group(1))
            else:
                if re.search(r"\([A-Z0-9_]+_9T[SLH]VT\)", ln):
                    stages += 1
                sm = re.search(r"\((ics55_ecos_sram_[A-Za-z0-9_]+)\)", ln)
                if sm:
                    srams.add(sm.group(1))
        if slk is not None:
            paths.append({
                "startpoint": sp[:120],
                "endpoint": ep[:120],
                "arrival_ns": arr,
                "required_ns": req,
                "slack_ns": slk,
                "stages": stages,
                "srams": sorted(srams),
            })
        if len(paths) >= limit:
            break
    return paths


def parse_opensta_power(rpt_path: Path) -> dict | None:
    if not rpt_path.is_file():
        return None
    txt = rpt_path.read_text(errors="replace")
    m = re.search(
        r"^Total\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)",
        txt,
        re.M,
    )
    if not m:
        return None
    return {
        "internal_mw": round(float(m.group(1)) * 1e3, 4),
        "switching_mw": round(float(m.group(2)) * 1e3, 4),
        "sta_leakage_vdd_only_mw": round(float(m.group(3)) * 1e3, 5),
        "total_vdd_only_mw": round(float(m.group(4)) * 1e3, 4),
    }


def enrich_power_with_3rail(sta_pwr: dict | None, leak_3rail: dict) -> dict | None:
    if sta_pwr is None:
        return None
    leak_all_mw = leak_3rail["total_leak_all_rails_mw"]
    dyn_mw = sta_pwr["internal_mw"] + sta_pwr["switching_mw"]
    return {
        "internal_mw": sta_pwr["internal_mw"],
        "switching_mw": sta_pwr["switching_mw"],
        "dynamic_mw": round(dyn_mw, 4),
        "sta_leakage_vdd_only_mw": sta_pwr["sta_leakage_vdd_only_mw"],
        "leakage_vdd_mw": round(leak_3rail["total_leak_vdd_uw"] / 1000.0, 5),
        "leakage_all_rails_mw": leak_all_mw,
        "total_vdd_only_mw": sta_pwr["total_vdd_only_mw"],
        "total_all_rails_mw": round(dyn_mw + leak_all_mw, 4),
        "stdcell_leak_3rail_uw": leak_3rail["stdcell_leak_total_uw"],
        "sram_leak_3rail_uw": leak_3rail["sram_leak_total_uw"],
        "vnw_share_of_stdcell_pct": leak_3rail["vnw_share_of_stdcell_pct"],
    }


def run_yosys_synth(*, abc_d_ps: int, work_dir: Path, reuse_synth: bool = False) -> tuple[Path, Path, float]:
    work_dir.mkdir(parents=True, exist_ok=True)
    synth_v = work_dir / f"{TOP_MODULE}_synth.v"
    yosys_log = work_dir / "yosys_synth.log"
    if reuse_synth and synth_v.is_file() and yosys_log.is_file():
        print(f"[yosys] Reusing cached synthesized netlist {synth_v}", flush=True)
        return synth_v, yosys_log, 0.0

    ylib = ensure_yosys_filtered_lib(BUILD_ROOT / "cache", corner="ss", ban_x0p5=True)
    sv_files, incs = get_v5_core_rtl_sources()
    macros = sorted(EXPECTED_MACROS.keys())
    macro_reads = "\n".join(f"read_liberty -lib {sram_host_paths(m)['lib_ss']}" for m in macros)
    macro_stats = " ".join(f"-liberty {sram_host_paths(m)['lib_ss']}" for m in macros)

    abc_script = work_dir / "abc.script"
    abc_script.write_text(
        "&get -n; &st; &dch; &nf; &st; &syn2; &if -g -K 6; &synch2; &nf; &put; buffer -N 12 -p -c; topo; stime -c; upsize -c; dnsize -c;\n"
    )
    lcu_ks = PNR_DIR / "lcu_kogge_stone.v"
    if not lcu_ks.is_file():
        raise FileNotFoundError(f"Missing Kogge-Stone LCU techmap: {lcu_ks}")

    ys = f"""read_liberty -lib {std_host_lib("SVT", "ss")}
read_liberty -lib {ylib}
{macro_reads}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DSYNTHESIS -DSYNTH_ICSPROUT55 -DICS55_SRAM_STUB {" ".join(incs)} -GICG_EN=1 -GASIC_ICS55_OPT=1 -GASIC_PIPE_OPT=1 --top {TOP_MODULE} {" ".join(sv_files)}
hierarchy -check -top {TOP_MODULE}
proc
opt_expr
opt_clean
check -assert
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod
setattr -mod -set keep_hierarchy 1 mcu_chimera_fe
flatten
opt_expr
opt_clean
memory -nomap
opt_clean
memory_map
opt -fast
booth
alumacc
techmap -map +/techmap.v -map {lcu_ks}
opt -fast
dfflibmap -liberty {ylib}
abc -D {abc_d_ps} -liberty {ylib} -script {abc_script}
opt_clean
setundef -zero -undriven
opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports
opt_clean -purge
check -assert
select -assert-none t:$mem* t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod
stat -top {TOP_MODULE} -liberty {std_host_lib("SVT", "ss")} {macro_stats}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
    ys_path = work_dir / "synth.ys"
    ys_path.write_text(ys)

    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "4"
    total_macros = sum(EXPECTED_MACROS.values())
    print(f"[yosys] Synthesizing W1.5-v5.5 {TOP_MODULE} (SS no-X0P5, Kogge-Stone+Booth, ICG_EN=1, ASIC_ICS55_OPT=1, {total_macros} hard SRAMs, abc -D {abc_d_ps}ps)...", flush=True)
    t0 = time.time()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-s", str(ys_path)],
        cwd=str(REPO_ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt = round(time.time() - t0, 2)
    yosys_log.write_text(proc.stdout)
    if proc.returncode != 0 or not synth_v.is_file():
        raise RuntimeError(f"Yosys synth failed (rc={proc.returncode}):\n" + "\n".join(proc.stdout.splitlines()[-50:]))
    print(f"[yosys] W1.5-v5 {TOP_MODULE} DONE in {dt:.1f}s", flush=True)
    return synth_v, yosys_log, dt


def _snap_x(v: float) -> float:
    return round(round(v / 0.2) * 0.2, 3)


def _snap_y(v: float) -> float:
    return round(round(v / 1.8) * 1.8, 3)


def compute_63macro_floorplan(
    macro_instances: dict[str, list[str]],
    die_w: float = 3280.0,
    die_h: float = 2376.0,
) -> tuple[tuple[float, float], tuple[float, float, float, float], list[tuple[str, str, float, float, str]]]:
    """
    Canyon-free SC9T_site-aligned (0.2 x 1.8 um) SINGLE-RING PERIMETER 63 hard SRAM macro
    subsystem-affinity floorplan (default 3280.0 x 2376.0 um = 7.7933 mm^2 die for v5.5
    with 63/63 ECOS SRAM MBIST collars + 128-bit MBIST bus muxing, targeting ~45% util,
    101.4 um North/South column highways, >=100 um East/West horizontal highways, and
    70-77 um perimeter IO channels for 0/0/0 GRT overflow and fast 0-DRC 6-metal DRT!):
      - North ring (8 cols = 16x 512x64): 9x L1 I$ (NW Cols 0..4b) + 7x 4K UOC (NE Cols 4t..7)
      - South ring (Cols 0..7 = 16x 512x64): 1x Cold GPR (SW Col 0b) + 1x L1D Tag (SW Col 0t) + 14x 4K UOC (Cols 1..7)
      - East single-column perimeter (rx1 ONLY, ZERO rx2 wall!): 3x 4K UOC + all 9x Chimera-FE tables
      - West-South (lx): 8x 32x128 Hybrid L0/DTCM (4 pairs) + 1x 32x128 VRF
      - West-Inner LSU affinity (lx_l1d): 4x 512x64 16K L1D Data banks (2 pairs, directly east of L0!)
      - West-North (lx/bx2, directly under NW L1 I$): all 6x BPU macros (2x BTB, 3x TAGE, 1x iBTB)
    """
    c0, c1, c2, c3 = 20.0, 21.6, _snap_x(die_w - 20.0), _snap_y(die_h - 21.6)
    placed: list[tuple[str, str, float, float, str]] = []

    m512 = sorted(macro_instances.get("ics55_ecos_sram_512x64_m4", []))
    m32x128 = sorted(macro_instances.get("ics55_ecos_sram_32x128_m4_vt2", []))
    m256x64 = sorted(macro_instances.get("ics55_ecos_sram_256x64_m4_ww", []))
    m256x32 = sorted(macro_instances.get("ics55_ecos_sram_256x32_m4_lp", []))
    m64x64 = sorted(macro_instances.get("ics55_ecos_sram_64x64_m4_ww", []))
    m128x32 = sorted(macro_instances.get("ics55_ecos_sram_128x32_m4_ww", []))
    m128x64 = sorted(macro_instances.get("ics55_ecos_sram_128x64_m4_vt2", []))

    assert len(m512) == EXPECTED_MACROS["ics55_ecos_sram_512x64_m4"], len(m512)
    assert len(m32x128) == EXPECTED_MACROS["ics55_ecos_sram_32x128_m4_vt2"], len(m32x128)
    assert len(m256x64) == EXPECTED_MACROS["ics55_ecos_sram_256x64_m4_ww"], len(m256x64)
    assert len(m256x32) == EXPECTED_MACROS["ics55_ecos_sram_256x32_m4_lp"], len(m256x32)
    assert len(m64x64) == EXPECTED_MACROS["ics55_ecos_sram_64x64_m4_ww"], len(m64x64)
    assert len(m128x32) == EXPECTED_MACROS["ics55_ecos_sram_128x32_m4_ww"], len(m128x32)
    assert len(m128x64) == EXPECTED_MACROS["ics55_ecos_sram_128x64_m4_vt2"], len(m128x64)

    ic_512 = [x for x in m512 if x.startswith("u_if_stage.u_icache.")]
    l1d_512 = [x for x in m512 if x.startswith("u_l1d_cache.")]
    rf_512 = [x for x in m512 if x.startswith("u_id_rf.")]
    uoc_512 = [x for x in m512 if x.startswith("u_chimera_fe.u_bsram_uoc.")]
    assert len(ic_512) == 9 and len(l1d_512) == 5 and len(rf_512) == 1 and len(uoc_512) == 24

    l0_32x128 = [x for x in m32x128 if x.startswith("u_lsu_1p5.")]
    vrf_32x128 = [x for x in m32x128 if x.startswith("u_vpu_128.")]
    assert len(l0_32x128) == 8 and len(vrf_32x128) == 1

    bpu_256x64 = [x for x in m256x64 if x.startswith("u_bpu.")]
    fe_256x64 = [x for x in m256x64 if x.startswith("u_chimera_fe.")]
    bpu_256x32 = [x for x in m256x32 if x.startswith("u_bpu.")]
    fe_256x32 = [x for x in m256x32 if x.startswith("u_chimera_fe.")]
    bpu_64x64 = [x for x in m64x64 if x.startswith("u_bpu.")]
    fe_64x64 = [x for x in m64x64 if x.startswith("u_chimera_fe.")]
    assert len(bpu_256x64) == 2 and len(fe_256x64) == 3
    assert len(bpu_256x32) == 3 and len(fe_256x32) == 1
    assert len(bpu_64x64) == 1 and len(fe_64x64) == 2

    wide_mode = (die_w >= 3200.0 and die_h >= 2340.0)
    margin_x = 90.0 if wide_mode else 70.0
    margin_y = 99.0 if wide_mode else 82.8
    pitch_x = round((die_w - 2.0 * margin_x - 298.83) / 7.0, 1)
    x_cols = [_snap_x(margin_x + i * pitch_x) for i in range(8)]
    bot_y0, bot_y1 = _snap_y(margin_y), _snap_y(margin_y + 99.0)
    top_y1 = _snap_y(die_h - margin_y - 90.535)
    top_y0 = _snap_y(top_y1 - 99.0)

    # North ring (16x 512x64): Cols 0..3 + Col 4 bot = 9x L1 I$, Col 4 top + Cols 5..7 = 7x 4K UOC (NE)
    north_512 = ic_512 + uoc_512[0:7]
    for ci, xc in enumerate(x_cols):
        placed.append((north_512[2 * ci], "ics55_ecos_sram_512x64_m4", xc, top_y0, "R0"))
        placed.append((north_512[2 * ci + 1], "ics55_ecos_sram_512x64_m4", xc, top_y1, "MX"))

    # South ring (16x 512x64): Col 0 bot = 1x Cold GPR (SW), Col 0 top = 1x L1D Tag, Cols 1..7 = 14x 4K UOC (S/SE)
    placed.append((rf_512[0], "ics55_ecos_sram_512x64_m4", x_cols[0], bot_y0, "R0"))
    placed.append((l1d_512[4], "ics55_ecos_sram_512x64_m4", x_cols[0], bot_y1, "MX"))
    for idx_c, ci in enumerate(range(1, 8)):
        xc = x_cols[ci]
        placed.append((uoc_512[10 + 2 * idx_c], "ics55_ecos_sram_512x64_m4", xc, bot_y0, "R0"))
        placed.append((uoc_512[10 + 2 * idx_c + 1], "ics55_ecos_sram_512x64_m4", xc, bot_y1, "MX"))

    # East single-column perimeter ONLY (rx1 = Col 7, ZERO double-wall canyons!): 3x UOC + all 9x FE tables
    rx1 = x_cols[7]
    if wide_mode:
        ey_uoc0, ey_uoc2 = 414.0, 720.0
        ey_fe0, ey_fe2, ey_fe64, ey_m128, ey_fe32 = 936.0, 1188.0, 1422.0, 1638.0, 1872.0
        wy_l0 = [414.0, 612.0, 810.0, 1008.0]
        wy_vrf, wy_bpu0, wy_bpu1, bpu_gap_x = 1206.0, 1404.0, 1710.0, 100.0
    else:
        ey_uoc0, ey_uoc2 = 378.0, 666.0
        ey_fe0, ey_fe2, ey_fe64, ey_m128, ey_fe32 = 864.0, 1098.0, 1314.0, 1512.0, 1728.0
        wy_l0 = [378.0, 558.0, 738.0, 918.0]
        wy_vrf, wy_bpu0, wy_bpu1, bpu_gap_x = 1098.0, 1296.0, 1566.0, 80.0

    placed.append((uoc_512[7], "ics55_ecos_sram_512x64_m4", rx1, _snap_y(ey_uoc0), "R0"))
    placed.append((uoc_512[8], "ics55_ecos_sram_512x64_m4", rx1, _snap_y(ey_uoc0 + 99.0), "MX"))
    placed.append((uoc_512[9], "ics55_ecos_sram_512x64_m4", rx1, _snap_y(ey_uoc2), "R0"))

    placed.append((fe_256x64[0], "ics55_ecos_sram_256x64_m4_ww", rx1, _snap_y(ey_fe0), "R0"))
    placed.append((fe_256x64[1], "ics55_ecos_sram_256x64_m4_ww", rx1, _snap_y(ey_fe0 + 66.6), "MX"))
    placed.append((fe_256x64[2], "ics55_ecos_sram_256x64_m4_ww", rx1, _snap_y(ey_fe2), "R0"))
    placed.append((m128x64[0], "ics55_ecos_sram_128x64_m4_vt2", rx1, _snap_y(ey_fe2 + 66.6), "MX"))
    placed.append((fe_64x64[0], "ics55_ecos_sram_64x64_m4_ww", rx1, _snap_y(ey_fe64), "R0"))
    placed.append((fe_64x64[1], "ics55_ecos_sram_64x64_m4_ww", rx1, _snap_y(ey_fe64 + 43.2), "MX"))
    rx1_32a = _snap_x(rx1 + 298.83 - 164.43)
    placed.append((m128x32[0], "ics55_ecos_sram_128x32_m4_ww", rx1_32a, _snap_y(ey_m128), "R0"))
    placed.append((m128x32[1], "ics55_ecos_sram_128x32_m4_ww", rx1_32a, _snap_y(ey_m128 + 50.4), "MX"))
    rx1_32b = _snap_x(rx1 + 298.83 - 167.43)
    placed.append((fe_256x32[0], "ics55_ecos_sram_256x32_m4_lp", rx1_32b, _snap_y(ey_fe32), "R0"))

    # West-South wing (lx): 8x 32x128 Hybrid L0/DTCM (4 pairs) + 1x 32x128 VRF
    lx = _snap_x(margin_x)
    for pi, py in enumerate(wy_l0):
        placed.append((l0_32x128[2 * pi], "ics55_ecos_sram_32x128_m4_vt2", lx, _snap_y(py), "R0"))
        placed.append((l0_32x128[2 * pi + 1], "ics55_ecos_sram_32x128_m4_vt2", lx, _snap_y(py + 39.6), "MX"))
    placed.append((vrf_32x128[0], "ics55_ecos_sram_32x128_m4_vt2", lx, _snap_y(wy_vrf), "R0"))

    # West-Inner LSU/L0-affinity wing (lx_l1d): 4x 512x64 16K L1D Data banks (2 pairs east of L0!)
    lx_l1d = _snap_x(lx + 567.63 + (100.0 if wide_mode else 70.0))
    placed.append((l1d_512[0], "ics55_ecos_sram_512x64_m4", lx_l1d, _snap_y(ey_uoc0), "R0"))
    placed.append((l1d_512[1], "ics55_ecos_sram_512x64_m4", lx_l1d, _snap_y(ey_uoc0 + 99.0), "MX"))
    placed.append((l1d_512[2], "ics55_ecos_sram_512x64_m4", lx_l1d, _snap_y(ey_uoc2), "R0"))
    placed.append((l1d_512[3], "ics55_ecos_sram_512x64_m4", lx_l1d, _snap_y(ey_uoc2 + 99.0), "MX"))

    # West-North wing (directly under NW L1 I$): all 6 BPU macros
    placed.append((bpu_256x64[0], "ics55_ecos_sram_256x64_m4_ww", lx, _snap_y(wy_bpu0), "R0"))
    placed.append((bpu_256x64[1], "ics55_ecos_sram_256x64_m4_ww", lx, _snap_y(wy_bpu0 + 66.6), "MX"))
    placed.append((bpu_64x64[0], "ics55_ecos_sram_64x64_m4_ww", lx, _snap_y(wy_bpu1), "R0"))
    bx2 = _snap_x(lx + 298.83 + bpu_gap_x)
    placed.append((bpu_256x32[0], "ics55_ecos_sram_256x32_m4_lp", bx2, _snap_y(wy_bpu0), "R0"))
    placed.append((bpu_256x32[1], "ics55_ecos_sram_256x32_m4_lp", bx2, _snap_y(wy_bpu0 + 70.2), "MX"))
    placed.append((bpu_256x32[2], "ics55_ecos_sram_256x32_m4_lp", bx2, _snap_y(wy_bpu1), "R0"))

    # Fail-closed geometric bounds + non-overlap + halo audit!
    rects = []
    for inst, master, x, y, _ori in placed:
        sp = MACRO_SPECS[master]
        w, h = float(sp["w"]), float(sp["h"])
        if x < c0 + 4.0 or y < c1 + 5.4 or x + w > c2 - 4.0 or y + h > c3 - 5.4:
            raise RuntimeError(f"Macro {inst} ({master}) @ ({x},{y}) violates core bounds {(c0, c1, c2, c3)}")
        rects.append((inst, x, y, x + w, y + h))
    for i in range(len(rects)):
        n1, ax0, ay0, ax1, ay1 = rects[i]
        for j in range(i + 1, len(rects)):
            n2, bx0, by0, bx1, by1 = rects[j]
            if (ax0 < bx1 + 4.0) and (bx0 < ax1 + 4.0) and (ay0 < by1 + 5.4) and (by0 < ay1 + 5.4):
                raise RuntimeError(f"Macro overlap/halo violation: {n1} vs {n2}")

    return (die_w, die_h), (c0, c1, c2, c3), placed


compute_58macro_floorplan = compute_63macro_floorplan


def extract_chimera_fe_seq_names(synth_v: Path) -> list[str]:
    """Extract exact flattened FF + hard-SRAM instance names owned by u_chimera_fe for exact Native-Only ablation."""
    txt = synth_v.read_text(errors="replace")
    inst_re = re.compile(
        r"^\s*(DFF\w*|SDFF\w*|EDFF\w*|CKGT\w*|ics55_ecos_sram_\w+)\s+(\\?\S+)\s*\((.*?)\);\s*$",
        re.M | re.S,
    )
    fe_insts: list[str] = []
    for m in inst_re.finditer(txt):
        ctype, iname, body = m.group(1), m.group(2).lstrip("\\"), m.group(3)
        if ctype.startswith("ics55_ecos_sram_"):
            if "u_chimera_fe." in iname:
                fe_insts.append(iname)
        elif "u_chimera_fe." in iname or re.search(r"\.QN?\(\s*\\?u_chimera_fe\.", body):
            fe_insts.append(iname)
    return sorted(set(fe_insts))


def run_post_synth_buffered_sta_and_ablation(
    *,
    synth_v: Path,
    work_dir: Path,
    period_ns: float,
    db: dict,
    threads: int = 4,
    timeout_s: int = 1800,
    archive_subdir: str = "post_synth_buf_sta",
) -> dict:
    buf_dir = work_dir / "post_synth_buf_sta"
    buf_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(synth_v, buf_dir / f"{TOP_MODULE}_synth.v")
    (buf_dir / f"{TOP_MODULE}.sdc").write_text(build_sdc(period_ns, io_frac=0.20))
    (buf_dir / "chimera_fe_seq_insts.txt").write_text("\n".join(extract_chimera_fe_seq_names(synth_v)) + "\n")

    macros = sorted(EXPECTED_MACROS.keys())
    macro_lefs = "\n".join(f"read_lef {sram_container_paths(m)['lef']}" for m in macros)
    macro_libs_ss = "\n".join(f"read_liberty {sram_container_paths(m)['lib_ss']}" for m in macros)

    (buf_dir / "repair_buf.tcl").write_text(f"""set_thread_count {threads}
read_lef {C_TECH_LEF}
read_lef {std_container_lef("SVT")}
{macro_lefs}
read_liberty {std_container_lib("SVT", "ss")}
{macro_libs_ss}
read_verilog /work/{TOP_MODULE}_synth.v
link_design {TOP_MODULE}
read_sdc /work/{TOP_MODULE}.sdc
{ICS55_RC_ONLY_TCL}
set_dont_use [list {OPENROAD_DONT_USE}]
initialize_floorplan -die_area "0 0 2520 1900.8" -core_area "20 21.6 2500 1879.2" -site SC9T_site
set_max_fanout 16 [current_design]
repair_design -slew_margin 10 -cap_margin 10
repair_timing -setup -skip_pin_swap -setup_margin 0.05
write_verilog /tmp/out/{TOP_MODULE}_buffered.v
puts [format "BUF_REPAIR_SS setup_wns=%.3f|setup_tns=%.3f" [sta::worst_slack -max] [sta::total_negative_slack -max]]
""")

    for ck in CORNER_ORDER:
        macro_libs = "\n".join(f"read_liberty {sram_container_paths(m)[f'lib_{ck}']}" for m in macros)
        ablation_block = ""
        if ck in ("tt", "ss"):
            ablation_block = f"""
# Diagnostic Native-Only Ablation (EXPLICITLY LABELED; NEVER functional signoff!)
array unset _fe_set
if {{[file exists /work/chimera_fe_seq_insts.txt]}} {{
  set _fh [open /work/chimera_fe_seq_insts.txt r]
  while {{[gets $_fh _ln] >= 0}} {{
    set _ln [string trim $_ln]
    if {{$_ln ne ""}} {{ set _fe_set($_ln) 1 }}
  }}
  close $_fh
}}
set fe_regs [list]
foreach _r [all_registers -cells] {{
  set _rn [string map {{"\\\\" ""}} [get_property $_r full_name]]
  if {{[info exists _fe_set($_rn)] || [string match "u_chimera_fe/*" $_rn] || [string match "*u_chimera_fe*" $_rn]}} {{
    lappend fe_regs $_r
  }}
}}
puts [format "ABLATION_FE_MATCHED_{ck.upper()} fe_regs=%d" [llength $fe_regs]]
if {{[llength $fe_regs] > 0}} {{
  set_false_path -from $fe_regs
  set_false_path -to   $fe_regs
}}
set fp_ab [open /tmp/out/sta_ablation_native_{ck}.rpt w]
with_output_to_variable ra1 {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp_ab $ra1
puts $fp_ab "\\n=== REG2REG MAX NATIVE_ONLY_ABLATION ({ck.upper()}) ==="
with_output_to_variable ra2 {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp_ab $ra2
close $fp_ab
puts [format "ABLATION_NATIVE_{ck.upper()} setup_wns=%.3f|setup_tns=%.3f" [sta::worst_slack -max] [sta::total_negative_slack -max]]
"""
        (buf_dir / f"sta_buf_{ck}.tcl").write_text(f"""set_thread_count {threads}
read_lef {C_TECH_LEF}
read_lef {std_container_lef("SVT")}
{macro_lefs}
read_liberty {std_container_lib("SVT", ck)}
{macro_libs}
read_verilog /tmp/out/{TOP_MODULE}_buffered.v
link_design {TOP_MODULE}
read_sdc /work/{TOP_MODULE}.sdc
{ICS55_RC_ONLY_TCL}

set fp [open /tmp/out/sta_buf_setup_{ck}.rpt w]
with_output_to_variable r1 {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r1
puts $fp "\\n=== REG2REG MAX ({ck.upper()}) ==="
with_output_to_variable r2 {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r2
close $fp

set fp [open /tmp/out/sta_buf_hold_{ck}.rpt w]
with_output_to_variable r3 {{report_checks -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r3
puts $fp "\\n=== REG2REG MIN ({ck.upper()}) ==="
with_output_to_variable r4 {{report_checks -from [all_registers] -to [all_registers] -path_delay min -group_path_count 3 -digits 3}}
puts $fp $r4
close $fp

set fp [open /tmp/out/sta_buf_power_{ck}.rpt w]
with_output_to_variable rp {{report_power}}
puts $fp $rp
close $fp

set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "POST_SYNTH_BUF_{ck.upper()} setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" $swns $stns $hwns $htns]
{ablation_block}
""")

    run_sh = "\n".join(
        [
            "set -euo pipefail",
            "mkdir -p /tmp/out",
            f"export OPENROAD_THREADS={threads}",
            f"export OMP_NUM_THREADS={threads}",
            "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/repair_buf.tcl > /tmp/out/post_synth_buf_opensta.log 2>&1",
        ]
        + [
            f"/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_buf_{ck}.tcl >> /tmp/out/post_synth_buf_opensta.log 2>&1"
            for ck in CORNER_ORDER
        ]
        + ['echo "===TAR_BEGIN==="', "tar -cf - -C /tmp/out ."]
    )
    cmd = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        f"--cpus={threads}",
        "-e", f"OPENROAD_THREADS={threads}",
        "-e", f"OMP_NUM_THREADS={threads}",
        "-v", f"{buf_dir}:/work:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
        ORFS_IMAGE,
        "bash", "-c", run_sh,
    ]

    print(f"[opensta-buf] Running 4-corner Buffered Post-Synth OpenSTA + Native-Only Ablation (T={period_ns:.3f}ns, cpus={threads})...", flush=True)
    t0 = time.time()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    dt = round(time.time() - t0, 2)
    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if proc.returncode != 0 or idx < 0:
        raise RuntimeError(
            f"Buffered Post-Synth OpenSTA failed (rc={proc.returncode}):\n"
            + (proc.stdout + proc.stderr).decode("utf-8", "replace")[-2500:]
        )

    out_dir = buf_dir / "out"
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(proc.stdout[idx + len(marker):])
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)
    print(f"[opensta-buf] DONE in {dt:.1f}s", flush=True)

    log_txt = (out_dir / "post_synth_buf_opensta.log").read_text(errors="replace")
    buf_v = out_dir / f"{TOP_MODULE}_buffered.v"
    leaf_counts = count_verilog_leaf_cells(buf_v, TOP_MODULE)
    phys = evaluate_physical_and_3rail_leakage(leaf_counts, db)
    if phys["x0p5_cells"] != 0:
        raise RuntimeError(f"FAIL-CLOSED: found {phys['x0p5_cells']} X0P5 cells in {buf_v}")

    corners: dict[str, dict] = {}
    ablation_native: dict[str, dict] = {}
    for ck in CORNER_ORDER:
        key = f"POST_SYNTH_BUF_{ck.upper()} "
        parsed: dict[str, float] = {}
        for ln in log_txt.splitlines():
            if ln.startswith(key):
                for tok in ln[len(key):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        parsed[k.strip()] = float(v.strip())
        swns = parsed.get("setup_wns")
        rpt_setup = out_dir / f"sta_buf_setup_{ck}.rpt"
        rpt_pwr = out_dir / f"sta_buf_power_{ck}.rpt"
        r2r_paths = parse_timing_paths(rpt_setup, limit=5, section="reg2reg")
        all_paths = parse_timing_paths(rpt_setup, limit=5, section="all")
        r2r_wns = r2r_paths[0]["slack_ns"] if r2r_paths else None
        fmax_all = round(1000.0 / (period_ns - swns), 2) if swns is not None and (period_ns - swns) > 0 else None
        fmax_r2r = round(1000.0 / (period_ns - r2r_wns), 2) if r2r_wns is not None and (period_ns - r2r_wns) > 0 else None
        pwr = enrich_power_with_3rail(parse_opensta_power(rpt_pwr), phys["leakage_by_corner"][ck])
        corners[ck] = {
            "corner": STD_CORNERS[ck],
            "label": CORNER_LABELS[ck],
            "setup_wns_ns": swns,
            "setup_tns_ns": parsed.get("setup_tns"),
            "hold_wns_ns": parsed.get("hold_wns"),
            "hold_tns_ns": parsed.get("hold_tns"),
            "reg2reg_setup_wns_ns": r2r_wns,
            "fmax_all_paths_mhz": fmax_all,
            "fmax_reg2reg_mhz": fmax_r2r,
            "power": pwr,
            "top_5_setup_paths": all_paths,
            "top_5_reg2reg_paths": r2r_paths,
        }
        if ck in ("tt", "ss"):
            akey = f"ABLATION_NATIVE_{ck.upper()} "
            aparsed: dict[str, float] = {}
            for ln in log_txt.splitlines():
                if ln.startswith(akey):
                    for tok in ln[len(akey):].split("|"):
                        if "=" in tok:
                            k, v = tok.split("=", 1)
                            aparsed[k.strip()] = float(v.strip())
            aswns = aparsed.get("setup_wns")
            arpt = out_dir / f"sta_ablation_native_{ck}.rpt"
            ar2r_paths = parse_timing_paths(arpt, limit=5, section="reg2reg")
            aall_paths = parse_timing_paths(arpt, limit=5, section="all")
            ar2r_wns = ar2r_paths[0]["slack_ns"] if ar2r_paths else None
            ablation_native[ck] = {
                "disclosure": "Diagnostic Native-Only ablation (set_false_path on u_chimera_fe); NOT functional signoff.",
                "setup_wns_ns": aswns,
                "reg2reg_setup_wns_ns": ar2r_wns,
                "fmax_all_paths_mhz": round(1000.0 / (period_ns - aswns), 2) if aswns is not None and (period_ns - aswns) > 0 else None,
                "fmax_reg2reg_mhz": round(1000.0 / (period_ns - ar2r_wns), 2) if ar2r_wns is not None and (period_ns - ar2r_wns) > 0 else None,
                "top_5_setup_paths": aall_paths,
                "top_5_reg2reg_paths": ar2r_paths,
            }

    arc_dir = PNR_DIR / archive_subdir
    arc_dir.mkdir(parents=True, exist_ok=True)
    for ck in CORNER_ORDER:
        for fn in (f"sta_buf_setup_{ck}.rpt", f"sta_buf_hold_{ck}.rpt", f"sta_buf_power_{ck}.rpt", f"sta_ablation_native_{ck}.rpt"):
            src = out_dir / fn
            if src.is_file():
                shutil.copy2(src, arc_dir / fn)

    return {
        "stage": "logical_pre_placement_buffered_post_synth",
        "period_ns": period_ns,
        "target_freq_mhz": round(1000.0 / period_ns, 2),
        "io_delay_ns": round(period_ns * 0.20, 3),
        "rst_explicitly_timed": True,
        "elapsed_s": dt,
        "physical": phys,
        "corners": corners,
        "native_only_ablation": ablation_native,
        "parasitic_source": PARASITIC_SOURCE,
    }


def build_pnr_tcl(
    *,
    synth_v_name: str,
    placed_macros: list[tuple[str, str, float, float, str]],
    die_um: tuple[float, float],
    core_box: tuple[float, float, float, float],
    gp_density: float,
    period_ns: float,
    multi_vt: bool,
    include_all_vt_lefs: bool,
    resume_from_odb: bool,
    threads: int,
) -> str:
    die_w, die_h = die_um
    c0, c1, c2, c3 = core_box
    vts_lib = VTS if multi_vt else ("SVT",)
    vts_lef = VTS if (multi_vt or include_all_vt_lefs) else ("SVT",)
    macros = sorted(EXPECTED_MACROS.keys())

    std_lefs = "\n".join(f"read_lef {std_container_lef(vt)}" for vt in vts_lef)
    std_ss_reads = "\n".join(f"read_liberty {std_container_lib(vt, 'ss')}" for vt in vts_lib)
    std_ff_reads = "\n".join(f"read_liberty {std_container_lib(vt, 'ff')}" for vt in vts_lib)
    std_ss_list = " ".join(std_container_lib(vt, "ss") for vt in vts_lib)
    std_ff_list = " ".join(std_container_lib(vt, "ff") for vt in vts_lib)

    macro_lefs = "\n".join(f"read_lef {sram_container_paths(m)['lef']}" for m in macros)
    macro_ss_reads = "\n".join(f"read_liberty {sram_container_paths(m)['lib_ss']}" for m in macros)
    macro_ff_reads = "\n".join(f"read_liberty {sram_container_paths(m)['lib_ff']}" for m in macros)
    macro_ss_list = " ".join(sram_container_paths(m)["lib_ss"] for m in macros)
    macro_ff_list = " ".join(sram_container_paths(m)["lib_ff"] for m in macros)

    # IMPORTANT: In selective Multi-VT mode, keep *_9TLVT and *_9THVT dont_use during repair_timing
    # so OpenROAD never over-swaps LVT beyond our strict <=12% critical-cone budget!
    dont_use_str = OPENROAD_DONT_USE + (" *_9TLVT *_9THVT" if multi_vt else "")

    place_lines = [
        r"""proc place_sram_by_norm {norm_name x_um y_um orient} {
  set block [ord::get_db_block]
  set dbu [$block getDbUnitsPerMicron]
  foreach inst [$block getInsts] {
    regsub -all {\\} [$inst getName] "" clean
    regsub -all {/} $clean "." clean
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
    for inst, _m, x, y, ori in placed_macros:
        place_lines.append(f"place_sram_by_norm {{{inst}}} {x:.3f} {y:.3f} {ori}")

    if resume_from_odb:
        preamble_block = f"""set_thread_count {threads}
{std_ss_reads}
{macro_ss_reads}
{std_ff_reads}
{macro_ff_reads}
define_scene ss -liberty [list {std_ss_list} {macro_ss_list}]
define_scene ff -liberty [list {std_ff_list} {macro_ff_list}]
puts "=== STAGE: RESUME_FROM_CHECKPOINT_ODB ==="
read_db /tmp/out/resume_input.odb
read_sdc /work/{TOP_MODULE}.sdc
{ICS55_RC_ONLY_TCL}
set_dont_use {{{dont_use_str}}}
set_propagated_clock [all_clocks]
set_placement_padding -global -left 2 -right 2
"""
    else:
        post_cts_save = "write_db /tmp/out/post_cts.odb" if (include_all_vt_lefs and not multi_vt) else "# post_cts checkpoint skipped"
        preamble_block = f"""set_thread_count {threads}
read_lef {C_TECH_LEF}
{std_lefs}
{macro_lefs}
{std_ss_reads}
{macro_ss_reads}
{std_ff_reads}
{macro_ff_reads}
define_scene ss -liberty [list {std_ss_list} {macro_ss_list}]
define_scene ff -liberty [list {std_ff_list} {macro_ff_list}]
read_verilog /work/{synth_v_name}
link_design {TOP_MODULE}
read_sdc /work/{TOP_MODULE}.sdc

set_dont_use {{{dont_use_str}}}

initialize_floorplan -die_area {{0 0 {die_w:.2f} {die_h:.2f}}} -core_area {{{c0:.2f} {c1:.2f} {c2:.2f} {c3:.2f}}} -site SC9T_site
{ICS55_TRACKS_AND_RC_TCL}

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
# Set routing layers and derates BEFORE routability-driven global_placement so RePlAce sees true MET1..T4M2 congestion!
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.60
set_global_routing_layer_adjustment MET2 0.32
set_global_routing_layer_adjustment MET3 0.22
set_global_routing_layer_adjustment MET4 0.10
set_global_routing_layer_adjustment MET5 0.06
set_global_routing_layer_adjustment T4M2 0.00
global_placement -density {gp_density:.2f} -routability_driven -timing_driven -pad_left 3 -pad_right 3
set_placement_padding -global -left 2 -right 2
catch {{repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}}
catch {{repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}}
estimate_parasitics -placement
repair_design -slew_margin 10 -cap_margin 10
detailed_placement
check_placement -verbose

puts "=== STAGE: CTS ==="
set_wire_rc -signal -layer MET3
set_wire_rc -clock  -layer MET5
clock_tree_synthesis -root_buf CLKBUFX8_9TSVT -buf_list {{{CTS_BUF_CELLS}}} -sink_clustering_enable
set_propagated_clock [all_clocks]
repair_clock_nets
detailed_placement
{post_cts_save}
"""

    hvt_swap_block = ""
    if multi_vt:
        # Safe HVT leakage recovery on cells well clear of critical SS setup path (>= wns + 4.8ns and >= 1.2ns) and FF hold (>= 0.25ns)
        hvt_swap_block = r"""
puts "=== STAGE: MULTIVT_HVT_LEAKAGE_RECOVERY ==="
set wns_before_hvt [sta::worst_slack -max]
set hvt_thresh [expr {($wns_before_hvt + 4.800) > 1.200 ? ($wns_before_hvt + 4.800) : 1.200}]
puts [format "MULTIVT_HVT_POLICY wns_before=%.3f hvt_thresh=%.3f" $wns_before_hvt $hvt_thresh]
set db [ord::get_db]
set block [ord::get_db_block]
array unset _hvt_max
array unset _hvt_min
foreach _p [get_pins -hierarchical *] {
  set _pn [get_property $_p name]
  if {$_pn eq "CK" || $_pn eq "CKN" || $_pn eq "CLK"} { continue }
  set _pfn [string map {"\\" ""} [get_property $_p full_name]]
  set _sl [string last "/" $_pfn]
  if {$_sl <= 0} { continue }
  set _in [string range $_pfn 0 [expr {$_sl - 1}]]
  set _smax [get_property $_p slack_max]
  if {[string is double -strict $_smax]} {
    if {![info exists _hvt_max($_in)] || $_smax < $_hvt_max($_in)} { set _hvt_max($_in) $_smax }
  }
  set _smin [get_property $_p slack_min]
  if {[string is double -strict $_smin]} {
    if {![info exists _hvt_min($_in)] || $_smin < $_hvt_min($_in)} { set _hvt_min($_in) $_smin }
  }
}
set hvt_swapped 0
foreach inst [$block getInsts] {
  set mname [[$inst getMaster] getName]
  if {![string match "*_9TSVT" $mname]} { continue }
  if {[string match "CLK*" $mname] || [string match "CKGT*" $mname] || [string match "TIE*" $mname] || [string match "TAP*" $mname] || [string match "FILL*" $mname]} { continue }
  set hvt_name "[string range $mname 0 end-5]9THVT"
  set hvt_master [$db findMaster $hvt_name]
  if {$hvt_master eq "NULL"} { continue }
  regsub -all {\\} [$inst getName] "" clean_iname
  if {[info exists _hvt_max($clean_iname)] && $_hvt_max($clean_iname) >= $hvt_thresh && $_hvt_max($clean_iname) < 1e8} {
    if {![info exists _hvt_min($clean_iname)] || $_hvt_min($clean_iname) >= 0.250} {
      $inst swapMaster $hvt_master
      incr hvt_swapped
    }
  }
}
array unset _hvt_max
array unset _hvt_min
estimate_parasitics -global_routing
puts [format "MULTIVT_HVT_SWAPPED count=%d wns_before=%.3f wns_after=%.3f hold_after=%.3f" $hvt_swapped $wns_before_hvt [sta::worst_slack -max] [sta::worst_slack -min]]
"""

    post_grt_save = "write_db /tmp/out/post_grt.odb" if (include_all_vt_lefs and not multi_vt) else "# post_grt checkpoint skipped"

    if resume_from_odb and multi_vt:
        repair_and_grt_block = f"""puts "=== STAGE: MULTIVT_POST_GRT_HOLD_VERIFY ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.65
set_global_routing_layer_adjustment MET2 0.35
set_global_routing_layer_adjustment MET3 0.25
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 25 -allow_congestion -verbose
estimate_parasitics -global_routing
set cur_wns  [sta::worst_slack -max]
set cur_hwns [sta::worst_slack -min]
puts [format "POST_GRT_CHECK iter=1 setup_wns=%.3f hold_wns=%.3f" $cur_wns $cur_hwns]
if {{$cur_hwns < 0.060}} {{
  repair_timing -hold -hold_margin 0.075 -max_passes 4 -max_iterations 1500 -max_buffer_percent 15
  if {{[sta::worst_slack -min] < 0.045}} {{
    repair_timing -hold -hold_margin 0.065 -allow_setup_violations -max_passes 3 -max_iterations 800 -max_buffer_percent 10
  }}
  detailed_placement
  global_route -congestion_iterations 25 -allow_congestion
  estimate_parasitics -global_routing
}}
set cur_wns  [sta::worst_slack -max]
set cur_hwns [sta::worst_slack -min]
puts [format "POST_GRT_FINAL setup_wns=%.3f hold_wns=%.3f" $cur_wns $cur_hwns]"""
    else:
        repair_and_grt_block = f"""puts "=== STAGE: MULTI_CORNER_POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.100 -repair_tns 45 -max_passes 2 -max_iterations 450 -max_buffer_percent 15
repair_timing -hold  -hold_margin  0.120 -allow_setup_violations -max_passes 5 -max_iterations 2500 -max_buffer_percent 20
if {{[sta::worst_slack -max] < 0.050}} {{
  repair_timing -setup -setup_margin 0.050 -repair_tns 35 -max_passes 1 -max_iterations 300 -max_buffer_percent 15
}}
detailed_placement

puts "=== STAGE: GLOBAL_ROUTE ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.60
set_global_routing_layer_adjustment MET2 0.32
set_global_routing_layer_adjustment MET3 0.22
set_global_routing_layer_adjustment MET4 0.10
set_global_routing_layer_adjustment MET5 0.06
set_global_routing_layer_adjustment T4M2 0.00
global_route -congestion_iterations 30 -allow_congestion -verbose
estimate_parasitics -global_routing

for {{set grt_it 1}} {{$grt_it <= 3}} {{incr grt_it}} {{
  set cur_wns  [sta::worst_slack -max]
  set cur_hwns [sta::worst_slack -min]
  puts [format "POST_GRT_CHECK iter=%d setup_wns=%.3f hold_wns=%.3f" $grt_it $cur_wns $cur_hwns]
  if {{$cur_wns >= 0.050 && $cur_hwns >= 0.055}} {{ break }}
  if {{$grt_it > 1 && $cur_hwns >= 0.050}} {{ break }}
  repair_design -slew_margin 12 -cap_margin 12
  if {{[sta::worst_slack -max] < 0.050}} {{
    repair_timing -setup -setup_margin 0.050 -repair_tns 40 -max_passes 2 -max_iterations 350 -max_buffer_percent 15
  }}
  if {{[sta::worst_slack -min] < 0.060}} {{
    repair_timing -hold -hold_margin 0.120 -allow_setup_violations -max_passes 5 -max_iterations 2500 -max_buffer_percent 20
  }}
  detailed_placement
  global_route -congestion_iterations 30 -allow_congestion -verbose
  estimate_parasitics -global_routing
}}
set cur_wns  [sta::worst_slack -max]
set cur_hwns [sta::worst_slack -min]
puts [format "POST_GRT_FINAL setup_wns=%.3f hold_wns=%.3f" $cur_wns $cur_hwns]
{post_grt_save}"""

    return f"""{preamble_block}
{repair_and_grt_block}
set fp_g [open /tmp/out/post_grt_timing.rpt w]
with_output_to_variable r_gmax {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp_g $r_gmax
puts $fp_g "\\n=== POST_GRT REG2REG MAX ==="
with_output_to_variable r_gr2r {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp_g $r_gr2r
close $fp_g
{hvt_swap_block}
puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

set block [ord::get_db_block]
set fp [open /tmp/out/area.rpt w]
with_output_to_variable rpt_area {{report_design_area}}
puts $fp $rpt_area
set ninst_active [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  Core: %.2f x %.2f um (%.4f mm^2)  ActiveInstances: %d  FFs: %d  Nets: %d" \
  {die_w} {die_h} [expr {{{die_w}*{die_h}/1e6}}] \
  [expr {{{c2}-{c0}}}] [expr {{{c3}-{c1}}}] [expr {{({c2}-{c0})*({c3}-{c1})/1e6}}] \
  $ninst_active $nff $nnets]
close $fp

set_placement_padding -global -left 0 -right 0
filler_placement {{{FILL_CELLS}}}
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

write_db /tmp/out/{TOP_MODULE}.odb
write_def /tmp/out/{TOP_MODULE}.def
write_verilog /tmp/out/{TOP_MODULE}_post_route.v
estimate_parasitics -global_routing -spef_file /tmp/out/{TOP_MODULE}.spef

set ninst [llength [$block getInsts]]
puts [format "ICS55_SUMMARY design={TOP_MODULE}|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f|core_um2=%.1f" \
  $ninst $nff $nnets [expr {{{die_w}*{die_h}}}] [expr {{({c2}-{c0})*({c3}-{c1})}}]]
"""


def build_selective_lvt_preswap_tcl(threads: int, max_lvt_pct: float = 12.0) -> str:
    """Selective critical-cone-only LVT swap strictly capped at <= max_lvt_pct (default 12%!) of active stdcells."""
    macros = sorted(EXPECTED_MACROS.keys())
    std_ss_reads = "\n".join(f"read_liberty {std_container_lib(vt, 'ss')}" for vt in VTS)
    std_ff_reads = "\n".join(f"read_liberty {std_container_lib(vt, 'ff')}" for vt in VTS)
    std_ss_list = " ".join(std_container_lib(vt, "ss") for vt in VTS)
    std_ff_list = " ".join(std_container_lib(vt, "ff") for vt in VTS)
    macro_ss_reads = "\n".join(f"read_liberty {sram_container_paths(m)['lib_ss']}" for m in macros)
    macro_ff_reads = "\n".join(f"read_liberty {sram_container_paths(m)['lib_ff']}" for m in macros)
    macro_ss_list = " ".join(sram_container_paths(m)["lib_ss"] for m in macros)
    macro_ff_list = " ".join(sram_container_paths(m)["lib_ff"] for m in macros)

    return f"""set_thread_count {threads}
{std_ss_reads}
{macro_ss_reads}
{std_ff_reads}
{macro_ff_reads}
define_scene ss -liberty [list {std_ss_list} {macro_ss_list}]
define_scene ff -liberty [list {std_ff_list} {macro_ff_list}]
puts "=== STAGE: SELECTIVE_LVT_CRITICAL_CONE_SWAP (CAP={max_lvt_pct:.1f}%) ==="
read_db /work/resume_cts.odb
read_sdc /work/{TOP_MODULE}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.65
set_global_routing_layer_adjustment MET2 0.35
set_global_routing_layer_adjustment MET3 0.25
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 25 -allow_congestion
estimate_parasitics -global_routing

set wns_pre [sta::worst_slack -max]
set lvt_thresh [expr {{$wns_pre + 2.500}}]
if {{$lvt_thresh > 0.350}} {{ set lvt_thresh 0.350 }}
puts [format "MULTIVT_LVT_POLICY wns_pre=%.3f lvt_thresh=%.3f cap_pct=%.1f" $wns_pre $lvt_thresh {max_lvt_pct:.1f}]

set db [ord::get_db]
set block [ord::get_db_block]
array unset _lvt_min
foreach _p [get_pins -hierarchical *] {{
  set _pn [get_property $_p name]
  if {{$_pn eq "CK" || $_pn eq "CKN" || $_pn eq "CLK"}} {{ continue }}
  set _pfn [string map {{"\\\\" ""}} [get_property $_p full_name]]
  set _sl [string last "/" $_pfn]
  if {{$_sl <= 0}} {{ continue }}
  set _in [string range $_pfn 0 [expr {{$_sl - 1}}]]
  set _s [get_property $_p slack_max]
  if {{[string is double -strict $_s]}} {{
    if {{![info exists _lvt_min($_in)] || $_s < $_lvt_min($_in)}} {{
      set _lvt_min($_in) $_s
    }}
  }}
}}

set total_svt 0
set cands [list]
foreach inst [$block getInsts] {{
  set mname [[$inst getMaster] getName]
  if {{![string match "*_9TSVT" $mname]}} {{ continue }}
  if {{[string match "TAP*" $mname] || [string match "FILL*" $mname]}} {{ continue }}
  incr total_svt
  if {{[string match "CLK*" $mname] || [string match "CKGT*" $mname] || [string match "TIE*" $mname]}} {{ continue }}
  set lvt_name "[string range $mname 0 end-5]9TLVT"
  set lvt_master [$db findMaster $lvt_name]
  if {{$lvt_master eq "NULL"}} {{ continue }}
  regsub -all {{\\\\}} [$inst getName] "" clean_iname
  if {{[info exists _lvt_min($clean_iname)] && $_lvt_min($clean_iname) <= $lvt_thresh && $_lvt_min($clean_iname) > -1e8}} {{
    lappend cands [list $_lvt_min($clean_iname) $inst $lvt_master]
  }}
}}
set max_lvt [expr {{int($total_svt * ({max_lvt_pct:.3f} / 100.0))}}]
set sorted_cands [lsort -real -index 0 $cands]
set lvt_swapped 0
foreach item $sorted_cands {{
  if {{$lvt_swapped >= $max_lvt}} {{ break }}
  set inst [lindex $item 1]
  set lvt_master [lindex $item 2]
  $inst swapMaster $lvt_master
  incr lvt_swapped
}}
array unset _lvt_min
estimate_parasitics -global_routing
puts [format "MULTIVT_LVT_SWAPPED count=%d total_svt=%d cap=%d cands=%d pct=%.2f wns_before=%.3f wns_after=%.3f hold_after=%.3f" $lvt_swapped $total_svt $max_lvt [llength $sorted_cands] [expr {{100.0 * $lvt_swapped / double($total_svt)}}] $wns_pre [sta::worst_slack -max] [sta::worst_slack -min]]
write_db /tmp/out/resume_input.odb
"""


def build_post_pnr_sta_tcl(corner_key: str, period_ns: float, multi_vt: bool, threads: int, run_ablation: bool = False) -> str:
    tag = corner_key.lower()
    upper = corner_key.upper()
    vts = VTS if multi_vt else ("SVT",)
    macros = sorted(EXPECTED_MACROS.keys())
    sc_libs = "\n".join(f"read_liberty {std_container_lib(vt, corner_key)}" for vt in vts)
    macro_libs = "\n".join(f"read_liberty {sram_container_paths(m)[f'lib_{corner_key}']}" for m in macros)

    ablation_block = ""
    if run_ablation and corner_key in ("tt", "ss"):
        ablation_block = f"""
puts "=== STAGE: POST_PNR_DIAGNOSTIC_NATIVE_ONLY_ABLATION ({upper}) ==="
array unset _fe_set
if {{[file exists /work/chimera_fe_seq_insts.txt]}} {{
  set _fh [open /work/chimera_fe_seq_insts.txt r]
  while {{[gets $_fh _ln] >= 0}} {{
    set _ln [string trim $_ln]
    if {{$_ln ne ""}} {{ set _fe_set($_ln) 1 }}
  }}
  close $_fh
}}
set fe_regs [list]
foreach _r [all_registers -cells] {{
  set _rn [string map {{"\\\\" ""}} [get_property $_r full_name]]
  if {{[info exists _fe_set($_rn)] || [string match "u_chimera_fe/*" $_rn] || [string match "*u_chimera_fe*" $_rn]}} {{
    lappend fe_regs $_r
  }}
}}
puts [format "POST_PNR_ABLATION_FE_MATCHED_{upper} fe_regs=%d" [llength $fe_regs]]
if {{[llength $fe_regs] > 0}} {{
  set_false_path -from $fe_regs
  set_false_path -to   $fe_regs
}}
set fp_ab [open /tmp/out/timing_ablation_native_{tag}.rpt w]
with_output_to_variable ra1 {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp_ab $ra1
puts $fp_ab "\\n=== REG2REG MAX NATIVE_ONLY_ABLATION ({upper}) ==="
with_output_to_variable ra2 {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp_ab $ra2
close $fp_ab
puts [format "POST_PNR_ABLATION_NATIVE_{upper} setup_wns=%.3f|setup_tns=%.3f" [sta::worst_slack -max] [sta::total_negative_slack -max]]
"""

    return f"""puts "=== STAGE: POST_PNR_{upper}_STA ==="
set_thread_count {threads}
{sc_libs}
{macro_libs}
if {{[file exists /tmp/out/{TOP_MODULE}.odb]}} {{
  read_db /tmp/out/{TOP_MODULE}.odb
}} else {{
  read_db /work/{TOP_MODULE}.odb
}}
read_sdc /work/{TOP_MODULE}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
if {{[file exists /tmp/out/{TOP_MODULE}.spef]}} {{
  puts "=== PARASITICS: ROUTED_SPEF ({upper}) ==="
  read_spef /tmp/out/{TOP_MODULE}.spef
  report_parasitic_annotation
}} elseif {{[file exists /work/{TOP_MODULE}.spef.gz]}} {{
  puts "=== PARASITICS: CACHED_ROUTED_SPEF ({upper}) ==="
  read_spef /work/{TOP_MODULE}.spef.gz
  report_parasitic_annotation
}} else {{
  estimate_parasitics -global_routing
}}

set fp [open /tmp/out/timing_setup_{tag}.rpt w]
with_output_to_variable r_max {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_max
puts $fp "\\n=== REG2REG MAX ({upper}, period={period_ns:.3f}ns) ==="
with_output_to_variable r_r2r_max {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_r2r_max
close $fp

set fp [open /tmp/out/timing_hold_{tag}.rpt w]
with_output_to_variable r_min {{report_checks -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_min
puts $fp "\\n=== REG2REG MIN ({upper} HOLD) ==="
with_output_to_variable r_r2r_min {{report_checks -from [all_registers] -to [all_registers] -path_delay min -group_path_count 3 -digits 3}}
puts $fp $r_r2r_min
close $fp

set fp [open /tmp/out/clock_skew_{tag}.rpt w]
with_output_to_variable r_skew {{report_clock_latency}}
puts $fp $r_skew
close $fp

set fp [open /tmp/out/power_{tag}.rpt w]
with_output_to_variable r_pwr {{report_power}}
puts $fp $r_pwr
close $fp

set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "ICS55_{upper}_SUMMARY {tag}_setup_wns=%.3f|{tag}_setup_tns=%.3f|{tag}_hold_wns=%.3f|{tag}_hold_tns=%.3f" $swns $stns $hwns $htns]
{ablation_block}
"""


def parse_macro_signoff_rpt(macro_rpt: Path) -> tuple[dict[str, dict], dict[str, int]]:
    insts: dict[str, dict] = {}
    pdn_sw = {"vdd_swires": 0, "vss_swires": 0}
    if not macro_rpt.is_file():
        return insts, pdn_sw
    for line in macro_rpt.read_text(errors="replace").splitlines():
        parts = line.strip().split()
        if len(parts) >= 11 and parts[0] == "MACRO_INST":
            _, name, master, x, y, w, h, orient, status, vdd_ok, vss_ok = parts[:11]
            insts[name.lstrip("\\")] = {
                "master": master,
                "x_um": float(x),
                "y_um": float(y),
                "w_um": float(w),
                "h_um": float(h),
                "orient": orient,
                "status": status,
                "vdd_connected": vdd_ok == "1",
                "vss_connected": vss_ok == "1",
            }
        elif line.startswith("PDN_SPECIALNETS"):
            mv = re.search(r"VDD_swires=(\d+)", line)
            ms = re.search(r"VSS_swires=(\d+)", line)
            if mv:
                pdn_sw["vdd_swires"] = int(mv.group(1))
            if ms:
                pdn_sw["vss_swires"] = int(ms.group(1))
    return insts, pdn_sw


def run_openroad_pnr_and_4corner_sta(
    *,
    synth_v: Path,
    work_dir: Path,
    period_ns: float,
    die_w: float,
    die_h: float,
    gp_density: float,
    multi_vt: bool,
    max_lvt_pct: float,
    include_all_vt_lefs: bool,
    threads: int,
    db: dict,
    timeout_s: int = 36000,
    archive_subdir: str = "svt_pnr",
    resume_from_odb: Path | None = None,
) -> dict:
    pnr_work = work_dir / "pnr"
    pnr_work.mkdir(parents=True, exist_ok=True)
    shutil.copy2(synth_v, pnr_work / synth_v.name)
    (pnr_work / f"{TOP_MODULE}.sdc").write_text(build_sdc(period_ns, io_frac=0.20))
    (pnr_work / "chimera_fe_seq_insts.txt").write_text("\n".join(extract_chimera_fe_seq_names(synth_v)) + "\n")

    use_resume = resume_from_odb is not None
    if use_resume:
        assert resume_from_odb is not None and resume_from_odb.is_file(), f"Missing resume ODB: {resume_from_odb}"
        shutil.copy2(resume_from_odb, pnr_work / "resume_cts.odb")

    net_insts = parse_netlist_macros(synth_v)
    by_master: dict[str, list[str]] = {}
    for iname, mname in net_insts.items():
        by_master.setdefault(mname, []).append(iname)

    die_um, core_box, placed = compute_63macro_floorplan(by_master, die_w=die_w, die_h=die_h)
    pnr_tcl = build_pnr_tcl(
        synth_v_name=synth_v.name,
        placed_macros=placed,
        die_um=die_um,
        core_box=core_box,
        gp_density=gp_density,
        period_ns=period_ns,
        multi_vt=multi_vt,
        include_all_vt_lefs=include_all_vt_lefs,
        resume_from_odb=use_resume,
        threads=threads,
    )
    (pnr_work / "pnr.tcl").write_text(pnr_tcl)
    if use_resume and multi_vt:
        (pnr_work / "mvt_preswap.tcl").write_text(build_selective_lvt_preswap_tcl(threads, max_lvt_pct=max_lvt_pct))
    for ck in CORNER_ORDER:
        (pnr_work / f"sta_{ck}.tcl").write_text(
            build_post_pnr_sta_tcl(ck, period_ns, multi_vt, threads, run_ablation=True)
        )

    sta_cmds = "\n".join(
        f"  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_{ck}.tcl >> /tmp/out/openroad.log 2>&1 || true"
        for ck in CORNER_ORDER
    )
    if use_resume and multi_vt:
        pre_step = (
            "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/mvt_preswap.tcl 2>&1 "
            "| tee /tmp/out/openroad.log "
            '| grep --line-buffered -E "=== STAGE:|MULTIVT_|\\[ERROR" >&2\n'
            "RC_PRE=${PIPESTATUS[0]}\n"
            "if [ $RC_PRE -ne 0 ]; then exit $RC_PRE; fi\n"
            "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl 2>&1 "
            "| tee -a /tmp/out/openroad.log "
            '| grep --line-buffered -E "=== STAGE:|POST_GRT_|MULTIVT_|ICS55_|GRT-0102|Final congestion|Total\\s+[0-9]+|Number of violations|Start [0-9]+|Completing|Total wire length|Design area|\\[ERROR" >&2'
        )
    else:
        cp_step = "cp /work/resume_cts.odb /tmp/out/resume_input.odb\n" if use_resume else ""
        pre_step = (
            cp_step
            + "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl 2>&1 "
            "| tee /tmp/out/openroad.log "
            '| grep --line-buffered -E "=== STAGE:|POST_GRT_|MULTIVT_|ICS55_|GRT-0102|Final congestion|Total\\s+[0-9]+|Number of violations|Start [0-9]+|Completing|Total wire length|Design area|\\[ERROR" >&2'
        )

    container_sh = f"""set -o pipefail
export OPENROAD_THREADS={threads}
export OMP_NUM_THREADS={threads}
mkdir -p /tmp/out
{pre_step}
RC=${{PIPESTATUS[0]}}
if [ -f /tmp/out/{TOP_MODULE}_ss.spef ]; then
  mv -f /tmp/out/{TOP_MODULE}_ss.spef /tmp/out/{TOP_MODULE}.spef
  rm -f /tmp/out/{TOP_MODULE}_ff.spef
elif [ -f /tmp/out/{TOP_MODULE}_ff.spef ]; then
  mv -f /tmp/out/{TOP_MODULE}_ff.spef /tmp/out/{TOP_MODULE}.spef
fi
if [ $RC -eq 0 ] && [ -f /tmp/out/{TOP_MODULE}.odb ]; then
{sta_cmds}
fi
rm -f /tmp/out/resume_input.odb
if [ -f /tmp/out/{TOP_MODULE}.spef ]; then gzip -1 -f /tmp/out/{TOP_MODULE}.spef; fi
if [ -f /tmp/out/{TOP_MODULE}.def ]; then gzip -1 -f /tmp/out/{TOP_MODULE}.def; fi
if [ -f /tmp/out/{TOP_MODULE}_post_route.v ]; then gzip -1 -f /tmp/out/{TOP_MODULE}_post_route.v; fi
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
exit $RC
"""
    cmd = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        f"--cpus={threads}",
        "-e", f"OPENROAD_THREADS={threads}",
        "-e", f"OMP_NUM_THREADS={threads}",
        "-v", f"{pnr_work}:/work:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
        ORFS_IMAGE,
        "bash", "-c", container_sh,
    ]

    print(
        f"[openroad] Launching W1.5-v5 58-macro 55nm PnR + 4-corner SPEF STA + Native-Only Ablation "
        f"({die_w:.1f}x{die_h:.1f}um = {die_w*die_h/1e6:.4f}mm^2, T={period_ns:.3f}ns, "
        f"multi_vt={multi_vt}, lvt_cap={max_lvt_pct:.1f}%, resume={use_resume}, cpus={threads})...",
        flush=True,
    )
    t0 = time.time()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=None, timeout=timeout_s)
    dt = round(time.time() - t0, 2)
    print(f"[openroad] Container finished rc={proc.returncode} in {dt:.1f}s", flush=True)

    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if idx < 0:
        err = proc.stdout.decode("utf-8", "replace")[-2000:]
        raise RuntimeError(f"OpenROAD failed before tar export (rc={proc.returncode}):\n{err}")

    out_dir = pnr_work / "out"
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(proc.stdout[idx + len(marker):])
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)

    log_txt = (out_dir / "openroad.log").read_text(errors="replace") if (out_dir / "openroad.log").is_file() else ""
    if proc.returncode != 0:
        raise RuntimeError(f"OpenROAD PnR failed rc={proc.returncode}:\n" + "\n".join(log_txt.splitlines()[-60:]))

    pr_v_gz = out_dir / f"{TOP_MODULE}_post_route.v.gz"
    pr_v = pnr_work / f"{TOP_MODULE}_post_route.v"
    pr_v.write_bytes(gzip.decompress(pr_v_gz.read_bytes()))
    pr_counts = count_verilog_leaf_cells(pr_v, TOP_MODULE)
    pr_phys = evaluate_physical_and_3rail_leakage(pr_counts, db)
    if pr_phys["x0p5_cells"] != 0:
        raise RuntimeError(f"FAIL-CLOSED: found {pr_phys['x0p5_cells']} X0P5 cells post-route!")

    summary: dict[str, str] = {}
    for prefix in ("ICS55_SUMMARY ", "ICS55_TT_SUMMARY ", "ICS55_SS_SUMMARY ", "ICS55_FF_SUMMARY ", "ICS55_FF_HOT_SUMMARY "):
        for line in log_txt.splitlines():
            if line.startswith(prefix):
                for tok in line[len(prefix):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        summary[k.strip()] = v.strip()

    wl_matches = re.findall(r"Total wire length\s*=\s*([0-9.]+)\s*um", log_txt)
    via_matches = re.findall(r"Total number of vias\s*=\s*(\d+)", log_txt)
    grt_ovf = re.findall(r"Total\s+\d+\s+\d+\s+([0-9.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", log_txt)
    area_txt = (out_dir / "area.rpt").read_text(errors="replace") if (out_dir / "area.rpt").is_file() else ""
    util_m = re.search(r"Design area\s+([0-9.]+)\s+um?\^2\s+([0-9.]+)%\s+utilization", area_txt)
    drc_path = out_dir / "drt.drc"
    drc_cnt = len(re.findall(r"^\s*violation type:", drc_path.read_text(errors="replace"), re.M)) if drc_path.is_file() else -1

    ord_macros, pdn_sw = parse_macro_signoff_rpt(out_dir / "macro_signoff.rpt")
    ord_macro_counts = dict(sorted(Counter(v["master"] for v in ord_macros.values()).items()))
    all_vdd_vss_ok = (len(ord_macros) == sum(EXPECTED_MACROS.values())) and all(
        v["vdd_connected"] and v["vss_connected"] for v in ord_macros.values()
    )

    corners: dict[str, dict] = {}
    ablation_native: dict[str, dict] = {}
    for ck in CORNER_ORDER:
        swns = float(summary[f"{ck}_setup_wns"]) if f"{ck}_setup_wns" in summary else None
        stns = float(summary[f"{ck}_setup_tns"]) if f"{ck}_setup_tns" in summary else None
        hwns = float(summary[f"{ck}_hold_wns"]) if f"{ck}_hold_wns" in summary else None
        htns = float(summary[f"{ck}_hold_tns"]) if f"{ck}_hold_tns" in summary else None
        rpt_setup = out_dir / f"timing_setup_{ck}.rpt"
        rpt_pwr = out_dir / f"power_{ck}.rpt"
        all_paths = parse_timing_paths(rpt_setup, limit=5, section="all")
        r2r_paths = parse_timing_paths(rpt_setup, limit=5, section="reg2reg")
        r2r_wns = r2r_paths[0]["slack_ns"] if r2r_paths else None
        fmax_all = round(1000.0 / (period_ns - swns), 2) if swns is not None and (period_ns - swns) > 0 else None
        fmax_r2r = round(1000.0 / (period_ns - r2r_wns), 2) if r2r_wns is not None and (period_ns - r2r_wns) > 0 else None
        pwr = enrich_power_with_3rail(parse_opensta_power(rpt_pwr), pr_phys["leakage_by_corner"][ck])
        corners[ck] = {
            "corner": STD_CORNERS[ck],
            "label": CORNER_LABELS[ck],
            "setup_wns_ns": swns,
            "setup_tns_ns": stns,
            "hold_wns_ns": hwns,
            "hold_tns_ns": htns,
            "reg2reg_setup_wns_ns": r2r_wns,
            "fmax_all_paths_mhz": fmax_all,
            "fmax_reg2reg_mhz": fmax_r2r,
            "power": pwr,
            "top_5_setup_paths": all_paths,
            "top_5_reg2reg_paths": r2r_paths,
        }
        if ck in ("tt", "ss"):
            akey = f"POST_PNR_ABLATION_NATIVE_{ck.upper()} "
            aparsed: dict[str, float] = {}
            for ln in log_txt.splitlines():
                if ln.startswith(akey):
                    for tok in ln[len(akey):].split("|"):
                        if "=" in tok:
                            k, v = tok.split("=", 1)
                            aparsed[k.strip()] = float(v.strip())
            aswns = aparsed.get("setup_wns")
            arpt = out_dir / f"timing_ablation_native_{ck}.rpt"
            ar2r = parse_timing_paths(arpt, limit=5, section="reg2reg")
            aall = parse_timing_paths(arpt, limit=5, section="all")
            ar2r_wns = ar2r[0]["slack_ns"] if ar2r else None
            ablation_native[ck] = {
                "disclosure": "Post-PnR SPEF Diagnostic Native-Only ablation (set_false_path on u_chimera_fe); NOT functional signoff.",
                "setup_wns_ns": aswns,
                "reg2reg_setup_wns_ns": ar2r_wns,
                "fmax_all_paths_mhz": round(1000.0 / (period_ns - aswns), 2) if aswns is not None and (period_ns - aswns) > 0 else None,
                "fmax_reg2reg_mhz": round(1000.0 / (period_ns - ar2r_wns), 2) if ar2r_wns is not None and (period_ns - ar2r_wns) > 0 else None,
                "top_5_setup_paths": aall,
                "top_5_reg2reg_paths": ar2r,
            }

    arc_dir = PNR_DIR / archive_subdir / "post_pnr_sta"
    arc_dir.mkdir(parents=True, exist_ok=True)
    for fn in ("area.rpt", "macro_signoff.rpt", "drt.drc", "post_grt_timing.rpt"):
        src = out_dir / fn
        if src.is_file():
            shutil.copy2(src, arc_dir / fn)
    shutil.copy2(pnr_work / f"{TOP_MODULE}.sdc", arc_dir / f"{TOP_MODULE}.sdc")
    for ck in CORNER_ORDER:
        for fn in (f"timing_setup_{ck}.rpt", f"timing_hold_{ck}.rpt", f"power_{ck}.rpt", f"clock_skew_{ck}.rpt", f"timing_ablation_native_{ck}.rpt"):
            src = out_dir / fn
            if src.is_file():
                shutil.copy2(src, arc_dir / fn)
    (arc_dir / "openroad.log.xz").write_bytes(
        lzma.compress(log_txt.encode("utf-8", "replace"), format=lzma.FORMAT_XZ, preset=6)
    )

    lvt_m = re.search(r"MULTIVT_LVT_SWAPPED count=(\d+)", log_txt)
    hvt_m = re.search(r"MULTIVT_HVT_SWAPPED count=(\d+)", log_txt)
    die_um2 = float(die_um[0] * die_um[1])
    core_um2 = float((core_box[2] - core_box[0]) * (core_box[3] - core_box[1]))
    return {
        "period_ns": period_ns,
        "target_freq_mhz": round(1000.0 / period_ns, 2),
        "multi_vt": multi_vt,
        "lvt_cap_pct": max_lvt_pct if multi_vt else 0.0,
        "lvt_preswap_count": int(lvt_m.group(1)) if lvt_m else 0,
        "hvt_recovery_swap_count": int(hvt_m.group(1)) if hvt_m else 0,
        "elapsed_s": dt,
        "die_um": [die_um[0], die_h],
        "die_um2": round(die_um2, 1),
        "die_mm2": round(die_um2 / 1e6, 5),
        "core_box_um": list(core_box),
        "core_um2": round(core_um2, 1),
        "core_mm2": round(core_um2 / 1e6, 5),
        "placed_design_area_um2": float(util_m.group(1)) if util_m else None,
        "placed_util_pct": float(util_m.group(2)) if util_m else None,
        "drc_violations": drc_cnt,
        "wirelength_um": float(wl_matches[-1]) if wl_matches else None,
        "vias": int(via_matches[-1]) if via_matches else None,
        "grt_final_usage_overflow": list(grt_ovf[-1]) if grt_ovf else None,
        "openroad_db_macro_counts": ord_macro_counts,
        "all_macros_pdn_connected": all_vdd_vss_ok,
        "pdn_specialnets": pdn_sw,
        "physical": pr_phys,
        "corners": corners,
        "native_only_ablation": ablation_native,
        "parasitic_source": PARASITIC_SOURCE,
        "multivt_disclosure": MULTIVT_IMPLANT_DISCLOSURE if multi_vt else None,
        "build_artifacts_local_only": {
            "odb": str((out_dir / f"{TOP_MODULE}.odb").relative_to(REPO_ROOT)),
            "spef_gz": str((out_dir / f"{TOP_MODULE}.spef.gz").relative_to(REPO_ROOT)),
            "post_cts_odb": str((out_dir / "post_cts.odb").relative_to(REPO_ROOT)) if (out_dir / "post_cts.odb").is_file() else None,
            "post_grt_odb": str((out_dir / "post_grt.odb").relative_to(REPO_ROOT)) if (out_dir / "post_grt.odb").is_file() else None,
        },
    }


def run_post_route_multimode_sta(
    *,
    pnr_out_dir: Path,
    sdc_path: Path,
    work_dir: Path,
    period_ns: float,
    pr_phys: dict,
    threads: int = 8,
    timeout_s: int = 1800,
    archive_subdir: str = "svt_pnr",
) -> dict:
    """
    Post-DRT Multi-Mode Signoff STA on the exact routed ODB + SPEF (ZERO set_false_path!):
      1. Mission-Mode 4-Corner STA (TT, SS, FF, FF_HOT):
         set_case_analysis 0 [get_ports {dft_scan_en_i dft_test_mode_i mbist_en_i}]
         + explicit warm_clk_w & vpu_fp_clk_w CKGTX2_9TSVT clock-gating check reports!
      2. MBIST-Mode 3-Corner STA (TT, SS, FF):
         set_case_analysis 1 [get_ports mbist_en_i]
         set_case_analysis 0 [get_ports {dft_scan_en_i dft_test_mode_i}]
         + explicit mbist_sel/addr/we/din -> 58 SRAMs -> 128-bit mbist_dout_o March-C- capture timing!
    """
    mm_work = work_dir / "multimode_sta"
    mm_work.mkdir(parents=True, exist_ok=True)
    odb_src = pnr_out_dir / f"{TOP_MODULE}.odb"
    spef_src = pnr_out_dir / f"{TOP_MODULE}.spef.gz"
    if not odb_src.is_file() or not spef_src.is_file():
        raise FileNotFoundError(f"Missing routed ODB or SPEF in {pnr_out_dir}")
    shutil.copy2(sdc_path, mm_work / f"{TOP_MODULE}.sdc")

    macros = sorted(EXPECTED_MACROS.keys())
    mbist_corners = ("tt", "ss", "ff")
    per_corner_threads = max(1, threads // 4)

    for ck in CORNER_ORDER:
        tag = ck.lower()
        upper = ck.upper()
        macro_libs = "\n".join(f"read_liberty {sram_container_paths(m)[f'lib_{ck}']}" for m in macros)
        mbist_tcl_block = ""
        if ck in mbist_corners:
            mbist_tcl_block = f"""
puts "=== STAGE: MBIST_MODE_{upper}_STA ==="
# Switch only mbist_en_i -> 1 in-memory on the exact routed ODB + SPEF (ZERO set_false_path!)
unset_case_analysis [get_ports mbist_en_i]
set_case_analysis 1 [get_ports mbist_en_i]

set sram_cells [get_cells -filter {{ref_name =~ ics55_ecos_sram_*}}]
set mbist_in   [get_ports {{mbist_we_i mbist_sel_i* mbist_addr_i* mbist_din_i*}}]
set mbist_out  [get_ports mbist_dout_o*]
puts [format "MBIST_PORT_AUDIT_{upper} srams=%d|mbist_in=%d|mbist_out=%d" [llength $sram_cells] [llength $mbist_in] [llength $mbist_out]]

set fp [open /tmp/out/mbist_setup_{tag}.rpt w]
with_output_to_variable r_all {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_all
puts $fp "\\n=== MBIST IN-TO-SRAM MAX ({upper}) ==="
with_output_to_variable r_i2s {{report_checks -from [get_ports {{mbist_we_i mbist_sel_i* mbist_addr_i* mbist_din_i*}}] -to [get_cells -filter {{ref_name =~ ics55_ecos_sram_*}}] -path_delay max -group_path_count 10 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_i2s
puts $fp "\\n=== MBIST SRAM-TO-DOUT MAX ({upper}) ==="
with_output_to_variable r_s2o {{report_checks -from [get_cells -filter {{ref_name =~ ics55_ecos_sram_*}}] -to [get_ports mbist_dout_o*] -path_delay max -group_path_count 10 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_s2o
puts $fp "\\n=== MBIST ALL-TO-DOUT MAX ({upper}) ==="
with_output_to_variable r_a2o {{report_checks -to [get_ports mbist_dout_o*] -path_delay max -group_path_count 10 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_a2o
puts $fp "\\n=== MBIST IN-TO-ALL-REGS MAX ({upper}) ==="
with_output_to_variable r_i2r {{report_checks -from [get_ports {{mbist_we_i mbist_sel_i* mbist_addr_i* mbist_din_i*}}] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_i2r
puts $fp "\\n=== MBIST ICG CLOCK-GATING ({upper}) ==="
set icg_cells_mb [get_cells -filter {{ref_name == CKGTX2_9TSVT}}]
foreach _ic $icg_cells_mb {{
  set _cn [string map {{"\\\\" ""}} [get_property $_ic full_name]]
  set ::_ep [get_pins -of_objects $_ic -filter {{name == E}}]
  puts $fp "ICG_CELL: $_cn  slack_max=[get_property $::_ep slack_max]  slack_min=[get_property $::_ep slack_min]"
  with_output_to_variable r_mcg {{report_checks -to $::_ep -path_delay max -digits 3}}
  puts $fp $r_mcg
}}
close $fp

set fp [open /tmp/out/mbist_hold_{tag}.rpt w]
with_output_to_variable r_h_all {{report_checks -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_h_all
puts $fp "\\n=== MBIST IN-TO-SRAM MIN ({upper}) ==="
with_output_to_variable r_h_i2s {{report_checks -from [get_ports {{mbist_we_i mbist_sel_i* mbist_addr_i* mbist_din_i*}}] -to [get_cells -filter {{ref_name =~ ics55_ecos_sram_*}}] -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_h_i2s
puts $fp "\\n=== MBIST SRAM-TO-DOUT MIN ({upper}) ==="
with_output_to_variable r_h_s2o {{report_checks -from [get_cells -filter {{ref_name =~ ics55_ecos_sram_*}}] -to [get_ports mbist_dout_o*] -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_h_s2o
puts $fp "\\n=== MBIST ALL-TO-DOUT MIN ({upper}) ==="
with_output_to_variable r_h_a2o {{report_checks -to [get_ports mbist_dout_o*] -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_h_a2o
close $fp

set fp [open /tmp/out/mbist_power_{tag}.rpt w]
with_output_to_variable r_pwr {{report_power}}
puts $fp $r_pwr
close $fp

set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "MBIST_{upper}_SUMMARY setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" $swns $stns $hwns $htns]
"""
        (mm_work / f"multimode_{tag}.tcl").write_text(f"""puts "=== STAGE: MISSION_MODE_{upper}_STA ==="
set_thread_count {per_corner_threads}
read_liberty {std_container_lib("SVT", ck)}
{macro_libs}
read_db /pnr_out/{TOP_MODULE}.odb
read_sdc /work/{TOP_MODULE}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
read_spef /pnr_out/{TOP_MODULE}.spef.gz
report_parasitic_annotation

# Mission-Mode static mode straps ONLY (ZERO set_false_path!)
set_case_analysis 0 [get_ports {{dft_scan_en_i dft_test_mode_i mbist_en_i}}]

set fp [open /tmp/out/mission_setup_{tag}.rpt w]
with_output_to_variable r_max {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_max
puts $fp "\\n=== REG2REG MAX MISSION_MODE ({upper}, period={period_ns:.3f}ns) ==="
with_output_to_variable r_r2r {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r_r2r
close $fp

set fp [open /tmp/out/mission_hold_{tag}.rpt w]
with_output_to_variable r_min {{report_checks -path_delay min -group_path_count 5 -digits 3}}
puts $fp $r_min
puts $fp "\\n=== REG2REG MIN MISSION_MODE ({upper} HOLD) ==="
with_output_to_variable r_r2r_min {{report_checks -from [all_registers] -to [all_registers] -path_delay min -group_path_count 3 -digits 3}}
puts $fp $r_r2r_min
close $fp

set fp [open /tmp/out/mission_icg_{tag}.rpt w]
puts $fp "=== MISSION_MODE ICG CLOCK-GATING CHECKS ({upper}) ==="
set icg_cells [get_cells -filter {{ref_name == CKGTX2_9TSVT}}]
puts $fp [format "Matched CKGTX2_9TSVT instances: %d" [llength $icg_cells]]
foreach _ic $icg_cells {{
  set _cn [string map {{"\\\\" ""}} [get_property $_ic full_name]]
  set ::_ep [get_pins -of_objects $_ic -filter {{name == E}}]
  set _tp [get_pins -of_objects $_ic -filter {{name == TE}}]
  set _tag [expr {{[string match "*u_warm_icg*" $_cn] ? "WARM_CLK_W" : "VPU_FP_CLK_W"}}]
  puts $fp [format "\\nICG_SUMMARY %s inst=%s E_slack_max=%s E_slack_min=%s TE_slack_max=%s" $_tag $_cn [get_property $::_ep slack_max] [get_property $::_ep slack_min] [get_property $_tp slack_max]]
  puts $fp "\\n=== ${{_tag}} ICG SETUP (MAX) ==="
  with_output_to_variable r_is {{report_checks -to $::_ep -path_delay max -fields {{slew cap input_pins fanout}} -digits 3}}
  puts $fp $r_is
  puts $fp "\\n=== ${{_tag}} ICG HOLD (MIN) ==="
  with_output_to_variable r_ih {{report_checks -to $::_ep -path_delay min -digits 3}}
  puts $fp $r_ih
}}
close $fp

set fp [open /tmp/out/mission_power_{tag}.rpt w]
with_output_to_variable r_pwr {{report_power}}
puts $fp $r_pwr
close $fp

set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "MISSION_{upper}_SUMMARY setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" $swns $stns $hwns $htns]
{mbist_tcl_block}
""")

    run_sh = "\n".join(
        [
            "set -euo pipefail",
            "mkdir -p /tmp/out",
            f"export OPENROAD_THREADS={per_corner_threads}",
            f"export OMP_NUM_THREADS={per_corner_threads}",
        ]
        + [
            f"/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/multimode_{ck}.tcl > /tmp/out/multimode_{ck}.log 2>&1 &"
            for ck in CORNER_ORDER
        ]
        + [
            "FAIL=0",
            "for p in $(jobs -p); do wait $p || FAIL=1; done",
            "cat /tmp/out/multimode_tt.log /tmp/out/multimode_ss.log /tmp/out/multimode_ff.log /tmp/out/multimode_ff_hot.log > /tmp/out/multimode_sta.log",
            "if [ $FAIL -ne 0 ]; then tail -n 60 /tmp/out/multimode_sta.log >&2; exit 1; fi",
            'echo "===TAR_BEGIN==="',
            "tar -cf - -C /tmp/out .",
        ]
    )
    cmd = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        f"--cpus={threads}",
        "-e", f"OPENROAD_THREADS={threads}",
        "-e", f"OMP_NUM_THREADS={threads}",
        "-v", f"{mm_work}:/work:ro",
        "-v", f"{pnr_out_dir}:/pnr_out:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
        ORFS_IMAGE,
        "bash", "-c", run_sh,
    ]

    print(f"[multimode-sta] Running Post-DRT Mission-Mode (4-corner + ICG) & MBIST-Mode (3-corner, 58 SRAMs) SPEF STA (cpus={threads})...", flush=True)
    t0 = time.time()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    dt = round(time.time() - t0, 2)
    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if proc.returncode != 0 or idx < 0:
        raise RuntimeError(
            f"Multi-Mode Post-Route STA failed (rc={proc.returncode}):\n"
            + (proc.stdout + proc.stderr).decode("utf-8", "replace")[-2500:]
        )

    out_dir = mm_work / "out"
    if out_dir.exists():
        shutil.rmtree(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(proc.stdout[idx + len(marker):])
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)
    print(f"[multimode-sta] DONE in {dt:.1f}s", flush=True)

    log_txt = (out_dir / "multimode_sta.log").read_text(errors="replace")

    def _parse_section(rpt: Path, header: str, limit: int = 5) -> list[dict]:
        if not rpt.is_file():
            return []
        txt = rpt.read_text(errors="replace")
        if header:
            m = re.search(rf"===\s*{re.escape(header)}[^\n]*===\n(.*?)(?=\n===|\Z)", txt, re.S)
            sec = m.group(1) if m else ""
        else:
            sec = txt.split("\n===", 1)[0]
        blocks = re.split(r"(?m)^Startpoint:\s+", sec)
        res: list[dict] = []
        for blk in blocks[1:]:
            lines = blk.splitlines()
            if not lines:
                continue
            sp = lines[0].strip()
            ep = ""
            arr = req = slk = None
            srams = set()
            stages = 0
            for ln in lines[1:]:
                if ln.startswith("Endpoint:"):
                    ep = ln.split("Endpoint:", 1)[1].strip()
                elif "data arrival time" in ln and arr is None:
                    mm = re.search(r"([+-]?[0-9.]+)\s+data arrival time", ln)
                    if mm:
                        arr = float(mm.group(1))
                elif "data required time" in ln:
                    mm = re.search(r"([+-]?[0-9.]+)\s+data required time", ln)
                    if mm:
                        req = float(mm.group(1))
                elif "slack (" in ln:
                    mm = re.search(r"([+-]?[0-9.]+)\s+slack\s+\(", ln)
                    if mm:
                        slk = float(mm.group(1))
                else:
                    if re.search(r"\([A-Z0-9_]+_9T[SLH]VT\)", ln):
                        stages += 1
                    sm = re.search(r"\((ics55_ecos_sram_[A-Za-z0-9_]+)\)", ln)
                    if sm:
                        srams.add(sm.group(1))
            if slk is not None:
                res.append({
                    "startpoint": sp[:140],
                    "endpoint": ep[:140],
                    "arrival_ns": arr,
                    "required_ns": req,
                    "slack_ns": slk,
                    "stages": stages,
                    "srams": sorted(srams),
                })
            if len(res) >= limit:
                break
        return res

    def _fmax(wns: float | None) -> float | None:
        if wns is None or (period_ns - wns) <= 0:
            return None
        return round(1000.0 / (period_ns - wns), 2)

    mission_corners: dict[str, dict] = {}
    for ck in CORNER_ORDER:
        key = f"MISSION_{ck.upper()}_SUMMARY "
        parsed: dict[str, float] = {}
        for ln in log_txt.splitlines():
            if ln.startswith(key):
                for tok in ln[len(key):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        parsed[k.strip()] = float(v.strip())
        swns = parsed.get("setup_wns")
        rpt_s = out_dir / f"mission_setup_{ck}.rpt"
        rpt_icg = out_dir / f"mission_icg_{ck}.rpt"
        rpt_pwr = out_dir / f"mission_power_{ck}.rpt"
        all_p = parse_timing_paths(rpt_s, limit=5, section="all")
        r2r_p = parse_timing_paths(rpt_s, limit=5, section="reg2reg")
        r2r_wns = r2r_p[0]["slack_ns"] if r2r_p else None
        warm_s = _parse_section(rpt_icg, "WARM_CLK_W ICG SETUP", limit=1)
        warm_h = _parse_section(rpt_icg, "WARM_CLK_W ICG HOLD", limit=1)
        vpu_s = _parse_section(rpt_icg, "VPU_FP_CLK_W ICG SETUP", limit=1)
        vpu_h = _parse_section(rpt_icg, "VPU_FP_CLK_W ICG HOLD", limit=1)
        pwr = enrich_power_with_3rail(parse_opensta_power(rpt_pwr), pr_phys["leakage_by_corner"][ck])
        mission_corners[ck] = {
            "corner": STD_CORNERS[ck],
            "label": CORNER_LABELS[ck],
            "setup_wns_ns": swns,
            "setup_tns_ns": parsed.get("setup_tns"),
            "hold_wns_ns": parsed.get("hold_wns"),
            "hold_tns_ns": parsed.get("hold_tns"),
            "reg2reg_setup_wns_ns": r2r_wns,
            "fmax_all_paths_mhz": _fmax(swns),
            "fmax_reg2reg_mhz": _fmax(r2r_wns),
            "icg_checks": {
                "warm_clk_w_setup_slack_ns": warm_s[0]["slack_ns"] if warm_s else None,
                "warm_clk_w_hold_slack_ns": warm_h[0]["slack_ns"] if warm_h else None,
                "warm_clk_w_setup_path": warm_s[0] if warm_s else None,
                "vpu_fp_clk_w_setup_slack_ns": vpu_s[0]["slack_ns"] if vpu_s else None,
                "vpu_fp_clk_w_hold_slack_ns": vpu_h[0]["slack_ns"] if vpu_h else None,
                "vpu_fp_clk_w_setup_path": vpu_s[0] if vpu_s else None,
            },
            "power": pwr,
            "top_5_setup_paths": all_p,
            "top_5_reg2reg_paths": r2r_p,
        }

    mbist_results: dict[str, dict] = {}
    for ck in mbist_corners:
        key = f"MBIST_{ck.upper()}_SUMMARY "
        parsed: dict[str, float] = {}
        for ln in log_txt.splitlines():
            if ln.startswith(key):
                for tok in ln[len(key):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        parsed[k.strip()] = float(v.strip())
        audit_m = re.search(rf"MBIST_PORT_AUDIT_{ck.upper()} srams=(\d+)\|mbist_in=(\d+)\|mbist_out=(\d+)", log_txt)
        rpt_s = out_dir / f"mbist_setup_{ck}.rpt"
        rpt_h = out_dir / f"mbist_hold_{ck}.rpt"
        rpt_pwr = out_dir / f"mbist_power_{ck}.rpt"
        in2sram_s = _parse_section(rpt_s, "MBIST IN-TO-SRAM MAX", limit=5)
        sram2dout_s = _parse_section(rpt_s, "MBIST SRAM-TO-DOUT MAX", limit=5)
        all2dout_s = _parse_section(rpt_s, "MBIST ALL-TO-DOUT MAX", limit=5)
        in2reg_s = _parse_section(rpt_s, "MBIST IN-TO-ALL-REGS MAX", limit=5)
        in2sram_h = _parse_section(rpt_h, "MBIST IN-TO-SRAM MIN", limit=3)
        sram2dout_h = _parse_section(rpt_h, "MBIST SRAM-TO-DOUT MIN", limit=3)
        all2dout_h = _parse_section(rpt_h, "MBIST ALL-TO-DOUT MIN", limit=3)
        i2s_wns = in2sram_s[0]["slack_ns"] if in2sram_s else None
        s2o_wns = sram2dout_s[0]["slack_ns"] if sram2dout_s else None
        a2o_wns = all2dout_s[0]["slack_ns"] if all2dout_s else None
        mbist_crit_wns = min([x for x in (i2s_wns, s2o_wns, a2o_wns) if x is not None], default=None)
        pwr = enrich_power_with_3rail(parse_opensta_power(rpt_pwr), pr_phys["leakage_by_corner"][ck])
        mbist_results[ck] = {
            "corner": STD_CORNERS[ck],
            "label": CORNER_LABELS[ck],
            "sram_cells_audited": int(audit_m.group(1)) if audit_m else 0,
            "mbist_in_ports": int(audit_m.group(2)) if audit_m else 0,
            "mbist_out_ports": int(audit_m.group(3)) if audit_m else 0,
            "chip_all_setup_wns_ns": parsed.get("setup_wns"),
            "chip_all_hold_wns_ns": parsed.get("hold_wns"),
            "mbist_in_to_sram_setup_wns_ns": i2s_wns,
            "mbist_in_to_sram_fmax_mhz": _fmax(i2s_wns),
            "mbist_sram_to_dout_setup_wns_ns": s2o_wns,
            "mbist_sram_to_dout_fmax_mhz": _fmax(s2o_wns),
            "mbist_all_to_dout_setup_wns_ns": a2o_wns,
            "mbist_all_to_dout_fmax_mhz": _fmax(a2o_wns),
            "mbist_collar_fmax_mhz": _fmax(mbist_crit_wns),
            "mbist_in_to_sram_hold_wns_ns": in2sram_h[0]["slack_ns"] if in2sram_h else None,
            "mbist_sram_to_dout_hold_wns_ns": sram2dout_h[0]["slack_ns"] if sram2dout_h else None,
            "mbist_all_to_dout_hold_wns_ns": all2dout_h[0]["slack_ns"] if all2dout_h else None,
            "power": pwr,
            "top_in_to_sram_setup_paths": in2sram_s,
            "top_sram_to_dout_setup_paths": sram2dout_s,
            "top_all_to_dout_setup_paths": all2dout_s,
            "top_in_to_reg_setup_paths": in2reg_s,
        }

    arc_base = PNR_DIR / archive_subdir / "post_pnr_sta"
    arc_mis = arc_base / "mission_mode"
    arc_mb = arc_base / "mbist_mode"
    arc_mis.mkdir(parents=True, exist_ok=True)
    arc_mb.mkdir(parents=True, exist_ok=True)
    for ck in CORNER_ORDER:
        for fn in (f"mission_setup_{ck}.rpt", f"mission_hold_{ck}.rpt", f"mission_icg_{ck}.rpt", f"mission_power_{ck}.rpt"):
            src = out_dir / fn
            if src.is_file():
                shutil.copy2(src, arc_mis / fn)
    for ck in mbist_corners:
        for fn in (f"mbist_setup_{ck}.rpt", f"mbist_hold_{ck}.rpt", f"mbist_power_{ck}.rpt"):
            src = out_dir / fn
            if src.is_file():
                shutil.copy2(src, arc_mb / fn)

    return {
        "period_ns": period_ns,
        "elapsed_s": dt,
        "parasitic_source": PARASITIC_SOURCE,
        "mission_mode": {
            "case_analysis": "set_case_analysis 0 [get_ports {dft_scan_en_i dft_test_mode_i mbist_en_i}]",
            "set_false_path_count": 0,
            "corners": mission_corners,
        },
        "mbist_mode": {
            "case_analysis": "set_case_analysis 1 [get_ports mbist_en_i]; set_case_analysis 0 [get_ports {dft_scan_en_i dft_test_mode_i}]",
            "set_false_path_count": 0,
            "corners": mbist_results,
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="W1.5-v5 Dedicated ICsprout55 55nm ASIC Synth + PnR + 4-Corner SPEF STA")
    ap.add_argument("--stage", choices=("synth", "buf_sta", "pnr_svt", "multimode_sta", "pnr_mvt", "all"), default="all")
    ap.add_argument("--abc-d-ps", type=int, default=7500)
    ap.add_argument("--period-ns", type=float, default=8.000)
    ap.add_argument("--buf-period-ns", type=float, default=6.000)
    ap.add_argument("--die-w", type=float, default=3280.0)
    ap.add_argument("--die-h", type=float, default=2376.0)
    ap.add_argument("--gp-density", type=float, default=0.34)
    ap.add_argument("--max-lvt-pct", type=float, default=12.0)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--reuse-synth", action="store_true")
    ap.add_argument("--resume-svt-odb", type=str, default=None, help="Optional post_cts.odb checkpoint to resume pnr_svt from")
    args = ap.parse_args()

    synth_dir = BUILD_ROOT / "synth_final"
    db = load_leakage_area_db(BUILD_ROOT / "cache")

    synth_v, yosys_log, synth_dt = run_yosys_synth(
        abc_d_ps=args.abc_d_ps,
        work_dir=synth_dir,
        reuse_synth=args.reuse_synth or (args.stage != "synth" and (synth_dir / f"{TOP_MODULE}_synth.v").is_file()),
    )
    yinfo = audit_yosys_log(yosys_log)
    net_macros = Counter(parse_netlist_macros(synth_v).values())
    net_counts = count_verilog_leaf_cells(synth_v, TOP_MODULE)
    synth_phys = evaluate_physical_and_3rail_leakage(net_counts, db)

    assert yinfo["yosys_stat_macro_counts"] == EXPECTED_MACROS, f"Yosys macro mismatch: {yinfo['yosys_stat_macro_counts']}"
    assert dict(sorted(net_macros.items())) == EXPECTED_MACROS, f"Netlist macro mismatch: {dict(net_macros)}"
    assert not yinfo["forbidden_memory_map_hits"], f"Forbidden memory_map hits: {yinfo['forbidden_memory_map_hits']}"
    assert not yinfo["forbidden_postmap_cells"], f"Forbidden post-map cells: {yinfo['forbidden_postmap_cells']}"
    assert synth_phys["icg_ckgtx2_cells"] == 2, f"Expected 2 CKGTX2_9TSVT, got {synth_phys['icg_ckgtx2_cells']}"
    assert synth_phys["x0p5_cells"] == 0, f"Expected 0 X0P5, got {synth_phys['x0p5_cells']}"

    synth_summary = {
        "git_head_sha": git_head_sha(),
        "abc_d_ps": args.abc_d_ps,
        "elapsed_s": synth_dt,
        "yosys_audit": yinfo,
        "physical": synth_phys,
    }
    (BUILD_ROOT / "synth_summary.json").write_text(json.dumps(synth_summary, indent=2) + "\n")
    print(
        f"[synth-audit] PASS: {synth_phys['stdcells']:,} stdcells ({synth_phys['stdcell_kge']:.2f} kGE, "
        f"{synth_phys['stdcell_mm2']:.4f} mm^2), {synth_phys['ffs']:,} FFs, {synth_phys['icg_ckgtx2_cells']} ICGs, "
        f"{synth_phys['sram_macro_count']} hard SRAMs ({synth_phys['sram_bare_mm2']:.4f} mm^2), "
        f"Total Active={synth_phys['total_silicon_mm2']:.4f} mm^2, 0 X0P5, 0 $mem_v2!",
        flush=True,
    )

    if args.stage == "synth":
        return 0

    if args.stage in ("buf_sta", "all"):
        buf_res = run_post_synth_buffered_sta_and_ablation(
            synth_v=synth_v,
            work_dir=BUILD_ROOT / "buf_sta",
            period_ns=args.buf_period_ns,
            db=db,
            threads=args.threads,
        )
        (BUILD_ROOT / "buf_sta_summary.json").write_text(json.dumps(buf_res, indent=2) + "\n")
        tt = buf_res["corners"]["tt"]
        ss = buf_res["corners"]["ss"]
        print(
            f"[buf-sta] TT={tt['fmax_all_paths_mhz']}/{tt['fmax_reg2reg_mhz']} MHz (All/R2R) | "
            f"SS={ss['fmax_all_paths_mhz']}/{ss['fmax_reg2reg_mhz']} MHz | "
            f"NativeAbl TT={buf_res['native_only_ablation']['tt']['fmax_reg2reg_mhz']} MHz, "
            f"SS={buf_res['native_only_ablation']['ss']['fmax_reg2reg_mhz']} MHz",
            flush=True,
        )
        if args.stage == "buf_sta":
            return 0

    svt_dir = BUILD_ROOT / "pnr_svt"
    if args.stage in ("pnr_svt", "all"):
        svt_resume = Path(args.resume_svt_odb).resolve() if args.resume_svt_odb else None
        svt_res = run_openroad_pnr_and_4corner_sta(
            synth_v=synth_v,
            work_dir=svt_dir,
            period_ns=args.period_ns,
            die_w=args.die_w,
            die_h=args.die_h,
            gp_density=args.gp_density,
            multi_vt=False,
            max_lvt_pct=0.0,
            include_all_vt_lefs=True,
            threads=args.threads,
            db=db,
            archive_subdir="svt_pnr",
            resume_from_odb=svt_resume,
        )
        (BUILD_ROOT / "pnr_svt_summary.json").write_text(json.dumps(svt_res, indent=2) + "\n")
        tt = svt_res["corners"]["tt"]
        ss = svt_res["corners"]["ss"]
        ff = svt_res["corners"]["ff"]
        print(
            f"[pnr-svt] Die={svt_res['die_mm2']:.4f}mm^2 Util={svt_res['placed_util_pct']}% DRC={svt_res['drc_violations']} | "
            f"TT={tt['fmax_all_paths_mhz']}/{tt['fmax_reg2reg_mhz']} MHz | "
            f"SS={ss['fmax_all_paths_mhz']}/{ss['fmax_reg2reg_mhz']} MHz | "
            f"Hold FF={ff['hold_wns_ns']}ns | TT 3-rail={tt['power']['total_all_rails_mw']}mW",
            flush=True,
        )
        if args.stage == "pnr_svt":
            return 0

    if args.stage == "multimode_sta":
        svt_sum_path = BUILD_ROOT / "pnr_svt_summary.json"
        if not svt_sum_path.is_file():
            raise FileNotFoundError(f"Missing pnr_svt_summary.json: {svt_sum_path}")
        svt_sum = json.loads(svt_sum_path.read_text())
        mm_res = run_post_route_multimode_sta(
            pnr_out_dir=svt_dir / "pnr" / "out",
            sdc_path=svt_dir / "pnr" / f"{TOP_MODULE}.sdc",
            work_dir=svt_dir,
            period_ns=args.period_ns,
            pr_phys=svt_sum["physical"],
            threads=args.threads,
            archive_subdir="svt_pnr",
        )
        (BUILD_ROOT / "multimode_sta_summary.json").write_text(json.dumps(mm_res, indent=2) + "\n")
        mtt = mm_res["mission_mode"]["corners"]["tt"]
        mss = mm_res["mission_mode"]["corners"]["ss"]
        btt = mm_res["mbist_mode"]["corners"]["tt"]
        bss = mm_res["mbist_mode"]["corners"]["ss"]
        print(
            f"[multimode-sta] Mission TT={mtt['fmax_all_paths_mhz']}/{mtt['fmax_reg2reg_mhz']} MHz (Hold={mtt['hold_wns_ns']}ns), "
            f"SS={mss['fmax_all_paths_mhz']}/{mss['fmax_reg2reg_mhz']} MHz (Hold={mss['hold_wns_ns']}ns) | "
            f"MBIST Collar TT={btt['mbist_collar_fmax_mhz']} MHz, SS={bss['mbist_collar_fmax_mhz']} MHz",
            flush=True,
        )
        return 0

    mvt_dir = BUILD_ROOT / "pnr_mvt_sel"
    if args.stage in ("pnr_mvt", "all"):
        grt_odb = svt_dir / "pnr" / "out" / "post_grt.odb"
        cts_odb = svt_dir / "pnr" / "out" / "post_cts.odb"
        resume_odb = grt_odb if grt_odb.is_file() else cts_odb
        if not resume_odb.is_file():
            raise FileNotFoundError(f"Missing post_grt.odb / post_cts.odb checkpoint from pnr_svt: {grt_odb}")
        print(f"[pnr-mvt] Resuming iso-placement Selective Multi-VT from {resume_odb}", flush=True)
        mvt_res = run_openroad_pnr_and_4corner_sta(
            synth_v=synth_v,
            work_dir=mvt_dir,
            period_ns=args.period_ns,
            die_w=args.die_w,
            die_h=args.die_h,
            gp_density=args.gp_density,
            multi_vt=True,
            max_lvt_pct=args.max_lvt_pct,
            include_all_vt_lefs=True,
            threads=args.threads,
            db=db,
            archive_subdir="mvt_sel_pnr",
            resume_from_odb=resume_odb,
        )
        (BUILD_ROOT / "pnr_mvt_sel_summary.json").write_text(json.dumps(mvt_res, indent=2) + "\n")
        tt = mvt_res["corners"]["tt"]
        ss = mvt_res["corners"]["ss"]
        ff = mvt_res["corners"]["ff"]
        print(
            f"[pnr-mvt] Die={mvt_res['die_mm2']:.4f}mm^2 Util={mvt_res['placed_util_pct']}% DRC={mvt_res['drc_violations']} "
            f"VT={mvt_res['physical']['vt_pct']} | "
            f"TT={tt['fmax_all_paths_mhz']}/{tt['fmax_reg2reg_mhz']} MHz | "
            f"SS={ss['fmax_all_paths_mhz']}/{ss['fmax_reg2reg_mhz']} MHz | "
            f"Hold FF={ff['hold_wns_ns']}ns | TT 3-rail={tt['power']['total_all_rails_mw']}mW",
            flush=True,
        )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
