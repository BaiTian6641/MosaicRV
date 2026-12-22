#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Host-Only Yosys `synth_xilinx -family xcup -uram` Sizing for:
  1. Hardened R4 AWS EC2 F2 Custom Logic Shell (`cl_mosaicrv_ocl_regs`,
     `cl_mosaicrv_axi_bridge`, `cl_mosaicrv_ddr_arb`, `w4_chimera_mpu_axi4_bridge`)
  2. Explicit Separate-Identity FPGA Bring-Up Configuration (`CL_PROFILE=W4_F2_BRINGUP`,
     `OCL_PROFILE_ID="F2BU"`, distinct `hw_cfg_hash64`, full RV64GCV+Sv48+16KB+
     OpenSBI/Linux+Wasm+Chimera compatibility)

Uses the EXACT SAME apples-to-apples Yosys `read_slang` + two-step `synth_xilinx
-family xcup -uram -noiopad -noclkbuf -nosrl` + `abc -lut 6` + recursive whitebox
leaf counting methodology as `vu47p_post_opt_sizing.json` (`W4_STD_PROD`), with
`OMP_NUM_THREADS=1`, ZERO Docker/OpenROAD, and strict `0 $dlatch / 0 $div / 0 $mod`.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
AWS_F2_DIR = SCRIPT_DIR.parent
PROD_DIR = AWS_F2_DIR.parents[1]
REPO_ROOT = PROD_DIR.parents[1]

SLANG_SO = os.environ.get(
    "YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
)

VU47P_BUDGET = {
    "device": "XCVU47P (AWS EC2 F2 UltraScale+ xcup)",
    "part": "xcvu47p-fsvh2892-2-e",
    "lut6": 1_303_680,
    "ff": 2_607_360,
    "bram36": 2_016,
    "uram288": 960,
    "dsp48e2": 9_024,
    "max_lut_util_pct": 65.0,
    "f2_shell_reserve_lut6": 195_552,
    "f2_shell_reserve_ff": 312_883,
    "f2_shell_reserve_bram36": 202,
}


def R(rel: str) -> str:
    return str(REPO_ROOT / rel)


CORE_PKGS = [
    R("rtl/common/mosaic_pkg.sv"),
    R("rtl/common/mosaic_uop_pkg.sv"),
    R("rtl/common/mosaic_htlb_pkg.sv"),
]
PROD_PKG = R("products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv")
PROD_TOP = R("products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv")

