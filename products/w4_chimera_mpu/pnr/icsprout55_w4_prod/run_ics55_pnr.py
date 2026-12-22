#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
MosaicRV W4_STD_PROD -- ICsprout55 v2 (55nm 9T) Real Hard-SRAM PnR Runner,
3-Way Cross-Checked Macro Signoff Engine, and Fail-Closed Negative Controls.

Targets:
  - `l1d_bank`: Real `mosaic_cache_bank` (`USE_ICS55_HARD_SRAM=1`,
    `USE_ICS55_TAG_SRAM=1`) binding `32x ics55_ecos_sram_128x64_m4_vt2` data +
    `8x ics55_ecos_sram_128x32_m4_ww` tag = 40 official hard SRAM macros.
  - `tlb`: Real `mosaic_tlb` (64-entry 4-way Sv48/Sv48x4/PG16K + PTW/PTW2) on
    ICsprout55 v2 9T SVT.
  - `--test-neg-controls`: Verifies fail-closed rejection on:
      1) Remove-macro binding (`USE_ICS55_HARD_SRAM=0` fallback to memory_map),
      2) Netlist vs DEF macro count/instance mismatch,
      3) Non-zero TritonRoute DRC violations,
      4) Negative setup WNS / non-zero OpenROAD exit code.

Parasitic Disclosure:
  Public `icsprout55-pdk` (tag `v2-2026.10.28-r1`) does NOT ship a calibrated
  foundry signoff RCX extraction deck. OpenROAD STA uses nominal layer R/C
  derived from `N551P6M_ecos.lef` (`estimated_lef_rc`, explicitly labeled in
  every report and JSON metric).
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
from collections import Counter
from pathlib import Path

OUT_ROOT = Path(__file__).resolve().parent
PNR_ROOT = OUT_ROOT.parent
PRODUCT_ROOT = PNR_ROOT.parent
REPO_ROOT = PRODUCT_ROOT.parent.parent
BUILD_ROOT = REPO_ROOT / "build" / "ics55_pnr"

PDK_HOST = Path("/Users/flare/mosaic-ref/pdk")
ICS55_PDK = PDK_HOST / "icsprout55-pdk"
ICS55_SRAM = PDK_HOST / "ics55_ecos_sram" / "macros"
SLANG_SO = os.environ.get("YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")
LIMA_VM = os.environ.get("MOSAIC_LIMA_VM", "mosaic-rosetta")
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")

# Official PDK paths inside container (/pdk mounted read-only to /Users/flare/mosaic-ref/pdk)
C_TECH_LEF = "/pdk/icsprout55-pdk/prtech/techLEF/N551P6M_ecos.lef"
C_SC_LEF = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef"
C_SC_LIB_TT = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib"
C_SC_LIB_SS = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib"
C_SC_LIB_FF = "/pdk/icsprout55-pdk/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib"

HOST_SC_LIB_TT = ICS55_PDK / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib"

MACRO_SPECS = {
    "ics55_ecos_sram_128x64_m4_vt2": {"w": 298.830, "h": 42.535},
    "ics55_ecos_sram_128x32_m4_ww": {"w": 164.430, "h": 42.535},
    "ics55_ecos_sram_256x128_m4": {"w": 567.630, "h": 58.535},
    "ics55_ecos_sram_256x64_m4_ww": {"w": 298.830, "h": 58.535},
    "ics55_ecos_sram_256x32_m4_lp": {"w": 167.430, "h": 62.360},
    "ics55_ecos_sram_64x128_m4": {"w": 567.630, "h": 34.535},
    "ics55_ecos_sram_32x128_m4_vt2": {"w": 567.630, "h": 30.535},
    "ics55_ecos_sram_512x64_m4": {"w": 298.830, "h": 90.535},
    "ics55_ecos_sram_64x64_m4_ww": {"w": 298.830, "h": 34.535},
}

# Nominal layer RC derived directly from N551P6M_ecos.lef (kOhm/um, pF/um, kOhm/via)
# Explicitly disclosed as estimated_lef_rc (NOT foundry calibrated signoff RCX).
ICS55_RC_ONLY_TCL = """
# Estimated wire/layer RC directly from N551P6M_ecos.lef (nominal, NOT signoff RCX)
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
]

OPENROAD_DONT_USE = (
    "BENC* G* SDFF* SEDFF* LAT* GLAT* TBUF* CMPR42* BHD* "
    "DFFN* DFFK* DFFX* EDFF* CKGT*"
)

CTS_BUF_CELLS = (
    "CLKBUFX1_9TSVT CLKBUFX2_9TSVT CLKBUFX4_9TSVT "
    "CLKBUFX8_9TSVT CLKBUFX12_9TSVT CLKBUFX16_9TSVT"
)
FILL_CELLS = (
    "FILL32_9TSVT FILL16_9TSVT FILL8_9TSVT "
    "FILL4_9TSVT FILL2_9TSVT FILL1_9TSVT"
)


def docker_prefix() -> list[str]:
    if shutil.which("docker"):
        return ["docker"]
    return ["limactl", "shell", LIMA_VM, "--", "docker"]


def ensure_yosys_filtered_lib() -> Path:
    """Create a cached ICsprout55 9T SVT Liberty with dont_use cells stripped
    for clean, fast Yosys dfflibmap + abc synthesis (OpenROAD still uses full
    unmodified official PDK Liberty)."""
    cache_dir = BUILD_ROOT / "cache"
    cache_dir.mkdir(parents=True, exist_ok=True)
    out_lib = cache_dir / "ics55_9tsvt_tt_yosys_filtered.lib"
    if out_lib.is_file() and out_lib.stat().st_size > 1_000_000:
        return out_lib

    print(f"[lib] Filtering {HOST_SC_LIB_TT.name} for Yosys dont_use hygiene...")
    pats = [re.compile(p) for p in ICS55_DONT_USE_PATTERNS]
    kept = 0
    dropped = 0
    lines_out: list[str] = []
    skip_depth = 0
    in_skip = False
    cell_re = re.compile(r"^\s*cell\s*\(\s*\"?([A-Za-z0-9_]+)\"?\s*\)\s*\{")

    with HOST_SC_LIB_TT.open("r", errors="replace") as f:
        for line in f:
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
    print(f"[lib] Wrote {out_lib} ({kept} cells kept, {dropped} dont_use/tie cells stripped)")
    return out_lib


def sram_host_paths(macro_name: str) -> dict[str, Path]:
    base = ICS55_SRAM / macro_name / macro_name
    return {
        "lef": base / "lef" / f"{macro_name}.lef",
        "lib_tt": base / "lib" / f"{macro_name}_tt1p2v25cctyp.lib",
        "lib_ss": base / "lib" / f"{macro_name}_ss1p08v125ccmax.lib",
        "stub_v": base / "verilog" / f"{macro_name}_stub.v",
    }


def sram_container_paths(macro_name: str) -> dict[str, str]:
    base = f"/pdk/ics55_ecos_sram/macros/{macro_name}/{macro_name}"
    return {
        "lef": f"{base}/lef/{macro_name}.lef",
        "lib_tt": f"{base}/lib/{macro_name}_tt1p2v25cctyp.lib",
        "lib_ss": f"{base}/lib/{macro_name}_ss1p08v125ccmax.lib",
        "lib_ff": f"{base}/lib/{macro_name}_ff1p32vm40ccmin.lib",
    }


def run_yosys_synth(
    *,
    top: str,
    sv_files: list[str],
    inc_dirs: list[str],
    params: list[str],
    macros: list[str],
    work_dir: Path,
    abc_d_ps: int = 1200,
    no_abc_buf: bool = True,
    reuse_synth: bool = False,
) -> tuple[Path, Path]:
    """Run native host Yosys read_slang + ICsprout55_9TSVT synthesis with
    official SRAM Liberty blackboxes (OMP_NUM_THREADS=1)."""
    work_dir.mkdir(parents=True, exist_ok=True)
    yosys_lib = ensure_yosys_filtered_lib()
    synth_v = work_dir / f"{top}_synth.v"
    yosys_log = work_dir / "yosys_synth.log"
    if reuse_synth and synth_v.is_file() and yosys_log.is_file():
        print(f"[yosys] Reusing existing {synth_v.name} ({synth_v.stat().st_size} bytes)")
        return synth_v, yosys_log

    inc_str = " ".join(f"-I{d}" for d in inc_dirs)
    param_str = " ".join(params)
    files_str = " ".join(sv_files)
    macro_lib_cmds = "\n".join(
        f"read_liberty -lib {sram_host_paths(m)['lib_tt']}" for m in macros
    )
    abc_script = work_dir / "abc.script"
    abc_body = "&get -n; &st; &dch; &nf; &st; &syn2; &if -g -K 6; &synch2; &nf; &put; topo; stime -c; upsize -c; dnsize -c;"
    if not no_abc_buf:
        abc_body = "&get -n; &st; &dch; &nf; &st; &syn2; &if -g -K 6; &synch2; &nf; &put; buffer -c; topo; stime -c; upsize -c; dnsize -c;"
    abc_script.write_text(abc_body + "\n")

    ys = f"""read_liberty -lib {yosys_lib}
{macro_lib_cmds}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DSYNTHESIS {inc_str} {param_str} --top {top} {files_str}
hierarchy -check -top {top}
proc
opt_expr
opt_clean
check -assert
select -assert-none t:$dlatch t:$mod t:$div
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
stat -liberty {yosys_lib} {" ".join(f"-liberty {sram_host_paths(m)['lib_tt']}" for m in macros)}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
    ys_path = work_dir / "synth.ys"
    ys_path.write_text(ys)

    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    print(f"[yosys] Synthesizing {top} on ICsprout55_9TSVT (macros={macros})...")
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
        raise RuntimeError(f"Yosys synthesis failed for {top} (rc={proc.returncode}, {dt:.1f}s):\n{tail}")
    print(f"[yosys] {top} synth DONE in {dt:.1f}s -> {synth_v.name}")
    return synth_v, yosys_log


