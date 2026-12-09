#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Shared ICsprout55 v2 (55nm 9T SVT/LVT/HVT + ECOS SRAM) Utilities for Chimera-Omni PnR & STA.

Parasitic & Signoff Disclosures:
  - OpenROAD PnR and OpenSTA timing use nominal layer R/C derived directly from
    `N551P6M_ecos.lef` (`estimated_lef_rc`); public `icsprout55-pdk` does NOT ship a
    calibrated foundry signoff RCX deck.
  - Multi-VT swaps (`_9TSVT` <-> `_9TLVT` / `_9THVT`) use identical `SC9T_site`
    (`0.20 x 1.80 um`) footprints. `N551P6M_ecos.lef` declares `NVT1/PVT1/NVT3/PVT3`
    as bare `MASTERSLICE` layers with zero spacing/enclosure DRC rules, so Multi-VT
    area parity is iso-footprint only prior to foundry DRC/LVS signoff.
  - All PDK static leakage figures sum ALL power rails (`VDD + VNW + VPW`) alongside
    OpenSTA's `VDD`-only power report so well-bias leakage at 125C is never hidden.
"""

from __future__ import annotations

import gzip
import hashlib
import json
import lzma
import os
import re
import shutil
import statistics
import subprocess
import tarfile
import tempfile
import time
from collections import Counter
from pathlib import Path

MODULE_DIR = Path(__file__).resolve().parent
REPO_ROOT = MODULE_DIR.parents[3]
BUILD_ROOT = REPO_ROOT / "build" / "icsprout55_chimera_omni"

PDK_HOST = Path("/Users/flare/mosaic-ref/pdk")
ICS55_PDK = PDK_HOST / "icsprout55-pdk"
ICS55_SRAM = PDK_HOST / "ics55_ecos_sram" / "macros"
SLANG_SO = os.environ.get("YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")
LIMA_VM = os.environ.get("MOSAIC_LIMA_VM", "mosaic-rosetta")
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")

NAND2_UM2 = 1.44
PARASITIC_SOURCE = (
    "estimated_lef_rc (N551P6M_ecos.lef nominal layer RPERSQ/CPERSQDIST/EDGECAP; "
    "NOT calibrated foundry signoff RCX)"
)
MULTIVT_IMPLANT_DISCLOSURE = (
    "ICsprout55_9T{SVT,LVT,HVT} share identical SC9T_site (0.20x1.80 um) footprints, while "
    "N551P6M_ecos.lef declares NVT1/PVT1/NVT3/PVT3 as bare MASTERSLICE layers with zero "
    "spacing/enclosure DRC rules (1,450 OBS implant rects in LVT and HVT macro LEFs vs 0 in SVT). "
    "Reported Multi-VT area parity is iso-footprint pending foundry DRC/LVS signoff."
)

# Standard cell LEF / Liberty paths (host & container)
VTS = ("SVT", "LVT", "HVT")
STD_CORNERS = {
    "tt": "tt_v1p2_25c",
    "ss": "ss_v1p08_125c",
    "ff": "ff_v1p32_-40c",
    "ff_hot": "ff_v1p32_125c",
}
SRAM_CORNER_SUF = {
    "tt": "tt1p2v25cctyp",
    "ss": "ss1p08v125ccmax",
    "ff": "ff1p32vm40ccmin",
    "ff_hot": "ff1p32v125ccmin",
}

C_TECH_LEF = "/pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef"


def std_host_lef(vt: str) -> Path:
    return ICS55_PDK / f"IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/lef/ICsprout55_9T{vt}_basic.lef"


def std_container_lef(vt: str) -> str:
    return f"/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/lef/ICsprout55_9T{vt}_basic.lef"


def std_host_lib(vt: str, corner_key: str) -> Path:
    cstr = STD_CORNERS[corner_key]
    return ICS55_PDK / f"IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/liberty/ICsprout55_9T{vt}_{cstr}_basic_nldm.lib"


def std_container_lib(vt: str, corner_key: str) -> str:
    cstr = STD_CORNERS[corner_key]
    return f"/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_{vt}/liberty/ICsprout55_9T{vt}_{cstr}_basic_nldm.lib"


C_SC_LEF = std_container_lef("SVT")
C_SC_LIB_TT = std_container_lib("SVT", "tt")
C_SC_LIB_SS = std_container_lib("SVT", "ss")
C_SC_LIB_FF = std_container_lib("SVT", "ff")
HOST_SC_LIB_TT = std_host_lib("SVT", "tt")
HOST_SC_LIB_SS = std_host_lib("SVT", "ss")
HOST_SC_LIB_FF = std_host_lib("SVT", "ff")

MACRO_SPECS = {
    "ics55_ecos_sram_256x128_m4": {"w": 567.630, "h": 58.535, "depth": 256, "bits": 128},
    "ics55_ecos_sram_256x64_m4_ww": {"w": 298.830, "h": 58.535, "depth": 256, "bits": 64},
    "ics55_ecos_sram_128x64_m4_vt2": {"w": 298.830, "h": 42.535, "depth": 128, "bits": 64},
    "ics55_ecos_sram_128x32_m4_ww": {"w": 164.430, "h": 42.535, "depth": 128, "bits": 32},
    "ics55_ecos_sram_64x128_m4": {"w": 567.630, "h": 34.535, "depth": 64, "bits": 128},
    "ics55_ecos_sram_64x64_m4_ww": {"w": 298.830, "h": 34.535, "depth": 64, "bits": 64},
    "ics55_ecos_sram_32x128_m4_vt2": {"w": 567.630, "h": 30.535, "depth": 32, "bits": 128},
    "ics55_ecos_sram_256x32_m4_lp": {"w": 167.430, "h": 62.360, "depth": 256, "bits": 32},
    "ics55_ecos_sram_512x64_m4": {"w": 298.830, "h": 90.535, "depth": 512, "bits": 64},
}


def sram_host_paths(macro_name: str) -> dict[str, Path]:
    base = ICS55_SRAM / macro_name / macro_name
    return {
        "lef": base / "lef" / f"{macro_name}.lef",
        "lib_tt": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['tt']}.lib",
        "lib_ss": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['ss']}.lib",
        "lib_ff": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['ff']}.lib",
        "lib_ff_hot": base / "lib" / f"{macro_name}_{SRAM_CORNER_SUF['ff_hot']}.lib",
        "stub_v": base / "verilog" / f"{macro_name}_stub.v",
        "core_v": base / "verilog" / f"{macro_name}_core.v",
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

ICS55_DONT_USE_PATTERNS = [
    r"^SDFF", r"^SEDFF", r"^G", r"^LAT", r"^DEL", r"^BHD",
    r"^TBUF", r"^CMPR42", r"^BENC", r"^ANTENNA", r"^FILL",
    r"^TAP", r"^CKGT", r"^DFFN", r"^DFFK", r"^DFFX", r"^EDFF",
    r"^XNOR4", r"^XOR4",
]

OPENROAD_DONT_USE = (
    "BENC* G* SDFF* SEDFF* LAT* GLAT* TBUF* CMPR42* BHD* "
    "DFFN* DFFK* DFFX* EDFF* CKGT* XNOR4* XOR4*"
)

CTS_BUF_CELLS = (
    "CLKBUFX1_9TSVT CLKBUFX2_9TSVT CLKBUFX4_9TSVT "
    "CLKBUFX8_9TSVT CLKBUFX12_9TSVT CLKBUFX16_9TSVT"
)

FILL_CELLS = (
    "FILL32_9TSVT FILL16_9TSVT FILL8_9TSVT "
    "FILL4_9TSVT FILL2_9TSVT FILL1_9TSVT"
)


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


def ensure_sku_manifest(sku: str = "W4_STD_PROD") -> Path:
    sku_dir = BUILD_ROOT / f"sku_{sku}"
    rtl_dir = sku_dir / "rtl"
    if not (rtl_dir / "mosaic_cfg_pkg.svh").is_file():
        subprocess.run(
            [
                "python3",
                "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
                "--sku",
                sku,
                "--out",
                str(sku_dir),
            ],
            cwd=str(REPO_ROOT),
            check=True,
        )
    return rtl_dir


def ensure_yosys_filtered_lib(cache_dir: Path | None = None) -> Path:
    """Strip dont_use/special cells from ICsprout55 9T SVT Liberty for clean Yosys dfflibmap/abc."""
    cdir = cache_dir or (BUILD_ROOT / "cache")
    cdir.mkdir(parents=True, exist_ok=True)
    out_lib = cdir / "ics55_9tsvt_tt_yosys_filtered.lib"
    if out_lib.is_file() and out_lib.stat().st_size > 1_000_000:
        return out_lib

    pats = [re.compile(p) for p in ICS55_DONT_USE_PATTERNS]
    kept = 0
    dropped = 0
    lines_out: list[str] = []
    skip_depth = 0
    in_skip = False
    cell_re = re.compile(r'^\s*cell\s*\(\s*"?([A-Za-z0-9_]+)"?\s*\)\s*\{')

    with HOST_SC_LIB_TT.open("r", errors="replace") as fh:
        for line in fh:
            if in_skip:
                skip_depth += line.count("{") - line.count("}")
                if skip_depth <= 0:
                    in_skip = False
                continue
            m = cell_re.match(line)
            if m:
                cname = m.group(1)
                if any(p.match(cname) for p in pats):
                    in_skip = True
                    skip_depth = line.count("{") - line.count("}")
                    if skip_depth <= 0:
                        in_skip = False
                    dropped += 1
                    continue
                kept += 1
            lines_out.append(line)

    out_lib.write_text("".join(lines_out))
    print(f"[lib] Filtered {HOST_SC_LIB_TT.name}: {kept} cells kept, {dropped} dont_use cells stripped")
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
    """Parse cell area (um^2) and per-rail leakage (VDD, VNW, VPW in nW) from a Liberty file."""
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
        # Multi-input ICsprout gates can have more than 20 kB of cell-level
        # leakage states. A fixed prefix silently drops states and supply rails.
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


def load_leakage_area_db(
    sram_macros: list[str] | None = None,
    rebuild: bool = False,
    *,
    cache_dir: Path | None = None,
) -> dict[str, dict[str, dict[str, float]]]:
    """Load & cache per-cell area + multi-rail VDD/VNW/VPW leakage across TT/SS/FF/FF_HOT."""
    cache_dir = cache_dir if cache_dir is not None else BUILD_ROOT / "cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    cache_file = cache_dir / "leakage_area_db_full_header_v2.json"
    macros = list(sram_macros or list(MACRO_SPECS.keys()))

    if cache_file.is_file() and not rebuild:
        db = json.loads(cache_file.read_text())
        if all(m in db.get("ss", {}) for m in macros):
            return db

    db: dict[str, dict[str, dict[str, float]]] = {}
    for ckey in STD_CORNERS:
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
    """Count every instantiated leaf cell across hierarchical or flat Yosys Verilog."""
    txt = verilog_path.read_text(errors="replace")
    # Split modules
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


def evaluate_multi_rail_leakage_and_area(
    leaf_counts: Counter,
    db: dict[str, dict[str, dict[str, float]]],
) -> dict:
    """Compute active stdcell + SRAM silicon area (excluding FILL/TAP), FF/VT counts, and VDD+VNW+VPW leakage."""
    stdcell_cnt = 0
    filler_cnt = 0
    tap_cnt = 0
    ff_cnt = 0
    macro_counts: dict[str, int] = {}
    vt_counts = {"LVT": 0, "SVT": 0, "HVT": 0}
    unknown: Counter = Counter()

    for cell, cnt in leaf_counts.items():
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
            if cell.endswith("_9TLVT"):
                vt_counts["LVT"] += cnt
            elif cell.endswith("_9THVT"):
                vt_counts["HVT"] += cnt
            elif cell.endswith("_9TSVT"):
                vt_counts["SVT"] += cnt

    corners_out: dict[str, dict] = {}
    stdcell_area_um2 = 0.0
    filler_area_um2 = 0.0
    tap_area_um2 = 0.0
    sram_area_um2 = 0.0

    for ckey in ("tt", "ss", "ff", "ff_hot"):
        cdb = db[ckey]
        s_area = 0.0
        f_area = 0.0
        t_area = 0.0
        m_area = 0.0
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
                s_vdd += cnt * info["vdd_nw"]
                s_vnw += cnt * info["vnw_nw"]
                s_vpw += cnt * info["vpw_nw"]
        if ckey == "ss":
            stdcell_area_um2 = s_area
            filler_area_um2 = f_area
            tap_area_um2 = t_area
            sram_area_um2 = m_area
        s_tot = s_vdd + s_vnw + s_vpw
        m_tot = m_vdd + m_vnw + m_vpw
        tot_all = s_tot + m_tot
        corners_out[ckey] = {
            "stdcell_leak_vdd_uw": round(s_vdd / 1000.0, 3),
            "stdcell_leak_vnw_uw": round(s_vnw / 1000.0, 3),
            "stdcell_leak_vpw_uw": round(s_vpw / 1000.0, 3),
            "stdcell_leak_total_uw": round(s_tot / 1000.0, 3),
            "sram_leak_vdd_uw": round(m_vdd / 1000.0, 3),
            "total_leak_vdd_uw": round((s_vdd + m_vdd) / 1000.0, 3),
            "total_leak_all_rails_uw": round(tot_all / 1000.0, 3),
            "vnw_share_of_stdcell_pct": round(100.0 * s_vnw / s_tot, 1) if s_tot > 1e-9 else 0.0,
        }

    vt_tot = max(1, sum(vt_counts.values()))
    return {
        "stdcells": stdcell_cnt,
        "filler_cells": filler_cnt,
        "tap_cells": tap_cnt,
        "ffs": ff_cnt,
        "stdcell_area_um2": round(stdcell_area_um2, 2),
        "filler_area_um2": round(filler_area_um2, 2),
        "tap_area_um2": round(tap_area_um2, 2),
        "stdcell_kge": round(stdcell_area_um2 / (NAND2_UM2 * 1000.0), 3),
        "stdcell_mm2": round(stdcell_area_um2 / 1e6, 5),
        "sram_macros": macro_counts,
        "sram_macro_count": sum(macro_counts.values()),
        "sram_bare_area_um2": round(sram_area_um2, 2),
        "sram_bare_mm2": round(sram_area_um2 / 1e6, 5),
        "total_silicon_um2": round(stdcell_area_um2 + sram_area_um2, 2),
        "total_silicon_mm2": round((stdcell_area_um2 + sram_area_um2) / 1e6, 5),
        "vt_counts": vt_counts,
        "vt_pct": {k: round(100.0 * v / vt_tot, 1) for k, v in vt_counts.items()},
        "unknown_cells": dict(unknown),
        "leakage_by_corner": corners_out,
    }


def build_standard_sdc(
    *,
    design_name: str,
    clk_port: str,
    period_ns: float,
    io_frac: float = 0.125,
    driver_cell: str = "BUFX4_9TSVT",
) -> str:
    """Create SDC with synchronous reset explicitly timed (NO set_false_path on rst!)."""
    io_delay = round(period_ns * io_frac, 3)
    return f"""# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T) SDC for `{design_name}`
