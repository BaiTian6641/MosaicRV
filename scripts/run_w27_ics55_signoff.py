#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Wave 27 Phase 27.4B — ICsprout55 v2 (55 nm 9T SVT/LVT/HVT + ECOS Hard SRAM)
Silicon Signoff, 4-Corner OpenSTA/OpenROAD PnR A/B & Scorecard Closure Driver.

Stages:
  1. `block-a-uoc`  : Standalone `mosaic_chimera_uop_cache` (`512x4`, `8x 256x128_m4`)
                      Post-GRT OpenROAD PnR (Place -> CTS -> Post-CTS Repair -> GRT ->
                      Post-GRT Repair -> SPEF) + 4-corner OpenSTA (`TT/SS/FF/FF_HOT`)
                      for BOTH `UOC_WAY4_HI_XOR_EN=0` and `UOC_WAY4_HI_XOR_EN=1`.
  2. `block-a-fe`   : Full 20-macro `mosaic_chimera_v25_fe` (`8x 256x128_m4 +
                      12x 256x64_m4_ww`, exact Wave 26 `16.6 ns` SDC & matched controls)
                      Post-GRT OpenROAD PnR + 4-corner OpenSTA (`TT/SS/FF/FF_HOT`) +
                      SS negative-endpoint census for BOTH `XOR=0` and `XOR=1` (direct
                      iso-stage comparison against Wave 26 `-0.3236 ns` / `166` endpoints).
  3. `synth-cores`  : Parallel host Yosys `read_slang` (`OMP_NUM_THREADS=1`) 55 nm
                      `ICsprout55_9TSVT` + hard-SRAM synthesis & hierarchical census for
                      all W4 (`I64/D64 WCB=0`, `I64/D64 WCB=1`, `I32/D64`, `I32/D32 2W`,
                      `W4 Native P0 no-TL0`), W8 Pod (`WCB=0/REM=0`, `WCB=1/REM=0`,
                      `WCB=0/REM=1`), `W2_CHIMERA_MCU`, and 256 KiB `mosaic_l2_coh_dir`.
  4. `block-b-c-sta`: OpenROAD Post-GRT SPEF + logical-fanout-buffered (`repair_design`)
                      4-corner OpenSTA (`TT/SS/FF/FF_HOT`) & OpenSTA `report_power` on
                      Wave 27 changed & core-limiting blocks (`mosaic_wcb` dual-snoop,
                      `mosaic_mshr` `256x4` vs `256x2`, `mosaic_cache_bank` `128x4` vs
                      `128x2`, `mosaic_l2_bank`, `mosaic_chimera_nano_mcu_fe`, and W4/W8/W2
                      critical core execution/LSQ/dispatch/rename/ROB/TLB/VPU submodules).

Parasitic & Signoff Disclosures:
  - All 55 nm STA & power use `estimated_lef_rc` from `N551P6M_ecos.lef` (NOT calibrated
    foundry signoff RCX). Every row tags its exact physical stage (`post_grt_spef`,
    `post_synth_buffered_repair_design`, or `post_synth_hier_census`).
  - All leakage totals sum all 3 Liberty rails (`VDD + VNW + VPW`) across `TT/SS/FF/FF_HOT`.
  - Zero `set_false_path` anywhere; zero commercial EDA names.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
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
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
OMNI_PNR_DIR = REPO_ROOT / "products" / "w4_chimera_mpu" / "pnr" / "icsprout55_chimera_omni"
sys.path.insert(0, str(OMNI_PNR_DIR))
import common_ics55 as c  # noqa: E402
import run_chimera_omni_top_pnr as top_pnr  # noqa: E402

BUILD_DIR = REPO_ROOT / "build" / "w27_phase274b_ics55"
OPENROAD_BIN = "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad"
CORNERS_4 = ("tt", "ss", "ff", "ff_hot")

ALL_SRAM_MACROS = sorted(c.MACRO_SPECS.keys())


def write_json_atomic(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n")
    tmp.replace(path)


def run_docker_openroad_batch(
    *,
    work_dir: Path,
    out_dir: Path,
    shell_script: str,
    timeout_s: int = 7200,
    tag: str = "openroad",
) -> tuple[int, str]:
    """Run ONE sequential OpenROAD/OpenSTA Docker container via mosaic-rosetta (`--rm`)."""
    out_dir.mkdir(parents=True, exist_ok=True)
    wrapped = f"""set -uo pipefail
mkdir -p /tmp/out
_W27_RC=0
(
set -euo pipefail
{shell_script}
) || _W27_RC=$?
if [ $_W27_RC -ne 0 ] && [ -f /tmp/out/openroad.log ]; then
  echo "=== OPENROAD LOG TAIL (rc=$_W27_RC) ===" >&2
  tail -n 100 /tmp/out/openroad.log >&2
fi
echo "W27_CONTAINER_RC=$_W27_RC" >&2
echo '===TAR_BEGIN==='
tar -cf - -C /tmp/out .
exit $_W27_RC
"""
    cmd = c.docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "--tmpfs", "/tmp:rw,exec,size=8g",
        "-v", f"{work_dir}:/work:ro",
        "-v", f"{c.PDK_HOST}:/pdk:ro",
        c.ORFS_IMAGE,
        "bash", "-c",
        wrapped,
    ]
    print(f"[docker:{tag}] Starting OpenROAD container...", flush=True)
    t0 = time.monotonic()
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout_s)
    dt = time.monotonic() - t0
    marker = b"===TAR_BEGIN===\n"
    idx = p.stdout.find(marker)
    if idx >= 0:
        with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
            tf.write(p.stdout[idx + len(marker):])
            tmp_tar = tf.name
        try:
            with tarfile.open(tmp_tar, "r:") as tar:
                tar.extractall(out_dir, filter="data")
        finally:
            os.unlink(tmp_tar)
    if p.returncode != 0 or idx < 0:
        err_tail = (p.stdout[:idx] if idx >= 0 else p.stdout)[-2000:].decode("utf-8", "replace")
        err_stderr = p.stderr[-4000:].decode("utf-8", "replace")
        raise RuntimeError(
            f"[docker:{tag}] Failed (rc={p.returncode}, {dt:.1f}s):\nSTDOUT:\n{err_tail}\nSTDERR:\n{err_stderr}"
        )
    pre_stdout = p.stdout[:idx].decode("utf-8", "replace")
    print(f"[docker:{tag}] Completed in {dt:.1f}s", flush=True)
    return p.returncode, pre_stdout


def parse_sta_corner_outputs(
    *,
    out_dir: Path,
    corner: str,
    period_ns: float,
    log_txt: str,
    prefix: str = "W27_STA",
) -> dict[str, Any]:
    tag = corner.lower()
    upper = corner.upper()
    m = re.search(
        rf"{prefix}_{upper}\s+setup_wns=([0-9eE.+-]+)\|setup_tns=([0-9eE.+-]+)\|hold_wns=([0-9eE.+-]+)\|hold_tns=([0-9eE.+-]+)\|neg_setup_eps=(\d+)\|neg_hold_eps=(\d+)",
        log_txt,
    )
    swns = float(m.group(1)) if m else None
    stns = float(m.group(2)) if m else None
    hwns = float(m.group(3)) if m else None
    htns = float(m.group(4)) if m else None
    neg_seps = int(m.group(5)) if m else None
    neg_heps = int(m.group(6)) if m else None

    setup_rpt = out_dir / f"timing_setup_{tag}.rpt"
    hold_rpt = out_dir / f"timing_hold_{tag}.rpt"
    pwr_rpt = out_dir / f"power_{tag}.rpt"

    top_all = c.parse_timing_paths(setup_rpt, limit=5, section="all")
    top_r2r = c.parse_timing_paths(setup_rpt, limit=5, section="reg2reg")
    r2r_wns = top_r2r[0]["slack_ns"] if top_r2r else None

    fmax_all = round(1000.0 / (period_ns - swns), 2) if (swns is not None and (period_ns - swns) > 0) else None
    fmax_r2r = round(1000.0 / (period_ns - r2r_wns), 2) if (r2r_wns is not None and (period_ns - r2r_wns) > 0) else None

    pwr = c.parse_opensta_power(pwr_rpt)

    neg_ep_families: dict[str, int] = {}
    neg_rpt = out_dir / f"negative_setup_{tag}.rpt"
    if neg_rpt.is_file():
        for ln in neg_rpt.read_text(errors="replace").splitlines():
            mm = re.search(r"^\s*\S+\s+\S+\s+\S+\s+\S+\s+\S+\s+(-?[0-9.]+)\s+\(VIOLATED\)\s+(\S+)", ln)
            if not mm:
                mm = re.search(r"^\s*([A-Za-z0-9_.\[\]/\\]+)\s+.*\(VIOLATED\)", ln)
                if mm:
                    ep = mm.group(1).split("[")[0]
                    neg_ep_families[ep] = neg_ep_families.get(ep, 0) + 1
            else:
                ep = mm.group(2).split("[")[0]
                neg_ep_families[ep] = neg_ep_families.get(ep, 0) + 1

    return {
        "setup_wns_ns": round(swns, 4) if swns is not None else None,
        "setup_tns_ns": round(stns, 4) if stns is not None else None,
        "hold_wns_ns": round(hwns, 4) if hwns is not None else None,
        "hold_tns_ns": round(htns, 4) if htns is not None else None,
        "neg_setup_endpoints": neg_seps,
        "neg_hold_endpoints": neg_heps,
        "reg2reg_setup_wns_ns": round(r2r_wns, 4) if r2r_wns is not None else None,
        "fmax_all_io_mhz": fmax_all,
        "fmax_reg2reg_mhz": fmax_r2r,
        "opensta_power_vdd": pwr,
        "top_5_all_io_paths": top_all,
        "top_5_reg2reg_paths": top_r2r,
        "top_neg_endpoint_families": dict(sorted(neg_ep_families.items(), key=lambda kv: -kv[1])[:12]),
    }


def enrich_4corner_power(corners_dict: dict[str, Any], phys_leak: dict[str, Any]) -> None:
    lbc = phys_leak.get("leakage_by_corner", {})
    for ck in CORNERS_4:
        cdict = corners_dict.get(ck)
        lk = lbc.get(ck)
        if not isinstance(cdict, dict) or not isinstance(lk, dict):
            continue
        all_lk_mw = round(lk["total_leak_all_rails_uw"] / 1000.0, 5)
        vdd_lk_mw = round(lk["total_leak_vdd_uw"] / 1000.0, 5)
        vnw_lk_mw = round(lk["stdcell_leak_vnw_uw"] / 1000.0, 5)
        vpw_lk_mw = round(lk["stdcell_leak_vpw_uw"] / 1000.0, 5)
        cdict["leakage_3rail_mw"] = {
            "vdd_mw": vdd_lk_mw,
            "vnw_mw": vnw_lk_mw,
            "vpw_mw": vpw_lk_mw,
            "all_rails_mw": all_lk_mw,
            "sram_vdd_mw": round(lk["sram_leak_vdd_uw"] / 1000.0, 5),
            "vnw_share_stdcell_pct": lk["vnw_share_of_stdcell_pct"],
        }
        pwr = cdict.get("opensta_power_vdd")
        if isinstance(pwr, dict):
            dyn_mw = round(float(pwr["internal_mw"]) + float(pwr["switching_mw"]), 4)
            cdict["power_summary_mw"] = {
                "internal_mw": pwr["internal_mw"],
                "switching_mw": pwr["switching_mw"],
                "dynamic_mw": dyn_mw,
                "leakage_vdd_opensta_mw": pwr["leakage_vdd_mw"],
                "leakage_all_rails_mw": all_lk_mw,
                "total_vdd_only_mw": pwr["total_mw"],
                "total_all_rails_mw": round(dyn_mw + all_lk_mw, 4),
            }


def build_4corner_odb_sta_tcl(
    *,
    design_name: str,
    corner: str,
    macros: list[str],
    period_ns: float,
    multi_vt: bool = True,
    use_spef: bool = True,
    propagated_clock: bool = True,
    odb_rel: str = "/tmp/out/grt.odb",
    spef_rel: str = "/tmp/out/grt.spef",
    sdc_rel: str | None = None,
) -> str:
    tag = corner.lower()
    upper = corner.upper()
    vts = c.VTS if multi_vt else ("SVT",)
    sc_libs = "\n".join(f"read_liberty {c.std_container_lib(vt, corner)}" for vt in vts)
    macro_libs = "\n".join(f"read_liberty {c.sram_container_paths(m)[f'lib_{corner}']}" for m in macros)
    sdc_path = sdc_rel or f"/work/{design_name}.sdc"
    clk_line = "set_propagated_clock [all_clocks]" if propagated_clock else ""
    para_block = (
        f"""set _spefs [glob -nocomplain {spef_rel} /tmp/out/grt_ss.spef /tmp/out/grt.spef /work/grt_ss.spef /work/grt.spef]
if {{[llength $_spefs] == 0}} {{ error "Missing GRT SPEF file" }}
puts "W27_READ_SPEF [lindex $_spefs 0]"
read_spef [lindex $_spefs 0]
report_parasitic_annotation
"""
        if use_spef
        else "# Logical-fanout-buffered post-repair_design STA (unplaced cells; no unplaced origin-to-macro Manhattan wire artifact)\n"
    )
    census_block = ""
    if corner == "tt":
        census_block = """
set mc [open /tmp/out/leaf_counts.tsv w]
array set _mc {}
foreach inst [[ord::get_db_block] getInsts] {
  set mname [[$inst getMaster] getName]
  if {[info exists _mc($mname)]} { incr _mc($mname) } else { set _mc($mname) 1 }
}
foreach mname [lsort [array names _mc]] {
  puts $mc "$mname\\t$_mc($mname)"
}
close $mc
"""
    return f"""puts "=== STAGE: W27_{upper}_STA ==="
set_thread_count 4
{sc_libs}
{macro_libs}
read_db {odb_rel}
read_sdc {sdc_path}
{c.ICS55_RC_ONLY_TCL}
{clk_line}
{para_block}
{census_block}
set fp [open /tmp/out/timing_setup_{tag}.rpt w]
with_output_to_variable r_max {{report_checks -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 4}}
puts $fp $r_max
puts $fp "\\n=== REG2REG MAX ({upper}, period={period_ns:.3f}ns) ==="
with_output_to_variable r_r2r {{report_checks -from [all_registers] -to [all_registers] -path_delay max -group_path_count 5 -fields {{slew cap input_pins fanout}} -digits 4}}
puts $fp $r_r2r
close $fp

set fp [open /tmp/out/timing_hold_{tag}.rpt w]
with_output_to_variable r_min {{report_checks -path_delay min -group_path_count 5 -digits 4}}
puts $fp $r_min
puts $fp "\\n=== REG2REG MIN ({upper} HOLD) ==="
with_output_to_variable r_r2r_min {{report_checks -from [all_registers] -to [all_registers] -path_delay min -group_path_count 3 -digits 4}}
puts $fp $r_r2r_min
close $fp

set fp [open /tmp/out/power_{tag}.rpt w]
with_output_to_variable r_pwr {{report_power}}
puts $fp $r_pwr
close $fp

set neg_seps [sta::endpoint_violation_count max]
set neg_heps [sta::endpoint_violation_count min]
if {{$neg_seps > 0}} {{
  set fp_n [open /tmp/out/negative_setup_{tag}.rpt w]
  with_output_to_variable r_neg {{report_checks -path_delay max -slack_max 0 -group_path_count 32 -endpoint_path_count 1 -format end -digits 4}}
  puts $fp_n $r_neg
  close $fp_n
}}
set swns [sta::worst_slack -max]
set stns [sta::total_negative_slack -max]
set hwns [sta::worst_slack -min]
set htns [sta::total_negative_slack -min]
puts [format "W27_STA_{upper} setup_wns=%.4f|setup_tns=%.4f|hold_wns=%.4f|hold_tns=%.4f|neg_setup_eps=%d|neg_hold_eps=%d" $swns $stns $hwns $htns $neg_seps $neg_heps]
"""