def parse_netlist_macros(verilog_path: Path) -> dict[str, str]:
    """Evidence 1: Parse every `ics55_ecos_sram_*` instance in post-synth netlist."""
    txt = verilog_path.read_text(errors="replace")
    insts: dict[str, str] = {}
    pat = re.compile(r"^\s*(ics55_ecos_sram_\w+)\s+(\\?\S+)\s*\(", re.MULTILINE)
    for m in pat.finditer(txt):
        master = m.group(1)
        inst = m.group(2).lstrip("\\")
        insts[inst] = master
    return insts


def parse_yosys_log_signoff(
    yosys_log: Path,
    forbidden_memory_map_arrays: list[str],
) -> dict:
    """Evidence 2: Inspect Yosys log for macro counts and verify target arrays
    did NOT fall back to `memory_map` DFF/MUX."""
    txt = yosys_log.read_text(errors="replace")
    mapped_arrays = re.findall(r"Mapping memory\s+\\?(\S+)\s+in module", txt)
    forbidden_hits = []
    for arr in mapped_arrays:
        for pat in forbidden_memory_map_arrays:
            if pat in arr:
                forbidden_hits.append(arr)

    # Parse final stat block macro counts (handles both `<cnt> <cell>` and `<cnt> <area> <cell>`)
    stat_idx = txt.rfind("Printing statistics.")
    stat_tail = txt[stat_idx:] if stat_idx >= 0 else txt
    macro_counts: dict[str, int] = {}
    for m in re.finditer(r"^\s*(\d+)\s+(?:[0-9.eE+-]+\s+)?(ics55_ecos_sram_\w+)\b", stat_tail, re.MULTILINE):
        macro_counts[m.group(2)] = int(m.group(1))
    for m in re.finditer(r"^\s*(ics55_ecos_sram_\w+)\s+(\d+)\b", stat_tail, re.MULTILINE):
        macro_counts[m.group(1)] = int(m.group(2))

    return {
        "mapped_arrays": mapped_arrays,
        "forbidden_memory_map_hits": forbidden_hits,
        "yosys_stat_macro_counts": macro_counts,
    }


def parse_openroad_macro_signoff(macro_rpt: Path) -> dict[str, dict]:
    """Evidence 3: Parse OpenROAD live DB macro report (`MACRO_INST ...`)."""
    insts: dict[str, dict] = {}
    if not macro_rpt.is_file():
        return insts
    for line in macro_rpt.read_text(errors="replace").splitlines():
        if not line.startswith("MACRO_INST "):
            continue
        parts = line.split()
        # MACRO_INST <inst> <master> <x> <y> <w> <h> <orient> <status> <vdd_ok> <vss_ok>
        if len(parts) >= 11:
            inst = parts[1].lstrip("\\")
            insts[inst] = {
                "master": parts[2],
                "x_um": float(parts[3]),
                "y_um": float(parts[4]),
                "w_um": float(parts[5]),
                "h_um": float(parts[6]),
                "orient": parts[7],
                "status": parts[8],
                "vdd_connected": parts[9] == "1",
                "vss_connected": parts[10] == "1",
            }
    return insts