# Synchronous reset is explicitly constrained (NO set_false_path!).

create_clock -name core_clk -period {period_ns:.3f} [get_ports {clk_port}]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.050 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]

set non_clk_in [all_inputs -no_clocks]
if {{[llength $non_clk_in] > 0}} {{
  set_input_delay  {io_delay:.3f} -clock [get_clocks core_clk] $non_clk_in
  set_driving_cell -lib_cell {driver_cell} -pin Y $non_clk_in
}}
set_output_delay {io_delay:.3f} -clock [get_clocks core_clk] [all_outputs]
set_load 0.020 [all_outputs]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
"""


def parse_timing_paths(rpt_path: Path, limit: int = 5, section: str = "all") -> list[dict]:
    """Parse OpenSTA `report_checks` file into structured critical-path entries."""
    if not rpt_path.is_file():
        return []
    txt = rpt_path.read_text(errors="replace")
    parts = txt.split("=== REG2REG")
    if section == "reg2reg":
        if len(parts) < 2:
            return []
        sec_txt = parts[1]
    else:
        sec_txt = parts[0]
    blocks = re.split(r"(?m)^Startpoint:\s+", sec_txt)
    paths: list[dict] = []
    for blk in blocks[1:]:
        lines = blk.splitlines()
        sp = lines[0].strip() if lines else ""
        ep_m = re.search(r"^Endpoint:\s+(.+)$", blk, re.M)
        pg_m = re.search(r"^Path Group:\s+(.+)$", blk, re.M)
        pt_m = re.search(r"^Path Type:\s+(.+)$", blk, re.M)
        arr_m = re.search(r"^\s*([0-9.-]+)\s+data arrival time\b", blk, re.M)
        req_m = re.search(r"^\s*([0-9.-]+)\s+data required time\b", blk, re.M)
        slk_m = re.search(r"^\s*([0-9.-]+)\s+slack\s+\(", blk, re.M)
        # Extract gate stages inside data path
        stages = []
        in_data = False
        for ln in lines:
            if "clock network delay" in ln or "input external delay" in ln or re.search(r"\([A-Za-z0-9_]+\)\s*$", ln):
                if "clock network delay" in ln:
                    in_data = True
                    continue
            if "data arrival time" in ln:
                break
            m_cell = re.search(r"([0-9.-]+)\s+\^?\s*\S+\s+\((ics55_ecos_sram_\w+|[A-Za-z0-9_]+_9T[A-Z]+)\)", ln)
            if m_cell:
                stages.append({"inc_ns": float(m_cell.group(1)), "cell": m_cell.group(2)})
        sram_cells = sorted({s["cell"] for s in stages if s["cell"].startswith("ics55_ecos_sram_")})
        paths.append({
            "startpoint": sp,
            "endpoint": ep_m.group(1).strip() if ep_m else "",
            "path_group": pg_m.group(1).strip() if pg_m else "",
            "path_type": pt_m.group(1).strip() if pt_m else "",
            "arrival_ns": float(arr_m.group(1)) if arr_m else None,
            "required_ns": float(req_m.group(1)) if req_m else None,
            "slack_ns": float(slk_m.group(1)) if slk_m else None,
            "cell_stage_count": len(stages),
            "sram_macros_in_path": sram_cells,
            "sample_cells": [s["cell"] for s in stages[:8]],
        })
        if len(paths) >= limit:
            break
    return paths


def parse_opensta_power(pwr_path: Path) -> dict | None:
    if not pwr_path.is_file():
        return None
    txt = pwr_path.read_text(errors="replace")
    m = re.search(
        r"^Total\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)",
        txt,
        re.M,
    )
    if not m:
        return None
    return {
        "internal_mw": round(float(m.group(1)) * 1000.0, 4),
        "switching_mw": round(float(m.group(2)) * 1000.0, 4),
        "leakage_vdd_mw": round(float(m.group(3)) * 1000.0, 5),
        "total_mw": round(float(m.group(4)) * 1000.0, 4),
    }


def enrich_pnr_power_with_all_rails(pnr_metrics: dict, post_route_physical: dict) -> None:
    """Attach honest 3-rail (VDD + VNW + VPW) leakage & total power directly onto `pnr_metrics.<corner>.power`."""
    leak_by_corner = post_route_physical.get("leakage_by_corner", {})
    for ck in ("tt", "ss", "ff"):
        cdict = pnr_metrics.get(ck)
        if not isinstance(cdict, dict):
            continue
        pwr = cdict.get("power")
        lk = leak_by_corner.get(ck)
        if not isinstance(pwr, dict) or not isinstance(lk, dict):
            continue
        vnw_mw = round(float(lk.get("stdcell_leak_vnw_uw", 0.0)) / 1000.0, 5)
        vpw_mw = round(float(lk.get("stdcell_leak_vpw_uw", 0.0)) / 1000.0, 5)
        all_leak_mw = round(float(lk.get("total_leak_all_rails_uw", 0.0)) / 1000.0, 5)
        vdd_tot_mw = pwr.get("total_mw")
        all_tot_mw = round(float(pwr["internal_mw"]) + float(pwr["switching_mw"]) + all_leak_mw, 4)
        pwr["leakage_vnw_mw"] = vnw_mw
        pwr["leakage_vpw_mw"] = vpw_mw
        pwr["leakage_all_rails_mw"] = all_leak_mw
        pwr["total_vdd_only_mw"] = vdd_tot_mw
        pwr["total_all_rails_mw"] = all_tot_mw


def run_opensta_svt_and_multivt(
    *,
    work_dir: Path,
    svt_verilog: Path,
    top_module: str,
    sdc_text: str,
    macros: list[str],
    period_ns: float,
    db: dict[str, dict[str, dict[str, float]]],
    enable_multivt: bool = True,
    reuse_svt_sta: bool = False,
    lvt_frac: float = 0.12,
    hvt_frac: float = 0.35,
    hvt_abs_ns: float = 0.35,
    timeout_s: int = 900,
) -> dict:
    """
    1. Run 3-corner (TT/SS/FF) + FF_HOT OpenSTA on the Yosys-synthesized 9TSVT netlist,
       plus dump SS per-instance slacks.
    2. Perform Slack-Driven Multi-VT (`_9TLVT` / `_9TSVT` / `_9THVT`) swap preserving
       SRAMs, clock/tie cells, then re-verify in real OpenSTA across TT/SS/FF!
    3. Compute exact VDD+VNW+VPW PDK multi-rail leakage for both SVT and Multi-VT.
    """
    work_dir.mkdir(parents=True, exist_ok=True)
    sdc_path = work_dir / f"{top_module}.sdc"
    sdc_path.write_text(sdc_text)

    shutil.copy2(svt_verilog, work_dir / "design_svt.v")
    macro_lefs = "\n".join(f"read_lef {sram_container_paths(m)['lef']}" for m in macros)
    all_std_lefs = "\n".join(f"read_lef {std_container_lef(vt)}" for vt in VTS)

    def _corner_libs(ckey: str, multi_vt: bool) -> str:
        vts = VTS if multi_vt else ("SVT",)
        lines = [f"read_liberty {std_container_lib(vt, ckey)}" for vt in vts]
        for m in macros:
            lines.append(f"read_liberty {sram_container_paths(m)[f'lib_{ckey}']}")
        return "\n".join(lines)

    def _sta_script(vfile: str, ckey: str, multi_vt: bool, dump_slacks: bool = False) -> str:
        tag = f"{'mvt' if multi_vt else 'svt'}_{ckey}"
        slack_dump = ""
        if dump_slacks:
            slack_dump = """