CORE_RTL = [
    R("rtl/common/mosaic_icg.sv"),
    R("rtl/common/mosaic_fifo.sv"),
    R("rtl/common/mosaic_skid_buffer.sv"),
    R("rtl/core/sram/mosaic_sram_1rw.sv"),
    R("rtl/core/sram/mosaic_sram_1r1w.sv"),
    R("rtl/core/lsu_cache/mosaic_ztso_snoop.sv"),
    R("rtl/core/backend/mosaic_alu.sv"),
    R("rtl/core/lsu_cache/mosaic_amo_alu.sv"),
    R("rtl/core/lsu_cache/mosaic_amo_unit.sv"),
    R("rtl/common/mosaic_arbiter.sv"),
    R("rtl/core/backend/mosaic_aux6_rename.sv"),
    R("rtl/core/backend/mosaic_bottleneck_ctrl.sv"),
    R("rtl/core/frontend/mosaic_branch_cmp.sv"),
    R("rtl/core/frontend/mosaic_branch_target.sv"),
    R("rtl/core/lsu_cache/mosaic_cache.sv"),
    R("rtl/core/lsu_cache/mosaic_cache_bank.sv"),
    R("rtl/core/lsu_cache/mosaic_cache_line_bridge.sv"),
    R("rtl/core/backend/mosaic_cfi_unit.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_cbc.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv"),
    R("rtl/core/chimera/mosaic_chimera_l2_uoc.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_peephole.sv"),
    R("rtl/core/chimera/mosaic_chimera_uop_bridge.sv"),
    R("rtl/core/chimera/mosaic_chimera_uop_cache.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_v25_fe.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_vm_fetch.sv"),
    R("rtl/core/chimera/mosaic_slot0_hook_cam.sv"),
    R("rtl/core/chimera/mosaic_chimera_bndry_predec.sv"),
    R("rtl/core/chimera/mosaic_chimera_d0_slicer.sv"),
    R("rtl/core/chimera/mosaic_chimera_microstate.sv"),
    R("rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv"),
    R("rtl/core/chimera/mosaic_chimera_d3_fuser.sv"),
    R("rtl/core/chimera/mosaic_chimera_v31_fe_top.sv"),
    R("rtl/core/frontend/mosaic_dual_fe_arb.sv"),
    R("rtl/core/backend/mosaic_cluster.sv"),
    R("rtl/core/backend/mosaic_cluster_bypass.sv"),
    R("rtl/core/backend/mosaic_csr.sv"),
    R("rtl/core/backend/mosaic_dataflow_fusion.sv"),
    R("rtl/core/frontend/mosaic_decoder.sv"),
    R("rtl/core/backend/mosaic_dispatch.sv"),
    R("rtl/core/frontend/mosaic_fetch.sv"),
    R("rtl/core/fpu_vpu/mosaic_fp_unit.sv"),
    R("rtl/core/fpu_vpu/mosaic_fpu.sv"),
    R("rtl/core/backend/mosaic_h_exec.sv"),
    R("rtl/core/mmu/mosaic_hier_mmu.sv"),
    R("rtl/core/frontend/mosaic_icache.sv"),
    R("rtl/core/frontend/mosaic_idec_queue.sv"),
    R("rtl/core/backend/mosaic_imc.sv"),
    R("rtl/core/backend/mosaic_interrupt.sv"),
    R("rtl/core/backend/mosaic_iq.sv"),
    R("rtl/core/lsu_cache/mosaic_l1_cache_path.sv"),
    R("rtl/core/mmu/mosaic_l1_tlb.sv"),
    R("rtl/core/mmu/mosaic_l2_stlb.sv"),
    R("rtl/core/backend/mosaic_lane_broker.sv"),
    R("rtl/core/lsu_cache/mosaic_llb.sv"),
    R("rtl/core/lsu_cache/mosaic_load_queue.sv"),
    R("rtl/core/lsu_cache/mosaic_locality_path.sv"),
    R("rtl/core/lsu_cache/mosaic_lsu_endpoint.sv"),
    R("rtl/core/lsu_cache/mosaic_lsu_pool.sv"),
    R("rtl/core/lsu_cache/mosaic_lt_classifier.sv"),
    R("rtl/core/backend/mosaic_macro_desc.sv"),
    R("rtl/core/backend/mosaic_md_unit.sv"),
    R("rtl/core/mmu/mosaic_mmu_v31.sv"),
    R("rtl/core/backend/mosaic_dual_flags_rename.sv"),
    R("rtl/core/backend/mosaic_csa_agu.sv"),
    R("rtl/core/lsu_cache/mosaic_mpp_gate.sv"),
    R("rtl/core/lsu_cache/mosaic_postdec_mpp.sv"),
    R("rtl/core/lsu_cache/mosaic_mshr.sv"),
    R("rtl/core/backend/mosaic_muldiv.sv"),
    R("rtl/core/lsu_cache/mosaic_owner_fsm.sv"),
    R("rtl/core/mmu/mosaic_pmask.sv"),
    R("rtl/core/mmu/mosaic_pmp.sv"),
    R("rtl/core/frontend/mosaic_predictor.sv"),
    R("rtl/core/lsu_cache/mosaic_prefetch.sv"),
    R("rtl/core/backend/mosaic_preview_token.sv"),
    R("rtl/core/backend/mosaic_prf.sv"),
    R("rtl/core/mmu/mosaic_ptw.sv"),
    R("rtl/core/mmu/mosaic_ptw2.sv"),
    R("rtl/core/frontend/mosaic_redirect_arb.sv"),
    R("rtl/core/backend/mosaic_rename.sv"),
    R("rtl/core/lsu_cache/mosaic_reservation.sv"),
    R("rtl/common/mosaic_result_fifo.sv"),
    R("rtl/core/backend/mosaic_retire.sv"),
    R("rtl/core/backend/mosaic_rob.sv"),
    R("rtl/core/backend/mosaic_rva23_opt_unit.sv"),
    R("rtl/core/backend/mosaic_shadow_dvr.sv"),
    R("rtl/core/backend/mosaic_smt_shared_ctrl.sv"),
    R("rtl/core/backend/mosaic_steering.sv"),
    R("rtl/core/lsu_cache/mosaic_store_queue.sv"),
    R("rtl/core/lsu_cache/mosaic_tile_l0.sv"),
    R("rtl/core/lsu_cache/mosaic_tile_l0_bank.sv"),
    R("rtl/core/lsu_cache/mosaic_tile_rc.sv"),
    R("rtl/core/mmu/mosaic_tlb.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_alu.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_cfg.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_chain.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_crypto.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_desc.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_fp.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_lsu.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_rep.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_restart.sv"),
    R("rtl/core/fpu_vpu/mosaic_vpu_pipe128.sv"),
    R("rtl/core/fpu_vpu/mosaic_uvrf.sv"),
    R("rtl/core/fpu_vpu/mosaic_vrf.sv"),
    R("rtl/core/backend/mosaic_wb_arbiter.sv"),
    R("rtl/core/backend/mosaic_core.sv"),
]