def verify_3way_macro_signoff(
    *,
    expected_counts: dict[str, int],
    forbidden_memory_map_arrays: list[str],
    netlist_v: Path,
    yosys_log: Path,
    macro_rpt: Path,
    def_path: Path | None = None,
    drc_count: int | None = None,
    setup_wns_ns: float | None = None,
    hold_wns_ns: float | None = None,
    openroad_rc: int = 0,
    enforce_timing: bool = True,
) -> dict:
    """Strict fail-closed 3-way macro signoff checker (Netlist + Yosys log + OpenROAD DB/DEF)."""
    errors: list[str] = []

    if openroad_rc != 0:
        errors.append(f"OpenROAD exited non-zero (rc={openroad_rc})")

    # Evidence 1: Netlist
    netlist_insts = parse_netlist_macros(netlist_v)
    netlist_counts = dict(Counter(netlist_insts.values()))

    # Evidence 2: Yosys log
    yosys_info = parse_yosys_log_signoff(yosys_log, forbidden_memory_map_arrays)
    if yosys_info["forbidden_memory_map_hits"]:
        errors.append(
            f"Target SRAM arrays fell back to memory_map DFF/MUX: "
            f"{yosys_info['forbidden_memory_map_hits'][:8]} "
            f"(total {len(yosys_info['forbidden_memory_map_hits'])})"
        )

    # Evidence 3: OpenROAD live DB macro report + DEF verification
    ord_insts = parse_openroad_macro_signoff(macro_rpt)
    ord_counts = dict(Counter(v["master"] for v in ord_insts.values()))

    def_counts: dict[str, int] = {}
    if def_path is not None and def_path.is_file():
        if def_path.suffix == ".xz":
            def_txt = lzma.decompress(def_path.read_bytes()).decode("utf-8", "replace")
        elif def_path.suffix == ".gz":
            def_txt = gzip.decompress(def_path.read_bytes()).decode("utf-8", "replace")
        else:
            def_txt = def_path.read_text(errors="replace")
        for m in re.finditer(r"^\s*-\s+\S+\s+(ics55_ecos_sram_\w+)\b", def_txt, re.MULTILINE):
            def_counts[m.group(1)] = def_counts.get(m.group(1), 0) + 1

    # Check expected counts against ALL 3 sources
    for macro, exp_n in expected_counts.items():
        n1 = netlist_counts.get(macro, 0)
        n2 = yosys_info["yosys_stat_macro_counts"].get(macro, 0)
        n3 = ord_counts.get(macro, 0)
        if n1 != exp_n:
            errors.append(f"Netlist count mismatch for {macro}: got {n1}, expected {exp_n}")
        if n2 != exp_n:
            errors.append(f"Yosys log stat count mismatch for {macro}: got {n2}, expected {exp_n}")
        if n3 != exp_n:
            errors.append(f"OpenROAD DB count mismatch for {macro}: got {n3}, expected {exp_n}")
        if def_path is not None and def_counts.get(macro, 0) != exp_n:
            errors.append(f"DEF count mismatch for {macro}: got {def_counts.get(macro, 0)}, expected {exp_n}")

    # Exact instance-name & master-name equality between Netlist and OpenROAD DB
    net_set = set(netlist_insts.items())
    ord_set = {(k, v["master"]) for k, v in ord_insts.items()}
    if net_set != ord_set:
        missing_in_ord = sorted(net_set - ord_set)[:5]
        extra_in_ord = sorted(ord_set - net_set)[:5]
        errors.append(f"Instance set mismatch netlist vs OpenROAD: missing={missing_in_ord}, extra={extra_in_ord}")

    # Check LEF dimensions, placement status, and VDD/VSS PDN connectivity
    bad_dims = 0
    bad_place = 0
    bad_pdn = 0
    for inst, info in ord_insts.items():
        spec = MACRO_SPECS.get(info["master"])
        if spec:
            if abs(info["w_um"] - spec["w"]) > 0.05 or abs(info["h_um"] - spec["h"]) > 0.05:
                bad_dims += 1
        if info["status"] not in ("PLACED", "FIRM", "LOCKED"):
            bad_place += 1
        if not (info["vdd_connected"] and info["vss_connected"]):
            bad_pdn += 1
    if bad_dims:
        errors.append(f"{bad_dims} macro(s) failed LEF dimension check")
    if bad_place:
        errors.append(f"{bad_place} macro(s) not PLACED/FIRM in OpenROAD DB")
    if bad_pdn:
        errors.append(f"{bad_pdn} macro(s) missing PDN VDD/VSS connection")

    # Pairwise zero-overlap bbox check across all placed macros
    placed_list = list(ord_insts.items())
    overlap_pairs = 0
    for i in range(len(placed_list)):
        n1, a = placed_list[i]
        ax0, ay0, ax1, ay1 = a["x_um"], a["y_um"], a["x_um"] + a["w_um"], a["y_um"] + a["h_um"]
        for j in range(i + 1, len(placed_list)):
            n2, b = placed_list[j]
            bx0, by0, bx1, by1 = b["x_um"], b["y_um"], b["x_um"] + b["w_um"], b["y_um"] + b["h_um"]
            if (ax0 < bx1 - 1e-3) and (bx0 < ax1 - 1e-3) and (ay0 < by1 - 1e-3) and (by0 < ay1 - 1e-3):
                overlap_pairs += 1
    if overlap_pairs:
        errors.append(f"{overlap_pairs} macro pair(s) physically overlap in OpenROAD DB")

    if drc_count is not None and drc_count > 0:
        errors.append(f"TritonRoute DRC count > 0 ({drc_count} violations)")
    if enforce_timing and setup_wns_ns is not None and setup_wns_ns < 0.0:
        errors.append(f"Setup WNS negative ({setup_wns_ns:.3f} ns)")
    if enforce_timing and hold_wns_ns is not None and hold_wns_ns < 0.0:
        errors.append(f"Hold WNS negative ({hold_wns_ns:.3f} ns)")

    return {
        "verdict": "PASS" if not errors else "FAIL",
        "errors": errors,
        "expected_counts": expected_counts,
        "evidence_1_netlist_counts": netlist_counts,
        "evidence_2_yosys_log_counts": yosys_info["yosys_stat_macro_counts"],
        "evidence_2_forbidden_memory_map_hits": yosys_info["forbidden_memory_map_hits"],
        "evidence_3_openroad_db_counts": ord_counts,
        "evidence_3_def_counts": def_counts,
        "all_macros_placed": bad_place == 0 and len(ord_insts) == sum(expected_counts.values()),
        "all_macros_lef_dims_verified": bad_dims == 0 and len(ord_insts) == sum(expected_counts.values()),
        "all_macros_pdn_connected": bad_pdn == 0 and len(ord_insts) == sum(expected_counts.values()),
        "all_macros_zero_overlap": overlap_pairs == 0 and len(ord_insts) == sum(expected_counts.values()),
        "overlap_pairs": overlap_pairs,
        "drc_count": drc_count,
        "setup_wns_ns": setup_wns_ns,
        "hold_wns_ns": hold_wns_ns,
    }