def load_leaf_counts_tsv(path: Path) -> Counter:
    counts: Counter = Counter()
    for ln in path.read_text(errors="replace").splitlines():
        if "\t" in ln:
            m, cnt = ln.split("\t", 1)
            counts[m.strip()] += int(cnt.strip())
    return counts


# ============================================================================
# STAGE 1: BLOCK A1 — Standalone `mosaic_chimera_uop_cache` 512x4 Hard-SRAM
#          Post-GRT OpenROAD PnR + 4-Corner OpenSTA (`XOR=0` vs `XOR=1`)
# ============================================================================
def run_block_a_uoc(threads: int = 6, resume: bool = False) -> dict[str, Any]:
    stage_dir = BUILD_DIR / "block_a_uoc"
    stage_dir.mkdir(parents=True, exist_ok=True)
    res_json = stage_dir / "block_a_uoc_results.json"
    if resume and res_json.is_file():
        print(f"[block-a-uoc] Reusing {res_json}", flush=True)
        return json.loads(res_json.read_text())

    sku_rtl = c.ensure_sku_manifest("W4_STD_PROD")
    ylib = c.ensure_yosys_filtered_lib(BUILD_DIR / "cache")
    db = c.load_leakage_area_db(["ics55_ecos_sram_256x128_m4"], cache_dir=BUILD_DIR / "cache")

    macros = ["ics55_ecos_sram_256x128_m4"]
    period_ns = 7.000
    abc_d_ps = 2200
    die_w, die_h = 1800.0, 1296.0
    core_box = (20.0, 21.6, 1780.0, 1274.4)
    col_x = [40.0, 1192.0]
    row_specs = [(64.8, "R0"), (131.4, "MX"), (1098.0, "R0"), (1164.6, "MX")]
    forbidden_arrays = ["hdr_mem_q", "lane0_mem_q", "lane1_mem_q", "lane2_mem_q", "lane3_mem_q"]

    variants = {
        "uoc_xor0": {"xor_en": 0, "label": "Wave 27 002ec0db UOC 512x4 HARD_SRAM=1 (UOC_WAY4_HI_XOR_EN=0 + Parallel-Prefix I08)"},
        "uoc_xor1": {"xor_en": 1, "label": "Wave 27 002ec0db UOC 512x4 HARD_SRAM=1 (UOC_WAY4_HI_XOR_EN=1 + Parallel-Prefix I08)"},
    }

    # Step 1: Synthesize both variants in parallel on host Yosys
    def synth_one(vkey: str, vcfg: dict[str, Any]) -> tuple[str, Path, Path, float]:
        wdir = stage_dir / vkey
        wdir.mkdir(parents=True, exist_ok=True)
        synth_v = wdir / "mosaic_chimera_uop_cache_synth.v"
        ylog = wdir / "yosys_synth.log"
        if resume and synth_v.is_file() and ylog.is_file():
            return vkey, synth_v, ylog, 0.0
        abc_scr = wdir / "abc.script"
        abc_scr.write_text("&get -n; &st; &syn2; &if -g -K 6; &nf; &put;\n")
        sram_lib = c.sram_host_paths("ics55_ecos_sram_256x128_m4")["lib_tt"]
        xor_en = vcfg["xor_en"]
        ys = f"""read_liberty -lib {c.HOST_SC_LIB_TT}
read_liberty -lib {ylib}
read_liberty -lib {sram_lib}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -DSYNTHESIS -DSYNTH_ICSPROUT55 \\
  -DMOSAIC_UOC_WAY4_HI_XOR_EN_OVERRIDE={xor_en} \\
  -I{sku_rtl} -Irtl/common -Irtl/core -Iproducts/w4_chimera_mpu/nodes/icsprout55 \\
  -GENTRIES=512 -GWAYS=4 -GSYNC_UOC_RD=1 -GUSTATE_TAG_EN=1 -GUSE_ICS55_HARD_SRAM=1 -GVMID_W=14 \\
  -GUOC_WAY4_HI_XOR_EN={xor_en} \\
  --top mosaic_chimera_uop_cache \\
  products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \\
  rtl/core/chimera/mosaic_chimera_uop_cache.sv
hierarchy -check -top mosaic_chimera_uop_cache
proc
chformal -remove
opt_expr
opt_clean
check -assert
select -assert-none t:$dlatch t:$mod t:$div t:$adlatch t:$dlatchsr t:$divfloor t:$modfloor
flatten
opt_expr
opt_clean
memory -nomap
opt_clean
memory_map
select -assert-none t:$mem_v2
opt -fast
techmap
opt -fast
dfflibmap -liberty {ylib}
abc -D {abc_d_ps} -liberty {ylib} -script {abc_scr}
opt_clean
setundef -zero -undriven
opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports
opt_clean -purge
check -assert
stat -liberty {c.HOST_SC_LIB_TT} -liberty {sram_lib}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
        (wdir / "synth.ys").write_text(ys)
        env = os.environ.copy()
        env["OMP_NUM_THREADS"] = "1"
        t0 = time.monotonic()
        p = subprocess.run(
            ["yosys", "-m", c.SLANG_SO, "-s", str(wdir / "synth.ys")],
            cwd=str(REPO_ROOT), env=env, capture_output=True, text=True,
        )
        dt = round(time.monotonic() - t0, 2)
        ylog.write_text(p.stdout + p.stderr)
        if p.returncode != 0 or not synth_v.is_file():
            raise RuntimeError(f"Yosys UOC synth failed ({vkey}):\n{(p.stdout + p.stderr)[-1500:]}")
        print(f"[yosys:{vkey}] DONE in {dt}s", flush=True)
        return vkey, synth_v, ylog, dt

    synth_info: dict[str, tuple[Path, Path, float]] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
        futs = [ex.submit(synth_one, k, v) for k, v in variants.items()]
        for f in concurrent.futures.as_completed(futs):
            vk, sv, yl, dt = f.result()
            synth_info[vk] = (sv, yl, dt)

    # Step 2: Sequential OpenROAD Post-GRT PnR + 4-corner OpenSTA per variant
    out_variants: dict[str, Any] = {}
    for vkey, vcfg in variants.items():
        wdir = stage_dir / vkey
        odir = wdir / "pnr_out"
        v_res_path = wdir / "variant_result.json"
        if resume and v_res_path.is_file():
            out_variants[vkey] = json.loads(v_res_path.read_text())
            continue

        synth_v, ylog, synth_s = synth_info[vkey]
        yinfo = c.parse_yosys_log_signoff(ylog, forbidden_arrays)
        net_insts = c.parse_netlist_macros(synth_v)
        macro_list = sorted(k for k, m in net_insts.items() if m == "ics55_ecos_sram_256x128_m4")
        if len(macro_list) != 8 or yinfo["forbidden_memory_map_hits"] or yinfo["forbidden_postmap_cells"]:
            raise RuntimeError(f"[{vkey}] Hard-SRAM signoff failed: macros={len(macro_list)} yinfo={yinfo}")

        pre_counts = c.count_verilog_leaf_cells(synth_v, "mosaic_chimera_uop_cache")
        pre_phys = c.evaluate_multi_rail_leakage_and_area(pre_counts, db)

        sdc_txt = c.build_standard_sdc(design_name="mosaic_chimera_uop_cache", clk_port="clk_i", period_ns=period_ns)
        (wdir / "mosaic_chimera_uop_cache.sdc").write_text(sdc_txt)

        sram_p = c.sram_container_paths("ics55_ecos_sram_256x128_m4")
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
  error "Macro instance not found: $norm_name"
}"""
        ]
        for idx, inst in enumerate(macro_list):
            bank = idx // 4
            sl = idx % 4
            place_lines.append(f"place_sram_by_norm {{{inst}}} {col_x[bank]:.3f} {row_specs[sl][0]:.3f} {row_specs[sl][1]}")

        std_lefs = "\n".join(f"read_lef {c.std_container_lef(vt)}" for vt in c.VTS)
        std_ss_reads = "\n".join(f"read_liberty {c.std_container_lib(vt, 'ss')}" for vt in c.VTS)
        std_ff_reads = "\n".join(f"read_liberty {c.std_container_lib(vt, 'ff')}" for vt in c.VTS)
        std_ss_list = " ".join(c.std_container_lib(vt, "ss") for vt in c.VTS)
        std_ff_list = " ".join(c.std_container_lib(vt, "ff") for vt in c.VTS)
        c0, c1, c2, c3 = core_box

        pnr_tcl = f"""set_thread_count {threads}
read_lef {c.C_TECH_LEF}
{std_lefs}
read_lef {sram_p['lef']}
{std_ss_reads}
read_liberty {sram_p['lib_ss']}
{std_ff_reads}
read_liberty {sram_p['lib_ff']}
define_scene ss -liberty [list {std_ss_list} {sram_p['lib_ss']}]
define_scene ff -liberty [list {std_ff_list} {sram_p['lib_ff']}]
read_verilog /work/{synth_v.name}
link_design mosaic_chimera_uop_cache
read_sdc /work/mosaic_chimera_uop_cache.sdc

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
global_placement -density 0.40 -routability_driven -timing_driven -pad_left 2 -pad_right 2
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
repair_timing -setup -setup_margin 0.080 -effort medium -repair_tns 50 -max_passes 3 -max_iterations 800 -max_buffer_percent 30
repair_timing -hold  -hold_margin  0.140 -allow_setup_violations -max_passes 4 -max_iterations 1000 -max_buffer_percent 30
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
  puts [format "POST_GRT_CHECK iter=%d setup_wns=%.3f hold_wns=%.3f" $grt_it $cur_wns $cur_hwns]
  if {{$grt_it > 1 && $cur_wns >= 0.050 && $cur_hwns >= 0.060}} {{ break }}
  repair_design -slew_margin 15 -cap_margin 15
  if {{[sta::worst_slack -max] < 0.080}} {{
    repair_timing -setup -setup_margin 0.080 -effort medium -repair_tns 50 -max_passes 3 -max_iterations 800 -max_buffer_percent 30
  }}
  if {{[sta::worst_slack -min] < 0.120}} {{
    repair_timing -hold -hold_margin 0.160 -allow_setup_violations -max_passes 4 -max_iterations 1000 -max_buffer_percent 30
  }}
  detailed_placement
  global_route -congestion_iterations 30 -allow_congestion
  estimate_parasitics -global_routing
}}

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
    puts $fp_m [format "MACRO_INST %s %s %.3f %.3f %.3f %.3f %s %s %d %d" $clean_name [$master getName] $x $y $w $h [$inst getOrient] [$inst getPlacementStatus] $vdd_ok $vss_ok]
  }}
}}
set vdd_net [$block findNet VDD]
set vss_net [$block findNet VSS]
puts $fp_m [format "PDN_SPECIALNETS VDD_swires=%d VSS_swires=%d" [llength [$vdd_net getSWires]] [llength [$vss_net getSWires]]]
close $fp_m

write_db /tmp/out/grt.odb
estimate_parasitics -global_routing -spef_file /tmp/out/grt.spef
puts "W27_UOC_GRT_DONE"
"""
        (wdir / "pnr_grt.tcl").write_text(pnr_tcl)
        for ck in CORNERS_4:
            (wdir / f"sta_{ck}.tcl").write_text(
                build_4corner_odb_sta_tcl(
                    design_name="mosaic_chimera_uop_cache",
                    corner=ck,
                    macros=macros,
                    period_ns=period_ns,
                    multi_vt=True,
                    use_spef=True,
                    propagated_clock=True,
                )
            )

        shell_cmd = "\n".join(
            [f"{OPENROAD_BIN} -exit /work/pnr_grt.tcl > /tmp/out/openroad.log 2>&1"]
            + [f"{OPENROAD_BIN} -exit /work/sta_{ck}.tcl >> /tmp/out/openroad.log 2>&1" for ck in CORNERS_4]
            + [
                'for ck in TT SS FF FF_HOT; do grep -q "W27_STA_${ck} " /tmp/out/openroad.log || { echo "Missing W27_STA_${ck}" >&2; exit 1; }; done',
                "rm -f /tmp/out/grt.odb /tmp/out/grt*.spef",
            ]
        )
        t_p0 = time.monotonic()
        run_docker_openroad_batch(work_dir=wdir, out_dir=odir, shell_script=shell_cmd, timeout_s=3600, tag=vkey)
        pnr_s = round(time.monotonic() - t_p0, 2)

        olog = (odir / "openroad.log").read_text(errors="replace")
        post_counts = load_leaf_counts_tsv(odir / "leaf_counts.tsv")
        post_phys = c.evaluate_multi_rail_leakage_and_area(post_counts, db)
        macros_odb, pdn_sw = c.parse_openroad_macro_signoff(odir / "macro_signoff.rpt")
        grt_ovf = re.findall(r"Total\s+[\d.]+\s+[\d.]+\s+([\d.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", olog)

        corners_out = {
            ck: parse_sta_corner_outputs(out_dir=odir, corner=ck, period_ns=period_ns, log_txt=olog)
            for ck in CORNERS_4
        }
        enrich_4corner_power(corners_out, post_phys)

        core_area = (c2 - c0) * (c3 - c1)
        active_area = round(post_phys["stdcell_area_um2"] + post_phys["tap_area_um2"] + post_phys["sram_bare_area_um2"], 2)
        vres = {
            "variant": vkey,
            "label": vcfg["label"],
            "xor_en": vcfg["xor_en"],
            "stage": "post_grt_spef_estimated_lef_rc",
            "parasitic_source": c.PARASITIC_SOURCE,
            "period_ns": period_ns,
            "die_um": [die_w, die_h],
            "die_mm2": round(die_w * die_h / 1e6, 5),
            "synth_wall_s": synth_s,
            "pnr_sta_wall_s": pnr_s,
            "zero_dlatch_div_mod": True,
            "zero_mem_v2_postmap": True,
            "hard_sram_macros_verified": len(macros_odb),
            "pdn_specialnets": pdn_sw,
            "grt_final_usage_overflow": list(grt_ovf[-1]) if grt_ovf else None,
            "pre_pnr": {
                "stdcells": pre_phys["stdcells"],
                "ffs": pre_phys["ffs"],
                "stdcell_area_um2": pre_phys["stdcell_area_um2"],
                "stdcell_kge": pre_phys["stdcell_kge"],
                "sram_bare_area_um2": pre_phys["sram_bare_area_um2"],
                "total_silicon_um2": pre_phys["total_silicon_um2"],
            },
            "post_grt_physical": {
                "stdcells": post_phys["stdcells"],
                "ffs": post_phys["ffs"],
                "tap_cells": post_phys["tap_cells"],
                "stdcell_area_um2": post_phys["stdcell_area_um2"],
                "stdcell_kge": post_phys["stdcell_kge"],
                "sram_bare_area_um2": post_phys["sram_bare_area_um2"],
                "total_active_silicon_um2": post_phys["total_silicon_um2"],
                "placed_util_pct": round(100.0 * active_area / core_area, 2),
                "vt_counts": post_phys["vt_counts"],
                "vt_pct": post_phys["vt_pct"],
            },
            "corners": corners_out,
        }
        write_json_atomic(v_res_path, vres)
        out_variants[vkey] = vres
        print(
            f"[{vkey}] SS WNS={corners_out['ss']['setup_wns_ns']}ns (Fmax={corners_out['ss']['fmax_all_io_mhz']} / R2R={corners_out['ss']['fmax_reg2reg_mhz']} MHz) | "
            f"TT Fmax={corners_out['tt']['fmax_all_io_mhz']} / R2R={corners_out['tt']['fmax_reg2reg_mhz']} MHz | "
            f"Cells={post_phys['stdcells']} ({post_phys['stdcell_kge']} kGE)",
            flush=True,
        )

    # Load archived Wave 25 uop_cache_512 baseline for exact reference
    w25_uoc = json.loads((OMNI_PNR_DIR / "uop_cache_512" / "metrics.json").read_text())
    summary = {
        "schema_version": 1,
        "block": "block_a_uoc_standalone_512x4",
        "rtl_sha": subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], cwd=str(REPO_ROOT), text=True).strip(),
        "w25_baseline_ref": {
            "source": "products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/uop_cache_512/metrics.json",
            "stage": "post_drt_0drc_spef_estimated_lef_rc",
            "period_ns": w25_uoc["pnr_metrics"]["period_ns"],
            "stdcells": w25_uoc["post_route_physical"]["stdcells"],
            "stdcell_area_um2": w25_uoc["post_route_physical"]["stdcell_area_um2"],
            "stdcell_kge": w25_uoc["post_route_physical"]["stdcell_kge"],
            "tt_fmax_all_io_mhz": w25_uoc["pnr_metrics"]["tt"]["fmax_mhz"],
            "tt_fmax_reg2reg_mhz": w25_uoc["pnr_metrics"]["tt"]["reg2reg_fmax_mhz"],
            "ss_setup_wns_ns": w25_uoc["pnr_metrics"]["ss"]["setup_wns_ns"],
            "ss_reg2reg_wns_ns": w25_uoc["pnr_metrics"]["ss"]["reg2reg_setup_wns_ns"],
            "ss_fmax_all_io_mhz": w25_uoc["pnr_metrics"]["ss"]["fmax_mhz"],
            "ss_fmax_reg2reg_mhz": w25_uoc["pnr_metrics"]["ss"]["reg2reg_fmax_mhz"],
        },
        "variants": out_variants,
    }
    write_json_atomic(res_json, summary)
    return summary