def run_yosys(script_text: str, work_dir: Path, tag: str, timeout_s: int = 1800) -> tuple[str, float]:
    work_dir.mkdir(parents=True, exist_ok=True)
    ys_path = work_dir / f"{tag}.ys"
    log_path = work_dir / f"{tag}.log"
    ys_path.write_text(script_text, encoding="utf-8")
    env = dict(os.environ)
    env["OMP_NUM_THREADS"] = "1"
    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-l", str(log_path), "-q", "-s", str(ys_path)],
        cwd=str(REPO_ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=timeout_s,
    )
    dt = round(time.monotonic() - t0, 2)
    log_txt = log_path.read_text(encoding="utf-8", errors="replace") if log_path.is_file() else proc.stdout
    if proc.returncode != 0:
        tail = "\n".join((log_txt or proc.stdout).splitlines()[-40:])
        raise RuntimeError(f"Yosys [{tag}] failed (rc={proc.returncode}, {dt}s):\n{tail}")
    return log_txt, dt


def parse_xilinx_stat_json(stat_json_path: Path, top_name: str) -> dict:
    raw = json.loads(stat_json_path.read_text(encoding="utf-8"))
    modules = raw.get("modules", {})
    top_key = f"\\{top_name}" if f"\\{top_name}" in modules else top_name

    def walk_cells(mname: str) -> dict[str, int]:
        acc: dict[str, int] = {}
        md = modules.get(mname, {})
        for cname, cnt in md.get("num_cells_by_type", {}).items():
            c = int(cnt)
            sub_key = cname if cname in modules else (f"\\{cname}" if f"\\{cname}" in modules else None)
            if sub_key:
                for sk, sv in walk_cells(sub_key).items():
                    acc[sk] = acc.get(sk, 0) + sv * c
            else:
                acc[cname] = acc.get(cname, 0) + c
        return acc

    def bucket_cells(cell_map: dict[str, int]) -> dict:
        lut_logic = lutram = srl = ff = latch = carry8 = muxf7 = muxf8 = 0
        dsp48e2 = ramb36 = ramb18 = uram288 = 0
        for cname, cnt in cell_map.items():
            c = int(cnt)
            u = cname.upper()
            if u in ("LUT1", "LUT2", "LUT3", "LUT4", "LUT5", "LUT6", "INV"):
                lut_logic += c
            elif u.startswith(("RAM32", "RAM64", "RAM128", "RAM256")):
                if u in ("RAM64M8", "RAM32M16"):
                    lutram += c * 8
                elif "M" in u or u == "RAM128X1D":
                    lutram += c * 4
                elif "X1D" in u or u == "RAM128X1S":
                    lutram += c * 2
                elif u == "RAM256X1S":
                    lutram += c * 4
                elif u == "RAM256X1D":
                    lutram += c * 8
                else:
                    lutram += c
            elif u.startswith("SRL"):
                srl += c
            elif u in ("FDRE", "FDSE", "FDCE", "FDPE", "FDRE_1", "FDSE_1", "FDCE_1", "FDPE_1"):
                ff += c
            elif u.startswith("LD"):
                latch += c
            elif u in ("CARRY8", "CARRY4"):
                carry8 += c
            elif u == "MUXF7":
                muxf7 += c
            elif u == "MUXF8":
                muxf8 += c
            elif u.startswith("DSP48"):
                dsp48e2 += c
            elif u.startswith("RAMB36"):
                ramb36 += c
            elif u.startswith("RAMB18"):
                ramb18 += c
            elif u.startswith("URAM288"):
                uram288 += c
        bram36_equiv = ramb36 + math.ceil(ramb18 / 2.0)
        lut6_total = lut_logic + lutram + srl
        return {
            "lut6_total": lut6_total,
            "lut_logic": lut_logic,
            "lutram_luts": lutram,
            "srl_luts": srl,
            "ff": ff,
            "latch": latch,
            "carry8": carry8,
            "muxf7": muxf7,
            "muxf8": muxf8,
            "dsp48e2": dsp48e2,
            "ramb36e2": ramb36,
            "ramb18e2": ramb18,
            "bram36_equiv": bram36_equiv,
            "uram288": uram288,
        }

    top_cells = walk_cells(top_key)
    res = bucket_cells(top_cells)
    res["raw_cells"] = dict(sorted(top_cells.items()))

    # Self-only top-15 submodule breakdown
    submods = []
    for mname, md in modules.items():
        leaf_only = {
            k: int(v)
            for k, v in md.get("num_cells_by_type", {}).items()
            if k not in modules and f"\\{k}" not in modules
        }
        b = bucket_cells(leaf_only)
        clean = mname.lstrip("\\")
        base, inst = clean.split("$", 1) if "$" in clean else (clean, clean)
        submods.append({
            "module": clean,
            "base_module": base,
            "inst_path": inst,
            "lut6_total": b["lut6_total"],
            "lut_logic": b["lut_logic"],
            "lutram_luts": b["lutram_luts"],
            "ff": b["ff"],
            "bram36_equiv": b["bram36_equiv"],
            "dsp48e2": b["dsp48e2"],
        })
    submods.sort(key=lambda x: x["lut6_total"], reverse=True)
    res["submodules_top15"] = submods[:15]
    return res


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", default=str(AWS_F2_DIR / "build" / "xcup_bringup_sizing"))
    parser.add_argument("--out-json", default=str(AWS_F2_DIR / "vu47p_capacity_plan.json"))
    args = parser.parse_args()

    work_dir = Path(args.work_dir).resolve()
    work_dir.mkdir(parents=True, exist_ok=True)
    profile_dir = AWS_F2_DIR / "build" / "profile_W4_F2_BRINGUP"

    # 1. Ensure W4_F2_BRINGUP manifest exists
    subprocess.run(
        [sys.executable, str(SCRIPT_DIR / "gen_f2_bringup_manifest.py"), "--out", str(profile_dir)],
        cwd=str(AWS_F2_DIR),
        check=True,
    )
    bringup_id = json.loads((profile_dir / "f2_bringup_identity.json").read_text(encoding="utf-8"))

    # 2. Synthesize updated R4 CL shell sub-blocks (including new cl_mosaicrv_ddr_arb)
    shell_targets = [
        ("cl_mosaicrv_ocl_regs", [str(AWS_F2_DIR / "cl_mosaicrv_ocl_regs.sv")], ["WDG_CYCLES=256"]),
        ("cl_mosaicrv_axi_bridge", [str(AWS_F2_DIR / "cl_mosaicrv_axi_bridge.sv")], []),
        ("cl_mosaicrv_ddr_arb", [str(AWS_F2_DIR / "cl_mosaicrv_ddr_arb.sv")], []),
        ("w4_chimera_mpu_axi4_bridge", [R("products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv")], []),
    ]
    shell_blocks: dict[str, dict] = {}
    for top, srcs, params in shell_targets:
        stat_json = work_dir / f"xcup_{top}.json"
        p_str = " ".join(f"-G {p}" for p in params)
        script = f"""
read_slang --std 1800-2017 --single-unit --unroll-limit=65536 -D SYNTHESIS -I {AWS_F2_DIR} {p_str} --top {top} {" ".join(srcs)}
hierarchy -check -top {top}
proc
opt_expr
opt_clean
check -assert
select -assert-none t:\\$dlatch t:\\$mod t:\\$div
synth_xilinx -family xcup -uram -noiopad -noclkbuf -top {top}
tee -q -o {stat_json} stat -tech xilinx -top {top} -json
"""
        print(f"  [shell] synth_xilinx -family xcup -uram [{top}]...", flush=True)
        _, dt = run_yosys(script, work_dir, f"xcup_{top}", timeout_s=600)
        res = parse_xilinx_stat_json(stat_json, top)
        res["synth_time_s"] = dt
        shell_blocks[top] = res
        print(
            f"    [{top}] OK ({dt}s): LUT6={res['lut6_total']:,} FF={res['ff']:,} "
            f"BRAM36={res['bram36_equiv']} URAM={res['uram288']} DSP={res['dsp48e2']}",
            flush=True,
        )

    shell_sum = {
        k: sum(shell_blocks[s][k] for s in shell_blocks)
        for k in ("lut6_total", "lut_logic", "lutram_luts", "srl_luts", "ff", "dsp48e2", "bram36_equiv", "uram288")
    }

    # 3. Synthesize W4_F2_BRINGUP core (exact same two-step xcup -uram + abc -lut 6 flow!)
    core_inc = [
        str(profile_dir / "rtl"),
        R("rtl/common"),
        R("rtl/core"),
        R("products/w4_chimera_mpu/rtl"),
        R("products/w4_chimera_mpu/bus"),
        str(AWS_F2_DIR),
    ]
    srcs = CORE_PKGS + [PROD_PKG] + CORE_RTL + [PROD_TOP]
    i_str = " ".join(f"-I {d}" for d in core_inc)
    params = [
        "ENABLE_PG16K=1",
        "PMM_PMLEN16_EN=1",
        "ENABLE_CHIMERA_VM_FETCH=1",
        "SYNC_PRED_SRAM=1",
        "ICG_EN=0",
    ]
    p_str = " ".join(f"-G {p}" for p in params)
    step1_il = work_dir / "w4_f2_bringup_memdsp.il"
    stat_json = work_dir / "xcup_w4_f2_bringup_core.json"

    step_a = f"""
read_slang --std 1800-2017 --single-unit --keep-hierarchy --no-implicit-memories --unroll-limit=65536 -D SYNTHESIS -D W4_DEFAULT_SKU_130NM {i_str} {p_str} --top w4_chimera_mpu_top {" ".join(srcs)}
hierarchy -check -top w4_chimera_mpu_top
proc
opt_expr
opt_clean
check -assert
select -assert-none t:\\$dlatch t:\\$mod t:\\$div
opt_dff
opt_clean
opt_mem
opt_mem_priority
opt_mem_feedback
memory_bmux2rom
memory_dff
opt_clean
memory_collect
select -set sync_mems t:\\$mem_v2 r:RD_CLK_ENABLE=1'1 %i t:\\$mem_v2 r:RD_CLK_ENABLE=2'b11 %i %u t:\\$mem_v2 r:RD_CLK_ENABLE=4'b1111 %i %u
select -set async_mems t:\\$mem_v2 @sync_mems %d
setattr -unset ram_style @async_mems
select -clear
setattr -unset ram_style */m:*cam_meta_mem_q */m:*cam_desc_mem_q */m:*cam_imm_mem_q */c:*cam_meta_mem_q */c:*cam_desc_mem_q */c:*cam_imm_mem_q
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top w4_chimera_mpu_top -run begin:begin
wreduce
peepopt
opt_clean
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top w4_chimera_mpu_top -run map_dsp:map_dsp
techmap -map +/cmp2lut.v -map +/cmp2lcu.v -D LUT_WIDTH=6
alumacc
opt_expr
opt_clean
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top w4_chimera_mpu_top -run map_memory:map_memory
write_rtlil {step1_il}
"""
    print("  [W4_F2_BRINGUP] Step A (read_slang + hygiene + xcup DSP48E2 + BRAM/URAM/LUTRAM)...", flush=True)
    _, dt_a = run_yosys(step_a, work_dir, "xcup_w4_f2_bringup_stepA", timeout_s=1800)

    abc_lut6_fast = work_dir / "abc_lut6_fast.script"
    abc_lut6_fast.write_text("strash; &get -n; &st; &if -K 6; &put\n", encoding="utf-8")

    step_b = f"""
read_rtlil {step1_il}
memory_map
opt_expr
opt_dff
opt_clean
techmap -map +/techmap.v -map +/xilinx/arith_map.v -D _EXPLICIT_CARRY -D LUT_SIZE=6
opt_expr
opt_clean
techmap -map +/techmap.v -map +/xilinx/cells_map.v
opt_clean
dfflegalize -cell $_DFFE_?P?P_ 01 -cell $_SDFFE_?P?P_ 01 -cell $_DLATCH_?P?_ 01
techmap -map +/xilinx/ff_map.v
opt_expr -mux_undef -noclkinv
abc -lut 6 -script {abc_lut6_fast}
opt_clean
techmap -map +/xilinx/lut_map.v -map +/xilinx/cells_map.v -D LUT_WIDTH=6
xilinx_dffopt
opt_lut_ins -tech xilinx
opt_clean
tee -q -o {stat_json} stat -tech xilinx -top w4_chimera_mpu_top -json
"""
    print("  [W4_F2_BRINGUP] Step B (xcup LUT6 + FF + CARRY8 mapping)...", flush=True)
    _, dt_b = run_yosys(step_b, work_dir, "xcup_w4_f2_bringup_stepB", timeout_s=1800)

    bringup_core = parse_xilinx_stat_json(stat_json, "w4_chimera_mpu_top")
    bringup_core["synth_time_s"] = round(dt_a + dt_b, 2)

    bu_total_lut6 = bringup_core["lut6_total"] + shell_sum["lut6_total"]
    bu_total_ff = bringup_core["ff"] + shell_sum["ff"]
    bu_total_bram36 = bringup_core["bram36_equiv"] + shell_sum["bram36_equiv"]
    bu_total_uram = bringup_core["uram288"] + shell_sum["uram288"]
    bu_total_dsp = bringup_core["dsp48e2"] + shell_sum["dsp48e2"]

    bu_lut_pct_raw = round(bu_total_lut6 / VU47P_BUDGET["lut6"] * 100.0, 2)
    bu_lut_pct_with_shell = round((bu_total_lut6 + VU47P_BUDGET["f2_shell_reserve_lut6"]) / VU47P_BUDGET["lut6"] * 100.0, 2)
    bu_ff_pct = round(bu_total_ff / VU47P_BUDGET["ff"] * 100.0, 2)
    bu_bram_pct = round(bu_total_bram36 / VU47P_BUDGET["bram36"] * 100.0, 2)

    print(
        f"  [W4_F2_BRINGUP + R4 Shell] MEASURED YOSYS xcup ({bringup_core['synth_time_s']}s): "
        f"LUT6={bu_total_lut6:,} ({bu_lut_pct_raw}% raw / {bu_lut_pct_with_shell}% w/ F2 shell), "
        f"FF={bu_total_ff:,} ({bu_ff_pct}%), BRAM36={bu_total_bram36} ({bu_bram_pct}%), "
        f"URAM={bu_total_uram}, DSP={bu_total_dsp}",
        flush=True,
    )

    # Load full W4_STD_PROD post-opt measured baseline from vu47p_post_opt_sizing.json
    prod_sizing = json.loads((AWS_F2_DIR / "vu47p_post_opt_sizing.json").read_text(encoding="utf-8"))
    prod_post = prod_sizing["fpga_xcup_comparison"]["post_opt_measured"]
    prod_total_lut6 = prod_post["lut6_total"] + shell_sum["lut6_total"]
    prod_total_ff = prod_post["ff"] + shell_sum["ff"]
    prod_total_bram36 = prod_post["bram36_equiv"] + shell_sum["bram36_equiv"]

    git_sha = subprocess.check_output(
        ["git", "-C", str(REPO_ROOT), "rev-parse", "--short=8", "HEAD"], text=True
    ).strip()
    yosys_ver = subprocess.check_output(["yosys", "-V"], text=True).strip()

    report = {
        "schema_version": 1,
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_sha": git_sha,
        "yosys_version": yosys_ver,
        "vivado_2024_2_cloud_status": "NOT_RUN_LOCAL (scheduled Dec 12-17 AWS EC2 f2.6xlarge window)",
        "methodology": (
            "Host-only Yosys read_slang (--keep-hierarchy --no-implicit-memories, OMP_NUM_THREADS=1, "
            "0 $dlatch/$div/$mod) with identical two-step synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl "
            "+ abc -lut 6 and recursive whitebox leaf counting as vu47p_post_opt_sizing.json."
        ),
        "vu47p_budget": VU47P_BUDGET,
        "r4_cl_shell_overhead_measured": {
            "blocks": shell_blocks,
            "total": shell_sum,
            "lut_pct_vu47p": round(shell_sum["lut6_total"] / VU47P_BUDGET["lut6"] * 100.0, 2),
            "ff_pct_vu47p": round(shell_sum["ff"] / VU47P_BUDGET["ff"] * 100.0, 2),
        },
        "profiles_side_by_side": {
            "W4_STD_PROD": {
                "role": "Primary full-width industrial production target",
                "cl_profile_id": 0,
                "ocl_profile_tag": "0x50524f44 (PROD)",
                "sku_enum": "SKU_STD_PROD (4)",
                "hw_cfg_hash64": "0x75b80555d788dd1f",
                "geometry": "4-wide OoO, ROB=128, PRF=160, 2 clusters x IQ=16, LQ=32, SQ=24, LSU=3, 64KiB/64KiB L1, BR_CKPTS=8, SYNC_PRED_SRAM=1",
                "isa_features": "RV64GCV + RVA23U64/S64 + Sv39/Sv48 + 16KB + PMLEN16 + H + OpenSBI/Linux + Wasm + Chimera VM",
                "yosys_xcup_measured": {
                    "core_lut6": prod_post["lut6_total"],
                    "shell_lut6": shell_sum["lut6_total"],
                    "total_cl_lut6": prod_total_lut6,
                    "lut_pct_vu47p_raw": round(prod_total_lut6 / VU47P_BUDGET["lut6"] * 100.0, 2),
                    "lut_pct_vu47p_with_f2_shell": round((prod_total_lut6 + VU47P_BUDGET["f2_shell_reserve_lut6"]) / VU47P_BUDGET["lut6"] * 100.0, 2),
                    "total_cl_ff": prod_total_ff,
                    "ff_pct_vu47p": round(prod_total_ff / VU47P_BUDGET["ff"] * 100.0, 2),
                    "total_cl_bram36": prod_total_bram36,
                    "bram36_pct_vu47p": round(prod_total_bram36 / VU47P_BUDGET["bram36"] * 100.0, 2),
                    "dsp48e2": prod_post["dsp48e2"],
                    "uram288": prod_post["uram288"],
                    "fits_65pct_raw_under_yosys": False,
                    "fits_65pct_with_f2_shell_under_yosys": False,
                },
                "vivado_2024_2_status": "NOT_RUN_LOCAL",
            },
            "W4_F2_BRINGUP": {
                "role": "Explicit separate-identity VU47P FPGA bring-up fallback (NEVER masquerades as W4_STD_PROD)",
                "cl_profile_id": bringup_id["cl_profile_id"],
                "ocl_profile_tag": f"{bringup_id['cl_profile_tag_hex']} (F2BU)",
                "sku_enum": f"{bringup_id['sku_enum_name']} ({bringup_id['sku_enum_val']})",
                "hw_cfg_hash64": bringup_id["cl_hw_cfg_hash64_hex"],
                "distinct_from_w4_std_prod": True,
                "geometry": (
                    f"{bringup_id['geometry']['frontend']['decode_width']}-wide OoO, "
                    f"ROB={bringup_id['geometry']['rob']['entries']}, "
                    f"PRF={bringup_id['geometry']['int_prf']['entries']}, "
                    f"{bringup_id['geometry']['fabric']['clusters']} cluster x IQ={bringup_id['geometry']['fabric']['iq_entries_per_cluster']}, "
                    f"LQ={bringup_id['geometry']['lsu']['lq_entries']}, "
                    f"SQ={bringup_id['geometry']['lsu']['sq_entries']}, "
                    f"LSU={bringup_id['geometry']['lsu']['units']}, "
                    f"{bringup_id['geometry']['caches']['l1i_sets']*4*64//1024}KiB/"
                    f"{bringup_id['geometry']['caches']['l1d_sets']*4*64//1024}KiB L1, "
                    f"BR_CKPTS=4, SYNC_PRED_SRAM=1"
                ),
                "isa_features": "RV64GCV + RVA23U64/S64 + Sv39/Sv48 + 16KB + PMLEN16 + H + OpenSBI/Linux + Wasm + Chimera VM",
                "yosys_xcup_measured": {
                    "core_lut6": bringup_core["lut6_total"],
                    "core_lut_logic": bringup_core["lut_logic"],
                    "core_lutram_luts": bringup_core["lutram_luts"],
                    "shell_lut6": shell_sum["lut6_total"],
                    "total_cl_lut6": bu_total_lut6,
                    "lut_pct_vu47p_raw": bu_lut_pct_raw,
                    "lut_pct_vu47p_with_f2_shell": bu_lut_pct_with_shell,
                    "total_cl_ff": bu_total_ff,
                    "ff_pct_vu47p": bu_ff_pct,
                    "total_cl_bram36": bu_total_bram36,
                    "bram36_pct_vu47p": bu_bram_pct,
                    "ramb36e2": bringup_core["ramb36e2"],
                    "ramb18e2": bringup_core["ramb18e2"],
                    "dsp48e2": bu_total_dsp,
                    "uram288": bu_total_uram,
                    "synth_time_s": bringup_core["synth_time_s"],
                    "fits_65pct_raw_under_yosys": bu_lut_pct_raw <= 65.0,
                    "fits_65pct_with_f2_shell_under_yosys": bu_lut_pct_with_shell <= 65.0,
                    "submodules_top15": bringup_core["submodules_top15"],
                },
                "vivado_2024_2_status": "NOT_RUN_LOCAL",
            },
        },
        "lut6_savings_bringup_vs_prod": {
            "delta_lut6": bu_total_lut6 - prod_total_lut6,
            "pct_reduction": round((prod_total_lut6 - bu_total_lut6) / prod_total_lut6 * 100.0, 2),
        },
    }

    out_path = Path(args.out_json).resolve()
    out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote honest VU47P capacity plan to {out_path}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