def run_openroad_container(
    *,
    work_dir: Path,
    out_dir: Path,
    tcl_text: str,
    design_name: str,
    ss_tcl_text: str | None = None,
    ff_tcl_text: str | None = None,
    timeout_s: int = 2400,
) -> tuple[int, str]:
    """Run OpenROAD inside mosaic-rosetta Docker container and stream /tmp/out back via tar."""
    (work_dir / "pnr.tcl").write_text(tcl_text)
    ss_run_cmd = ""
    if ss_tcl_text:
        (work_dir / "sta_ss.tcl").write_text(ss_tcl_text)
        ss_run_cmd += """if [ $RC -eq 0 ] && [ -f /tmp/out/""" + design_name + """.odb ]; then
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_ss.tcl >> /tmp/out/openroad.log 2>&1 || true
fi
"""
    if ff_tcl_text:
        (work_dir / "sta_ff.tcl").write_text(ff_tcl_text)
        ss_run_cmd += """if [ $RC -eq 0 ] && [ -f /tmp/out/""" + design_name + """.odb ]; then
  /OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/sta_ff.tcl >> /tmp/out/openroad.log 2>&1 || true
fi
"""
    container_cmd = f"""set -o pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl > /tmp/out/openroad.log 2>&1
RC=$?
{ss_run_cmd}rm -f /tmp/out/{design_name}.guide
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
        ORFS_IMAGE,
        "bash", "-c", container_cmd,
    ]
    print(f"[openroad] Launching sequential OpenROAD (THREADS=4) for {design_name}...")
    t0 = time.time()
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    dt = time.time() - t0
    print(f"[openroad] {design_name} container finished rc={proc.returncode} in {dt:.1f}s")

    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if idx < 0:
        err_txt = (proc.stdout + proc.stderr).decode("utf-8", "replace")[-1200:]
        raise RuntimeError(f"OpenROAD failed before tar export ({design_name}): {err_txt}")

    tar_bytes = proc.stdout[idx + len(marker):]
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(tar_bytes)
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)

    # Recompress DEF & post-route Verilog with xz -9e for compact git footprint; keep raw .odb in build/
    for gz_name in (f"{design_name}.def.gz", f"{design_name}_post_route.v.gz"):
        gz_path = out_dir / gz_name
        if gz_path.is_file():
            raw = gzip.decompress(gz_path.read_bytes())
            xz_path = gz_path.with_suffix(".xz")
            xz_path.write_bytes(lzma.compress(raw, format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME))
            gz_path.unlink()

    # Keep large raw .odb in build/ (gitignored) instead of committed out_dir
    odb_file = out_dir / f"{design_name}.odb"
    if odb_file.is_file():
        dst_odb = work_dir / f"{design_name}.odb"
        shutil.move(str(odb_file), str(dst_odb))

    log_path = out_dir / "openroad.log"
    log_txt = log_path.read_text(errors="replace") if log_path.is_file() else ""
    if log_path.is_file():
        (out_dir / "openroad.log.gz").write_bytes(gzip.compress(log_path.read_bytes(), compresslevel=9))
        log_path.unlink()
    return proc.returncode, log_txt


def parse_pnr_metrics(log_txt: str, out_dir: Path, period_ns: float) -> dict:
    """Parse exact metrics from OpenROAD logs & report files (zero fabrication)."""
    m_drc = re.findall(r"Number of violations = (\d+)", log_txt)
    drc_cnt = int(m_drc[-1]) if m_drc else None
    m_wl = re.findall(r"Total wire length = (\d+) um", log_txt)
    wl_um = int(m_wl[-1]) if m_wl else None
    m_vias = re.findall(r"Total number of vias = (\d+)", log_txt)
    vias = int(m_vias[-1]) if m_vias else None

    m_sum = re.search(r"^ICS55_SUMMARY (.+)$", log_txt, re.MULTILINE)
    summary = {}
    if m_sum:
        for kv in m_sum.group(1).split("|"):
            if "=" in kv:
                k, v = kv.split("=", 1)
                summary[k] = v
    m_ss = re.search(r"^ICS55_SS_SUMMARY (.+)$", log_txt, re.MULTILINE)
    if m_ss:
        for kv in m_ss.group(1).split("|"):
            if "=" in kv:
                k, v = kv.split("=", 1)
                summary[k] = v
    m_ff = re.search(r"^ICS55_FF_SUMMARY (.+)$", log_txt, re.MULTILINE)
    if m_ff:
        for kv in m_ff.group(1).split("|"):
            if "=" in kv:
                k, v = kv.split("=", 1)
                summary[k] = v

    setup_wns = float(summary["setup_wns"]) if "setup_wns" in summary else None
    setup_tns = float(summary["setup_tns"]) if "setup_tns" in summary else None
    hold_wns = float(summary["hold_wns"]) if "hold_wns" in summary else None
    hold_tns = float(summary["hold_tns"]) if "hold_tns" in summary else None
    ss_wns = float(summary["ss_setup_wns"]) if "ss_setup_wns" in summary else None
    ss_tns = float(summary["ss_setup_tns"]) if "ss_setup_tns" in summary else None
    ss_hold = float(summary["ss_hold_wns"]) if "ss_hold_wns" in summary else None
    ff_wns = float(summary["ff_setup_wns"]) if "ff_setup_wns" in summary else None
    ff_hold = float(summary["ff_hold_wns"]) if "ff_hold_wns" in summary else None
    ff_hold_tns = float(summary["ff_hold_tns"]) if "ff_hold_tns" in summary else None
    fmax_tt_mhz = round(1000.0 / (period_ns - setup_wns), 2) if setup_wns is not None and (period_ns - setup_wns) > 0 else None
    fmax_ss_mhz = round(1000.0 / (period_ns - ss_wns), 2) if ss_wns is not None and (period_ns - ss_wns) > 0 else None

    return {
        "period_ns": period_ns,
        "target_freq_mhz": round(1000.0 / period_ns, 2),
        "drc_violations": drc_cnt,
        "wirelength_um": wl_um,
        "vias": vias,
        "setup_wns_tt_ns": setup_wns,
        "setup_tns_tt_ns": setup_tns,
        "hold_wns_tt_ns": hold_wns,
        "hold_tns_tt_ns": hold_tns,
        "fmax_tt_mhz": fmax_tt_mhz,
        "setup_wns_ss_ns": ss_wns,
        "setup_tns_ss_ns": ss_tns,
        "hold_wns_ss_ns": ss_hold,
        "fmax_ss_mhz": fmax_ss_mhz,
        "setup_wns_ff_ns": ff_wns,
        "hold_wns_ff_ns": ff_hold,
        "hold_tns_ff_ns": ff_hold_tns,
        "raw_summary": summary,
        "parasitic_source": "estimated_lef_rc (N551P6M_ecos.lef nominal layer RPERSQ/CPERSQDIST/EDGECAP; NOT foundry-calibrated signoff RCX)",
    }


def run_l1d_bank(period_ns: float = 4.000, threads: int = 4, reuse_synth: bool = False) -> dict:
    """Run 1: Real L1D Cache Bank (`mosaic_cache_bank` with `USE_ICS55_HARD_SRAM=1`,
    32x `ics55_ecos_sram_128x64_m4_vt2` data + 8x `ics55_ecos_sram_128x32_m4_ww` tag)."""
    name = "l1d_bank"
    top = "mosaic_cache_bank"
    work_dir = BUILD_ROOT / name
    out_dir = OUT_ROOT / name
    macros = ["ics55_ecos_sram_128x64_m4_vt2", "ics55_ecos_sram_128x32_m4_ww"]

    synth_v, yosys_log = run_yosys_synth(
        top=top,
        sv_files=[
            "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
            "rtl/core/lsu_cache/mosaic_cache_bank.sv",
        ],
        inc_dirs=["rtl/core"],
        params=[
            "-GBANK_SETS=128", "-GWAYS=4", "-GLINE_BYTES=64",
            "-GCPU_DATA_WIDTH=64", "-GADDR_WIDTH=64", "-GBANK_MSHRS=2",
            "-GID_WIDTH=4", "-GUSE_ICS55_HARD_SRAM=1", "-GUSE_ICS55_TAG_SRAM=1",
        ],
        macros=macros,
        work_dir=work_dir,
        abc_d_ps=1400,
        no_abc_buf=True,
        reuse_synth=reuse_synth,
    )

    # Build deterministic symmetric placement for all 40 macros:
    # Left wing (ways 0,1): 2 cols x 8 rows of 128x64 (298.83 x 42.535 um)
    # Center spine (tags + logic): 2 cols x 4 rows of 128x32 (164.43 x 42.535 um) at top & bottom,
    #   wide stdcell core island in center
    # Right wing (ways 2,3): 2 cols x 8 rows of 128x64 (298.83 x 42.535 um)
    # Back-to-back pairs: bottom macro R0 (pins down), 7.2 um back gap, top macro MX (pins up),
    # 30.6 um pin-to-pin routing channel!
    net_insts = parse_netlist_macros(synth_v)
    data_insts = sorted(k for k, v in net_insts.items() if v == "ics55_ecos_sram_128x64_m4_vt2")
    tag_insts = sorted(k for k, v in net_insts.items() if v == "ics55_ecos_sram_128x32_m4_ww")
    assert len(data_insts) == 32, f"Expected 32 data macros, got {len(data_insts)}"
    assert len(tag_insts) == 8, f"Expected 8 tag macros, got {len(tag_insts)}"

    # Core coordinates (generous 58 um pin channels & 51 um vertical channels for 0-overflow 40-macro routing):
    die_w, die_h = 1960.0, 706.0
    core_llx, core_lly, core_urx, core_ury = 20.0, 21.6, 1940.0, 673.2

    col_x = [40.0, 390.0, 1250.0, 1600.0]
    row_y = []
    row_orient = []
    for p in range(4):
        yb = round(54.0 + p * 154.8, 3)
        yt = round(yb + 54.0, 3)
        row_y.extend([yb, yt])
        row_orient.extend(["R0", "MX"])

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
    for idx, inst in enumerate(data_insts):
        way = idx // 8
        wd = idx % 8
        x = col_x[way]
        y = row_y[wd]
        ori = row_orient[wd]
        place_lines.append(f'place_sram_by_norm {{{inst}}} {x:.3f} {y:.3f} {ori}')

    # 8 tag macros: 4 ways x (lo, hi) -> place 4 on bottom pair (rows 0,1) and 4 on top pair (rows 6,7)
    tag_slots = [
        (760.0, row_y[0], "R0"), (1010.0, row_y[0], "R0"),
        (760.0, row_y[1], "MX"), (1010.0, row_y[1], "MX"),
        (760.0, row_y[6], "R0"), (1010.0, row_y[6], "R0"),
        (760.0, row_y[7], "MX"), (1010.0, row_y[7], "MX"),
    ]
    for inst, (tx, ty, tori) in zip(tag_insts, tag_slots):
        place_lines.append(f'place_sram_by_norm {{{inst}}} {tx:.3f} {ty:.3f} {tori}')

    sdc_txt = f"""create_clock -name core_clk -period {period_ns:.3f} [get_ports clk]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.050 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]
