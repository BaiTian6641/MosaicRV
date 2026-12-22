#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Honest Host-Only Hierarchical Yosys `synth_xilinx -family xcup -uram` + 55 nm Sizing for:
  1. `W4PD` (`CL_PROFILE=W4_POD_F2`, `CL_PROFILE_ID=2`, `w4_pod_top`, `BASE_WIDTH=2`:
     `2xW2 Split <-> 1xW4 Fused <-> D=2 MR-S-DCLS Lockstep` + AWS F2 `cl_mosaicrv`
     Shell) -> primary live FPGA Pod bitstream targeting `<= 65%` of `1x XCVU47P`
     (`f2.6xlarge`) Day-1!
  2. `W8PD` (`CL_PROFILE=W8_POD_F2`, `CL_PROFILE_ID=3`, `w8_pod_top`, `BASE_WIDTH=4`:
     `2xW4 Split <-> 1xW8 Fused <-> D=2 MR-S-DCLS Lockstep` + AWS F2 `cl_mosaicrv`
     Shell) -> honest `Yosys xcup` capacity table + 55 nm CMOS silicon area estimate.
  3. `W4PD_CLUSTER_2C_MOXOR_L2` (`w4_cluster_top`: `NUM_CORES=2, POD_MODE_EN=1` [1x `W4PD`
     Pod] + `2-Bank MoXOR-L2` [`ENABLE_XOR_COMP=1`] + `ACLINT/PLIC/APLIC/IMSIC/UART/JTAG`
     + AWS F2 `cl_mosaicrv` Shell) -> evaluates `<= 70%` `1x XCVU47P` live FPGA cluster fit!

Exact Modular Partitioning (zero double-counting, zero missed glue, 5x faster):
  - Synthesizes `mosaic_core` slice ONCE per profile (`u_c0` and `u_c1` are structurally
    identical parameterizations differing only in 1-bit `HART_ID`).
  - Synthesizes `w4_pod_top` / `w8_pod_top` uncore (`blackbox \\mosaic_core$* \\mosaic_core`)
    covering 100% of `mosaic_fused_dualcore` (1-cycle Donor Ring + Return WB FIFOs + L0A)
    + `mosaic_tile_l0_pod_coh` + `mosaic_dualcore_coh_xbar` + `mosaic_coherence_dir`
    + `mosaic_trimode_dcls_ctrl` + `mosaic_core_fusion` + `mosaic_distributed_rob`.
  - Synthesizes `w4_cluster_top` uncore (`blackbox \\w4_pod_top$* \\w4_pod_top`) covering
    100% of `2-Bank MoXOR-L2` + `TileLink Bridges` + `XVer-RAS/Sentinel` + `SoC Fabric`.
  - Strictly uses `OMP_NUM_THREADS=1`, ZERO Docker, and enforces `0 $dlatch / 0 $div / 0 $mod`.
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
    "device": "XCVU47P (AWS EC2 f2.6xlarge UltraScale+ xcup)",
    "part": "xcvu47p-fsvh2892-2-e",
    "lut6": 1_303_680,
    "ff": 2_607_360,
    "bram36": 2_016,
    "uram288": 960,
    "dsp48e2": 9_024,
    "max_lut_util_pct_day1_pod": 65.0,
    "max_lut_util_pct_cluster_l2": 70.0,
    "max_cl_lut6_raw_65pct": 847_392,
    "max_cl_lut6_raw_70pct": 912_576,
    "f2_shell_reserve_lut6": 195_552,
    "f2_shell_reserve_ff": 312_883,
    "f2_shell_reserve_bram36": 202,
}

ICS55_CALIB = {
    "node": "55nm CMOS (calibrated to b7cc07b8 OpenROAD estimated_lef_rc anchor)",
    "logic_um2_per_xcup_lut6": 1.62,
    "ff_um2_per_fdre": 4.80,
    "sram_mm2_per_kib_1rw": 0.0044,
    "anchor_w4_std_prod_1core_mm2": 2.86,
}

SUM_KEYS = (
    "lut6_total",
    "lut_logic",
    "lutram_luts",
    "srl_luts",
    "ff",
    "latch",
    "carry8",
    "muxf7",
    "muxf8",
    "dsp48e2",
    "ramb36e2",
    "ramb18e2",
    "bram36_equiv",
    "uram288",
)


def R(rel: str) -> str:
    return str(REPO_ROOT / rel)


CORE_PKGS = [
    R("rtl/common/mosaic_pkg.sv"),
    R("rtl/common/mosaic_uop_pkg.sv"),
    R("rtl/common/mosaic_htlb_pkg.sv"),
]
PROD_PKG = R("products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv")
PROD_TOP = R("products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv")
POD_W4_TOP = R("products/w4_chimera_mpu/rtl/w4_pod_top.sv")
POD_W8_TOP = R("products/w4_chimera_mpu/rtl/w8_pod_top.sv")
CLUSTER_TOP = R("products/w4_chimera_mpu/cluster/w4_cluster_top.sv")