# ============================================================================
# STAGE 2: BLOCK A2 — Full 20-Macro `mosaic_chimera_v25_fe` Post-GRT SPEF
#          Iso-Stage Match vs Wave 26 `-0.3236 ns` / `166` SS Endpoints
# ============================================================================
def run_block_a_fe(threads: int = 6, resume: bool = False) -> dict[str, Any]:
    stage_dir = BUILD_DIR / "block_a_fe"
    stage_dir.mkdir(parents=True, exist_ok=True)
    res_json = stage_dir / "block_a_fe_results.json"
    if resume and res_json.is_file():
        print(f"[block-a-fe] Reusing {res_json}", flush=True)
        return json.loads(res_json.read_text())

    prof = top_pnr.PROFILES["mainline"]
    sku_rtl = c.ensure_sku_manifest("W4_STD_PROD")
    ylib = c.ensure_yosys_filtered_lib(BUILD_DIR / "cache")
    macros = sorted(prof["expected_macros"].keys())
    db = c.load_leakage_area_db(macros, cache_dir=BUILD_DIR / "cache")
    wrapper_sv = REPO_ROOT / "products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv"
    sv_files = top_pnr.full_fe_sources(wrapper_sv)
    period_ns = float(prof["period_ns"])  # 16.600 ns exact Wave 26 SDC!

    variants = {
        "fe_xor0": {"xor_en": 0, "label": "Wave 27 002ec0db Full 20-SRAM Chimera FE (UOC_WAY4_HI_XOR_EN=0 + Parallel-Prefix I08)"},
        "fe_xor1": {"xor_en": 1, "label": "Wave 27 002ec0db Full 20-SRAM Chimera FE (UOC_WAY4_HI_XOR_EN=1 + Parallel-Prefix I08)"},
    }

    def synth_fe(vkey: str, vcfg: dict[str, Any]) -> tuple[str, Path, Path, float]:
        wdir = stage_dir / vkey
        wdir.mkdir(parents=True, exist_ok=True)
        synth_v = wdir / "mosaic_chimera_v25_fe_synth.v"
        ylog = wdir / "yosys_synth.log"
        if resume and synth_v.is_file() and ylog.is_file():
            return vkey, synth_v, ylog, 0.0
        abc_scr = wdir / "abc_top.script"
        abc_scr.write_text("&get -n; &st; &syn2; &if -g -K 6; &nf; &put\n")
        macro_reads = "\n".join(f"read_liberty -lib {c.sram_host_paths(m)['lib_tt']}" for m in macros)
        macro_stats = " ".join(f"-liberty {c.sram_host_paths(m)['lib_tt']}" for m in macros)
        xor_en = vcfg["xor_en"]
        ys = f"""read_liberty -lib {c.HOST_SC_LIB_TT}
read_liberty -lib {ylib}
{macro_reads}
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 {" ".join(prof['defines'])} \\
  -DMOSAIC_UOC_WAY4_HI_XOR_EN_OVERRIDE={xor_en} \\
  -I{sku_rtl} -Irtl/common -Irtl/core -Iproducts/w4_chimera_mpu/nodes/icsprout55 \\
  {" ".join(prof['params'])} --top mosaic_chimera_v25_fe {" ".join(sv_files)}
hierarchy -check -top mosaic_chimera_v25_fe
proc; chformal -remove; opt_expr; opt_clean; check -assert
select -assert-none t:$dlatch t:$mod t:$div t:$adlatch t:$dlatchsr t:$divfloor t:$modfloor
flatten; opt_expr; opt_clean
memory -nomap; opt_clean; memory_map
select -assert-none t:$mem_v2
opt -fast; techmap; opt -fast
dfflibmap -liberty {ylib}
abc -D {prof['abc_d_ps']} -liberty {ylib} -script {abc_scr}
opt_clean; setundef -zero -undriven; opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports; opt_clean -purge; check -assert
stat -liberty {c.HOST_SC_LIB_TT} {macro_stats}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
        (wdir / "synth.ys").write_text(ys)
        env = os.environ.copy()
        env["OMP_NUM_THREADS"] = "1"
        t0 = time.monotonic()
        p = subprocess.run(
            ["yosys", "-m", c.SLANG_SO, "-s", str(wdir / "synth.ys")],
            cwd=str(REPO_ROOT), env=env, capture_output=True, text=True,
        )
        dt = round(time.monotonic() - t0, 2)
        ylog.write_text(p.stdout + p.stderr)
        if p.returncode != 0 or not synth_v.is_file():
            raise RuntimeError(f"Full FE Yosys synth failed ({vkey}):\n{(p.stdout + p.stderr)[-1500:]}")
        print(f"[yosys:{vkey}] DONE in {dt}s", flush=True)
        return vkey, synth_v, ylog, dt

    synth_info: dict[str, tuple[Path, Path, float]] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
        futs = [ex.submit(synth_fe, k, v) for k, v in variants.items()]
        for f in concurrent.futures.as_completed(futs):
            vk, sv, yl, dt = f.result()
            synth_info[vk] = (sv, yl, dt)

    archive_sdc = (OMNI_PNR_DIR / "top_mainline" / "mosaic_chimera_v25_fe.sdc").read_text()
    main_sdc_head = archive_sdc.split("# Formally proved COLD_MCP2_EN=", 1)[0].rstrip() + "\n"

    out_variants: dict[str, Any] = {}
    for vkey, vcfg in variants.items():
        wdir = stage_dir / vkey
        odir = wdir / "pnr_out"
        v_res_path = wdir / "variant_result.json"
        if resume and v_res_path.is_file():
            out_variants[vkey] = json.loads(v_res_path.read_text())
            continue

        synth_v, ylog, synth_s = synth_info[vkey]
        yinfo = c.parse_yosys_log_signoff(ylog, prof["forbidden_memory_map_arrays"])
        net_macros = c.parse_netlist_macros(synth_v)
        by_master = {m: [n for n, t in net_macros.items() if t == m] for m in prof["expected_macros"]}
        if Counter(net_macros.values()) != Counter(prof["expected_macros"]) or yinfo["forbidden_memory_map_hits"]:
            raise RuntimeError(f"[{vkey}] FE macro mismatch: {Counter(net_macros.values())} yinfo={yinfo}")

        pre_counts = c.count_verilog_leaf_cells(synth_v, "mosaic_chimera_v25_fe")
        pre_phys = c.evaluate_multi_rail_leakage_and_area(pre_counts, db)

        placements = top_pnr.compute_macro_floorplan("mainline", by_master)
        sdc_txt = main_sdc_head + top_pnr.build_cold_mcp2_sdc_block(synth_v)
        (wdir / "mosaic_chimera_v25_fe.sdc").write_text(sdc_txt)

        # Match Wave 26 run_full_fe_physical_ab.py EXACTLY up through first GRT + SPEF!
        template = top_pnr.build_top_pnr_tcl(
            profile_key="mainline",
            synth_v_name=synth_v.name,
            placed_macros=placements,
            threads=threads,
        )
        grt_tcl = template.split("for {set grt_it 1}", 1)[0]
        macro_audit = (
            template.split('puts "=== STAGE: MACRO_SIGNOFF_AUDIT ==="\n', 1)[1].split("close $fp_m", 1)[0]
            + "close $fp_m\n"
        )
        grt_tcl += (
            "\ncheck_placement -verbose\n"
            + macro_audit
            + "\nwrite_db /tmp/out/grt.odb\n"
            + "estimate_parasitics -global_routing -spef_file /tmp/out/grt.spef\n"
            + 'puts "W27_FE_GRT_DONE"\n'
        )
        (wdir / "pnr_grt.tcl").write_text(grt_tcl)

        for ck in CORNERS_4:
            (wdir / f"sta_{ck}.tcl").write_text(
                build_4corner_odb_sta_tcl(
                    design_name="mosaic_chimera_v25_fe",
                    corner=ck,
                    macros=macros,
                    period_ns=period_ns,
                    multi_vt=True,
                    use_spef=True,
                    propagated_clock=True,
                )
            )

        shell_cmd = "\n".join(
            [f"{OPENROAD_BIN} -exit /work/pnr_grt.tcl > /tmp/out/openroad.log 2>&1"]
            + [f"{OPENROAD_BIN} -exit /work/sta_{ck}.tcl >> /tmp/out/openroad.log 2>&1" for ck in CORNERS_4]
            + [
                'for ck in TT SS FF FF_HOT; do grep -q "W27_STA_${ck} " /tmp/out/openroad.log || { echo "Missing W27_STA_${ck}" >&2; exit 1; }; done',
                "rm -f /tmp/out/grt.odb /tmp/out/grt*.spef",
            ]
        )
        t_p0 = time.monotonic()
        run_docker_openroad_batch(work_dir=wdir, out_dir=odir, shell_script=shell_cmd, timeout_s=7200, tag=vkey)
        pnr_s = round(time.monotonic() - t_p0, 2)

        olog = (odir / "openroad.log").read_text(errors="replace")
        post_counts = load_leaf_counts_tsv(odir / "leaf_counts.tsv")
        post_phys = c.evaluate_multi_rail_leakage_and_area(post_counts, db)
        macros_odb, pdn_sw = c.parse_openroad_macro_signoff(odir / "macro_signoff.rpt")
        grt_ovf = re.findall(r"Total\s+[\d.]+\s+[\d.]+\s+([\d.]+%)\s+\d+\s*/\s*\d+\s*/\s*(\d+)", olog)

        corners_out = {
            ck: parse_sta_corner_outputs(out_dir=odir, corner=ck, period_ns=period_ns, log_txt=olog)
            for ck in CORNERS_4
        }
        enrich_4corner_power(corners_out, post_phys)

        die_w, die_h = prof["die_um"]
        c0, c1, c2, c3 = prof["core_box"]
        core_area = (c2 - c0) * (c3 - c1)
        active_area = round(post_phys["stdcell_area_um2"] + post_phys["tap_area_um2"] + post_phys["sram_bare_area_um2"], 2)
        vres = {
            "variant": vkey,
            "label": vcfg["label"],
            "xor_en": vcfg["xor_en"],
            "stage": "post_grt_spef_estimated_lef_rc_iso_w26_fe_ab",
            "parasitic_source": c.PARASITIC_SOURCE,
            "period_ns": period_ns,
            "die_um": [die_w, die_h],
            "die_mm2": round(die_w * die_h / 1e6, 5),
            "synth_wall_s": synth_s,
            "pnr_sta_wall_s": pnr_s,
            "zero_dlatch_div_mod": True,
            "zero_mem_v2_postmap": True,
            "hard_sram_macros_verified": len(macros_odb),
            "hard_icgs": post_counts.get("CKGTX2_9TSVT", 0),
            "pdn_specialnets": pdn_sw,
            "grt_final_usage_overflow": list(grt_ovf[-1]) if grt_ovf else None,
            "pre_pnr": {
                "stdcells": pre_phys["stdcells"],
                "ffs": pre_phys["ffs"],
                "stdcell_area_um2": pre_phys["stdcell_area_um2"],
                "stdcell_kge": pre_phys["stdcell_kge"],
                "sram_bare_area_um2": pre_phys["sram_bare_area_um2"],
                "total_silicon_um2": pre_phys["total_silicon_um2"],
            },
            "post_grt_physical": {
                "stdcells": post_phys["stdcells"],
                "ffs": post_phys["ffs"],
                "tap_cells": post_phys["tap_cells"],
                "stdcell_area_um2": post_phys["stdcell_area_um2"],
                "stdcell_kge": post_phys["stdcell_kge"],
                "sram_bare_area_um2": post_phys["sram_bare_area_um2"],
                "total_active_silicon_um2": post_phys["total_silicon_um2"],
                "placed_util_pct": round(100.0 * active_area / core_area, 2),
                "vt_counts": post_phys["vt_counts"],
                "vt_pct": post_phys["vt_pct"],
            },
            "corners": corners_out,
        }
        write_json_atomic(v_res_path, vres)
        out_variants[vkey] = vres
        print(
            f"[{vkey}] SS WNS={corners_out['ss']['setup_wns_ns']}ns TNS={corners_out['ss']['setup_tns_ns']}ns "
            f"neg_eps={corners_out['ss']['neg_setup_endpoints']} | TT WNS={corners_out['tt']['setup_wns_ns']}ns "
            f"(Fmax={corners_out['tt']['fmax_all_io_mhz']} / R2R={corners_out['tt']['fmax_reg2reg_mhz']} MHz) | "
            f"Stdcells={post_phys['stdcells']} ({post_phys['stdcell_area_um2']} um^2)",
            flush=True,
        )

    w26_fe = json.loads((REPO_ROOT / "results/reports/w26_ics55_full_fe_physical_ab.json").read_text())
    w26_grt_after = w26_fe["stages"]["grt"]["variants"]["after"]
    summary = {
        "schema_version": 1,
        "block": "block_a_full_fe_20sram_iso_w26",
        "rtl_sha": subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], cwd=str(REPO_ROOT), text=True).strip(),
        "w26_baseline_ref": {
            "source": "results/reports/w26_ics55_full_fe_physical_ab.json (stages.grt.variants.after)",
            "stage": "post_grt_spef_estimated_lef_rc",
            "period_ns": 16.6,
            "ss_setup_wns_ns": w26_grt_after["timing"]["ss"]["setup_wns_ns"],
            "ss_setup_tns_ns": w26_grt_after["timing"]["ss"]["setup_tns_ns"],
            "ss_neg_setup_endpoints": w26_grt_after["ss_endpoints_below_zero"]["setup"],
            "ss_worst_path": w26_grt_after["timing"]["ss"]["paths"]["max_all"],
            "ss_reg2reg_wns_ns": w26_grt_after["timing"]["ss"]["paths"]["max_reg2reg"][0],
            "tt_setup_wns_ns": w26_grt_after["timing"]["tt"]["setup_wns_ns"],
            "stdcells": w26_grt_after["placed_masters"]["stdcell"]["count"],
            "stdcell_area_um2": w26_grt_after["placed_masters"]["stdcell"]["area_um2"],
            "sram_area_um2": w26_grt_after["placed_masters"]["sram"]["area_um2"],
            "leakage_3rail_uw": w26_grt_after["library_characterized_state_mean_leakage_uw"],
        },
        "variants": out_variants,
    }
    write_json_atomic(res_json, summary)
    return summary


# ============================================================================
# STAGE 3: WHOLE-CORE & PLATFORM 55 nm HARD-SRAM SYNTHESIS CENSUS
#          (W4 I64/D64 WCB=0/1, W4 I32/D64, W4 I32/D32, W4 Native P0,
#           W8 Pod WCB=0/1 & REM=0/1, W2_CHIMERA_MCU, 256 KiB L2)
# ============================================================================
def ensure_all_skus() -> dict[str, Path]:
    sku_root = BUILD_DIR / "skus"
    sku_root.mkdir(parents=True, exist_ok=True)
    specs = {
        "w4_i64_d64": [
            sys.executable, "-B", "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
            "--sku", "W4_STD_PROD", "--out", str(sku_root / "w4_i64_d64"),
        ],
        "w4_i32_d64": [
            sys.executable, "-B", "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
            "--sku", "W4_STD_PROD", "--l1i-ways", "2", "--out", str(sku_root / "w4_i32_d64"),
        ],
        "w4_i32_d32": [
            sys.executable, "-B", "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
            "--sku", "W4_STD_PROD", "--l1i-ways", "2", "--l1d-ways", "2", "--out", str(sku_root / "w4_i32_d32"),
        ],
        "w2_mcu": [
            sys.executable, "-B", "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
            "--sku", "W2_CHIMERA_MCU", "--out", str(sku_root / "w2_mcu"),
        ],
        "w8_pod": [
            sys.executable, "-B", "products/w4_chimera_mpu/fpga/aws_f2/scripts/gen_f2_pod_manifest.py",
            "--profile", "W8_POD_F2", "--rob", "128", "--prf", "192", "--iq", "16",
            "--lq", "32", "--sq", "24", "--l1-sets", "128", "--mshrs", "8",
            "--vec-enable", "1", "--br-ckpts", "8", "--tlb-sets", "16",
            "--tlb-ways", "4", "--enable-pg16k", "1", "--out", str(sku_root / "w8_pod"),
        ],
    }
    out: dict[str, Path] = {}
    for k, cmd in specs.items():
        rtl_dir = sku_root / k / "rtl"
        if not (rtl_dir / "mosaic_cfg_pkg.svh").is_file():
            subprocess.run(cmd, cwd=str(REPO_ROOT), check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        out[k] = rtl_dir
    return out


def map_sync_mem_v2_to_ics55_macros(arrays: list[dict[str, Any]]) -> dict[str, Any]:
    """
    Map cut synchronous-read `$mem_v2` arrays (e.g. W8 Pod 128-set 4-way L1 / Pod L0,
    shared L2 banks, fe_lbuf, predictor) to tightest real `ics55_ecos_sram` catalog macros
    so ZERO SRAM bits are double-counted or omitted when comparing across tops.
    """
    # Real catalog macros sorted by area per bit / tightest fit
    catalog = [
        ("ics55_ecos_sram_32x128_m4_vt2", 32, 128),
        ("ics55_ecos_sram_64x64_m4_ww", 64, 64),
        ("ics55_ecos_sram_64x128_m4", 64, 128),
        ("ics55_ecos_sram_128x32_m4_ww", 128, 32),
        ("ics55_ecos_sram_128x64_m4_vt2", 128, 64),
        ("ics55_ecos_sram_256x32_m4_lp", 256, 32),
        ("ics55_ecos_sram_256x64_m4_ww", 256, 64),
        ("ics55_ecos_sram_256x128_m4", 256, 128),
        ("ics55_ecos_sram_512x64_m4", 512, 64),
    ]
    macro_counts: Counter = Counter()
    by_category: dict[str, dict[str, Any]] = {}
    total_bits = 0
    total_area_um2 = 0.0

    for arr in arrays:
        sz = int(arr["size"])
        w = int(arr["width"])
        bits = sz * w
        total_bits += bits
        p = arr["instance_path"]
        if "u_icache_path" in p:
            cat = "l1i_cache"
        elif "u_dcache_path" in p:
            cat = "l1d_cache"
        elif "pod_l0" in p.lower() or "l0_b" in p.lower() or "u_l0" in p.lower() or "u_pod_l0" in p.lower():
            cat = "pod_l0"
        elif "u_fe_pred" in p:
            cat = "predictor"
        elif "fe_lbuf" in p:
            cat = "fe_lbuf"
        elif "u_bank" in p and "l2" in p.lower() or "mosaic_l2" in p.lower() or "g_bank" in p and "mosaic_l2" in arr.get("module", ""):
            cat = "l2_cache"
        else:
            cat = "other_sync_sram"

        # Pick minimum-area real macro tiling covering (sz, w)
        best = None
        for mname, md, mw in catalog:
            n_d = math.ceil(sz / md)
            n_w = math.ceil(w / mw)
            n_tot = n_d * n_w
            area_one = c.MACRO_SPECS[mname]["w"] * c.MACRO_SPECS[mname]["h"]
            area_tot = n_tot * area_one
            if best is None or area_tot < best[0]:
                best = (area_tot, mname, n_tot)
        assert best is not None
        area_tot, mname, n_tot = best
        macro_counts[mname] += n_tot
        total_area_um2 += area_tot
        entry = by_category.setdefault(cat, {"arrays": 0, "bits": 0, "kib": 0.0, "macros": 0, "bare_area_um2": 0.0, "by_master": {}})
        entry["arrays"] += 1
        entry["bits"] += bits
        entry["kib"] = round(entry["bits"] / 8192.0, 4)
        entry["macros"] += n_tot
        entry["bare_area_um2"] = round(entry["bare_area_um2"] + area_tot, 2)
        entry["by_master"][mname] = entry["by_master"].get(mname, 0) + n_tot

    return {
        "total_sync_arrays_cut": len(arrays),
        "total_sync_bits": total_bits,
        "total_sync_kib": round(total_bits / 8192.0, 4),
        "mapped_ics55_macro_count": sum(macro_counts.values()),
        "mapped_ics55_by_master": dict(sorted(macro_counts.items())),
        "mapped_ics55_bare_area_um2": round(total_area_um2, 2),
        "mapped_ics55_bare_area_mm2": round(total_area_um2 / 1e6, 5),
        "by_category": by_category,
    }


def synthesize_one_core_target(
    *,
    key: str,
    spec: dict[str, Any],
    skus: dict[str, Path],
    ylib: Path,
    db: dict[str, Any],
    resume: bool = False,
) -> dict[str, Any]:
    wdir = BUILD_DIR / "cores" / key
    wdir.mkdir(parents=True, exist_ok=True)
    out_json = wdir / "core_synth_result.json"
    if resume and out_json.is_file():
        print(f"[cores:{key}] Reusing {out_json}", flush=True)
        return json.loads(out_json.read_text())

    top = spec["top"]
    sku_rtl = skus[spec["sku"]] if spec.get("sku") else None
    macro_libs = [str(c.sram_host_paths(m)["lib_tt"]) for m in ALL_SRAM_MACROS if c.sram_host_paths(m)["lib_tt"].is_file()]
    read_libs_str = (
        f"read_liberty -lib {c.HOST_SC_LIB_TT}\n"
        f"read_liberty -lib {ylib}\n"
        + "\n".join(f"read_liberty -lib {ml}" for ml in macro_libs)
    )
    lib_stat_args = f"-liberty {c.HOST_SC_LIB_TT} " + " ".join(f"-liberty {ml}" for ml in macro_libs)

    elab_json = wdir / f"{key}_elab.json"
    stat_json = wdir / f"{key}_stat.json"
    synth_v = wdir / f"{key}_synth.v"
    ylog = wdir / f"{key}.log"

    inc_dirs = []
    if sku_rtl is not None:
        inc_dirs.append(f"-I{sku_rtl}")
    inc_dirs += [
        "-Irtl/common", "-Irtl/core",
        "-Iproducts/w4_chimera_mpu/rtl",
        "-Iproducts/w4_chimera_mpu/nodes/icsprout55",
    ]
    bb_mods = spec.get("blackbox_modules", [])
    bb_flags = " ".join(f"--blackboxed-module {m}" for m in bb_mods)
    slang_cmd = (
        f"read_slang --std 1800-2017 --single-unit --libraries-inherit-macros "
        f"--keep-hierarchy --no-implicit-memories {bb_flags} --unroll-limit=65536 "
        f"{' '.join(spec['defines'])} {' '.join(spec['params'])} "
        f"{' '.join(inc_dirs)} "
        f"-Y .sv -y rtl/core -y rtl/common -y products/w4_chimera_mpu/rtl -y products/w4_chimera_mpu/nodes/icsprout55 "
        f"--top {top} {' '.join(spec['files'])}"
    )

    ltp_line = "ltp -noff\n" if spec.get("run_ltp", False) else ""
    ys = f"""{read_libs_str}
{slang_cmd}
hierarchy -check -top {top}
proc
chformal -remove
opt -fast
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
memory -nomap
opt_clean
write_json {elab_json}