set non_clk_in [all_inputs -no_clocks]
set_input_delay  {period_ns * 0.15:.3f} -clock [get_clocks core_clk] $non_clk_in
set_output_delay {period_ns * 0.15:.3f} -clock [get_clocks core_clk] [all_outputs]
set_false_path -from [get_ports rst]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
"""
    (work_dir / f"{name}.sdc").write_text(sdc_txt)

    macro_lefs_tcl = "\n".join(f"read_lef {sram_container_paths(m)['lef']}" for m in macros)
    macro_libs_tt_tcl = "\n".join(f"read_liberty {sram_container_paths(m)['lib_tt']}" for m in macros)
    macro_libs_ss_tcl = "\n".join(f"read_liberty {sram_container_paths(m)['lib_ss']}" for m in macros)

    tcl = f"""set_thread_count {threads}
read_lef {C_TECH_LEF}
read_lef {C_SC_LEF}
{macro_lefs_tcl}
read_liberty {C_SC_LIB_TT}
{macro_libs_tt_tcl}
read_verilog /work/{top}_synth.v
link_design {top}
read_sdc /work/{name}.sdc

set_dont_use {{{OPENROAD_DONT_USE}}}

initialize_floorplan -die_area {{0 0 {die_w:.2f} {die_h:.2f}}} -core_area {{{core_llx:.2f} {core_lly:.2f} {core_urx:.2f} {core_ury:.2f}}} -site SC9T_site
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
global_placement -density 0.38 -routability_driven -timing_driven -pad_left 2 -pad_right 2
catch {{repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}}
catch {{repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}}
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

puts "=== STAGE: POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.050
repair_timing -hold  -hold_margin  0.040 -allow_setup_violations
detailed_placement

puts "=== STAGE: GLOBAL_ROUTE ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.50
set_global_routing_layer_adjustment MET2 0.20
set_global_routing_layer_adjustment MET3 0.15
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 20 -allow_congestion -verbose
estimate_parasitics -global_routing
if {{[sta::worst_slack -max] < 0.0 || [sta::worst_slack -min] < 0.040}} {{
  if {{[sta::worst_slack -max] < 0.0}} {{
    repair_timing -setup -setup_margin 0.050
  }}
  if {{[sta::worst_slack -min] < 0.040}} {{
    repair_timing -hold -hold_margin 0.040 -allow_setup_violations
  }}
  detailed_placement
  global_route -congestion_iterations 20 -allow_congestion
}}

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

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

puts "=== STAGE: EXPORT_AND_REPORTS ==="
catch {{write_guides /tmp/out/{name}.guide}}
write_db /tmp/out/{name}.odb
write_def /tmp/out/{name}.def
write_verilog /tmp/out/{name}_post_route.v

estimate_parasitics -global_routing