set t_sd0 [clock milliseconds]
array set _svt_ref {}
foreach _inst [get_cells -hierarchical *] {
  set _rn [get_property $_inst ref_name]
  if {[string match "*_9TSVT" $_rn]} {
    set _fn [string map {"\\\\" ""} [get_property $_inst full_name]]
    set _svt_ref($_fn) $_rn
  }
}
array set _svt_min {}
foreach _p [get_pins -hierarchical *] {
  set _pn [get_property $_p name]
  if {$_pn eq "CK" || $_pn eq "CKN" || $_pn eq "CLK"} { continue }
  set _pfn [string map {"\\\\" ""} [get_property $_p full_name]]
  set _sl [string last "/" $_pfn]
  if {$_sl <= 0} { continue }
  set _in [string range $_pfn 0 [expr {$_sl - 1}]]
  if {![info exists _svt_ref($_in)]} { continue }
  set _s [get_property $_p slack_max]
  if {[string is double -strict $_s]} {
    if {![info exists _svt_min($_in)] || $_s < $_svt_min($_in)} {
      set _svt_min($_in) $_s
    }
  }
}
set fp_s [open /tmp/out/svt_ss_inst_slacks.txt w]
foreach _in [array names _svt_min] {
  puts $fp_s "$_in\t$_svt_ref($_in)\t$_svt_min($_in)"
}
close $fp_s
puts [format "SLACK_DUMP_DONE insts=%d elapsed_ms=%d" [array size _svt_min] [expr {[clock milliseconds] - $t_sd0}]]
"""
        return f"""set_thread_count 4