# Cut synchronous-read $mem_v2 arrays cleanly (RD_CLK_ENABLE all-1s + Pod L0 SYNC_DATA_RD=1 512b arrays)
select -count t:$mem_v2
delete t:$mem_v2 r:RD_CLK_ENABLE=1'b1 %i
delete t:$mem_v2 r:RD_CLK_ENABLE=2'b11 %i
delete t:$mem_v2 r:RD_CLK_ENABLE=4'b1111 %i
delete mosaic_tile_l0_pod_coh*/t:$mem_v2 r:WIDTH=512 %i
select -count t:$mem_v2
opt_clean
memory_map
select -assert-none t:$mem_v2
opt -fast
techmap
opt -fast
dfflibmap -liberty {ylib}
abc -liberty {ylib} -script +strash;map
opt_clean
{ltp_line}tee -q -o {stat_json} stat -json -top {top} {lib_stat_args}
"""
    ys_path = wdir / f"{key}.ys"
    ys_path.write_text(ys)
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    print(f"[cores:{key}] Starting Yosys synthesis ({top})...", flush=True)
    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", c.SLANG_SO, "-l", str(ylog), "-q", "-s", str(ys_path)],
        cwd=str(REPO_ROOT), env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=7200,
    )
    dt = round(time.monotonic() - t0, 2)
    log_txt = ylog.read_text(errors="replace") if ylog.is_file() else proc.stdout
    if proc.returncode != 0 or not stat_json.is_file():
        tail = "\n".join((log_txt or proc.stdout).splitlines()[-60:])
        raise RuntimeError(f"[cores:{key}] Yosys failed (rc={proc.returncode}, {dt}s):\n{tail}")

    # Walk elab_json for hard macros & $mem_v2 inventory, then unlink huge elab_json
    elab = json.loads(elab_json.read_text())
    modules = elab["modules"]
    elab_macros: list[dict[str, Any]] = []
    mem_v2_arrays: list[dict[str, Any]] = []

    def walk(mname: str, prefix: str) -> None:
        mod = modules.get(mname)
        if not mod:
            return
        for cname, cdata in sorted(mod.get("cells", {}).items()):
            ctype = cdata.get("type", "")
            full = f"{prefix}.{cname.lstrip(chr(92))}"
            if ctype.startswith("ics55_ecos_sram_"):
                elab_macros.append({"path": full, "master": ctype})
            elif ctype == "$mem_v2":
                prm = cdata.get("parameters", {})
                def _pi(v: Any) -> int:
                    if isinstance(v, str) and v and set(v) <= {"0", "1"}:
                        return int(v, 2)
                    return int(v or 0)
                sz = _pi(prm.get("SIZE", 0))
                w = _pi(prm.get("WIDTH", 0))
                rp = _pi(prm.get("RD_PORTS", 0))
                wp = _pi(prm.get("WR_PORTS", 0))
                rce = str(prm.get("RD_CLK_ENABLE", "0"))
                pod_l0_sync = mname.split("$")[0] == "mosaic_tile_l0_pod_coh" and w == 512
                sync_rd = (rp > 0 and len(rce) > 0 and all(ch == "1" for ch in rce)) or pod_l0_sync
                mem_v2_arrays.append({
                    "instance_path": full,
                    "module": mname,
                    "size": sz,
                    "width": w,
                    "bits": sz * w,
                    "rd_ports": rp,
                    "wr_ports": wp,
                    "rd_clk_enable": rce,
                    "sync_read": sync_rd,
                })
            elif ctype in modules:
                walk(ctype, full)

    walk(top, top)
    elab_json.unlink(missing_ok=True)

    # Parse stat_json first so blackboxed mosaic_sram_1rw instances (e.g. mosaic_l2_coh_dir) can be accounted exactly
    raw_stat = stat_json.read_text()
    stat_data = json.loads(raw_stat[raw_stat.find("{") : raw_stat.rfind("}") + 1])
    design_stat = stat_data["design"]
    design_cells = dict(design_stat.get("num_cells_by_type", {}))
    extra_stdcell_um2 = 0.0

    if "mosaic_sram_1rw" in bb_mods:
        bb_sram_keys = [k for k in list(design_cells.keys()) if k == "mosaic_sram_1rw" or k.startswith("$paramod") and "mosaic_sram_1rw" in k]
        n_sram_1rw = sum(design_cells.pop(k) for k in bb_sram_keys)
        if n_sram_1rw > 0:
            # Synthesize exact mosaic_sram_1rw logic wrapper (SECDED ECC + 4x CKGTX2_9TSVT ICG + MBIST collar)
            # cutting ONLY the 4x 256x72 synchronous 1RW way_mem_q arrays.
            sw_ys = wdir / "sram_1rw_sub.ys"
            sw_stat = wdir / "sram_1rw_sub_stat.json"
            sw_ys.write_text(f"""read_liberty -lib {c.HOST_SC_LIB_TT}