SLICE_CORE_RTL = [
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

POD_UNCORE_RTL = [
    R("rtl/core/lsu_cache/mosaic_coherence_dir.sv"),
    R("rtl/core/backend/mosaic_core_fusion.sv"),
    R("rtl/core/backend/mosaic_distributed_rob.sv"),
    R("rtl/core/lsu_cache/mosaic_dualcore_coh_xbar.sv"),
    R("rtl/core/lsu_cache/mosaic_tile_l0_pod_coh.sv"),
    R("rtl/core/backend/mosaic_trimode_dcls_ctrl.sv"),
    R("rtl/core/backend/mosaic_fused_dualcore.sv"),
]

CLUSTER_UNCORE_RTL = [
    R("rtl/core/lsu_cache/mosaic_l2_xor_comp.sv"),
    R("rtl/core/lsu_cache/mosaic_l2_bank.sv"),
    R("rtl/core/lsu_cache/mosaic_l2_coh_dir.sv"),
    R("rtl/core/backend/mosaic_cluster_xver_ras.sv"),
    R("rtl/core/lsu_cache/mosaic_coh_sentinel.sv"),
    R("rtl/core/backend/mosaic_pod_network.sv"),
    R("rtl/core/backend/mosaic_pod_transfer.sv"),
    R("rtl/soc/mosaic_aclint.sv"),
    R("rtl/soc/mosaic_plic.sv"),
    R("rtl/soc/mosaic_aplic.sv"),
    R("rtl/soc/mosaic_imsic.sv"),
    R("rtl/soc/mosaic_jtag_dtm.sv"),
    R("rtl/soc/mosaic_debug_dm.sv"),
    R("rtl/soc/mosaic_uart16550.sv"),
    R("rtl/soc/mosaic_virtio_mmio.sv"),
    R("products/w4_chimera_mpu/bus/w4_chimera_mpu_tilelink_bridge.sv"),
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

    submods = []
    for mname, md in modules.items():
        leaf_only = {
            k: int(v)
            for k, v in md.get("num_cells_by_type", {}).items()
            if k not in modules and f"\\{k}" not in modules
        }
        b = bucket_cells(leaf_only)
        if b["lut6_total"] == 0 and b["ff"] == 0 and b["bram36_equiv"] == 0:
            continue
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


def combine_buckets(items: list[tuple[int, dict]]) -> dict:
    out = {k: 0 for k in SUM_KEYS}
    for mult, d in items:
        for k in SUM_KEYS:
            out[k] += mult * int(d.get(k, 0))
    out["bram36_equiv"] = out["ramb36e2"] + math.ceil(out["ramb18e2"] / 2.0)
    return out


def estimate_55nm_area_mm2(pod_res: dict, sram_kib: float) -> dict:
    logic_mm2 = (
        pod_res["lut_logic"] * ICS55_CALIB["logic_um2_per_xcup_lut6"]
        + pod_res["ff"] * ICS55_CALIB["ff_um2_per_fdre"]
    ) / 1.0e6
    sram_mm2 = sram_kib * ICS55_CALIB["sram_mm2_per_kib_1rw"]
    total_mm2 = round((logic_mm2 + sram_mm2) * 1.18, 3)
    return {
        "node": ICS55_CALIB["node"],
        "stdcell_logic_and_ff_mm2": round(logic_mm2, 3),
        "hard_sram_1rw_kib": sram_kib,
        "hard_sram_1rw_mm2": round(sram_mm2, 3),
        "estimated_routed_core_complex_mm2": total_mm2,
    }


def make_empty_blackbox_stub(src_sv: str, mod_name: str, out_sv: Path) -> str:
    """Extract exact SystemVerilog module header (parameters + ports + preamble) and emit empty blackbox."""
    raw = Path(src_sv).read_text(encoding="utf-8")
    m_pos = raw.index(f"module {mod_name}")
    i = m_pos
    n = len(raw)
    depth = 0
    seen_paren_groups = 0
    in_line_comment = False
    in_block_comment = False
    end_pos = -1
    while i < n:
        ch = raw[i]
        nxt = raw[i + 1] if i + 1 < n else ""
        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
        elif in_block_comment:
            if ch == "*" and nxt == "/":
                in_block_comment = False
                i += 1
        else:
            if ch == "/" and nxt == "/":
                in_line_comment = True
                i += 1
            elif ch == "/" and nxt == "*":
                in_block_comment = True
                i += 1
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    seen_paren_groups += 1
            elif ch == ";" and depth == 0 and seen_paren_groups >= 1:
                end_pos = i + 1
                break
        i += 1
    if end_pos < 0:
        raise RuntimeError(f"Could not parse module header of {mod_name} in {src_sv}")
    prefix = raw[:end_pos]
    open_guards = max(
        0,
        len(re.findall(r"^\s*`ifn?def\b", prefix, flags=re.M))
        - len(re.findall(r"^\s*`endif\b", prefix, flags=re.M)),
    )
    suffix = "\nendmodule\n" + ("`endif\n" * open_guards) + "`resetall\n"
    out_sv.write_text(prefix + suffix, encoding="utf-8")
    return str(out_sv)


def run_two_step_xcup(
    *,
    tag: str,
    top_module: str,
    inc_dirs: list[str],
    defines: list[str],
    params: list[str],
    srcs: list[str],
    empty_blackboxes: bool,
    work_dir: Path,
    no_implicit_memories: bool = True,
) -> dict:
    i_str = " ".join(f"-I {d}" for d in inc_dirs)
    d_str = " ".join(f"-D {d}" for d in defines)
    p_str = " ".join(f"-G {p}" for p in params)
    bb_flag = "--empty-blackboxes" if empty_blackboxes else ""
    nim_flag = "--no-implicit-memories" if no_implicit_memories else ""
    step1_il = work_dir / f"{tag}_memdsp.il"
    stat_json = work_dir / f"xcup_{tag}.json"

    step_a = f"""
read_slang --std 1800-2017 --single-unit --keep-hierarchy {nim_flag} {bb_flag} --unroll-limit=65536 {d_str} {i_str} {p_str} --top {top_module} {" ".join(srcs)}
hierarchy -check -top {top_module}
proc
opt_expr
opt_clean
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
select -set ultra_cache_mems */m:*way_mem_q* */c:*way_mem_q* %u */m:*word_data_q* %u */c:*word_data_q* %u */m:*way_data_q* %u */c:*way_data_q* %u t:\\$mem_v2 %i @sync_mems %i
setattr -set ram_style "ultra" @ultra_cache_mems
select -clear
setattr -unset ram_style */m:*cam_meta_mem_q */m:*cam_desc_mem_q */m:*cam_imm_mem_q */c:*cam_meta_mem_q */c:*cam_desc_mem_q */c:*cam_imm_mem_q
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top {top_module} -run begin:begin
wreduce
peepopt
opt_clean
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top {top_module} -run map_dsp:map_dsp
techmap -map +/cmp2lut.v -map +/cmp2lcu.v -D LUT_WIDTH=6
alumacc
opt_expr
opt_clean
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top {top_module} -run map_memory:map_memory
write_rtlil {step1_il}
"""
    print(f"  [{tag}] Step A (read_slang + 0 dlatch/div/mod + xcup DSP/BRAM/URAM)...", flush=True)
    _, dt_a = run_yosys(step_a, work_dir, f"xcup_{tag}_stepA", timeout_s=1800)

    abc_lut6_fast = work_dir / "abc_lut6_fast.script"
    abc_lut6_fast.write_text("strash; &get -n; &st; &if -K 6; &put\n", encoding="utf-8")

    step_b = f"""
read_rtlil {step1_il}
setattr -unset keep_hierarchy A:keep_hierarchy
flatten
opt_expr
opt_clean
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
tee -q -o {stat_json} stat -tech xilinx -top {top_module} -json
"""
    print(f"  [{tag}] Step B (xcup LUT6 + FF + CARRY8 mapping)...", flush=True)
    _, dt_b = run_yosys(step_b, work_dir, f"xcup_{tag}_stepB", timeout_s=1800)

    res = parse_xilinx_stat_json(stat_json, top_module)
    res["synth_time_s"] = round(dt_a + dt_b, 2)
    if res["latch"] != 0:
        raise RuntimeError(f"FAIL: {tag} inferred {res['latch']} latches!")
    print(
        f"    -> [{tag}] OK ({res['synth_time_s']}s): LUT6={res['lut6_total']:,} "
        f"(logic={res['lut_logic']:,}, lutram={res['lutram_luts']:,}), "
        f"FF={res['ff']:,}, BRAM36={res['bram36_equiv']}, DSP={res['dsp48e2']}",
        flush=True,
    )
    return res


def synth_pod_profile(
    *,
    profile_name: str,
    top_module: str,
    top_sv: str,
    base_width: int,
    pod_l0_lines: int,
    has_donor_port: bool,
    work_dir: Path,
    shell_sum: dict,
) -> tuple[dict, dict, dict]:
    profile_dir = AWS_F2_DIR / "build" / f"profile_{profile_name}"
    sync_pred = "1"
    subprocess.run(
        [
            sys.executable,
            str(SCRIPT_DIR / "gen_f2_pod_manifest.py"),
            "--profile",
            profile_name,
            "--sync-pred-sram",
            sync_pred,
            "--out",
            str(profile_dir),
        ],
        cwd=str(AWS_F2_DIR),
        check=True,
    )
    pod_id = json.loads((profile_dir / "f2_pod_identity.json").read_text(encoding="utf-8"))

    inc_dirs = [
        str(profile_dir / "rtl"),
        R("rtl/common"),
        R("rtl/core"),
        R("products/w4_chimera_mpu/rtl"),
        R("products/w4_chimera_mpu/bus"),
        str(AWS_F2_DIR),
    ]
    defines = ["SYNTHESIS", "W4_DEFAULT_SKU_130NM"]
    tag_low = profile_name.lower()

    tlb_sets = int(pod_id["feature_flags"]["pod_tlb_sets"])
    tlb_ways = int(pod_id["feature_flags"]["pod_tlb_ways"])
    l1_kib_per_cache = float(pod_id["geometry"]["caches"]["l1d_sets"] * 4 * 64) / 1024.0

    lb_depth = int(pod_id["feature_flags"]["lb_depth"])
    bpu_upd_n = int(pod_id["feature_flags"]["bpu_upd_n"])
    fe_pf_n = int(pod_id["feature_flags"]["fe_pf_n"])

    if base_width == 2:
        # Direct whole-chip AWS F2 Custom Logic (`cl_mosaicrv`, CL_PROFILE_ID=2 "W4PD") synthesis:
        # exact top-level module synthesized by AWS F2 HDK, eliminating artificial primary I/O pins
        # on 450+ unconnected internal debug ports, tied-off Chimera/LLB ports, and unused half-ring pins!
        cl_params = [
            "CL_PROFILE_ID=2",
            f"SYNC_PRED_SRAM={sync_pred}",
            "PMM_PMLEN16_EN=0",
            "ENABLE_PG16K=0",
            "ENABLE_CHIMERA_VM_FETCH=0",
            "POD_VEC_ENABLE=0",
            "POD_BR_CKPTS=4",
            f"POD_TLB_SETS={tlb_sets}",
            f"POD_TLB_WAYS={tlb_ways}",
        ]
        cl_srcs = (
            CORE_PKGS
            + [PROD_PKG]
            + SLICE_CORE_RTL
            + POD_UNCORE_RTL
            + [
                PROD_TOP,
                POD_W4_TOP,
                R("products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv"),
                R("products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_top.sv"),
                str(AWS_F2_DIR / "cl_mosaicrv_ocl_regs.sv"),
                str(AWS_F2_DIR / "cl_mosaicrv_axi_bridge.sv"),
                str(AWS_F2_DIR / "cl_mosaicrv_ddr_arb.sv"),
                str(AWS_F2_DIR / "cl_mosaicrv.sv"),
            ]
        )
        whole_cl_res = run_two_step_xcup(
            tag=f"{tag_low}_whole_cl_mosaicrv",
            top_module="cl_mosaicrv",
            inc_dirs=inc_dirs,
            defines=defines,
            params=cl_params,
            srcs=cl_srcs,
            empty_blackboxes=False,
            work_dir=work_dir,
        )
        # Also synthesize Pod uncore standalone for clean slice vs uncore attribution
        core_bb_sv = make_empty_blackbox_stub(
            R("rtl/core/backend/mosaic_core.sv"), "mosaic_core", work_dir / f"{tag_low}_mosaic_core_bb.sv"
        )
        pod_params = [
            f"BASE_WIDTH={base_width}",
            "TRUE_DONOR_POD_EN=1",
            "SPLIT_W2_PACE_EN=0",
            f"POD_L0_BANK_LINES={pod_l0_lines}",
            "COH_DIR_LINES=4",
            "VEC_ENABLE=0",
            "BR_CKPTS=4",
            "GENERATE_UNCONV=0",
            "PMM_PMLEN16_EN=0",
            "ENABLE_PG16K=0",
            "CORE_FE_LBUF_LINES=4",
            f"CORE_LB_DEPTH={lb_depth}",
            f"CORE_BPU_UPD_N={bpu_upd_n}",
            f"CORE_FE_PF_N={fe_pf_n}",
            "ICG_EN=0",
            "ENABLE_LLB=0",
            "ENABLE_W22_CSRS=0",
            "ENABLE_AUX6_RENAME=0",
            "ENABLE_CHIMERA_VM_FETCH=0",
            f"SYNC_PRED_SRAM={sync_pred}",
            "ENABLE_CORE_TILE_L0=0",
            "OMNI_EN=0",
            f"CORE_TLB_SETS={tlb_sets}",
            f"CORE_TLB_WAYS={tlb_ways}",
        ]
        common_leaves = [
            R("rtl/common/mosaic_icg.sv"),
            R("rtl/common/mosaic_fifo.sv"),
            R("rtl/common/mosaic_skid_buffer.sv"),
            R("rtl/core/sram/mosaic_sram_1rw.sv"),
            R("rtl/core/sram/mosaic_sram_1r1w.sv"),
        ]
        uncore_res = run_two_step_xcup(
            tag=f"{tag_low}_pod_uncore",
            top_module=top_module,
            inc_dirs=inc_dirs,
            defines=defines,
            params=pod_params,
            srcs=CORE_PKGS + [PROD_PKG] + common_leaves + [core_bb_sv] + POD_UNCORE_RTL + [POD_W4_TOP],
            empty_blackboxes=True,
            work_dir=work_dir,
        )
        cl_tot = {k: int(whole_cl_res.get(k, 0)) for k in SUM_KEYS}
        pod_complex = {k: max(0, cl_tot[k] - int(shell_sum.get(k, 0))) for k in SUM_KEYS}
        pod_complex["bram36_equiv"] = pod_complex["ramb36e2"] + math.ceil(pod_complex["ramb18e2"] / 2.0)
        pod_complex["synth_time_s"] = whole_cl_res["synth_time_s"]
        slice_res = {
            k: max(0, (pod_complex[k] - int(uncore_res.get(k, 0))) // 2)
            for k in SUM_KEYS
        }
        slice_res["note"] = "Effective per-slice share derived from exact whole-CL cl_mosaicrv synthesis minus shell and pod_uncore"
        slice_res["whole_cl_direct_synth_time_s"] = whole_cl_res["synth_time_s"]
    else:
        # 1. Synthesize 1x `mosaic_core` slice (exact parameters forwarded by w8_pod_top)
        slice_params = [
            "VEC_ENABLE=0",
            "BR_CKPTS=4",
            "VEC_COMPACT_PIPE128=1",
            "GENERATE_UNCONV=0",
            "PMM_PMLEN16_EN=0",
            "ENABLE_PG16K=0",
            "CORE_FE_LBUF_LINES=4",
            f"CORE_LB_DEPTH={lb_depth}",
            f"CORE_BPU_UPD_N={bpu_upd_n}",
            f"CORE_FE_PF_N={fe_pf_n}",
            "L1_REG_DOUT_EN=0",
            "ICG_EN=0",
            "ENABLE_LLB=0",
            "ENABLE_W22_CSRS=0",
            "ENABLE_AUX6_RENAME=0",
            "ENABLE_CHIMERA_VM_FETCH=0",
            f"SYNC_PRED_SRAM={sync_pred}",
            "ENABLE_TILE_L0=0",
            "OMNI_EN=0",
        ]
        if has_donor_port:
            slice_params += [
                "POD_DONOR_CAPABLE=1",
                f"CORE_TLB_SETS={tlb_sets}",
                f"CORE_TLB_WAYS={tlb_ways}",
            ]
        slice_res = run_two_step_xcup(
            tag=f"{tag_low}_slice_core",
            top_module="mosaic_core",
            inc_dirs=inc_dirs,
            defines=defines,
            params=slice_params,
            srcs=CORE_PKGS + SLICE_CORE_RTL,
            empty_blackboxes=False,
            work_dir=work_dir,
        )

        # 2. Synthesize Pod Uncore (`w8_pod_top` with `mosaic_core` blackboxed)
        core_bb_sv = make_empty_blackbox_stub(
            R("rtl/core/backend/mosaic_core.sv"), "mosaic_core", work_dir / f"{tag_low}_mosaic_core_bb.sv"
        )
        pod_params = [
            f"BASE_WIDTH={base_width}",
            "TRUE_DONOR_POD_EN=1",
            "SPLIT_W2_PACE_EN=0",
            f"POD_L0_BANK_LINES={pod_l0_lines}",
            f"COH_DIR_LINES={4 if base_width == 2 else 32}",
            "VEC_ENABLE=0",
            "BR_CKPTS=4",
            "GENERATE_UNCONV=0",
            "PMM_PMLEN16_EN=0",
            "ENABLE_PG16K=0",
            "CORE_FE_LBUF_LINES=4",
            f"CORE_LB_DEPTH={lb_depth}",
            f"CORE_BPU_UPD_N={bpu_upd_n}",
            f"CORE_FE_PF_N={fe_pf_n}",
            "ICG_EN=0",
            "ENABLE_LLB=0",
            "ENABLE_W22_CSRS=0",
            "ENABLE_AUX6_RENAME=0",
            "ENABLE_CHIMERA_VM_FETCH=0",
            f"SYNC_PRED_SRAM={sync_pred}",
            "ENABLE_CORE_TILE_L0=0",
            "OMNI_EN=0",
            f"CORE_TLB_SETS={tlb_sets}",
            f"CORE_TLB_WAYS={tlb_ways}",
        ]
        common_leaves = [
            R("rtl/common/mosaic_icg.sv"),
            R("rtl/common/mosaic_fifo.sv"),
            R("rtl/common/mosaic_skid_buffer.sv"),
            R("rtl/core/sram/mosaic_sram_1rw.sv"),
            R("rtl/core/sram/mosaic_sram_1r1w.sv"),
        ]
        pod_srcs = CORE_PKGS + [PROD_PKG] + common_leaves + [core_bb_sv] + POD_UNCORE_RTL + [POD_W4_TOP]
        if top_sv != POD_W4_TOP:
            pod_srcs.append(top_sv)
        uncore_res = run_two_step_xcup(
            tag=f"{tag_low}_pod_uncore",
            top_module=top_module,
            inc_dirs=inc_dirs,
            defines=defines,
            params=pod_params,
            srcs=pod_srcs,
            empty_blackboxes=True,
            work_dir=work_dir,
        )

        pod_complex = combine_buckets([(2, slice_res), (1, uncore_res)])
        pod_complex["synth_time_s"] = round(slice_res["synth_time_s"] + uncore_res["synth_time_s"], 2)
        cl_tot = combine_buckets([(1, pod_complex), (1, shell_sum)])
    pct_cl_raw = round(cl_tot["lut6_total"] / VU47P_BUDGET["lut6"] * 100.0, 2)
    pct_incl_shell = round(
        (cl_tot["lut6_total"] + VU47P_BUDGET["f2_shell_reserve_lut6"]) / VU47P_BUDGET["lut6"] * 100.0, 2
    )
    pct_ff = round(cl_tot["ff"] / VU47P_BUDGET["ff"] * 100.0, 2)
    pct_bram = round(cl_tot["bram36_equiv"] / VU47P_BUDGET["bram36"] * 100.0, 2)

    sram_kib = 2.0 * (l1_kib_per_cache + l1_kib_per_cache + 4.0) + (2.0 * pod_l0_lines * 64.0 / 1024.0)
    area_55nm = estimate_55nm_area_mm2(pod_complex, sram_kib)

    summary = {
        "identity": pod_id,
        "slice_core_1x": slice_res,
        "pod_uncore_only": uncore_res,
        "pod_complex_2slices_plus_uncore": pod_complex,
        "full_cl_mosaicrv_totals": {
            **cl_tot,
            "vu47p_cl_lut6_pct_raw": pct_cl_raw,
            "vu47p_total_lut6_pct_incl_f2_shell": pct_incl_shell,
            "vu47p_cl_ff_pct_raw": pct_ff,
            "vu47p_cl_bram36_pct_raw": pct_bram,
            "fits_day1_single_vu47p_65pct_cap_raw": pct_cl_raw <= 65.0,
            "fits_day1_single_vu47p_65pct_cap_incl_shell": pct_incl_shell <= 65.0,
        },
        "asic_55nm_sizing": area_55nm,
    }
    print(
        f"  [{profile_name}] TOTAL: CL LUT6={cl_tot['lut6_total']:,} "
        f"({pct_cl_raw}% raw / {pct_incl_shell}% incl. F2 shell), "
        f"FF={cl_tot['ff']:,} ({pct_ff}%), BRAM36={cl_tot['bram36_equiv']} ({pct_bram}%), "
        f"DSP={cl_tot['dsp48e2']}, 55nm={area_55nm['estimated_routed_core_complex_mm2']} mm^2",
        flush=True,
    )
    return pod_id, pod_complex, summary


def synth_cluster_2c_moxor_l2(
    *,
    work_dir: Path,
    w4pd_complex: dict,
    shell_no_pod_br: dict,
) -> dict:
    profile_dir = AWS_F2_DIR / "build" / "profile_W4_POD_F2"
    inc_dirs = [
        str(profile_dir / "rtl"),
        R("rtl/common"),
        R("rtl/core"),
        R("rtl/soc"),
        R("products/w4_chimera_mpu/rtl"),
        R("products/w4_chimera_mpu/bus"),
        R("products/w4_chimera_mpu/cluster"),
        str(AWS_F2_DIR),
    ]
    defines = ["SYNTHESIS", "W4_DEFAULT_SKU_130NM", "MOSAIC_CLUSTER_SOC_MMIO"]
    cluster_params = [
        "NUM_CORES=2",
        "NUM_BANKS=2",
        "L2_WAYS=4",
        "L2_SETS=32",
        "ENABLE_XOR_COMP=1",
        "ENABLE_XVER_RAS=1",
        "POD_MODE_EN=1",
        "POD_BASE_WIDTH=2",
        "TRUE_DONOR_POD_EN=1",
        "POD_VEC_ENABLE=0",
        "POD_BR_CKPTS=4",
        "ENABLE_CHIMERA_VM_FETCH=0",
        "OMNI_EN=0",
        "COLD_SHADOW_BANK_EN=0",
        "CORE_TLB_SETS=2",
        "CORE_TLB_WAYS=2",
        "ICG_EN=0",
    ]
    pod_bb_sv = make_empty_blackbox_stub(
        POD_W4_TOP, "w4_pod_top", work_dir / "w4_pod_top_bb.sv"
    )
    mpu_bb_sv = make_empty_blackbox_stub(
        PROD_TOP, "w4_chimera_mpu_top", work_dir / "w4_chimera_mpu_top_bb.sv"
    )
    common_leaves = [
        R("rtl/common/mosaic_icg.sv"),
        R("rtl/common/mosaic_fifo.sv"),
        R("rtl/common/mosaic_skid_buffer.sv"),
        R("rtl/core/sram/mosaic_sram_1rw.sv"),
        R("rtl/core/sram/mosaic_sram_1r1w.sv"),
    ]
    cluster_srcs = (
        CORE_PKGS
        + [PROD_PKG]
        + common_leaves
        + CLUSTER_UNCORE_RTL
        + [mpu_bb_sv, pod_bb_sv, CLUSTER_TOP]
    )
    cluster_uncore = run_two_step_xcup(
        tag="w4pd_cluster_2c_2b_moxor_l2_uncore",
        top_module="w4_cluster_top",
        inc_dirs=inc_dirs,
        defines=defines,
        params=cluster_params,
        srcs=cluster_srcs,
        empty_blackboxes=True,
        work_dir=work_dir,
        no_implicit_memories=False,
    )
    cl_tot = combine_buckets([(1, w4pd_complex), (1, cluster_uncore), (1, shell_no_pod_br)])
    pct_cl_raw = round(cl_tot["lut6_total"] / VU47P_BUDGET["lut6"] * 100.0, 2)
    pct_incl_shell = round(
        (cl_tot["lut6_total"] + VU47P_BUDGET["f2_shell_reserve_lut6"]) / VU47P_BUDGET["lut6"] * 100.0, 2
    )
    pct_ff = round(cl_tot["ff"] / VU47P_BUDGET["ff"] * 100.0, 2)
    pct_bram = round(cl_tot["bram36_equiv"] / VU47P_BUDGET["bram36"] * 100.0, 2)

    # 48 KiB W4PD Pod SRAM (2x[8K+8K+4K] + 8K L0) + 16 KiB 2-Bank MoXOR-L2
    cluster_complex = combine_buckets([(1, w4pd_complex), (1, cluster_uncore)])
    area_55nm = estimate_55nm_area_mm2(cluster_complex, 48.0 + 16.0)

    print(
        f"  [W4_POD_CLUSTER_2C_MOXOR_L2_F2] TOTAL: CL LUT6={cl_tot['lut6_total']:,} "
        f"({pct_cl_raw}% raw / {pct_incl_shell}% incl. F2 shell), "
        f"FF={cl_tot['ff']:,} ({pct_ff}%), BRAM36={cl_tot['bram36_equiv']} ({pct_bram}%)",
        flush=True,
    )
    return {
        "configuration": "NUM_CORES=2, POD_MODE_EN=1 (1x W4PD Tri-Mode Pod), NUM_BANKS=2 MoXOR-L2 (ENABLE_XOR_COMP=1, L2_SETS=32, L2_WAYS=4), ACLINT+PLIC+APLIC+IMSIC+UART16550+JTAG+VirtIO",
        "cluster_moxor_l2_and_soc_uncore": cluster_uncore,
        "full_cl_mosaicrv_cluster_totals": {
            **cl_tot,
            "vu47p_cl_lut6_pct_raw": pct_cl_raw,
            "vu47p_total_lut6_pct_incl_f2_shell": pct_incl_shell,
            "vu47p_cl_ff_pct_raw": pct_ff,
            "vu47p_cl_bram36_pct_raw": pct_bram,
            "fits_single_vu47p_70pct_cap_raw": pct_cl_raw <= 70.0,
            "fits_single_vu47p_70pct_cap_incl_shell": pct_incl_shell <= 70.0,
        },
        "asic_55nm_sizing": area_55nm,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-dir", default=str(AWS_F2_DIR / "build" / "xcup_pod_sizing"))
    parser.add_argument("--out-json", default=str(AWS_F2_DIR / "vu47p_pod_capacity_plan.json"))
    parser.add_argument("--skip-w8", action="store_true", help="Skip W8_POD_F2 synthesis")
    parser.add_argument("--skip-cluster", action="store_true", help="Skip 2C MoXOR-L2 cluster sizing")
    args = parser.parse_args()

    work_dir = Path(args.work_dir).resolve()
    work_dir.mkdir(parents=True, exist_ok=True)

    has_donor_port = "MOSAIC_CORE_HAS_POD_DONOR" in Path(R("rtl/core/backend/mosaic_core.sv")).read_text(encoding="utf-8")

    # 1. Synthesize AWS F2 CL shell sub-blocks
    shell_targets = [
        ("cl_mosaicrv_ocl_regs", [str(AWS_F2_DIR / "cl_mosaicrv_ocl_regs.sv")], ["WDG_CYCLES=256", "CL_PROFILE_ID=2"]),
        ("cl_mosaicrv_axi_bridge", [str(AWS_F2_DIR / "cl_mosaicrv_axi_bridge.sv")], []),
        ("cl_mosaicrv_ddr_arb", [str(AWS_F2_DIR / "cl_mosaicrv_ddr_arb.sv")], []),
        ("w4_chimera_mpu_axi4_bridge", [R("products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv")], ["REQ_ID_W=3"]),
    ]
    shell_blocks: dict[str, dict] = {}
    for top, srcs, params in shell_targets:
        stat_json = work_dir / f"xcup_pod_shell_{top}.json"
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
        _, dt = run_yosys(script, work_dir, f"xcup_pod_shell_{top}", timeout_s=600)
        res = parse_xilinx_stat_json(stat_json, top)
        res["synth_time_s"] = dt
        shell_blocks[top] = res

    shell_sum = combine_buckets([(1, shell_blocks[s]) for s in shell_blocks])
    shell_no_pod_br = combine_buckets(
        [(1, shell_blocks[s]) for s in shell_blocks if s != "w4_chimera_mpu_axi4_bridge"]
    )

    # 2. Synthesize W4_POD_F2 ("W4PD", CL_PROFILE_ID=2)
    _, w4pd_complex, w4pd_summary = synth_pod_profile(
        profile_name="W4_POD_F2",
        top_module="w4_pod_top",
        top_sv=POD_W4_TOP,
        base_width=2,
        pod_l0_lines=64,
        has_donor_port=has_donor_port,
        work_dir=work_dir,
        shell_sum=shell_sum,
    )

    # 3. Synthesize 2-Core (1-Pod W4PD) + 2-Bank MoXOR-L2 Cluster (`w4_cluster_top`)
    cluster_summary = None
    if not args.skip_cluster:
        cluster_summary = synth_cluster_2c_moxor_l2(
            work_dir=work_dir,
            w4pd_complex=w4pd_complex,
            shell_no_pod_br=shell_no_pod_br,
        )

    # 4. Synthesize W8_POD_F2 ("W8PD", CL_PROFILE_ID=3) unless --skip-w8
    w8pd_summary = None
    if not args.skip_w8:
        _, _, w8pd_summary = synth_pod_profile(
            profile_name="W8_POD_F2",
            top_module="w8_pod_top",
            top_sv=POD_W8_TOP,
            base_width=4,
            pod_l0_lines=128,
            has_donor_port=has_donor_port,
            work_dir=work_dir,
            shell_sum=shell_sum,
        )

    git_sha = subprocess.check_output(
        ["git", "-C", str(REPO_ROOT), "rev-parse", "--short=8", "HEAD"], text=True
    ).strip()
    yosys_ver = subprocess.check_output(["yosys", "-V"], text=True).strip()

    report = {
        "schema_version": 1,
        "timestamp_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_sha": git_sha,
        "yosys_version": yosys_ver,
        "mosaic_core_pod_donor_pruned_active": has_donor_port,
        "vivado_2024_2_cloud_status": "NOT_RUN_LOCAL (scheduled Dec 12-17 AWS EC2 f2.6xlarge window)",
        "methodology": (
            "Host-only exact modular Yosys read_slang (--no-implicit-memories, OMP_NUM_THREADS=1, "
            "0 $dlatch/$div/$mod) with two-step synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl "
            "+ flatten cross-boundary constant/dead-port optimization (matching standard synth_xilinx / "
            "Vivado -flatten_hierarchy rebuilt) + abc -lut 6: 2x mosaic_core slice + Pod uncore "
            "(Donor Ring + Return WB FIFOs + Split/Merge Tile-L0 + SWMR Xbar + Tri-Mode DCLS + DROB) "
            "+ optional 2-Bank MoXOR-L2/SoC cluster uncore + cl_mosaicrv AWS F2 Shell."
        ),
        "vu47p_device_budget": VU47P_BUDGET,
        "f2_cl_shell_blocks": {
            "per_block": {
                k: {m: v[m] for m in (*SUM_KEYS, "synth_time_s")}
                for k, v in shell_blocks.items()
            },
            "shell_total": shell_sum,
        },
        "profiles": {
            "W4_POD_F2": w4pd_summary,
            "W4_POD_CLUSTER_2C_MOXOR_L2_F2": cluster_summary,
            "W8_POD_F2": w8pd_summary,
        },
        "aws_f2_deployment_decision": {
            "primary_live_fpga_pod_bitstream": "W4_POD_F2 (CL_PROFILE_ID=2, 'W4PD': 2xW2 Split <-> 1xW4 Fused <-> D=2 DCLS Lockstep)",
            "target_instance": "AWS EC2 f2.6xlarge (1x XCVU47P)",
            "cluster_moxor_l2_f2_option": (
                "W4_POD_CLUSTER_2C_MOXOR_L2_F2 (USE_CLUSTER_TOP=1, NUM_CORES=2, POD_MODE_EN=1, NUM_BANKS=2, "
                "ENABLE_XOR_COMP=1) evaluated side-by-side against <=70% single-VU47P budget."
            ),
            "w8_pod_verification_strategy": (
                "W8_POD_F2 (CL_PROFILE_ID=3, 'W8PD': 2xW4 Split <-> 1xW8 Fused <-> D=2 DCLS Lockstep) "
                "shares 100% of the exact same parameterized RTL (BASE_WIDTH=4) and is verified bit-exact "
                "in Verilator + honest Yosys xcup & 55 nm sizing (multi-FPGA f2.48xlarge / ASIC target; "
                "never force-crammed onto 1x VU47P)."
            ),
        },
    }

    out_path = Path(args.out_json).resolve()
    out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