set fp [open /tmp/out/timing_setup_tt.rpt w]
set out [with_output_to_variable rpt_max {{report_checks -path_delay max -group_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp $rpt_max
close $fp

set fp [open /tmp/out/timing_hold_tt.rpt w]
set out [with_output_to_variable rpt_min {{report_checks -path_delay min -group_count 5 -digits 3}}]
puts $fp $rpt_min
close $fp

set fp [open /tmp/out/area.rpt w]
set out [with_output_to_variable rpt_area {{report_design_area}}]
puts $fp $rpt_area
set ninst [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  Instances: %d  FFs: %d  Nets: %d" {die_w} {die_h} [expr {{{die_w}*{die_h}/1e6}}] $ninst $nff $nnets]
close $fp

set fp [open /tmp/out/power_tt.rpt w]
set out [with_output_to_variable rpt_pwr {{report_power}}]
puts $fp $rpt_pwr
close $fp

set setup_wns [sta::worst_slack -max]
set setup_tns [sta::total_negative_slack -max]
set hold_wns  [sta::worst_slack -min]
set hold_tns  [sta::total_negative_slack -min]

puts [format "ICS55_SUMMARY design={name}|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" \
  $ninst $nff $nnets [expr {{{die_w}*{die_h}}}] $setup_wns $setup_tns $hold_wns $hold_tns]
"""

    ss_tcl = f"""puts "=== STAGE: SS_1P08V_125C_STA ==="
read_liberty {C_SC_LIB_SS}
{macro_libs_ss_tcl}
read_db /tmp/out/{name}.odb
read_sdc /work/{name}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
if {{[file exists /tmp/out/{name}.guide]}} {{
  catch {{read_guides /tmp/out/{name}.guide}}
}}
if {{[catch {{estimate_parasitics -global_routing}}]}} {{
  estimate_parasitics -placement
}}
set fp [open /tmp/out/timing_setup_ss.rpt w]
set out [with_output_to_variable rpt_ss_max {{report_checks -path_delay max -group_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp $rpt_ss_max
close $fp
set fp [open /tmp/out/timing_hold_ss.rpt w]
set out [with_output_to_variable rpt_ss_min {{report_checks -path_delay min -group_count 5 -digits 3}}]
puts $fp $rpt_ss_min
close $fp
set ss_setup_wns [sta::worst_slack -max]
set ss_setup_tns [sta::total_negative_slack -max]
set ss_hold_wns  [sta::worst_slack -min]
puts [format "ICS55_SS_SUMMARY ss_setup_wns=%.3f|ss_setup_tns=%.3f|ss_hold_wns=%.3f" $ss_setup_wns $ss_setup_tns $ss_hold_wns]
"""

    rc, log_txt = run_openroad_container(
        work_dir=work_dir,
        out_dir=out_dir,
        tcl_text=tcl,
        design_name=name,
        ss_tcl_text=ss_tcl,
        timeout_s=3600,
    )
    shutil.copy2(work_dir / f"{name}.sdc", out_dir / f"{name}.sdc")
    # Save compressed synth log for reproducibility
    (out_dir / "yosys_synth.log.gz").write_bytes(gzip.compress(yosys_log.read_bytes(), compresslevel=9))

    metrics = parse_pnr_metrics(log_txt, out_dir, period_ns)
    signoff = verify_3way_macro_signoff(
        expected_counts={
            "ics55_ecos_sram_128x64_m4_vt2": 32,
            "ics55_ecos_sram_128x32_m4_ww": 8,
        },
        forbidden_memory_map_arrays=["word_data_q", "way_tag_q"],
        netlist_v=synth_v,
        yosys_log=yosys_log,
        macro_rpt=out_dir / "macro_signoff.rpt",
        def_path=out_dir / f"{name}.def.xz",
        drc_count=metrics["drc_violations"],
        setup_wns_ns=metrics["setup_wns_tt_ns"],
        hold_wns_ns=metrics["hold_wns_tt_ns"],
        openroad_rc=rc,
        enforce_timing=True,
    )
    metrics["openroad_rc"] = rc
    metrics["macro_signoff_3way"] = signoff
    (out_dir / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(json.dumps({"l1d_bank_verdict": signoff["verdict"], "drc": metrics["drc_violations"],
                      "setup_wns_tt": metrics["setup_wns_tt_ns"], "hold_wns_tt": metrics["hold_wns_tt_ns"],
                      "fmax_tt_mhz": metrics["fmax_tt_mhz"], "fmax_ss_mhz": metrics["fmax_ss_mhz"],
                      "errors": signoff["errors"]}, indent=2))
    if signoff["verdict"] != "PASS":
        raise RuntimeError(f"l1d_bank failed signoff: {signoff['errors']}")
    return metrics


def run_tlb(
    period_ns: float = 5.500,
    threads: int = 4,
    reuse_synth: bool = False,
    tlb_sets: int = 16,
    run_name: str = "tlb",
) -> dict:
    """Run 2: Real `mosaic_tlb` (Sv48/Sv48x4/PG16K + PTW + PTW2) on ICsprout55 v2."""
    name = run_name
    top = "mosaic_tlb"
    work_dir = BUILD_ROOT / name
    out_dir = OUT_ROOT / name
    sku_rtl = BUILD_ROOT / "sku_W4_STD_PROD" / "rtl"
    if not (sku_rtl / "mosaic_cfg_pkg.svh").is_file():
        subprocess.run(
            ["python3", "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
             "--sku", "W4_STD_PROD", "--out", str(BUILD_ROOT / "sku_W4_STD_PROD")],
            cwd=str(REPO_ROOT), check=True,
        )

    synth_v, yosys_log = run_yosys_synth(
        top=top,
        sv_files=[
            "rtl/common/mosaic_pkg.sv",
            "rtl/core/mmu/mosaic_pmp.sv",
            "rtl/core/mmu/mosaic_ptw.sv",
            "rtl/core/mmu/mosaic_ptw2.sv",
            "rtl/core/mmu/mosaic_tlb.sv",
        ],
        inc_dirs=[str(sku_rtl), "rtl/core"],
        params=["-GENABLE_PG16K=1", "-GPMP_IN_TLB_EN=0", f"-GTLB_SETS={tlb_sets}", "-GTLB_WAYS=4"],
        macros=[],
        work_dir=work_dir,
        abc_d_ps=2000,
        no_abc_buf=True,
        reuse_synth=reuse_synth,
    )

    # Parse Yosys stdcell area to size die for 0-DRC pin-density headroom
    # (64-entry FF-CAM has 155k stdcells & 143k nets -> ~21% initial util avoids MET2/3 shorts!)
    log_s = yosys_log.read_text(errors="replace")
    m_area = re.search(r"Chip area for module.*:\s+([\d.]+)", log_s)
    cell_area = float(m_area.group(1)) if m_area else 160000.0
    init_util = 0.21 if tlb_sets >= 16 else 0.28
    side_area = (cell_area / init_util) ** 0.5
    core_side = max(side_area, 540.0)
    # Snap to 1.8 um row height
    core_side = round((int(core_side / 1.8) + 1) * 1.8, 2)
    die_side = round(core_side + 24.0, 2)
    print(f"[{name}] sets={tlb_sets} (entries={tlb_sets*4}) Yosys cell_area={cell_area:.1f} um^2 -> core={core_side}x{core_side} um, die={die_side}x{die_side} um")

    sdc_txt = f"""create_clock -name core_clk -period {period_ns:.3f} [get_ports clk]
set_clock_uncertainty -setup 0.150 [get_clocks core_clk]
set_clock_uncertainty -hold  0.050 [get_clocks core_clk]
set_clock_transition 0.100 [get_clocks core_clk]
set non_clk_in [all_inputs -no_clocks]
set_input_delay  {period_ns * 0.15:.3f} -clock [get_clocks core_clk] $non_clk_in
set_output_delay {period_ns * 0.15:.3f} -clock [get_clocks core_clk] [all_outputs]
set_false_path -from [get_ports rst]
set_max_transition 0.450 [current_design]
set_max_fanout 16 [current_design]
"""
    (work_dir / f"{name}.sdc").write_text(sdc_txt)

    tcl = f"""set_thread_count {threads}
read_lef {C_TECH_LEF}
read_lef {C_SC_LEF}
read_liberty {C_SC_LIB_TT}
read_verilog /work/{top}_synth.v
link_design {top}
read_sdc /work/{name}.sdc

set_dont_use {{{OPENROAD_DONT_USE}}}

initialize_floorplan -die_area {{0 0 {die_side:.2f} {die_side:.2f}}} -core_area {{12.0 12.0 {core_side + 12.0:.2f} {core_side + 12.0:.2f}}} -site SC9T_site
{ICS55_TRACKS_AND_RC_TCL}

tapcell -distance 25 -tapcell_master TAPX1_9TSVT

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
pdngen

puts "=== STAGE: IO_PINS ==="
place_pins -hor_layers {{MET3 MET5}} -ver_layers {{MET2 MET4}}

puts "=== STAGE: PLACEMENT ==="
global_placement -density 0.28 -routability_driven -timing_driven -pad_left 3 -pad_right 3
catch {{repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}}
catch {{repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}}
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

puts "=== STAGE: POST_CTS_REPAIR ==="
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.050
repair_timing -hold  -hold_margin  0.040 -allow_setup_violations
detailed_placement

puts "=== STAGE: GLOBAL_ROUTE ==="
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.55
set_global_routing_layer_adjustment MET2 0.45
set_global_routing_layer_adjustment MET3 0.35
set_global_routing_layer_adjustment MET4 0.15
set_global_routing_layer_adjustment MET5 0.10
set_global_routing_layer_adjustment T4M2 0.05
global_route -congestion_iterations 30 -allow_congestion -verbose
estimate_parasitics -global_routing
if {{[sta::worst_slack -max] < 0.0 || [sta::worst_slack -min] < 0.040}} {{
  if {{[sta::worst_slack -max] < 0.0}} {{
    repair_timing -setup -setup_margin 0.050
  }}
  if {{[sta::worst_slack -min] < 0.040}} {{
    repair_timing -hold -hold_margin 0.040 -allow_setup_violations
  }}
  detailed_placement
  global_route -congestion_iterations 30 -allow_congestion
}}

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

filler_placement {{{FILL_CELLS}}}
check_placement -verbose

set block [ord::get_db_block]
catch {{write_guides /tmp/out/{name}.guide}}
write_db /tmp/out/{name}.odb
write_def /tmp/out/{name}.def
write_verilog /tmp/out/{name}_post_route.v

estimate_parasitics -global_routing

set fp [open /tmp/out/timing_setup_tt.rpt w]
set out [with_output_to_variable rpt_max {{report_checks -path_delay max -group_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp $rpt_max
close $fp

set fp [open /tmp/out/timing_hold_tt.rpt w]
set out [with_output_to_variable rpt_min {{report_checks -path_delay min -group_count 5 -digits 3}}]
puts $fp $rpt_min
close $fp

set fp [open /tmp/out/area.rpt w]
set out [with_output_to_variable rpt_area {{report_design_area}}]
puts $fp $rpt_area
set ninst [llength [$block getInsts]]
set nff [llength [all_registers]]
set nnets [llength [$block getNets]]
puts $fp [format "Die: %.2f x %.2f um (%.4f mm^2)  Instances: %d  FFs: %d  Nets: %d" {die_side} {die_side} [expr {{{die_side}*{die_side}/1e6}}] $ninst $nff $nnets]
close $fp

set fp [open /tmp/out/power_tt.rpt w]
set out [with_output_to_variable rpt_pwr {{report_power}}]
puts $fp $rpt_pwr
close $fp

set setup_wns [sta::worst_slack -max]
set setup_tns [sta::total_negative_slack -max]
set hold_wns  [sta::worst_slack -min]
set hold_tns  [sta::total_negative_slack -min]

puts [format "ICS55_SUMMARY design={name}|ninst=%d|nff=%d|nnets=%d|die_um2=%.1f|setup_wns=%.3f|setup_tns=%.3f|hold_wns=%.3f|hold_tns=%.3f" \
  $ninst $nff $nnets [expr {{{die_side}*{die_side}}}] $setup_wns $setup_tns $hold_wns $hold_tns]
"""
    ss_tcl = f"""puts "=== STAGE: SS_1P08V_125C_STA ==="
read_liberty {C_SC_LIB_SS}
read_db /tmp/out/{name}.odb
read_sdc /work/{name}.sdc
{ICS55_RC_ONLY_TCL}
set_propagated_clock [all_clocks]
if {{[file exists /tmp/out/{name}.guide]}} {{
  catch {{read_guides /tmp/out/{name}.guide}}
}}
if {{[catch {{estimate_parasitics -global_routing}}]}} {{
  estimate_parasitics -placement
}}
set fp [open /tmp/out/timing_setup_ss.rpt w]
set out [with_output_to_variable rpt_ss_max {{report_checks -path_delay max -group_count 5 -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp $rpt_ss_max
close $fp
set fp [open /tmp/out/timing_hold_ss.rpt w]
set out [with_output_to_variable rpt_ss_min {{report_checks -path_delay min -group_count 5 -digits 3}}]
puts $fp $rpt_ss_min
close $fp
set ss_setup_wns [sta::worst_slack -max]
set ss_setup_tns [sta::total_negative_slack -max]
set ss_hold_wns  [sta::worst_slack -min]
puts [format "ICS55_SS_SUMMARY ss_setup_wns=%.3f|ss_setup_tns=%.3f|ss_hold_wns=%.3f" $ss_setup_wns $ss_setup_tns $ss_hold_wns]
"""
    rc, log_txt = run_openroad_container(
        work_dir=work_dir,
        out_dir=out_dir,
        tcl_text=tcl,
        design_name=name,
        ss_tcl_text=ss_tcl,
        timeout_s=3600,
    )
    shutil.copy2(work_dir / f"{name}.sdc", out_dir / f"{name}.sdc")
    (out_dir / "yosys_synth.log.gz").write_bytes(gzip.compress(yosys_log.read_bytes(), compresslevel=9))

    metrics = parse_pnr_metrics(log_txt, out_dir, period_ns)
    metrics["openroad_rc"] = rc
    metrics["yosys_cell_area_um2"] = round(cell_area, 2)
    fmax_ss = metrics["fmax_ss_mhz"] or 0.0
    metrics["l1_l2_stlb_assessment"] = {
        "closes_250mhz_tt": (metrics["fmax_tt_mhz"] or 0.0) >= 250.0,
        "closes_200mhz_ss": fmax_ss >= 200.0,
        "recommendation": (
            "64-entry flat FF-CAM closes 55nm timing cleanly at target corner."
            if fmax_ss >= 200.0
            else "64-entry flat FF-CAM is timing/area-heavy at SS 1.08V 125C; split into 16-entry FF-CAM L1-TLB + 256-entry SRAM L2-STLB (ics55_ecos_sram_256x64_m4_ww + 256x32_m4_lp) for >250 MHz 55nm SS closure."
        ),
    }
    (out_dir / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(json.dumps({"tlb_rc": rc, "drc": metrics["drc_violations"],
                      "setup_wns_tt": metrics["setup_wns_tt_ns"], "hold_wns_tt": metrics["hold_wns_tt_ns"],
                      "fmax_tt_mhz": metrics["fmax_tt_mhz"], "fmax_ss_mhz": metrics["fmax_ss_mhz"],
                      "recommendation": metrics["l1_l2_stlb_assessment"]["recommendation"]}, indent=2))
    if rc != 0 or (metrics["drc_violations"] is not None and metrics["drc_violations"] > 0):
        raise RuntimeError(f"TLB PnR failed (rc={rc}, drc={metrics['drc_violations']})")
    return metrics


def run_negative_controls() -> dict:
    """Mandatory Fail-Closed Remove-Macro & Failure Negative Controls."""
    print("=== RUNNING MANDATORY FAIL-CLOSED NEGATIVE CONTROLS ===")
    l1d_dir = OUT_ROOT / "l1d_bank"
    l1d_work = BUILD_ROOT / "l1d_bank"
    assert (l1d_work / "mosaic_cache_bank_synth.v").is_file(), "Run --target l1d_bank first!"

    results = {}

    # Neg-Ctrl 1: REAL Yosys synthesis with macro binding REMOVED (`USE_ICS55_HARD_SRAM=0`)!
    nc1_work = BUILD_ROOT / "neg_ctrl_remove_macro"
    nc1_work.mkdir(parents=True, exist_ok=True)
    ys_nc1 = nc1_work / "synth_nomacro.ys"
    yosys_lib = ensure_yosys_filtered_lib()
    ys_nc1.write_text(f"""read_liberty -lib {yosys_lib}
read_slang --std 1800-2017 --single-unit -Irtl/core -GBANK_SETS=128 -GWAYS=4 -GLINE_BYTES=64 -GCPU_DATA_WIDTH=64 -GADDR_WIDTH=64 -GUSE_ICS55_HARD_SRAM=0 --top mosaic_cache_bank rtl/core/lsu_cache/mosaic_cache_bank.sv
hierarchy -check -top mosaic_cache_bank
proc; opt_expr; opt_clean; flatten; memory -nomap; memory_map
stat
write_verilog -noattr -noexpr -nohex -nodec {nc1_work / 'nomacro.v'}
""")
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    r1 = subprocess.run(["yosys", "-m", SLANG_SO, "-s", str(ys_nc1)],
                        cwd=str(REPO_ROOT), env=env, capture_output=True, text=True)
    nc1_log = nc1_work / "yosys_nomacro.log"
    nc1_log.write_text(r1.stdout + r1.stderr)
    res1 = verify_3way_macro_signoff(
        expected_counts={"ics55_ecos_sram_128x64_m4_vt2": 32, "ics55_ecos_sram_128x32_m4_ww": 8},
        forbidden_memory_map_arrays=["word_data_q", "way_tag_q"],
        netlist_v=nc1_work / "nomacro.v",
        yosys_log=nc1_log,
        macro_rpt=nc1_work / "empty_macro_signoff.rpt",
        drc_count=0,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )
    results["remove_macro_binding"] = {
        "caught": res1["verdict"] == "FAIL",
        "errors": res1["errors"],
        "forbidden_memory_map_count": len(res1["evidence_2_forbidden_memory_map_hits"]),
    }

    # Neg-Ctrl 2: Mutated macro_signoff.rpt missing 1 MACRO_INST vs clean netlist
    nc2_rpt = nc1_work / "mutated_missing_1_macro.rpt"
    orig_macro_lines = [l for l in (l1d_dir / "macro_signoff.rpt").read_text().splitlines() if l.startswith("MACRO_INST ")]
    nc2_rpt.write_text("\n".join(orig_macro_lines[:-1]) + "\n")
    res2 = verify_3way_macro_signoff(
        expected_counts={"ics55_ecos_sram_128x64_m4_vt2": 32, "ics55_ecos_sram_128x32_m4_ww": 8},
        forbidden_memory_map_arrays=["word_data_q", "way_tag_q"],
        netlist_v=l1d_work / "mosaic_cache_bank_synth.v",
        yosys_log=l1d_work / "yosys_synth.log",
        macro_rpt=nc2_rpt,
        drc_count=0,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )
    results["netlist_vs_odb_count_mismatch"] = {
        "caught": res2["verdict"] == "FAIL",
        "errors": res2["errors"],
    }

    # Neg-Ctrl 5: Overlapping macro coordinates injected into macro_signoff.rpt
    nc5_rpt = nc1_work / "mutated_overlap_macro.rpt"
    ov_lines = list(orig_macro_lines)
    p0 = ov_lines[0].split()
    p1 = ov_lines[1].split()
    p1[3], p1[4] = p0[3], p0[4]  # force macro 1 onto macro 0 coordinates
    ov_lines[1] = " ".join(p1)
    nc5_rpt.write_text("\n".join(ov_lines) + "\n")
    res5 = verify_3way_macro_signoff(
        expected_counts={"ics55_ecos_sram_128x64_m4_vt2": 32, "ics55_ecos_sram_128x32_m4_ww": 8},
        forbidden_memory_map_arrays=["word_data_q", "way_tag_q"],
        netlist_v=l1d_work / "mosaic_cache_bank_synth.v",
        yosys_log=l1d_work / "yosys_synth.log",
        macro_rpt=nc5_rpt,
        drc_count=0,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )
    results["macro_bbox_overlap"] = {
        "caught": res5["verdict"] == "FAIL" and res5["overlap_pairs"] > 0,
        "overlap_pairs": res5["overlap_pairs"],
        "errors": res5["errors"],
    }

    # Neg-Ctrl 3: DRC > 0
    res3 = verify_3way_macro_signoff(
        expected_counts={"ics55_ecos_sram_128x64_m4_vt2": 32, "ics55_ecos_sram_128x32_m4_ww": 8},
        forbidden_memory_map_arrays=["word_data_q", "way_tag_q"],
        netlist_v=l1d_work / "mosaic_cache_bank_synth.v",
        yosys_log=l1d_work / "yosys_synth.log",
        macro_rpt=l1d_dir / "macro_signoff.rpt",
        drc_count=3,
        setup_wns_ns=0.5,
        hold_wns_ns=0.1,
        openroad_rc=0,
    )
    results["drc_nonzero"] = {"caught": res3["verdict"] == "FAIL", "errors": res3["errors"]}

    # Neg-Ctrl 4: Negative setup WNS & non-zero OpenROAD RC
    res4 = verify_3way_macro_signoff(
        expected_counts={"ics55_ecos_sram_128x64_m4_vt2": 32, "ics55_ecos_sram_128x32_m4_ww": 8},
        forbidden_memory_map_arrays=["word_data_q", "way_tag_q"],
        netlist_v=l1d_work / "mosaic_cache_bank_synth.v",
        yosys_log=l1d_work / "yosys_synth.log",
        macro_rpt=l1d_dir / "macro_signoff.rpt",
        drc_count=0,
        setup_wns_ns=-0.250,
        hold_wns_ns=0.1,
        openroad_rc=1,
    )
    results["negative_wns_and_openroad_rc"] = {"caught": res4["verdict"] == "FAIL", "errors": res4["errors"]}

    all_caught = all(v["caught"] for v in results.values())
    out = {"verdict": "PASS" if all_caught else "FAIL", "controls": results}
    (OUT_ROOT / "neg_controls_report.json").write_text(json.dumps(out, indent=2) + "\n")
    print(json.dumps(out, indent=2))
    if not all_caught:
        raise RuntimeError("One or more negative controls failed to trigger FAIL!")
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", choices=["l1d_bank", "tlb", "tlb_l1_16", "all"], default="all")
    ap.add_argument("--period-l1d", type=float, default=4.000)
    ap.add_argument("--period-tlb", type=float, default=5.500)
    ap.add_argument("--threads", type=int, default=4)
    ap.add_argument("--reuse-synth", action="store_true")
    ap.add_argument("--test-neg-controls", action="store_true")
    args = ap.parse_args()

    if args.test_neg_controls:
        run_negative_controls()
        return 0
    if args.target in ("l1d_bank", "all"):
        run_l1d_bank(period_ns=args.period_l1d, threads=args.threads, reuse_synth=args.reuse_synth)
    if args.target in ("tlb", "all"):
        run_tlb(period_ns=args.period_tlb, threads=args.threads, reuse_synth=args.reuse_synth, tlb_sets=16, run_name="tlb")
    if args.target == "tlb_l1_16":
        run_tlb(period_ns=args.period_tlb, threads=args.threads, reuse_synth=args.reuse_synth, tlb_sets=4, run_name="tlb_l1_16")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        sys.exit(1)