read_liberty -lib {ylib}
read_slang --std 1800-2017 --single-unit --libraries-inherit-macros --unroll-limit=65536 \\
  -DSYNTHESIS -DSYNTH_ICSPROUT55 -GDATA_W=64 -GDEPTH=256 -GNUM_WAYS=4 -GDATA_PACK_WAY_INTO_ADDR=0 \\
  -GBYTE_WE_EN=1 -GECC_EN=1 -GICG_EN=1 -Irtl/common --top mosaic_sram_1rw \\
  rtl/common/mosaic_icg.sv rtl/core/sram/mosaic_sram_1rw.sv
hierarchy -check -top mosaic_sram_1rw
proc; chformal -remove; opt -fast
memory -nomap; opt_clean
delete t:$mem_v2
select -assert-none t:$mem_v2
opt -fast; techmap; opt -fast
dfflibmap -liberty {ylib}
abc -liberty {ylib} -script +strash;map
opt_clean
tee -q -o {sw_stat} stat -json -top mosaic_sram_1rw -liberty {c.HOST_SC_LIB_TT}
""")
            subprocess.run(
                ["yosys", "-m", c.SLANG_SO, "-q", "-s", str(sw_ys)],
                cwd=str(REPO_ROOT), env=env, check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            )
            sw_raw = sw_stat.read_text()
            sw_design = json.loads(sw_raw[sw_raw.find("{") : sw_raw.rfind("}") + 1])["design"]
            extra_stdcell_um2 = float(sw_design.get("area", 0.0)) * n_sram_1rw
            for ct, cnt in sw_design.get("num_cells_by_type", {}).items():
                design_cells[ct] = design_cells.get(ct, 0) + cnt * n_sram_1rw
            # Add exact 4x 256x72 synchronous 1RW arrays per mosaic_sram_1rw instance
            for inst_idx in range(n_sram_1rw):
                for w_idx in range(4):
                    mem_v2_arrays.append({
                        "instance_path": f"{top}.mosaic_sram_1rw[{inst_idx}].way_mem_q[{w_idx}]",
                        "module": "mosaic_sram_1rw",
                        "size": 256,
                        "width": 72,
                        "bits": 256 * 72,
                        "rd_ports": 1,
                        "wr_ports": 1,
                        "rd_clk_enable": "1",
                        "sync_read": True,
                    })

    elab_macro_counts = dict(sorted(Counter(m["master"] for m in elab_macros).items()))
    sync_cut_arrays = [a for a in mem_v2_arrays if a["sync_read"]]
    async_kept_arrays = [a for a in mem_v2_arrays if not a["sync_read"]]
    sync_cut_mapping = map_sync_mem_v2_to_ics55_macros(sync_cut_arrays)

    stat_macro_counts = dict(sorted({k: v for k, v in design_cells.items() if k.startswith("ics55_ecos_sram_")}.items()))

    if elab_macro_counts != stat_macro_counts:
        raise RuntimeError(f"[cores:{key}] elab vs stat macro mismatch: {elab_macro_counts} vs {stat_macro_counts}")
    if "expected_macro_total" in spec and sum(stat_macro_counts.values()) != spec["expected_macro_total"]:
        raise RuntimeError(
            f"[cores:{key}] Expected {spec['expected_macro_total']} hard macros, got {sum(stat_macro_counts.values())}: {stat_macro_counts}"
        )

    # Break down bound hard macros by subsystem path
    bound_by_group: dict[str, dict[str, Any]] = {}
    for m in elab_macros:
        p = m["path"]
        master = m["master"]
        area_um2 = c.MACRO_SPECS[master]["w"] * c.MACRO_SPECS[master]["h"]
        if "u_icache_path" in p:
            grp = "l1i"
        elif "u_dcache_path" in p:
            grp = "l1d"
        elif "u_uc_tile_l0" in p:
            grp = "tile_l0"
        elif "u_cvm_fe" in p or "u_chimera_nano" in p:
            grp = "chimera"
        else:
            grp = "other"
        g = bound_by_group.setdefault(grp, {"macros": 0, "bare_area_um2": 0.0, "by_master": {}})
        g["macros"] += 1
        g["bare_area_um2"] = round(g["bare_area_um2"] + area_um2, 3)
        g["by_master"][master] = g["by_master"].get(master, 0) + 1

    total_chip_area_um2 = float(design_stat.get("area", 0.0)) + extra_stdcell_um2
    bound_sram_bare_um2 = sum(
        cnt * (c.MACRO_SPECS[m]["w"] * c.MACRO_SPECS[m]["h"]) for m, cnt in stat_macro_counts.items()
    )
    bound_stdcell_um2 = max(0.0, total_chip_area_um2 - bound_sram_bare_um2)
    total_ffs = sum(v for k, v in design_cells.items() if k.startswith(("DFF", "SDFF")))
    total_stdcells = sum(v for k, v in design_cells.items() if not k.startswith("ics55_ecos_sram_"))
    icg_count = int(design_cells.get("CKGTX2_9TSVT", 0))

    m_ltp = re.findall(r"Longest topological path in [^:]+ \(length=(\d+)\)", log_txt)
    max_ltp = max((int(x) for x in m_ltp), default=None)

    # Exact 3-rail leakage (on bound design cells + also include cut sync SRAM macros for complete chip accounting)
    leak_bound = c.evaluate_multi_rail_leakage_and_area(Counter(design_cells), db)
    combined_cells = Counter(design_cells)
    for m, cnt in sync_cut_mapping["mapped_ics55_by_master"].items():
        combined_cells[m] += cnt
    leak_complete = c.evaluate_multi_rail_leakage_and_area(combined_cells, db)

    # Hierarchical top-20 module breakdown
    mod_stats = {k.lstrip("\\"): v for k, v in stat_data.get("modules", {}).items()}
    mod_cache: dict[str, dict[str, Any]] = {}

    def compute_mod(mname: str) -> dict[str, Any]:
        if mname in mod_cache:
            return mod_cache[mname]
        ms = mod_stats.get(mname, {})
        cbt = ms.get("num_cells_by_type", {})
        sc = ffs = macs = 0
        m_area = 0.0
        for ct, cnt in cbt.items():
            if ct.startswith("ics55_ecos_sram_"):
                macs += cnt
                m_area += cnt * (c.MACRO_SPECS[ct]["w"] * c.MACRO_SPECS[ct]["h"])
            elif ct in mod_stats:
                ch = compute_mod(ct)
                sc += cnt * ch["stdcells"]
                ffs += cnt * ch["ffs"]
                macs += cnt * ch["macros"]
                m_area += cnt * ch["macro_area_um2"]
            else:
                sc += cnt
                if ct.startswith(("DFF", "SDFF")):
                    ffs += cnt
        tot_a = float(ms.get("area", 0.0))
        sc_a = max(0.0, tot_a - m_area)
        r = {
            "module": mname,
            "base_module": mname.split("$")[0],
            "stdcells": sc,
            "ffs": ffs,
            "macros": macs,
            "macro_area_um2": round(m_area, 2),
            "stdcell_area_um2": round(sc_a, 2),
            "stdcell_mm2": round(sc_a / 1e6, 5),
            "stdcell_kge": round(sc_a / (c.NAND2_UM2 * 1000.0), 2),
        }
        mod_cache[mname] = r
        return r

    all_mods = sorted([compute_mod(m) for m in mod_stats], key=lambda r: r["stdcell_area_um2"], reverse=True)
    wcb_mod = next((r for r in all_mods if r["base_module"] == "mosaic_wcb"), None)
    cvm_mod = next((r for r in all_mods if r["base_module"] == "mosaic_chimera_v25_fe"), None)
    nano_mod = next((r for r in all_mods if r["base_module"] == "mosaic_chimera_nano_mcu_fe"), None)
    tl0_mod = next((r for r in all_mods if r["base_module"] == "mosaic_tile_l0"), None)

    total_bare_bound_mm2 = round((bound_stdcell_um2 + bound_sram_bare_um2) / 1e6, 5)
    total_bare_complete_mm2 = round(
        (bound_stdcell_um2 + bound_sram_bare_um2 + sync_cut_mapping["mapped_ics55_bare_area_um2"]) / 1e6, 5
    )

    # 60%-util core-only floorplan area (excluding IO ring, for clean core-vs-core ratio!)
    # stdcell_core = stdcell / 0.60, sram_core = total_sram_bare * 1.45 (halo & pin channels)
    sram_complete_bare_mm2 = (bound_sram_bare_um2 + sync_cut_mapping["mapped_ics55_bare_area_um2"]) / 1e6
    core_area_60util_mm2 = round((bound_stdcell_um2 / 1e6) / 0.60 + sram_complete_bare_mm2 * 1.45, 4)

    res = {
        "key": key,
        "label": spec["label"],
        "top_module": top,
        "sku": spec.get("sku"),
        "stage": "post_synth_hier_ics55_9tsvt",
        "synth_wall_s": dt,
        "zero_dlatch_div_mod": True,
        "zero_mem_v2_postmap": True,
        "ltp_max_comb_levels": max_ltp,
        "ckgtx2_9tsvt_icg_count": icg_count,
        "total_stdcells": total_stdcells,
        "total_ffs": total_ffs,
        "stdcell_area_um2": round(bound_stdcell_um2, 2),
        "stdcell_mm2": round(bound_stdcell_um2 / 1e6, 5),
        "stdcell_kge": round(bound_stdcell_um2 / (c.NAND2_UM2 * 1000.0), 2),
        "bound_hard_macros_count": sum(stat_macro_counts.values()),
        "bound_hard_macros_by_master": stat_macro_counts,
        "bound_hard_macros_by_group": bound_by_group,
        "bound_hard_sram_bare_um2": round(bound_sram_bare_um2, 2),
        "bound_hard_sram_bare_mm2": round(bound_sram_bare_um2 / 1e6, 5),
        "cut_sync_mem_v2_accounting": sync_cut_mapping,
        "async_expanded_to_ffs_arrays": len(async_kept_arrays),
        "async_expanded_to_ffs_kib": round(sum(a["bits"] for a in async_kept_arrays) / 8192.0, 4),
        "total_bare_bound_silicon_mm2": total_bare_bound_mm2,
        "total_bare_complete_silicon_mm2": total_bare_complete_mm2,
        "complete_sram_bare_mm2": round(sram_complete_bare_mm2, 5),
        "complete_sram_macro_count": sum(stat_macro_counts.values()) + sync_cut_mapping["mapped_ics55_macro_count"],
        "estimated_60pct_util_core_area_mm2": core_area_60util_mm2,
        "leakage_3rail_bound_mw": {
            ck: {
                "vdd_mw": round(v["total_leak_vdd_uw"] / 1000.0, 4),
                "vnw_mw": round(v["stdcell_leak_vnw_uw"] / 1000.0, 4),
                "all_rails_mw": round(v["total_leak_all_rails_uw"] / 1000.0, 4),
            }
            for ck, v in leak_bound["leakage_by_corner"].items()
        },
        "leakage_3rail_complete_mw": {
            ck: {
                "vdd_mw": round(v["total_leak_vdd_uw"] / 1000.0, 4),
                "vnw_mw": round(v["stdcell_leak_vnw_uw"] / 1000.0, 4),
                "all_rails_mw": round(v["total_leak_all_rails_uw"] / 1000.0, 4),
            }
            for ck, v in leak_complete["leakage_by_corner"].items()
        },
        "notable_submodules": {
            "mosaic_wcb": wcb_mod,
            "mosaic_chimera_v25_fe": cvm_mod,
            "mosaic_chimera_nano_mcu_fe": nano_mod,
            "mosaic_tile_l0": tl0_mod,
        },
        "top20_modules": all_mods[:20],
        "synth_verilog_path": str(synth_v),
    }
    write_json_atomic(out_json, res)
    print(
        f"[cores:{key}] DONE in {dt}s | bound_macros={res['bound_hard_macros_count']} ({res['bound_hard_sram_bare_mm2']} mm2) | "
        f"stdcell={res['stdcell_mm2']} mm2 ({res['stdcell_kge']} kGE, {res['total_ffs']} FFs) | "
        f"complete_bare={res['total_bare_complete_silicon_mm2']} mm2 | ltp={max_ltp}",
        flush=True,
    )
    return res


def run_synth_cores(max_workers: int = 3, targets_filter: list[str] | None = None, resume: bool = False) -> dict[str, Any]:
    skus = ensure_all_skus()
    ylib = c.ensure_yosys_filtered_lib(BUILD_DIR / "cache")
    db = c.load_leakage_area_db(ALL_SRAM_MACROS, cache_dir=BUILD_DIR / "cache")

    w4_files = [
        "rtl/common/mosaic_icg.sv",
        "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv",
        "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
        "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
        "products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv",
        "products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv",
        "rtl/core/lsu_cache/mosaic_ztso_snoop.sv",
        "rtl/core/backend/mosaic_core.sv",
        "products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv",
    ]
    w8_files = [
        "rtl/common/mosaic_icg.sv",
        "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv",
        "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
        "rtl/core/backend/mosaic_core.sv",
        "rtl/core/backend/mosaic_fused_dualcore.sv",
        "products/w4_chimera_mpu/rtl/w4_pod_top.sv",
        "products/w4_chimera_mpu/rtl/w8_pod_top.sv",
    ]
    w2_files = [
        "rtl/common/mosaic_icg.sv",
        "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv",
        "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
        "rtl/core/chimera/mosaic_chimera_nano_mcu_fe.sv",
        "rtl/core/backend/mosaic_core.sv",
        "products/w4_chimera_mpu/rtl/w2_chimera_mcu_top.sv",
    ]
    l2_files = [
        "rtl/common/mosaic_icg.sv",
        "rtl/common/mosaic_pkg.sv",
        "rtl/core/lsu_cache/mosaic_l2_coh_dir.sv",
    ]

    core_specs: dict[str, dict[str, Any]] = {
        "w4_i64_d64_wcb0": {
            "label": "W4 I64/D64 WCB=0 (Flagship W4_STD_PROD, 136 hard SRAM macros)",
            "top": "w4_chimera_mpu_top",
            "sku": "w4_i64_d64",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW4_ENFORCE_SKU_GEOM", "-DW4_DEFAULT_SKU_STD_PROD"],
            "params": ["-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=1", "-GSYNC_PRED_SRAM=1", "-GICG_EN=1", "-GOMNI_EN=1"],
            "files": w4_files,
            "expected_macro_total": 136,
        },
        "w4_i64_d64_wcb1": {
            "label": "W4 I64/D64 WCB=1 (Opt-In Core WCB, 136 hard SRAM macros)",
            "top": "w4_chimera_mpu_top",
            "sku": "w4_i64_d64",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW4_ENFORCE_SKU_GEOM", "-DW4_DEFAULT_SKU_STD_PROD", "-DW27_CORE_WCB_EN_OVERRIDE=1"],
            "params": ["-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=1", "-GSYNC_PRED_SRAM=1", "-GICG_EN=1", "-GOMNI_EN=1"],
            "files": w4_files,
            "expected_macro_total": 136,
        },
        "w4_i32_d64_wcb0": {
            "label": "W4 I32/D64 WCB=0 (Bounded-Code Secondary SKU, 126 hard SRAM macros)",
            "top": "w4_chimera_mpu_top",
            "sku": "w4_i32_d64",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW4_DEFAULT_SKU_STD_PROD"],
            "params": ["-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=1", "-GSYNC_PRED_SRAM=1", "-GICG_EN=1", "-GOMNI_EN=1"],
            "files": w4_files,
            "expected_macro_total": 126,
        },
        "w4_i32_d32_2way": {
            "label": "W4 I32/D32 2-Way WCB=0 (Rejected SKU, 86 hard SRAM macros)",
            "top": "w4_chimera_mpu_top",
            "sku": "w4_i32_d32",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW4_DEFAULT_SKU_STD_PROD"],
            "params": ["-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=1", "-GSYNC_PRED_SRAM=1", "-GICG_EN=1", "-GOMNI_EN=1"],
            "files": w4_files,
            "expected_macro_total": 86,
        },
        "w4_native_p0_notl0": {
            "label": "W4 Native RVA23 P0 (VM=0, AUX6=0, Tile-L0=0, 100 hard L1 macros — Iso-Feature Denominator for W8 Pod)",
            "top": "w4_chimera_mpu_top",
            "sku": "w4_i64_d64",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW4_ENFORCE_SKU_GEOM", "-DW4_DEFAULT_SKU_STD_PROD"],
            "params": [
                "-GUSE_ICS55_HARD_SRAM=1", "-GENABLE_TILE_L0=0", "-GSYNC_PRED_SRAM=1", "-GICG_EN=1",
                "-GENABLE_CHIMERA_VM_FETCH=0", "-GOMNI_EN=0", "-GENABLE_AUX6_RENAME=0",
            ],
            "files": w4_files,
            "expected_macro_total": 100,
        },
        "w2_chimera_mcu": {
            "label": "W2_CHIMERA_MCU (Canonical 2W DEC_W=2, VLEN128, Chimera-Nano UOC32, USE_ICS55_HARD_SRAM=1)",
            "top": "w2_chimera_mcu_top",
            "sku": "w2_mcu",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55"],
            "params": ["-GUSE_ICS55_HARD_SRAM=1", "-GICG_EN=1", "-GVEC_ENABLE=1", "-GVLEN=128"],
            "files": w2_files,
        },
        "l2_coh_dir_256k": {
            "label": "Shared MoXOR-L2 Coherence Directory (256 KiB, 2 Masters, 4 Banks, 256 Sets, 4 Ways, ECC=1)",
            "top": "mosaic_l2_coh_dir",
            "sku": None,
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55"],
            "params": [
                "-GNUM_MASTERS=2", "-GNUM_BANKS=4", "-GNUM_SETS=256",
                "-GTAG_WAYS=4", "-GDATA_WAYS=4", "-GPA_W=48", "-GAXI_DATA_W=64", "-GECC_EN=1", "-GICG_EN=1",
            ],
            "files": l2_files,
            "blackbox_modules": ["mosaic_sram_1rw"],
            "skip_ltp": True,
        },
        "w8_pod_wcb0_rem0": {
            "label": "W8 Pod Default (W8_POD_F2 Full-Geom, 2xW4 Split <-> 1xW8 Fused, WCB=0, REM=0)",
            "top": "w8_pod_top",
            "sku": "w8_pod",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55"],
            "params": [
                "-GTRUE_DONOR_POD_EN=1", "-GVEC_ENABLE=1", "-GSYNC_PRED_SRAM=1",
                "-GENABLE_CHIMERA_VM_FETCH=0", "-GUSE_ICS55_HARD_SRAM=0", "-GICG_EN=1",
            ],
            "files": w8_files,
        },
        "w8_pod_wcb1_rem0": {
            "label": "W8 Pod WCB=1 (W8_POD_F2 Full-Geom, W27_CORE_WCB_EN=1, REM=0)",
            "top": "w8_pod_top",
            "sku": "w8_pod",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW27_CORE_WCB_EN_OVERRIDE=1"],
            "params": [
                "-GTRUE_DONOR_POD_EN=1", "-GVEC_ENABLE=1", "-GSYNC_PRED_SRAM=1",
                "-GENABLE_CHIMERA_VM_FETCH=0", "-GUSE_ICS55_HARD_SRAM=0", "-GICG_EN=1",
            ],
            "files": w8_files,
        },
        "w8_pod_wcb0_rem1": {
            "label": "W8 Pod REM=1 (W8_POD_F2 Full-Geom, WCB=0, W27_POD_REMOTE_ALU_EN=1)",
            "top": "w8_pod_top",
            "sku": "w8_pod",
            "defines": ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55", "-DW27_POD_REMOTE_ALU_EN_OVERRIDE=1"],
            "params": [
                "-GTRUE_DONOR_POD_EN=1", "-GVEC_ENABLE=1", "-GSYNC_PRED_SRAM=1",
                "-GENABLE_CHIMERA_VM_FETCH=0", "-GUSE_ICS55_HARD_SRAM=0", "-GICG_EN=1",
            ],
            "files": w8_files,
        },
    }

    keys = targets_filter if targets_filter else list(core_specs.keys())
    results: dict[str, Any] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as ex:
        futs = {
            ex.submit(synthesize_one_core_target, key=k, spec=core_specs[k], skus=skus, ylib=ylib, db=db, resume=resume): k
            for k in keys
        }
        for f in concurrent.futures.as_completed(futs):
            k = futs[f]
            results[k] = f.result()

    out_path = BUILD_DIR / "cores" / "all_cores_synth_summary.json"
    existing = json.loads(out_path.read_text()) if out_path.is_file() else {}
    existing.update(results)
    write_json_atomic(out_path, existing)
    return existing


# ============================================================================
# STAGE 4: BLOCK B & C — Targeted Post-GRT OpenROAD PnR & Buffered 4-Corner
#          OpenSTA + Power on Wave 27 Changed & Core-Limiting Sub-Blocks
# ============================================================================
def run_buffered_or_grt_block(
    *,
    key: str,
    spec: dict[str, Any],
    skus: dict[str, Path],
    ylib: Path,
    db: dict[str, Any],
    threads: int = 6,
    resume: bool = False,
    synth_only: bool = False,
) -> dict[str, Any]:
    wdir = BUILD_DIR / "blocks_bc" / key
    wdir.mkdir(parents=True, exist_ok=True)
    res_path = wdir / "block_result.json"
    if resume and res_path.is_file():
        print(f"[blocks-bc:{key}] Reusing {res_path}", flush=True)
        return json.loads(res_path.read_text())

    top = spec["top"]
    sku_rtl = skus[spec["sku"]] if spec.get("sku") else None
    macros = spec.get("macros", [])
    period_ns = float(spec["period_ns"])
    abc_d_ps = int(spec.get("abc_d_ps", 2500))
    mode = spec.get("mode", "buffered_sta")  # "grt_spef" or "buffered_sta"

    synth_v = wdir / f"{top}_synth.v"
    ylog = wdir / "yosys_synth.log"
    if not (resume and synth_v.is_file() and ylog.is_file()):
        macro_reads = "\n".join(f"read_liberty -lib {c.sram_host_paths(m)['lib_tt']}" for m in macros)
        macro_stats = " ".join(f"-liberty {c.sram_host_paths(m)['lib_tt']}" for m in macros)
        abc_scr = wdir / "abc.script"
        abc_scr.write_text("&get -n; &st; &syn2; &if -g -K 6; &nf; &put;\n")
        inc_dirs = ([f"-I{sku_rtl}"] if sku_rtl else []) + [
            "-Irtl/common", "-Irtl/core", "-Iproducts/w4_chimera_mpu/rtl", "-Iproducts/w4_chimera_mpu/nodes/icsprout55",
        ]
        cut_sync = spec.get("cut_sync_mem", False)
        cut_pod_l0 = spec.get("cut_pod_l0_512", False)
        no_imp = "--no-implicit-memories" if spec.get("no_implicit_memories", False) else ""
        bb_mods = spec.get("blackbox_modules", [])
        bb_flags = " ".join(f"--blackboxed-module {m}" for m in bb_mods)
        cut_lines = []
        if cut_sync:
            cut_lines += [
                "delete t:$mem_v2 r:RD_CLK_ENABLE=1'b1 %i",
                "delete t:$mem_v2 r:RD_CLK_ENABLE=2'b11 %i",
                "delete t:$mem_v2 r:RD_CLK_ENABLE=4'b1111 %i",
            ]
        if cut_pod_l0:
            cut_lines.append("delete t:$mem_v2 r:WIDTH=512 %i")
        if bb_mods:
            # Drop blackbox cell stubs after hierarchy/opt so OpenROAD sees real combinational/sequential bank logic cleanly
            # (SRAM wrapper logic & macro area are already accounted in core_synth_result.json).
            for bm in bb_mods:
                cut_lines.append(f"delete t:{bm}")
                cut_lines.append(f"delete t:*mosaic_sram_1rw*")
        cut_block = "\n".join(cut_lines)
        ys = f"""read_liberty -lib {c.HOST_SC_LIB_TT}