read_lef {C_TECH_LEF}
{all_std_lefs}
{macro_lefs}
{_corner_libs(ckey, multi_vt)}
read_verilog /work/{vfile}
link_design {top_module}
read_sdc /work/{top_module}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
set fp [open /tmp/out/sta_setup_{tag}.rpt w]
with_output_to_variable r1 {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r1
puts $fp "\\n=== REG2REG MAX ==="
with_output_to_variable r2 {{report_checks -from [all_registers] -to [all_registers] -path_delay max -fields {{slew cap input_pins fanout}} -digits 3}}
puts $fp $r2
close $fp
set fp [open /tmp/out/sta_hold_{tag}.rpt w]
with_output_to_variable r3 {{report_checks -path_delay min -group_path_count 3 -digits 3}}
puts $fp $r3
close $fp
set fp [open /tmp/out/sta_power_{tag}.rpt w]
with_output_to_variable rp {{report_power}}
puts $fp $rp
close $fp
{slack_dump}
set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "OPENSTA_{tag.upper()} setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" $swns $stns $hwns $htns]
"""

    # Step 1: Run SVT across TT/SS/FF + dump SS instance slacks (when Multi-VT is enabled)
    for ck in ("tt", "ss", "ff"):
        (work_dir / f"sta_svt_{ck}.tcl").write_text(
            _sta_script("design_svt.v", ck, multi_vt=False, dump_slacks=(enable_multivt and ck == "ss"))
        )

    cmd_svt = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
        ORFS_IMAGE,
        "bash", "-c",
        """set -euo pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_svt_tt.tcl > /tmp/out/opensta_svt.log 2>&1
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_svt_ss.tcl >> /tmp/out/opensta_svt.log 2>&1
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_svt_ff.tcl >> /tmp/out/opensta_svt.log 2>&1
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
""",
    ]
    marker = b"===TAR_BEGIN===\n"
    sta_out = work_dir / "sta_out"
    sta_out.mkdir(parents=True, exist_ok=True)
    need_slacks = enable_multivt and not (sta_out / "svt_ss_inst_slacks.txt").is_file()
    if not (reuse_svt_sta and (sta_out / "opensta_svt.log").is_file() and not need_slacks):
        print(f"[opensta] Running 3-corner OpenSTA on SVT netlist for {top_module}...")
        t0 = time.time()
        p_svt = subprocess.run(cmd_svt, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
        idx = p_svt.stdout.find(marker)
        if p_svt.returncode != 0 or idx < 0:
            raise RuntimeError(
                f"OpenSTA SVT failed ({top_module}, rc={p_svt.returncode}):\n"
                + (p_svt.stdout + p_svt.stderr).decode("utf-8", "replace")[-1500:]
            )
        with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
            tf.write(p_svt.stdout[idx + len(marker):])
            tmp_tar = tf.name
        try:
            with tarfile.open(tmp_tar, "r:") as tar:
                tar.extractall(sta_out)
        finally:
            os.unlink(tmp_tar)
        print(f"[opensta] SVT 3-corner OpenSTA DONE in {time.time() - t0:.1f}s")
    else:
        print(f"[opensta] Reusing cached SVT 3-corner OpenSTA for {top_module}")

    svt_log = (sta_out / "opensta_svt.log").read_text(errors="replace")
    svt_summary = _parse_opensta_summaries(svt_log, sta_out, "svt", period_ns)
    svt_counts = count_verilog_leaf_cells(svt_verilog, top_module)
    svt_phys = evaluate_multi_rail_leakage_and_area(svt_counts, db)
    for ck in ("tt", "ss", "ff"):
        if svt_summary.get(ck, {}).get("opensta_power"):
            lk = svt_phys["leakage_by_corner"][ck]
            pwr = svt_summary[ck]["opensta_power"]
            all_lk_mw = round(lk["total_leak_all_rails_uw"] / 1000.0, 5)
            pwr["leakage_vnw_mw"] = round(lk["stdcell_leak_vnw_uw"] / 1000.0, 5)
            pwr["leakage_vpw_mw"] = round(lk["stdcell_leak_vpw_uw"] / 1000.0, 5)
            pwr["leakage_all_rails_mw"] = all_lk_mw
            pwr["total_vdd_only_mw"] = pwr["total_mw"]
            pwr["total_all_rails_mw"] = round(pwr["internal_mw"] + pwr["switching_mw"] + all_lk_mw, 4)

    if not enable_multivt:
        return {
            "period_ns": period_ns,
            "target_freq_mhz": round(1000.0 / period_ns, 2),
            "svt": {"opensta": svt_summary, "physical": svt_phys},
            "multivt": None,
            "parasitic_source": PARASITIC_SOURCE,
        }

    # Step 2: Build Multi-VT Verilog from exact OpenSTA SS per-instance slacks (quantile thresholds)
    ss_avail = set(db["ss"].keys())
    inst_vt: dict[str, str] = {}
    slacks_file = sta_out / "svt_ss_inst_slacks.txt"
    eligible_rows: list[tuple[str, str, float]] = []
    if slacks_file.is_file():
        for ln in slacks_file.read_text(errors="replace").splitlines():
            parts = ln.split("\t")
            if len(parts) != 3:
                continue
            full_inst, ref, s_str = parts
            base = ref.rsplit("_9T", 1)[0]
            if base.startswith(("TIE", "TAP", "FILL", "CLK", "ANTENNA")):
                continue
            eligible_rows.append((full_inst, base, float(s_str)))

    if eligible_rows:
        sorted_slacks = sorted(r[2] for r in eligible_rows)
        n_el = len(sorted_slacks)
        lvt_cutoff = min(0.050, sorted_slacks[min(n_el - 1, max(0, int(n_el * lvt_frac)))])
        hvt_cutoff = max(hvt_abs_ns, sorted_slacks[min(n_el - 1, max(0, int(n_el * (1.0 - hvt_frac))))])
        for full_inst, base, slk in eligible_rows:
            if slk <= lvt_cutoff and f"{base}_9TLVT" in ss_avail:
                inst_vt[full_inst] = "LVT"
            elif slk >= hvt_cutoff and f"{base}_9THVT" in ss_avail:
                inst_vt[full_inst] = "HVT"
    else:
        lvt_cutoff = 0.0
        hvt_cutoff = hvt_abs_ns

    mvt_verilog = work_dir / "design_mvt.v"
    _rewrite_verilog_vt(svt_verilog, mvt_verilog, inst_vt, ss_avail)

    # Step 3: Run 3-corner OpenSTA on Multi-VT netlist
    for ck in ("tt", "ss", "ff"):
        (work_dir / f"sta_mvt_{ck}.tcl").write_text(_sta_script("design_mvt.v", ck, multi_vt=True))

    cmd_mvt = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
        ORFS_IMAGE,
        "bash", "-c",
        """set -euo pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_mvt_tt.tcl > /tmp/out/opensta_mvt.log 2>&1
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_mvt_ss.tcl >> /tmp/out/opensta_mvt.log 2>&1
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_mvt_ff.tcl >> /tmp/out/opensta_mvt.log 2>&1
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
""",
    ]
    print(f"[opensta] Running 3-corner OpenSTA on Multi-VT netlist for {top_module}...")
    t1 = time.time()
    p_mvt = subprocess.run(cmd_mvt, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    idx2 = p_mvt.stdout.find(marker)
    if p_mvt.returncode != 0 or idx2 < 0:
        raise RuntimeError(
            f"OpenSTA MVT failed ({top_module}, rc={p_mvt.returncode}):\n"
            + (p_mvt.stdout + p_mvt.stderr).decode("utf-8", "replace")[-1500:]
        )
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(p_mvt.stdout[idx2 + len(marker):])
        tmp_tar2 = tf.name
    try:
        with tarfile.open(tmp_tar2, "r:") as tar:
            tar.extractall(sta_out)
    finally:
        os.unlink(tmp_tar2)
    print(f"[opensta] Multi-VT 3-corner OpenSTA DONE in {time.time() - t1:.1f}s")

    mvt_log = (sta_out / "opensta_mvt.log").read_text(errors="replace")
    mvt_summary = _parse_opensta_summaries(mvt_log, sta_out, "mvt", period_ns)

    mvt_counts = count_verilog_leaf_cells(mvt_verilog, top_module)
    mvt_phys = evaluate_multi_rail_leakage_and_area(mvt_counts, db)
    for ck in ("tt", "ss", "ff"):
        if mvt_summary.get(ck, {}).get("opensta_power"):
            lk = mvt_phys["leakage_by_corner"][ck]
            pwr = mvt_summary[ck]["opensta_power"]
            all_lk_mw = round(lk["total_leak_all_rails_uw"] / 1000.0, 5)
            pwr["leakage_vnw_mw"] = round(lk["stdcell_leak_vnw_uw"] / 1000.0, 5)
            pwr["leakage_vpw_mw"] = round(lk["stdcell_leak_vpw_uw"] / 1000.0, 5)
            pwr["leakage_all_rails_mw"] = all_lk_mw
            pwr["total_vdd_only_mw"] = pwr["total_mw"]
            pwr["total_all_rails_mw"] = round(pwr["internal_mw"] + pwr["switching_mw"] + all_lk_mw, 4)

    return {
        "period_ns": period_ns,
        "target_freq_mhz": round(1000.0 / period_ns, 2),
        "svt": {"opensta": svt_summary, "physical": svt_phys},
        "multivt": {
            "opensta": mvt_summary,
            "physical": mvt_phys,
            "thresholds_ss_ns": {"lvt_le": round(lvt_cutoff, 3), "hvt_ge": round(hvt_cutoff, 3)},
            "implant_disclosure": MULTIVT_IMPLANT_DISCLOSURE,
        },
        "parasitic_source": PARASITIC_SOURCE,
    }


def _rewrite_verilog_vt(src: Path, dst: Path, inst_vt: dict[str, str], avail: set[str]) -> None:
    """Swap `_9TSVT` instances in Verilog using OpenSTA hierarchical/leaf instance names."""
    mod_re = re.compile(r"^\s*module\s+(\\?\S+)\s*\(")
    inst_re = re.compile(r"^(\s*)([A-Za-z0-9_]+_9TSVT)(\s+)(\\?\S+)(\s*\(.*\n)")
    # Pre-index by leaf name -> preferred VT (if unique, match cleanly; if collided in hier, also keep hierarchical lookup)
    cur_hier = ""
    out_lines: list[str] = []
    with src.open("r", errors="replace") as fh:
        for line in fh:
            mm = mod_re.match(line)
            if mm:
                mname = mm.group(1).lstrip("\\")
                cur_hier = mname.split("$", 1)[1] if "$" in mname else ""
                if "." in cur_hier:
                    # strip leading top module name so it matches OpenSTA get_name path (`i_uop_cache/...`)
                    cur_hier = "/".join(cur_hier.split(".")[1:])
            im = inst_re.match(line)
            if im:
                indent, ctype, sp, raw_inst, tail = im.groups()
                clean_i = raw_inst.lstrip("\\")
                hier_i = f"{cur_hier}/{clean_i}" if cur_hier else clean_i
                vt = inst_vt.get(hier_i)
                if vt and vt != "SVT":
                    cand = ctype[:-3] + vt  # replace _9TSVT -> _9TLVT / _9THVT
                    if cand in avail:
                        line = f"{indent}{cand}{sp}{raw_inst}{tail}"
            out_lines.append(line)
    dst.write_text("".join(out_lines))


def _parse_opensta_summaries(log_txt: str, sta_out: Path, mode_tag: str, period_ns: float) -> dict:
    out: dict[str, dict] = {}
    for ck in ("tt", "ss", "ff"):
        key = f"OPENSTA_{mode_tag.upper()}_{ck.upper()} "
        parsed: dict[str, float] = {}
        for ln in log_txt.splitlines():
            if ln.startswith(key):
                for tok in ln[len(key):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        parsed[k.strip()] = float(v.strip())
        swns = parsed.get("setup_wns")
        fmax = round(1000.0 / (period_ns - swns), 2) if swns is not None and (period_ns - swns) > 0 else None
        rpt_setup = sta_out / f"sta_setup_{mode_tag}_{ck}.rpt"
        rpt_pwr = sta_out / f"sta_power_{mode_tag}_{ck}.rpt"
        # Also extract Reg2Reg slack from rpt_setup
        r2r_wns = None
        if rpt_setup.is_file():
            rtxt = rpt_setup.read_text(errors="replace")
            idx = rtxt.find("=== REG2REG MAX")
            if idx >= 0:
                rm = re.search(r"(-?\d+\.\d+)\s+slack\s+\(", rtxt[idx:])
                if rm:
                    r2r_wns = float(rm.group(1))
        out[ck] = {
            "setup_wns_ns": swns,
            "setup_tns_ns": parsed.get("setup_tns"),
            "hold_wns_ns": parsed.get("hold_wns"),
            "hold_tns_ns": parsed.get("hold_tns"),
            "reg2reg_setup_wns_ns": r2r_wns,
            "fmax_mhz": fmax,
            "opensta_power": parse_opensta_power(rpt_pwr),
            "top_setup_paths": parse_timing_paths(rpt_setup, limit=5) if ck == "ss" else [],
        }
    return out


def parse_netlist_macros(verilog_path: Path) -> dict[str, str]:
    """Evidence 1: Parse every `ics55_ecos_sram_*` instance in synthesized netlist."""
    txt = verilog_path.read_text(errors="replace")
    insts: dict[str, str] = {}
    pat = re.compile(r"^\s*(ics55_ecos_sram_\w+)\s+(\\?\S+)\s*\(", re.MULTILINE)
    for m in pat.finditer(txt):
        insts[m.group(2).lstrip("\\")] = m.group(1)
    return insts


def parse_yosys_log_signoff(yosys_log: Path, forbidden_memory_map_arrays: list[str]) -> dict:
    """Evidence 2: Check Yosys log macro counts & verify target arrays did NOT hit memory_map."""
    txt = yosys_log.read_text(errors="replace")
    mapped_arrays = re.findall(r"Mapping memory\s+\\?(\S+)\s+in module", txt)
    forbidden_hits = [
        arr for arr in mapped_arrays if any(pat in arr for pat in forbidden_memory_map_arrays)
    ]
    stat_idx = txt.rfind("Printing statistics.")
    stat_tail = txt[stat_idx:] if stat_idx >= 0 else txt
    macro_counts: dict[str, int] = {}
    for m in re.finditer(r"^\s*(\d+)\s+(?:[0-9.eE+-]+\s+|-+\s+)(ics55_ecos_sram_\w+)\b", stat_tail, re.M):
        macro_counts[m.group(2)] = int(m.group(1))
    for m in re.finditer(r"^\s*(ics55_ecos_sram_\w+)\s+(\d+)\b", stat_tail, re.M):
        macro_counts[m.group(1)] = int(m.group(2))

    area_m = re.search(r"Chip area for module [^:]+:\s*([0-9.]+)", stat_tail)
    bad_cells = []
    for pat, label in [
        (r"(?:\$(?:a?dlatch|dlatchsr)|\bLAT[A-Z0-9_]*9TSVT\b)", "$dlatch/latch"),
        (r"\$(?:mod|div|modfloor|divfloor)\b", "$mod/$div"),
        (r"\$(?:dff|sdff|adff|dffe|sdffe)\b", "unmapped $dff"),
    ]:
        if re.search(pat, stat_tail, re.M):
            bad_cells.append(label)

    return {
        "mapped_arrays": mapped_arrays,
        "forbidden_memory_map_hits": forbidden_hits,
        "yosys_stat_macro_counts": macro_counts,
        "synth_chip_area_um2": float(area_m.group(1)) if area_m else None,
        "forbidden_postmap_cells": bad_cells,
    }


def parse_openroad_macro_signoff(macro_rpt: Path) -> tuple[dict[str, dict], dict[str, int]]:
    """Evidence 3: Parse OpenROAD live DB `MACRO_INST` + `PDN_SPECIALNETS` report."""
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


def parse_drc_count(drc_path: Path) -> int:
    if not drc_path.is_file():
        return -1
    return len(re.findall(r"^\s*violation type:", drc_path.read_text(errors="replace"), re.M))


def verify_3way_pnr_signoff(
    *,
    expected_counts: dict[str, int],
    forbidden_memory_map_arrays: list[str],
    netlist_v: Path,
    yosys_log: Path,
    macro_rpt: Path,
    def_path: Path | None,
    drc_count: int | None,
    setup_wns_ns: float | None,
    hold_wns_ns: float | None,
    openroad_rc: int,
    enforce_timing: bool = True,
) -> dict:
    """Strict fail-closed 3-way macro signoff + DRC/Setup/Hold/Overlap check."""
    errors: list[str] = []
    if openroad_rc != 0:
        errors.append(f"OpenROAD exited non-zero (rc={openroad_rc})")

    net_insts = parse_netlist_macros(netlist_v) if netlist_v.is_file() else {}
    net_counts = dict(Counter(net_insts.values()))

    yinfo = parse_yosys_log_signoff(yosys_log, forbidden_memory_map_arrays) if yosys_log.is_file() else {
        "forbidden_memory_map_hits": ["missing_yosys_log"],
        "yosys_stat_macro_counts": {},
        "forbidden_postmap_cells": [],
    }
    if yinfo["forbidden_memory_map_hits"]:
        errors.append(f"Forbidden memory_map fallback: {yinfo['forbidden_memory_map_hits'][:8]}")
    if yinfo["forbidden_postmap_cells"]:
        errors.append(f"Forbidden post-map cells present: {yinfo['forbidden_postmap_cells']}")

    ord_insts, pdn_sw = parse_openroad_macro_signoff(macro_rpt)
    ord_counts = dict(Counter(v["master"] for v in ord_insts.values()))

    def_counts: dict[str, int] = {}
    if def_path is not None:
        if def_path.is_file():
            if def_path.suffix == ".xz":
                def_txt = lzma.decompress(def_path.read_bytes()).decode("utf-8", "replace")
            elif def_path.suffix == ".gz":
                def_txt = gzip.decompress(def_path.read_bytes()).decode("utf-8", "replace")
            else:
                def_txt = def_path.read_text(errors="replace")
            for m in re.finditer(r"^\s*-\s+\S+\s+(ics55_ecos_sram_\w+)\b", def_txt, re.M):
                def_counts[m.group(1)] = def_counts.get(m.group(1), 0) + 1
        else:
            errors.append(f"Missing routed DEF: {def_path}")

    for macro, exp_n in expected_counts.items():
        checks = [
            ("netlist", net_counts.get(macro, 0)),
            ("yosys_stat", yinfo["yosys_stat_macro_counts"].get(macro, 0)),
            ("openroad_db", ord_counts.get(macro, 0)),
        ]
        if def_path is not None:
            checks.append(("routed_def", def_counts.get(macro, 0)))
        for src_name, cnt in checks:
            if cnt != exp_n:
                errors.append(f"{src_name} macro count mismatch ({macro}): got {cnt}, expected {exp_n}")

    expected_total = sum(expected_counts.values())
    if expected_total > 0:
        net_set = set(net_insts.items())
        ord_set = {(k, v["master"]) for k, v in ord_insts.items()}
        if net_set != ord_set:
            errors.append(
                f"Instance set mismatch netlist vs OpenROAD DB: missing={sorted(net_set - ord_set)[:4]}, "
                f"extra={sorted(ord_set - net_set)[:4]}"
            )

    bad_dims = bad_place = bad_pdn = 0
    for info in ord_insts.values():
        spec = MACRO_SPECS.get(info["master"])
        if spec and (abs(info["w_um"] - spec["w"]) > 0.05 or abs(info["h_um"] - spec["h"]) > 0.05):
            bad_dims += 1
        if info["status"] not in ("PLACED", "FIRM", "LOCKED"):
            bad_place += 1
        if not (info["vdd_connected"] and info["vss_connected"]):
            bad_pdn += 1
    if bad_dims:
        errors.append(f"{bad_dims} macro(s) failed LEF dimension check")
    if bad_place:
        errors.append(f"{bad_place} macro(s) not PLACED/FIRM")
    if bad_pdn:
        errors.append(f"{bad_pdn} macro(s) missing VDD/VSS PDN connectivity")
    if expected_total > 0 and (pdn_sw["vdd_swires"] < 1 or pdn_sw["vss_swires"] < 1):
        errors.append(f"PDN specialnet stripes missing: {pdn_sw}")

    plist = list(ord_insts.values())
    overlaps = 0
    for i in range(len(plist)):
        a = plist[i]
        for j in range(i + 1, len(plist)):
            b = plist[j]
            if (
                a["x_um"] < b["x_um"] + b["w_um"] - 1e-3
                and b["x_um"] < a["x_um"] + a["w_um"] - 1e-3
                and a["y_um"] < b["y_um"] + b["h_um"] - 1e-3
                and b["y_um"] < a["y_um"] + a["h_um"] - 1e-3
            ):
                overlaps += 1
    if overlaps:
        errors.append(f"{overlaps} overlapping macro pair(s)")

    if drc_count is None or drc_count != 0:
        errors.append(f"TritonRoute DRC != 0 (got {drc_count})")
    if enforce_timing:
        if setup_wns_ns is None or setup_wns_ns < 0.0:
            errors.append(f"Setup WNS negative or missing ({setup_wns_ns})")
        if hold_wns_ns is None or hold_wns_ns < 0.0:
            errors.append(f"Hold WNS negative or missing ({hold_wns_ns})")

    return {
        "verdict": "PASS" if not errors else "FAIL",
        "errors": errors,
        "expected_counts": expected_counts,
        "evidence_1_netlist_counts": net_counts,
        "evidence_2_yosys_log_counts": yinfo["yosys_stat_macro_counts"],
        "evidence_2_forbidden_memory_map_hits": yinfo["forbidden_memory_map_hits"],
        "evidence_3_openroad_db_counts": ord_counts,
        "evidence_3_def_counts": def_counts,
        "pdn_specialnets": pdn_sw,
        "all_macros_placed": bad_place == 0 and len(ord_insts) == expected_total,
        "all_macros_lef_dims_verified": bad_dims == 0 and len(ord_insts) == expected_total,
        "all_macros_pdn_connected": bad_pdn == 0 and len(ord_insts) == expected_total,
        "all_macros_zero_overlap": overlaps == 0 and len(ord_insts) == expected_total,
        "overlap_pairs": overlaps,
        "drc_violations": drc_count,
        "setup_wns_ns": setup_wns_ns,
        "hold_wns_ns": hold_wns_ns,
    }


def build_corner_sta_tcl(
    *,
    design_name: str,
    corner_key: str,
    macros: list[str],
    period_ns: float,
    vcd_path_container: str | None = None,
    vcd_scope: str | None = None,
    multi_vt: bool = False,
) -> str:
    tag = corner_key.lower()
    upper = corner_key.upper()
    vts = VTS if multi_vt else ("SVT",)
    sc_libs = "\n".join(f"read_liberty {std_container_lib(vt, corner_key)}" for vt in vts)
    macro_libs = "\n".join(f"read_liberty {sram_container_paths(m)[f'lib_{corner_key}']}" for m in macros)
    vcd_cmd = ""
    if vcd_path_container and vcd_scope:
        vcd_cmd = f"""