read_liberty -lib {ylib}
{macro_reads}
read_slang --std 1800-2017 --single-unit --libraries-inherit-macros {no_imp} {bb_flags} --unroll-limit=65536 \\
  {" ".join(spec.get("defines", ["-DSYNTHESIS", "-DSYNTH_ICSPROUT55"]))} \\
  {" ".join(spec.get("params", []))} \\
  {" ".join(inc_dirs)} \\
  -Y .sv -y rtl/core -y rtl/common -y products/w4_chimera_mpu/nodes/icsprout55 \\
  --top {top} {" ".join(spec["files"])}
hierarchy -check -top {top}
proc
chformal -remove
opt_expr
opt_clean
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
flatten
opt_expr
opt_clean
memory -nomap
opt_clean
{cut_block}
memory_map
select -assert-none t:$mem_v2
opt -fast
techmap
opt -fast
dfflibmap -liberty {ylib}
abc -D {abc_d_ps} -liberty {ylib} -script {abc_scr}
opt_clean
setundef -zero -undriven
opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports
opt_clean -purge
stat -liberty {c.HOST_SC_LIB_TT} {macro_stats}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
        (wdir / "synth.ys").write_text(ys)
        env = os.environ.copy()
        env["OMP_NUM_THREADS"] = "1"
        t0 = time.monotonic()
        p = subprocess.run(
            ["yosys", "-m", c.SLANG_SO, "-s", str(wdir / "synth.ys")],
            cwd=str(REPO_ROOT), env=env, capture_output=True, text=True, timeout=3600,
        )
        synth_s = round(time.monotonic() - t0, 2)
        ylog.write_text(p.stdout + p.stderr)
        if p.returncode != 0 or not synth_v.is_file():
            raise RuntimeError(f"[blocks-bc:{key}] Yosys failed:\n{(p.stdout + p.stderr)[-1500:]}")
        print(f"[blocks-bc:{key}] Yosys DONE in {synth_s}s", flush=True)
    else:
        synth_s = 0.0

    pre_counts = c.count_verilog_leaf_cells(synth_v, top)
    pre_phys = c.evaluate_multi_rail_leakage_and_area(pre_counts, db)
    if synth_only:
        return {"key": key, "synth_only": True, "synth_wall_s": synth_s, "pre_pnr": pre_phys}
    clk_port = spec.get("clk_port", "clk_i")
    sdc_txt = c.build_standard_sdc(design_name=top, clk_port=clk_port, period_ns=period_ns, io_frac=spec.get("io_frac", 0.20))
    (wdir / f"{top}.sdc").write_text(sdc_txt)

    macro_lefs = "\n".join(f"read_lef {c.sram_container_paths(m)['lef']}" for m in macros)
    macro_ss_reads = "\n".join(f"read_liberty {c.sram_container_paths(m)['lib_ss']}" for m in macros)
    macro_tt_reads = "\n".join(f"read_liberty {c.sram_container_paths(m)['lib_tt']}" for m in macros)

    if mode == "grt_spef":
        # Full OpenROAD floorplan + macro placement (if any) + global_placement + repair_design + repair_timing + GRT + SPEF!
        if not macros:
            fp_block = f"""initialize_floorplan -utilization 45 -aspect_ratio 1.0 -core_space 10 -site SC9T_site
{c.ICS55_TRACKS_AND_RC_TCL}
place_pins -hor_layers {{MET3 MET5}} -ver_layers {{MET2 MET4}}"""
        else:
            net_insts = c.parse_netlist_macros(synth_v)
            place_lines = [
                r"""proc place_sram_grid {norm_name x_um y_um} {
  set block [ord::get_db_block]
  set dbu [$block getDbUnitsPerMicron]
  foreach inst [$block getInsts] {
    regsub -all {\\} [$inst getName] "" clean
    if {$clean eq $norm_name} {
      $inst setOrient R0
      $inst setLocation [expr {int(round($x_um * $dbu))}] [expr {int(round($y_um * $dbu))}]
      $inst setPlacementStatus FIRM
      return
    }
  }
}"""
            ]
            # Arrange macros cleanly on left/right edges leaving a clean center stdcell channel
            n_mac = len(net_insts)
            cols = 2 if n_mac <= 4 else 4
            cur_x, cur_y, row_h, col_i = 20.0, 21.6, 0.0, 0
            max_x = 0.0
            for iname, master in sorted(net_insts.items()):
                mw = c.MACRO_SPECS[master]["w"]
                mh = c.MACRO_SPECS[master]["h"]
                place_lines.append(f"place_sram_grid {{{iname}}} {cur_x:.2f} {cur_y:.2f}")
                max_x = max(max_x, cur_x + mw)
                row_h = max(row_h, mh)
                col_i += 1
                if col_i >= cols:
                    col_i = 0
                    cur_x = 20.0
                    cur_y += row_h + 36.0
                    row_h = 0.0
                else:
                    cur_x += mw + 36.0
            needed_y = cur_y + row_h + 60.0
            extra_sc_h = (pre_phys["stdcell_area_um2"] / 0.35) / max(max_x, 400.0)
            side_w = math.ceil((max(max_x + 40.0, 600.0)) / 20.0) * 20.0
            side_h = math.ceil((needed_y + extra_sc_h + 40.0) / 18.0) * 18.0
            fp_block = f"""initialize_floorplan -die_area {{0 0 {side_w:.2f} {side_h:.2f}}} -core_area {{10.0 10.8 {side_w-10.0:.2f} {side_h-10.8:.2f}}} -site SC9T_site
{c.ICS55_TRACKS_AND_RC_TCL}
{chr(10).join(place_lines)}
cut_rows -halo_width_x 4.0 -halo_width_y 5.4
place_pins -hor_layers {{MET3 MET5}} -ver_layers {{MET2 MET4}}"""

        prep_tcl = f"""set_thread_count {threads}
read_lef {c.C_TECH_LEF}
read_lef {c.std_container_lef('SVT')}
{macro_lefs}
read_liberty {c.std_container_lib('SVT', 'tt')}
{macro_tt_reads}
read_verilog /work/{synth_v.name}
link_design {top}
read_sdc /work/{top}.sdc
set_dont_use {{{c.OPENROAD_DONT_USE}}}
{fp_block}
global_placement -density 0.45 -routability_driven -timing_driven
catch {{repair_tie_fanout -separation 10 TIELOX1_9TSVT/Y}}
catch {{repair_tie_fanout -separation 10 TIEHIX1_9TSVT/Y}}
repair_design -slew_margin 10 -cap_margin 10
detailed_placement
estimate_parasitics -placement
repair_timing -setup -setup_margin 0.050 -effort medium -max_passes 2 -max_iterations 500
detailed_placement
set_routing_layers -signal MET1-T4M2 -clock MET3-T4M2
set_global_routing_layer_adjustment MET1 0.50
set_global_routing_layer_adjustment MET2 0.25
set_global_routing_layer_adjustment MET3 0.20
global_route -congestion_iterations 25 -allow_congestion
estimate_parasitics -global_routing -spef_file /tmp/out/grt.spef
write_db /tmp/out/grt.odb
puts "W27_BLOCK_GRT_DONE"
"""
        stage_label = "post_grt_spef_ideal_clk_estimated_lef_rc"
        use_spef = True
    else:
        # Hard-SRAM block or large block: logical-fanout-buffered `repair_design` in OpenROAD (SVT, ideal clock, estimated_lef_rc)!
        # Compute generous auto-floorplan area covering stdcells + macros so initialize_floorplan succeeds cleanly.
        tot_um2 = max(25000.0, (pre_phys["stdcell_area_um2"] / 0.35) + (pre_phys["sram_bare_area_um2"] * 2.5))
        side = math.ceil(math.sqrt(tot_um2) / 10.0) * 10.0 + 40.0
        # Place macros cleanly on grid if any
        net_insts = c.parse_netlist_macros(synth_v)
        place_lines = []
        if net_insts:
            place_lines.append(
                r"""proc place_sram_grid {norm_name x_um y_um} {
  set block [ord::get_db_block]
  set dbu [$block getDbUnitsPerMicron]
  foreach inst [$block getInsts] {
    regsub -all {\\} [$inst getName] "" clean
    if {$clean eq $norm_name} {
      $inst setOrient R0
      $inst setLocation [expr {int(round($x_um * $dbu))}] [expr {int(round($y_um * $dbu))}]
      $inst setPlacementStatus FIRM
      return
    }
  }
}"""
            )
            cur_x, cur_y, row_h = 20.0, 21.6, 0.0
            max_w = max(side - 20.0, 1400.0)
            for iname, master in sorted(net_insts.items()):
                mw = c.MACRO_SPECS[master]["w"]
                mh = c.MACRO_SPECS[master]["h"]
                if cur_x + mw + 10.0 > max_w:
                    cur_x = 20.0
                    cur_y += row_h + 10.8
                    row_h = 0.0
                place_lines.append(f"place_sram_grid {{{iname}}} {cur_x:.2f} {cur_y:.2f}")
                cur_x += mw + 10.0
                row_h = max(row_h, mh)
            side_w = max(side, max_w + 20.0)
            side_h = max(side, math.ceil((cur_y + row_h + 40.0) / 18.0) * 18.0)
        else:
            side_w = side_h = side

        prep_tcl = f"""set_thread_count {threads}
read_lef {c.C_TECH_LEF}
read_lef {c.std_container_lef('SVT')}
{macro_lefs}
read_liberty {c.std_container_lib('SVT', 'tt')}
{macro_tt_reads}
read_verilog /work/{synth_v.name}
link_design {top}
read_sdc /work/{top}.sdc
set_dont_use {{{c.OPENROAD_DONT_USE}}}
initialize_floorplan -die_area {{0 0 {side_w:.2f} {side_h:.2f}}} -core_area {{10.0 10.8 {side_w-10.0:.2f} {side_h-10.8:.2f}}} -site SC9T_site
{c.ICS55_TRACKS_AND_RC_TCL}
set_max_fanout 16 [current_design]
repair_design -slew_margin 10 -cap_margin 10
repair_timing -setup -setup_margin 0.050 -effort medium -max_passes 2 -max_iterations 500
write_db /tmp/out/grt.odb
puts "W27_BLOCK_BUFFERED_DONE"
"""
        stage_label = "post_synth_buffered_repaired_ideal_clk_logical_fanout"
        use_spef = False

    (wdir / "prep.tcl").write_text(prep_tcl)
    for ck in CORNERS_4:
        (wdir / f"sta_{ck}.tcl").write_text(
            build_4corner_odb_sta_tcl(
                design_name=top,
                corner=ck,
                macros=macros,
                period_ns=period_ns,
                multi_vt=False,
                use_spef=use_spef,
                propagated_clock=False,
                odb_rel="/tmp/out/grt.odb",
                spef_rel="/tmp/out/grt.spef",
            )
        )

    odir = wdir / "sta_out"
    shell_cmd = "\n".join(
        [f"{OPENROAD_BIN} -exit /work/prep.tcl > /tmp/out/openroad.log 2>&1"]
        + [f"{OPENROAD_BIN} -exit /work/sta_{ck}.tcl >> /tmp/out/openroad.log 2>&1" for ck in CORNERS_4]
        + [
            'for ck in TT SS FF FF_HOT; do grep -q "W27_STA_${ck} " /tmp/out/openroad.log || { echo "Missing W27_STA_${ck}" >&2; exit 1; }; done',
            "rm -f /tmp/out/grt.odb /tmp/out/grt*.spef",
        ]
    )
    t_s0 = time.monotonic()
    run_docker_openroad_batch(work_dir=wdir, out_dir=odir, shell_script=shell_cmd, timeout_s=3600, tag=key)
    sta_s = round(time.monotonic() - t_s0, 2)

    olog = (odir / "openroad.log").read_text(errors="replace")
    post_counts = load_leaf_counts_tsv(odir / "leaf_counts.tsv")
    post_phys = c.evaluate_multi_rail_leakage_and_area(post_counts, db)
    corners_out = {
        ck: parse_sta_corner_outputs(out_dir=odir, corner=ck, period_ns=period_ns, log_txt=olog)
        for ck in CORNERS_4
    }
    enrich_4corner_power(corners_out, post_phys)

    res = {
        "key": key,
        "label": spec["label"],
        "top_module": top,
        "stage": stage_label,
        "parasitic_source": c.PARASITIC_SOURCE,
        "period_ns": period_ns,
        "synth_wall_s": synth_s,
        "sta_wall_s": sta_s,
        "pre_pnr": {
            "stdcells": pre_phys["stdcells"],
            "ffs": pre_phys["ffs"],
            "stdcell_area_um2": pre_phys["stdcell_area_um2"],
            "stdcell_kge": pre_phys["stdcell_kge"],
            "sram_macro_count": pre_phys["sram_macro_count"],
            "sram_bare_area_um2": pre_phys["sram_bare_area_um2"],
        },
        "post_stage_physical": {
            "stdcells": post_phys["stdcells"],
            "ffs": post_phys["ffs"],
            "stdcell_area_um2": post_phys["stdcell_area_um2"],
            "stdcell_kge": post_phys["stdcell_kge"],
            "sram_macro_count": post_phys["sram_macro_count"],
            "sram_bare_area_um2": post_phys["sram_bare_area_um2"],
            "total_silicon_um2": post_phys["total_silicon_um2"],
        },
        "corners": corners_out,
    }
    write_json_atomic(res_path, res)
    print(
        f"[blocks-bc:{key}] ({stage_label}) TT R2R={corners_out['tt']['fmax_reg2reg_mhz']} / IO={corners_out['tt']['fmax_all_io_mhz']} MHz | "
        f"SS R2R={corners_out['ss']['fmax_reg2reg_mhz']} / IO={corners_out['ss']['fmax_all_io_mhz']} MHz | "
        f"kGE={post_phys['stdcell_kge']} | macros={post_phys['sram_macro_count']} | "
        f"TT_pwr={corners_out['tt'].get('power_summary_mw', {}).get('total_all_rails_mw')} mW",
        flush=True,
    )
    return res


def run_blocks_bc_sta(
    threads: int = 6,
    keys_filter: list[str] | None = None,
    resume: bool = False,
    synth_only: bool = False,
    max_workers: int = 4,
) -> dict[str, Any]:
    skus = ensure_all_skus()
    ylib = c.ensure_yosys_filtered_lib(BUILD_DIR / "cache")
    db = c.load_leakage_area_db(ALL_SRAM_MACROS, cache_dir=BUILD_DIR / "cache")

    block_specs: dict[str, dict[str, Any]] = {
        "w27_mosaic_wcb_e4": {
            "label": "Wave 27 Dual-Snoop 4-Entry 64B WCB (mosaic_wcb.sv, ld_snoop2 + urgency telemetry)",
            "top": "mosaic_wcb",
            "sku": "w4_i64_d64",
            "params": ["-GWCB_ENTRIES=4", "-GPA_W=56", "-GBEAT_DRAIN_EN=1", "-GLINE_WORDS=8", "-GIDLE_THRESH=8"],
            "files": ["rtl/core/lsu_cache/mosaic_wcb.sv"],
            "macros": [],
            "clk_port": "clk",
            "period_ns": 2.500,
            "abc_d_ps": 1500,
            "mode": "grt_spef",
        },
        "w27_l1i_mshr_i64": {
            "label": "W4 L1I 64 KiB 4-Way Hard-SRAM (mosaic_mshr, 256x4, 20 macros: 16x 256x128 + 4x 256x64)",
            "top": "mosaic_mshr",
            "sku": "w4_i64_d64",
            "params": ["-GSETS=256", "-GWAYS=4", "-GSYNC_TAG_EN=1", "-GUSE_ICS55_HARD_SRAM=1", "-GLINE_BITS=512"],
            "files": [
                "rtl/common/mosaic_pkg.sv",
                "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
                "rtl/core/lsu_cache/mosaic_mshr.sv",
            ],
            "macros": ["ics55_ecos_sram_256x128_m4", "ics55_ecos_sram_256x64_m4_ww"],
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_l1i_mshr_i32": {
            "label": "W4 L1I 32 KiB 2-Way Hard-SRAM (mosaic_mshr, 256x2, 10 macros: 8x 256x128 + 2x 256x64)",
            "top": "mosaic_mshr",
            "sku": "w4_i32_d64",
            "params": ["-GSETS=256", "-GWAYS=2", "-GSYNC_TAG_EN=1", "-GUSE_ICS55_HARD_SRAM=1", "-GLINE_BITS=512"],
            "files": [
                "rtl/common/mosaic_pkg.sv",
                "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
                "rtl/core/lsu_cache/mosaic_mshr.sv",
            ],
            "macros": ["ics55_ecos_sram_256x128_m4", "ics55_ecos_sram_256x64_m4_ww"],
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_l1d_bank_d64": {
            "label": "W4 L1D Bank 32 KiB 4-Way Hard-SRAM (mosaic_cache_bank, 128x4, 40 macros: 32x 128x64 + 8x 128x32)",
            "top": "mosaic_cache_bank",
            "sku": "w4_i64_d64",
            "params": ["-GBANK_SETS=128", "-GWAYS=4", "-GUSE_ICS55_HARD_SRAM=1", "-GUSE_ICS55_TAG_SRAM=1"],
            "files": [
                "rtl/common/mosaic_pkg.sv",
                "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
                "rtl/core/lsu_cache/mosaic_cache_bank.sv",
            ],
            "macros": ["ics55_ecos_sram_128x64_m4_vt2", "ics55_ecos_sram_128x32_m4_ww"],
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_l1d_bank_d32": {
            "label": "W4 L1D Bank 16 KiB 2-Way Hard-SRAM (mosaic_cache_bank, 128x2, 20 macros: 16x 128x64 + 4x 128x32)",
            "top": "mosaic_cache_bank",
            "sku": "w4_i32_d32",
            "params": ["-GBANK_SETS=128", "-GWAYS=2", "-GUSE_ICS55_HARD_SRAM=1", "-GUSE_ICS55_TAG_SRAM=1"],
            "files": [
                "rtl/common/mosaic_pkg.sv",
                "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
                "rtl/core/lsu_cache/mosaic_cache_bank.sv",
            ],
            "macros": ["ics55_ecos_sram_128x64_m4_vt2", "ics55_ecos_sram_128x32_m4_ww"],
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_chimera_nano_mcu_fe": {
            "label": "W2_CHIMERA_MCU Chimera-Nano FE (EMIT_W=2, UOC=32, 2x 256x64_m4_ww hard SRAMs)",
            "top": "mosaic_chimera_nano_mcu_fe",
            "sku": "w2_mcu",
            "params": ["-GEMIT_W=2", "-GUOC_ENTRIES=32", "-GUSE_ICS55_HARD_SRAM=1", "-GICG_EN=1"],
            "files": [
                "rtl/common/mosaic_icg.sv",
                "rtl/core/chimera/mosaic_chimera_nano_mcu_fe.sv",
            ],
            "macros": ["ics55_ecos_sram_256x64_m4_ww"],
            "clk_port": "clk_i",
            "period_ns": 7.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_l2_bank_64k": {
            "label": "Shared MoXOR-L2 64 KiB Bank Control/Directory/Coherence (1 of 4 banks of 256 KiB L2, ECC=1, 8x mosaic_sram_1rw cut)",
            "top": "mosaic_l2_bank",
            "sku": None,
            "params": [
                "-GNUM_MASTERS=2", "-GNUM_SETS=256", "-GTAG_WAYS=4", "-GDATA_WAYS=4",
                "-GPA_W=48", "-GAXI_DATA_W=64", "-GECC_EN=1", "-GICG_EN=1",
            ],
            "files": [
                "rtl/common/mosaic_icg.sv",
                "rtl/common/mosaic_pkg.sv",
                "rtl/core/lsu_cache/mosaic_l2_bank.sv",
            ],
            "macros": [],
            "no_implicit_memories": True,
            "blackbox_modules": ["mosaic_sram_1rw"],
            "clk_port": "clk_i",
            "period_ns": 7.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_pod_l0_16k": {
            "label": "W8 Pod 16 KiB Split/Merge Coherent Pod L0 (mosaic_tile_l0_pod_coh, BANK_LINES=128, SYNC_DATA_RD=1)",
            "top": "mosaic_tile_l0_pod_coh",
            "sku": "w8_pod",
            "params": ["-GBANK_LINES=128", "-GLINE_WORDS=8", "-GPA_W=64", "-GSYNC_DATA_RD=1"],
            "files": ["rtl/core/lsu_cache/mosaic_tile_l0_pod_coh.sv"],
            "macros": [],
            "no_implicit_memories": True,
            "cut_pod_l0_512": True,
            "clk_port": "clk_i",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "grt_spef",
        },
        "w27_w4_store_queue": {
            "label": "W4 Flagship 24-Entry Store Queue (mosaic_store_queue, W4_STD_PROD)",
            "top": "mosaic_store_queue",
            "sku": "w4_i64_d64",
            "params": [],
            "files": ["rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", "rtl/core/lsu_cache/mosaic_store_queue.sv"],
            "macros": [],
            "no_implicit_memories": True,
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "grt_spef",
        },
        "w27_w4_load_queue": {
            "label": "W4 Flagship 32-Entry Load Queue (mosaic_load_queue, W4_STD_PROD)",
            "top": "mosaic_load_queue",
            "sku": "w4_i64_d64",
            "params": [],
            "files": ["rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", "rtl/core/lsu_cache/mosaic_load_queue.sv"],
            "macros": [],
            "no_implicit_memories": True,
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_w4_rename": {
            "label": "W4 Flagship 4-Wide Rename & Checkpoint Table (mosaic_rename, W4_STD_PROD)",
            "top": "mosaic_rename",
            "sku": "w4_i64_d64",
            "params": ["-GLANES=4", "-GCOMMIT_LANES=4", "-GNUM_BR_CKPT=8", "-GPIPE_RENAME=1"],
            "files": ["rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", "rtl/core/backend/mosaic_rename.sv"],
            "macros": [],
            "no_implicit_memories": True,
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "buffered_sta",
        },
        "w27_w4_rob": {
            "label": "W4 Flagship 128-Entry ROB (mosaic_rob, W4_STD_PROD)",
            "top": "mosaic_rob",
            "sku": "w4_i64_d64",
            "params": ["-GALLOC_LANES=4", "-GRET_LANES=4"],
            "files": ["rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", "rtl/core/backend/mosaic_rob.sv"],
            "macros": [],
            "no_implicit_memories": True,
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "grt_spef",
        },
        "w27_l1i_mshr_i64_grt": {
            "label": "W4 L1I 64 KiB 4-Way Hard-SRAM Post-GRT SPEF (mosaic_mshr, 256x4, 20 macros)",
            "top": "mosaic_mshr",
            "sku": "w4_i64_d64",
            "params": ["-GSETS=256", "-GWAYS=4", "-GSYNC_TAG_EN=1", "-GUSE_ICS55_HARD_SRAM=1", "-GLINE_BITS=512"],
            "files": [
                "rtl/common/mosaic_pkg.sv",
                "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
                "rtl/core/lsu_cache/mosaic_mshr.sv",
            ],
            "macros": ["ics55_ecos_sram_256x128_m4", "ics55_ecos_sram_256x64_m4_ww"],
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "grt_spef",
        },
        "w27_l1i_mshr_i32_grt": {
            "label": "W4 L1I 32 KiB 2-Way Hard-SRAM Post-GRT SPEF (mosaic_mshr, 256x2, 10 macros)",
            "top": "mosaic_mshr",
            "sku": "w4_i32_d64",
            "params": ["-GSETS=256", "-GWAYS=2", "-GSYNC_TAG_EN=1", "-GUSE_ICS55_HARD_SRAM=1", "-GLINE_BITS=512"],
            "files": [
                "rtl/common/mosaic_pkg.sv",
                "products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv",
                "rtl/core/lsu_cache/mosaic_mshr.sv",
            ],
            "macros": ["ics55_ecos_sram_256x128_m4", "ics55_ecos_sram_256x64_m4_ww"],
            "clk_port": "clk",
            "period_ns": 6.000,
            "abc_d_ps": 2500,
            "mode": "grt_spef",
        },
        "w27_chimera_nano_grt": {
            "label": "W2_CHIMERA_MCU Chimera-Nano FE Post-GRT SPEF (EMIT_W=2, UOC=32, 2x 256x64_m4_ww)",
            "top": "mosaic_chimera_nano_mcu_fe",
            "sku": "w2_mcu",
            "params": ["-GEMIT_W=2", "-GUOC_ENTRIES=32", "-GUSE_ICS55_HARD_SRAM=1", "-GICG_EN=1"],
            "files": [
                "rtl/common/mosaic_icg.sv",
                "rtl/core/chimera/mosaic_chimera_nano_mcu_fe.sv",
            ],
            "macros": ["ics55_ecos_sram_256x64_m4_ww"],
            "clk_port": "clk_i",
            "period_ns": 7.000,
            "abc_d_ps": 2500,
            "mode": "grt_spef",
        },
    }

    keys = keys_filter if keys_filter else list(block_specs.keys())
    results: dict[str, Any] = {}
    if synth_only:
        with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as ex:
            futs = {
                ex.submit(
                    run_buffered_or_grt_block,
                    key=k, spec=block_specs[k], skus=skus, ylib=ylib, db=db,
                    threads=threads, resume=resume, synth_only=True,
                ): k
                for k in keys
            }
            for f in concurrent.futures.as_completed(futs):
                k = futs[f]
                results[k] = f.result()
        return results

    for k in keys:
        results[k] = run_buffered_or_grt_block(
            key=k, spec=block_specs[k], skus=skus, ylib=ylib, db=db, threads=threads, resume=resume,
        )

    out_path = BUILD_DIR / "blocks_bc" / "blocks_bc_sta_summary.json"
    existing = json.loads(out_path.read_text()) if out_path.is_file() else {}
    existing.update(results)
    write_json_atomic(out_path, existing)
    return existing


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--stage",
        choices=["block-a-uoc", "block-a-fe", "synth-cores", "blocks-bc", "all"],
        required=True,
    )
    ap.add_argument("--threads", type=int, default=6)
    ap.add_argument("--max-workers", type=int, default=3)
    ap.add_argument("--targets", nargs="*", default=None)
    ap.add_argument("--resume", action="store_true")
    ap.add_argument("--synth-only", action="store_true")
    args = ap.parse_args()

    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    if args.stage in ("block-a-uoc", "all"):
        run_block_a_uoc(threads=args.threads, resume=args.resume)
    if args.stage in ("block-a-fe", "all"):
        run_block_a_fe(threads=args.threads, resume=args.resume)
    if args.stage in ("synth-cores", "all"):
        run_synth_cores(max_workers=args.max_workers, targets_filter=args.targets, resume=args.resume)
    if args.stage in ("blocks-bc", "all"):
        run_blocks_bc_sta(
            threads=args.threads, keys_filter=args.targets, resume=args.resume,
            synth_only=args.synth_only, max_workers=args.max_workers,
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