puts "=== VCD_ACTIVITY ({upper}) ==="
read_vcd -scope "{vcd_scope}" {vcd_path_container}
report_activity_annotation
"""
    extra_pwr_skew = f"""
set fp [open /tmp/out/clock_skew_{tag}.rpt w]
with_output_to_variable r_skew {{report_clock_latency}}
puts $fp $r_skew
close $fp

set fp [open /tmp/out/power_{tag}.rpt w]
with_output_to_variable r_pwr {{report_power}}
puts $fp $r_pwr
close $fp
"""
    return f"""puts "=== STAGE: {upper}_STA ==="
set_thread_count 4
{sc_libs}
{macro_libs}
read_db /tmp/out/{design_name}.odb
read_sdc /work/{design_name}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
if {{[file exists /tmp/out/{design_name}.spef]}} {{
  puts "=== PARASITICS: ROUTED_SPEF ({upper}) ==="
  read_spef /tmp/out/{design_name}.spef
  report_parasitic_annotation
}} elseif {{[file exists /work/{design_name}.spef.gz]}} {{
  puts "=== PARASITICS: CACHED_ROUTED_SPEF ({upper}) ==="
  read_spef /work/{design_name}.spef.gz
  report_parasitic_annotation
}} elseif {{[catch {{estimate_parasitics -global_routing}}]}} {{
  puts "=== PARASITICS: FALLBACK_PLACEMENT ({upper}) ==="
  estimate_parasitics -placement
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
{vcd_cmd}{extra_pwr_skew}
set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "ICS55_{upper}_SUMMARY {tag}_setup_wns=%.3f|{tag}_setup_tns=%.3f|{tag}_hold_wns=%.3f|{tag}_hold_tns=%.3f" $swns $stns $hwns $htns]
"""


def run_openroad_pnr_container(
    *,
    design_name: str,
    work_dir: Path,
    out_dir: Path,
    pnr_tcl: str,
    macros: list[str],
    period_ns: float,
    extra_mounts: list[str] | None = None,
    timeout_s: int = 2400,
    multi_vt: bool = False,
) -> tuple[int, str]:
    """Run ONE sequential OpenROAD PnR + 3-corner TT/SS/FF STA container and extract compact outputs."""
    (work_dir / "pnr.tcl").write_text(pnr_tcl)
    for ck in ("tt", "ss", "ff"):
        (work_dir / f"sta_{ck}.tcl").write_text(
            build_corner_sta_tcl(design_name=design_name, corner_key=ck, macros=macros, period_ns=period_ns, multi_vt=multi_vt)
        )

    container_cmd = f"""set -o pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl > /tmp/out/openroad.log 2>&1
RC=$?
if [ -f /tmp/out/{design_name}_ss.spef ]; then
  mv -f /tmp/out/{design_name}_ss.spef /tmp/out/{design_name}.spef
  rm -f /tmp/out/{design_name}_ff.spef
elif [ -f /tmp/out/{design_name}_ff.spef ]; then
  mv -f /tmp/out/{design_name}_ff.spef /tmp/out/{design_name}.spef
fi
if [ $RC -eq 0 ] && [ -f /tmp/out/{design_name}.odb ]; then
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_tt.tcl >> /tmp/out/openroad.log 2>&1 || true
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_ss.tcl >> /tmp/out/openroad.log 2>&1 || true
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_ff.tcl >> /tmp/out/openroad.log 2>&1 || true
fi
rm -f /tmp/out/{design_name}.guide
if [ -f /tmp/out/{design_name}.spef ]; then gzip -9 -f /tmp/out/{design_name}.spef; fi
if [ -f /tmp/out/{design_name}.def ]; then gzip -9 -f /tmp/out/{design_name}.def; fi
if [ -f /tmp/out/{design_name}_post_route.v ]; then gzip -9 -f /tmp/out/{design_name}_post_route.v; fi
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
exit $RC
"""
    cmd = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        "-v", f"{PDK_HOST}:/pdk:ro",
    ]
    for mnt in extra_mounts or []:
        cmd.extend(["-v", mnt])
    cmd.extend([ORFS_IMAGE, "bash", "-c", container_cmd])

    print(f"[openroad] Launching sequential OpenROAD (THREADS=4) for {design_name}...")
    t0 = time.time()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    dt = time.time() - t0
    print(f"[openroad] {design_name} container finished rc={proc.returncode} in {dt:.1f}s")

    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if idx < 0:
        err_txt = (proc.stdout + proc.stderr).decode("utf-8", "replace")[-1600:]
        raise RuntimeError(f"OpenROAD failed before tar export ({design_name}, rc={proc.returncode}):\n{err_txt}")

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

    for gz_name in (f"{design_name}.def.gz", f"{design_name}_post_route.v.gz"):
        gz_path = out_dir / gz_name
        if gz_path.is_file():
            raw = gzip.decompress(gz_path.read_bytes())
            xz_path = gz_path.with_suffix(".xz")
            xz_path.write_bytes(lzma.compress(raw, format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME))
            gz_path.unlink()

    odb_file = out_dir / f"{design_name}.odb"
    if odb_file.is_file():
        shutil.move(str(odb_file), str(work_dir / f"{design_name}.odb"))
    spef_gz = out_dir / f"{design_name}.spef.gz"
    if spef_gz.is_file():
        shutil.move(str(spef_gz), str(work_dir / f"{design_name}.spef.gz"))

    log_path = out_dir / "openroad.log"
    log_txt = log_path.read_text(errors="replace") if log_path.is_file() else ""
    if log_path.is_file():
        (out_dir / "openroad.log.gz").write_bytes(gzip.compress(log_path.read_bytes(), compresslevel=9))
        log_path.unlink()

    return proc.returncode, log_txt


def parse_pnr_results(design_name: str, log_txt: str, out_dir: Path, period_ns: float) -> dict:
    summary: dict[str, str] = {}
    for prefix in ("ICS55_SUMMARY ", "ICS55_TT_SUMMARY ", "ICS55_SS_SUMMARY ", "ICS55_FF_SUMMARY "):
        for line in log_txt.splitlines():
            if line.startswith(prefix):
                for tok in line[len(prefix):].split("|"):
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        summary[k.strip()] = v.strip()

    wl_matches = re.findall(r"Total wire length\s*=\s*([0-9.]+)\s*um", log_txt)
    via_matches = re.findall(r"Total number of vias\s*=\s*(\d+)", log_txt)
    grt_ovf = re.findall(r"Total\s+\d+\s+\d+\s+([0-9.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", log_txt)
    # Also parse report_design_area -> "Design area 12345 u^2 42% utilization."
    area_txt = (out_dir / "area.rpt").read_text(errors="replace") if (out_dir / "area.rpt").is_file() else ""
    util_m = re.search(r"Design area\s+([0-9.]+)\s+um?\^2\s+([0-9.]+)%\s+utilization", area_txt)

    def _f(k: str) -> float | None:
        return float(summary[k]) if k in summary else None

    def _fmax(wns: float | None) -> float | None:
        return round(1000.0 / (period_ns - wns), 2) if wns is not None and (period_ns - wns) > 0 else None

    def _r2r(ck: str) -> float | None:
        rp = out_dir / f"timing_setup_{ck}.rpt"
        if not rp.is_file():
            return None
        txt = rp.read_text(errors="replace")
        idx = txt.find("=== REG2REG MAX")
        if idx < 0:
            return None
        m = re.search(r"(-?\d+\.\d+)\s+slack\s+\(", txt[idx:])
        return float(m.group(1)) if m else None

    tt_wns, ss_wns, ff_wns = _f("tt_setup_wns"), _f("ss_setup_wns"), _f("ff_setup_wns")
    r2r_tt, r2r_ss = _r2r("tt"), _r2r("ss")

    return {
        "design": design_name,
        "period_ns": period_ns,
        "target_freq_mhz": round(1000.0 / period_ns, 2),
        "ninst": int(summary["ninst"]) if "ninst" in summary else None,
        "nff": int(summary["nff"]) if "nff" in summary else None,
        "nnets": int(summary["nnets"]) if "nnets" in summary else None,
        "die_um2": float(summary["die_um2"]) if "die_um2" in summary else None,
        "die_mm2": round(float(summary["die_um2"]) / 1e6, 5) if "die_um2" in summary else None,
        "placed_design_area_um2": float(util_m.group(1)) if util_m else None,
        "placed_util_pct": float(util_m.group(2)) if util_m else None,
        "drc_violations": parse_drc_count(out_dir / "drt.drc"),
        "wirelength_um": float(wl_matches[-1]) if wl_matches else None,
        "vias": int(via_matches[-1]) if via_matches else None,
        "grt_final_usage_overflow": grt_ovf[-1] if grt_ovf else None,
        "tt": {
            "setup_wns_ns": tt_wns,
            "setup_tns_ns": _f("tt_setup_tns"),
            "hold_wns_ns": _f("tt_hold_wns"),
            "hold_tns_ns": _f("tt_hold_tns"),
            "reg2reg_setup_wns_ns": r2r_tt,
            "fmax_mhz": _fmax(tt_wns),
            "reg2reg_fmax_mhz": _fmax(r2r_tt),
            "power": parse_opensta_power(out_dir / "power_tt.rpt"),
            "top_5_setup_paths": parse_timing_paths(out_dir / "timing_setup_tt.rpt", limit=5, section="all"),
        },
        "ss": {
            "setup_wns_ns": ss_wns,
            "setup_tns_ns": _f("ss_setup_tns"),
            "hold_wns_ns": _f("ss_hold_wns"),
            "hold_tns_ns": _f("ss_hold_tns"),
            "reg2reg_setup_wns_ns": r2r_ss,
            "fmax_mhz": _fmax(ss_wns),
            "reg2reg_fmax_mhz": _fmax(r2r_ss),
            "power": parse_opensta_power(out_dir / "power_ss.rpt"),
            "top_5_setup_paths": parse_timing_paths(out_dir / "timing_setup_ss.rpt", limit=5, section="all"),
            "top_5_reg2reg_paths": parse_timing_paths(out_dir / "timing_setup_ss.rpt", limit=5, section="reg2reg"),
        },
        "ff": {
            "setup_wns_ns": ff_wns,
            "setup_tns_ns": _f("ff_setup_tns"),
            "hold_wns_ns": _f("ff_hold_wns"),
            "hold_tns_ns": _f("ff_hold_tns"),
            "fmax_mhz": _fmax(ff_wns),
            "power": parse_opensta_power(out_dir / "power_ff.rpt"),
        },
        "parasitic_source": PARASITIC_SOURCE,
    }


def compact_large_def_if_needed(out_dir: Path, work_dir: Path, design_name: str, cap_mib: float = 0.90) -> str:
    """Keep routed DEF compact (< 6 MiB repo cap): archive full routed DEF in build/ and extract macro+PDN+pin DEF."""
    def_xz = out_dir / f"{design_name}.def.xz"
    if not def_xz.is_file():
        return "missing"
    if def_xz.stat().st_size <= int(cap_mib * 1024 * 1024):
        return "full_routed_def_xz"
    raw_def = lzma.decompress(def_xz.read_bytes()).decode("utf-8", "replace")
    # Archive full routed DEF in build/ first so zero routing evidence is lost locally
    shutil.copy2(def_xz, work_dir / f"{design_name}.def.xz")
    def_xz.unlink()

    # Keep DEF header, DIEAREA, ROW, TRACKS, all hard-SRAM COMPONENTS, PINS, and SPECIALNETS summary
    out_lines: list[str] = []
    in_comp = False
    in_nets = False
    in_vias = False
    in_snet_vias = False
    cur_comp: list[str] = []
    kept_macros: list[str] = []
    comp_hdr_idx = -1
    sram_re = re.compile(r"^\s*-\s+\S+\s+ics55_ecos_sram_\w+\b")

    for ln in raw_def.splitlines(keepends=True):
        if not in_comp and not in_nets and not in_vias:
            if ln.startswith("VIAS "):
                in_vias = True
                continue
            if ln.startswith("COMPONENTS "):
                in_comp = True
                comp_hdr_idx = len(out_lines)
                out_lines.append(ln)
                continue
            if ln.startswith("NETS "):
                in_nets = True
                out_lines.append(
                    f"# Full signal NETS archived in build/icsprout55_chimera_omni/{work_dir.name}/{design_name}.def.xz\n"
                )
                continue
            if ln.startswith("SPECIALNETS "):
                in_snet_vias = True
                out_lines.append(ln)
                continue
            if in_snet_vias:
                if ln.startswith("END SPECIALNETS"):
                    in_snet_vias = False
                    out_lines.append(ln)
                elif ln.lstrip().startswith("- ") or ln.strip() == ";":
                    out_lines.append(ln)
                elif "STRIPE" in ln or "FOLLOWPIN" in ln:
                    out_lines.append(ln)
                continue
            out_lines.append(ln)
        elif in_vias:
            if ln.startswith("END VIAS"):
                in_vias = False
        elif in_comp:
            if ln.startswith("END COMPONENTS"):
                in_comp = False
                out_lines.extend(kept_macros)
                out_lines.append(ln)
            else:
                cur_comp.append(ln)
                if ";" in ln:
                    stmt = "".join(cur_comp)
                    if sram_re.match(stmt):
                        kept_macros.append(stmt)
                    cur_comp = []
        elif in_nets:
            if ln.startswith("END NETS"):
                in_nets = False

    if comp_hdr_idx >= 0:
        out_lines[comp_hdr_idx] = f"COMPONENTS {len(kept_macros)} ; # Hard SRAM macros extracted (stdcells in post_route.v.xz)\n"

    compact_def = "".join(out_lines)
    (out_dir / f"{design_name}_macros_pdn.def.xz").write_bytes(
        lzma.compress(compact_def.encode("utf-8"), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
    )
    return "macros_pins_pdn_extract_def_xz (full routed DEF audited & archived in build/)"


def compact_post_route_verilog_if_needed(
    out_dir: Path, work_dir: Path, design_name: str, raw_v: str, cap_kib: int = 200
) -> str:
    """Keep post-route Verilog compact (<6 MiB repo cap): archive full netlist in build/ and strip fillers or extract macros+ICGs."""
    pr_xz = out_dir / f"{design_name}_post_route.v.xz"
    full_arc = work_dir / f"{design_name}_post_route_full.v.xz"
    if pr_xz.is_file() and pr_xz.stat().st_size <= cap_kib * 1024:
        return "full_post_route_v_xz"
    if pr_xz.is_file() and not full_arc.is_file():
        shutil.copy2(pr_xz, full_arc)

    # First pass: strip multi-line FILL* / TAP* / decap* physical-only cells
    phys_re = re.compile(r"^\s*(FILL|TAP|sg13g2_fill_|sg13g2_decap_)\S*\s+\S+\s*\(")
    kept_active: list[str] = []
    skip_stmt = False
    for ln in raw_v.splitlines(keepends=True):
        if not skip_stmt and phys_re.match(ln):
            skip_stmt = True
            if ";" in ln:
                skip_stmt = False
            continue
        if skip_stmt:
            if ";" in ln:
                skip_stmt = False
            continue
        kept_active.append(ln)
    active_bytes = lzma.compress(
        "".join(kept_active).encode("utf-8"), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME
    )
    if len(active_bytes) <= cap_kib * 1024:
        pr_xz.write_bytes(active_bytes)
        return "active_cells_post_route_v_xz (FILL/TAP stripped; full archived in build/)"

    # Second pass for large (>100k gate) blocks: retain module header/IO + all SRAM macros + ICG cells
    keep_inst_re = re.compile(r"^\s*(ics55_ecos_sram_\w+|CKGT\w+|sg13g2_lgcp_\w+)\s+\S+\s*\(")
    any_inst_re = re.compile(r"^\s*[A-Za-z_][A-Za-z0-9_$]*\s+\S+\s*\(")
    structural: list[str] = [
        f"// Compact structural extract (ports + SRAM macros + ICGs); full gate netlist archived in build/icsprout55_chimera_omni/{work_dir.name}/{design_name}_post_route_full.v.xz\n"
    ]
    in_hdr = True
    cur_stmt: list[str] = []
    in_inst = False
    keep_cur = False
    for ln in kept_active:
        s = ln.lstrip()
        if in_hdr:
            if s.startswith(("wire ", "input ", "output ", "inout ", "module ", "//")) or not any_inst_re.match(ln):
                if s.startswith("wire "):
                    continue
                if s.startswith("endmodule"):
                    structural.append(ln)
                    break
                structural.append(ln)
                continue
            in_hdr = False
        if s.startswith("endmodule"):
            structural.append(ln)
            break
        if not in_inst:
            if any_inst_re.match(ln):
                in_inst = True
                keep_cur = bool(keep_inst_re.match(ln))
                cur_stmt = [ln] if keep_cur else []
                if ";" in ln:
                    if keep_cur:
                        structural.extend(cur_stmt)
                    in_inst = False
                    cur_stmt = []
        else:
            if keep_cur:
                cur_stmt.append(ln)
            if ";" in ln:
                if keep_cur:
                    structural.extend(cur_stmt)
                in_inst = False
                cur_stmt = []

    pr_xz.write_bytes(
        lzma.compress("".join(structural).encode("utf-8"), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
    )
    return "macros_icg_io_extract_v_xz (full active cell counts in metrics.json & full netlist archived in build/)"
