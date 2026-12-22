#!/usr/bin/env python3
"""MosaicRV Wave 19B — Honest Silicon Census for W4_130NM vs W4_STD.

Measures real Yosys (read_slang + honest FF memory_map, sram_cut ONLY on
genuine compiled SRAM macros) + 3-corner OpenROAD STA across:
  - Nangate45 (45nm TT 1.10V 25C, NAND2 = 0.798 um^2)
  - IHP SG13G2 TT (130nm 1.20V 25C, NAND2 = 7.2576 um^2)
  - IHP SG13G2 SS (130nm 1.08V 125C, re-timing TT-repaired netlist)

Outputs all netlists, logs, STA reports, JSON ledger, and Markdown summary
into `build/wave19b_synth/` (never modifies `docs/` or tracked RTL).

Usage:
  python3 scripts/wave19b_w4_130nm_census.py [--workers 4] [--only id1,id2]
                                             [--sta-only] [--no-resume]
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT_DIR = REPO_ROOT / "build" / "wave19b_synth"
SLANG_SO = os.environ.get(
    "YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
)
PDK_CACHE = pathlib.Path.home() / ".cache" / "mosaic_130nm_pdk"
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")

SYNTH_PDKS = {
    "nangate45": {
        "host_lib": str(
            PDK_CACHE / "NangateOpenCellLibrary_typical.dontuse_0cffe1a219de.lib"
        ),
        "orfs_lefs": [
            "/OpenROAD-flow-scripts/flow/platforms/nangate45/lef/NangateOpenCellLibrary.tech.lef",
            "/OpenROAD-flow-scripts/flow/platforms/nangate45/lef/NangateOpenCellLibrary.macro.mod.lef",
        ],
        "corners": {
            "n45_tt": {
                "lib": "/OpenROAD-flow-scripts/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib",
                "period_ns": 1.30,
            }
        },
        "nand2_um2": 0.798,
        "dff_ge": 5.67,
        "sram_ge_per_bit": 0.75,
        "abc_d_ps": 1400,
    },
    "ihp_sg13g2": {
        "host_lib": str(
            PDK_CACHE / "sg13g2_stdcell_typ_1p20V_25C.dontuse_c04edc50aa75.lib"
        ),
        "orfs_lefs": [
            "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lef/sg13g2_tech.lef",
            "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lef/sg13g2_stdcell.lef",
        ],
        "corners": {
            "sg13g2_tt": {
                "lib": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lib/sg13g2_stdcell_typ_1p20V_25C.lib",
                "period_ns": 4.0,
            },
            "sg13g2_ss": {
                "lib": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lib/sg13g2_stdcell_slow_1p08V_125C.lib",
                "period_ns": 6.5,
            },
        },
        "nand2_um2": 7.2576,
        "dff_ge": 6.50,
        "sram_ge_per_bit": 0.85,
        "abc_d_ps": 3000,
    },
}


def R(rel: str) -> str:
    return str(REPO_ROOT / rel)


def sku_incs(sku: str) -> list[str]:
    return [
        R(f"products/w4_chimera_mpu/build/sku_{sku}/rtl"),
        R("rtl/common"),
        R("rtl/core"),
    ]


def ensure_manifests() -> None:
    gen = REPO_ROOT / "products/w4_chimera_mpu/scripts/gen_product_manifest.py"
    for sku in ("W4_STD", "W4_130NM"):
        cfg = REPO_ROOT / f"products/w4_chimera_mpu/build/sku_{sku}/rtl/mosaic_cfg_pkg.svh"
        if not cfg.exists():
            subprocess.run(
                [sys.executable, str(gen), "--sku", sku],
                check=True,
                cwd=str(REPO_ROOT / "products/w4_chimera_mpu"),
            )


def detect_lima_vm() -> str:
    env_vm = os.environ.get("MOSAIC_LIMA_VM", "").strip()
    if env_vm:
        return env_vm
    p = subprocess.run(
        ["limactl", "list", "--format", "{{.Name}} {{.Status}}"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )
    if p.returncode == 0:
        for line in p.stdout.splitlines():
            parts = line.strip().split()
            if len(parts) >= 2 and parts[1].lower() == "running":
                return parts[0]
    raise RuntimeError(
        "No running Lima VM detected for OpenROAD STA; set MOSAIC_LIMA_VM or start a Lima VM."
    )


PKG_SRCS = [R("rtl/common/mosaic_pkg.sv"), R("rtl/common/mosaic_uop_pkg.sv")]
VEC_POOL_SRCS = PKG_SRCS + [
    R("rtl/core/fpu_vpu/mosaic_fpu.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_alu.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_fp.sv"),
    R("rtl/core/fpu_vpu/mosaic_vpu_pipe128.sv"),
    R("rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv"),
]
L1_SRCS = PKG_SRCS + [
    R("rtl/core/lsu_cache/mosaic_cache_bank.sv"),
    R("rtl/core/lsu_cache/mosaic_cache.sv"),
    R("rtl/core/lsu_cache/mosaic_mshr.sv"),
    R("rtl/core/lsu_cache/mosaic_cache_line_bridge.sv"),
    R("rtl/core/lsu_cache/mosaic_llb.sv"),
    R("rtl/core/lsu_cache/mosaic_prefetch.sv"),
    R("rtl/core/lsu_cache/mosaic_locality_path.sv"),
    R("rtl/core/lsu_cache/mosaic_l1_cache_path.sv"),
]
V25_SRCS = [
    R("rtl/common/mosaic_pkg.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_cbc.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv"),
    R("rtl/core/chimera/mosaic_chimera_uop_cache.sv"),
    R("rtl/core/chimera/mosaic_chimera_l2_uoc.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_peephole.sv"),
    R("archive/rtl_legacy_chimera/mosaic_chimera_v25_fe.sv"),
]
DISP_SRCS = PKG_SRCS + [
    R("rtl/core/lsu_cache/mosaic_owner_fsm.sv"),
    R("rtl/core/backend/mosaic_steering.sv"),
    R("rtl/core/backend/mosaic_dispatch.sv"),
]
TLB_SRCS = PKG_SRCS + [
    R("rtl/core/mmu/mosaic_ptw.sv"),
    R("rtl/core/mmu/mosaic_ptw2.sv"),
    R("rtl/core/mmu/mosaic_tlb.sv"),
]

# Design catalog:
#   run_sta: True runs 3-corner OpenROAD STA (n45_tt, sg13g2_tt, sg13g2_ss)
#   abc:     "std" (&dch -f + &nf + sizing), "fast" (&nf + sizing), "fast_nodch" (&nf)
#   std_mult / c130_mult: multiplicity in bottom-up W4_STD and W4_130NM ledgers
DESIGNS = [
    # --- Group A: Direct Parameterized Core Pruning Hooks (Wave 19B Obj 1) ---
    {
        "id": "rename_std_ck16",
        "group": "prune_hook",
        "sku": "W4_STD",
        "top": "mosaic_rename",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast_nodch",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_rename.sv")],
        "params": ["LANES=8", "COMMIT_LANES=8", "EXTRA_WB=2", "NUM_BR_CKPT=16", "PIPE_RENAME=1"],
    },
    {
        "id": "rename_std_ck8",
        "group": "prune_hook",
        "sku": "W4_STD",
        "top": "mosaic_rename",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast_nodch",
        "sta": "std",
        "run_sta": False,
        "std_mult": 0,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_rename.sv")],
        "params": ["LANES=8", "COMMIT_LANES=8", "EXTRA_WB=2", "NUM_BR_CKPT=8", "PIPE_RENAME=1"],
    },
    {
        "id": "rename_std_ck4",
        "group": "prune_hook",
        "sku": "W4_STD",
        "top": "mosaic_rename",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_rename.sv")],
        "params": ["LANES=8", "COMMIT_LANES=8", "EXTRA_WB=2", "NUM_BR_CKPT=4", "PIPE_RENAME=1"],
    },
    {
        "id": "rename_130nm_ck4",
        "group": "prune_hook",
        "sku": "W4_130NM",
        "top": "mosaic_rename",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_rename.sv")],
        "params": ["LANES=8", "COMMIT_LANES=8", "EXTRA_WB=2", "NUM_BR_CKPT=4", "PIPE_RENAME=1"],
    },
    {
        "id": "vec_pool_legacy",
        "group": "prune_hook",
        "sku": "W4_STD",
        "top": "mosaic_vec_exec_pool",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast_nodch",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": VEC_POOL_SRCS,
        "params": ["VLEN=128", "ELEN=64", "E=1", "L=1", "COMPACT_PIPE128=0", "COMPACT_VPU_LANES=1"],
    },
    {
        "id": "vec_pool_compact",
        "group": "prune_hook",
        "sku": "W4_130NM",
        "top": "mosaic_vec_exec_pool",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": VEC_POOL_SRCS,
        "params": ["VLEN=128", "ELEN=64", "E=1", "L=1", "COMPACT_PIPE128=1", "COMPACT_VPU_LANES=1"],
    },
    {
        "id": "idec_q_32_obs8",
        "group": "prune_hook",
        "sku": "W4_STD",
        "top": "mosaic_idec_queue",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": [R("rtl/common/mosaic_pkg.sv"), R("rtl/core/frontend/mosaic_idec_queue.sv")],
        "params": ["DEPTH=32", "PUSH_W=4", "POP_W=4", "XLEN=64", "OBS_W=8"],
    },
    {
        "id": "idec_q_16_obs0",
        "group": "prune_hook",
        "sku": "W4_130NM",
        "top": "mosaic_idec_queue",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": [R("rtl/common/mosaic_pkg.sv"), R("rtl/core/frontend/mosaic_idec_queue.sv")],
        "params": ["DEPTH=16", "PUSH_W=4", "POP_W=4", "XLEN=64", "OBS_W=0"],
    },
    # --- Group B: Core Queue / Window Pruning (W4_STD vs W4_130NM) ---
    {
        "id": "rob_128",
        "group": "geom_prune",
        "sku": "W4_STD",
        "top": "mosaic_rob",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_rob.sv")],
        "params": ["ALLOC_LANES=4", "RET_LANES=4", "EXTRA_CMP=6"],
    },
    {
        "id": "rob_64",
        "group": "geom_prune",
        "sku": "W4_130NM",
        "top": "mosaic_rob",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_rob.sv")],
        "params": ["ALLOC_LANES=4", "RET_LANES=4", "EXTRA_CMP=6"],
    },
    {
        "id": "prf_160",
        "group": "geom_prune",
        "sku": "W4_STD",
        "top": "mosaic_prf",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_prf.sv")],
        "params": ["BANK_LOCAL_RD=1", "DUAL_RD=1"],
    },
    {
        "id": "prf_128",
        "group": "geom_prune",
        "sku": "W4_130NM",
        "top": "mosaic_prf",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_prf.sv")],
        "params": ["BANK_LOCAL_RD=1", "DUAL_RD=1"],
    },
    {
        "id": "iq_std_16",
        "group": "geom_prune",
        "sku": "W4_STD",
        "top": "mosaic_iq",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 2,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_iq.sv")],
        "params": ["EXTRA_WU=11", "FUS_ALU_ANY_LANE=1"],
    },
    {
        "id": "iq_130nm_8",
        "group": "geom_prune",
        "sku": "W4_130NM",
        "top": "mosaic_iq",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 2,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_iq.sv")],
        "params": ["EXTRA_WU=11", "FUS_ALU_ANY_LANE=1"],
    },
    {
        "id": "lq_std_32x24",
        "group": "geom_prune",
        "sku": "W4_STD",
        "top": "mosaic_load_queue",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast_nodch",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_load_queue.sv")],
        "params": [],
    },
    {
        "id": "lq_130nm_16x16",
        "group": "geom_prune",
        "sku": "W4_130NM",
        "top": "mosaic_load_queue",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_load_queue.sv")],
        "params": [],
    },
    {
        "id": "sq_std_24",
        "group": "geom_prune",
        "sku": "W4_STD",
        "top": "mosaic_store_queue",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_store_queue.sv")],
        "params": [],
    },
    {
        "id": "sq_130nm_16",
        "group": "geom_prune",
        "sku": "W4_130NM",
        "top": "mosaic_store_queue",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_store_queue.sv")],
        "params": [],
    },
    {
        "id": "disp_std",
        "group": "geom_prune",
        "sku": "W4_STD",
        "top": "mosaic_dispatch",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": DISP_SRCS,
        "params": ["LANES=4", "EXTRA_WU=11", "EXTRA_RQ=9", "DUAL_PRF_RD=1"],
    },
    {
        "id": "disp_130nm",
        "group": "geom_prune",
        "sku": "W4_130NM",
        "top": "mosaic_dispatch",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": DISP_SRCS,
        "params": ["LANES=4", "EXTRA_WU=11", "EXTRA_RQ=9", "DUAL_PRF_RD=1"],
    },
    # --- Group C: Pruned Unconventional Subsystems (GENERATE_UNCONV=1 -> 0) ---
    {
        "id": "uc_lt_classifier",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_lt_classifier",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_lt_classifier.sv")],
        "params": ["NUM_CLUSTERS=2", "PRF_ENTRIES=160", "CRIT_TBL_ENTRIES=64"],
    },
    {
        "id": "uc_tile_rc",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_tile_rc",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_tile_rc.sv")],
        "params": ["ENTRIES=16", "HART_W=2", "DATA_W=64"],
    },
    {
        "id": "uc_fusion",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_dataflow_fusion",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_dataflow_fusion.sv")],
        "params": ["MAX_MEMBERS=3", "PKT_SLOTS=8"],
    },
    {
        "id": "uc_mpp_gate",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_mpp_gate",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_mpp_gate.sv")],
        "params": [],
    },
    {
        "id": "uc_preview_token",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_preview_token",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_preview_token.sv")],
        "params": [],
    },
    {
        "id": "uc_imc",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_imc",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_imc.sv")],
        "params": [],
    },
    {
        "id": "uc_tile_l0",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_tile_l0",
        "clk": "clk_i",
        "mode": "sram_cut",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_tile_l0_bank.sv"), R("rtl/core/lsu_cache/mosaic_tile_l0.sv")],
        "params": ["SETS=64", "WAYS=4", "LINES_PER_PAGE=32", "BANKED_EN=1", "SYNC_DATA_RD=1", "NUM_BANKS=4"],
    },
    {
        "id": "uc_shadow_dvr",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_shadow_dvr",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_shadow_dvr.sv")],
        "params": ["WINDOW_N=32", "LANES=4", "MAX_OUTSTANDING=8", "REGS_N=32"],
    },
    {
        "id": "uc_vec_rep",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_vec_rep",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/fpu_vpu/mosaic_vec_rep.sv")],
        "params": ["MAX_ELEMS=16"],
    },
    {
        "id": "uc_bctrl",
        "group": "unconv_pruned",
        "sku": "W4_STD",
        "top": "mosaic_bottleneck_ctrl",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_bottleneck_ctrl.sv")],
        "params": [],
    },
    # --- Group D: Remaining Core Blocks for Complete Bottom-Up Ledger ---
    {
        "id": "wb_arb_w4",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_wb_arbiter",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_wb_arbiter.sv")],
        "params": ["SOURCES=14", "EXTRA_WB=2", "EXTRA_RQ=9"],
    },
    {
        "id": "pmp_16",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_pmp",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/mmu/mosaic_pmp.sv")],
        "params": [],
    },
    {
        "id": "csr_rva23",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_csr",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_csr.sv")],
        "params": [],
    },
    {
        "id": "decoder_x1",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_decoder",
        "clk": None,
        "mode": "ff_honest",
        "abc": "std",
        "sta": "none",
        "run_sta": False,
        "std_mult": 4,
        "c130_mult": 4,
        "srcs": PKG_SRCS + [R("rtl/core/frontend/mosaic_decoder.sv")],
        "params": [],
    },
    {
        "id": "alu_x1",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_alu",
        "clk": None,
        "mode": "ff_honest",
        "abc": "std",
        "sta": "none",
        "run_sta": False,
        "std_mult": 4,
        "c130_mult": 4,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_alu.sv")],
        "params": ["XLEN=64"],
    },
    {
        "id": "md_unit_x1",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_md_unit",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": False,
        "std_mult": 2,
        "c130_mult": 2,
        "srcs": PKG_SRCS + [R("rtl/core/backend/mosaic_muldiv.sv"), R("rtl/core/backend/mosaic_md_unit.sv")],
        "params": [],
    },
    {
        "id": "fp_unit_x1",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_fp_unit",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/fpu_vpu/mosaic_fpu.sv"), R("rtl/core/fpu_vpu/mosaic_fp_unit.sv")],
        "params": ["FAST_DIV_SQRT=1", "PIPE_FMA_DEEP=1"],
    },
    {
        "id": "amo_unit",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_amo_unit",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/lsu_cache/mosaic_amo_alu.sv"), R("rtl/core/lsu_cache/mosaic_amo_unit.sv")],
        "params": [],
    },
    {
        "id": "fetch_w4",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_fetch",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/frontend/mosaic_predictor.sv"), R("rtl/core/frontend/mosaic_fetch.sv")],
        "params": ["ENABLE_PRED=0"],
    },
    {
        "id": "predictor_w4",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_predictor",
        "clk": "clk",
        "mode": "sram_cut",
        "abc": "std",
        "sta": "std",
        "run_sta": True,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": [R("rtl/common/mosaic_pkg.sv"), R("rtl/core/frontend/mosaic_predictor.sv")],
        "params": ["ENABLE_TAGE=1", "WIDE_PRED=1", "MCU_PRED=0"],
    },
    {
        "id": "vrf_128",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_vrf",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/fpu_vpu/mosaic_vrf.sv")],
        "params": ["VLEN=128", "ELEN=64", "VREGS=32", "BANK_W=32", "BANKS=32", "LANES_MAX=1", "RD_PORTS=2", "WR_PORTS=1", "RD_LATENCY=1"],
    },
    {
        "id": "vec_lsu_128",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_vec_lsu",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": False,
        "allow_divmod": True,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": PKG_SRCS + [R("rtl/core/fpu_vpu/mosaic_vec_lsu.sv")],
        "params": ["VLEN=128", "ELEN=64", "NLSM=8"],
    },
    {
        "id": "tlb_ptw_x1",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_tlb",
        "clk": "clk",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": False,
        "std_mult": 2,
        "c130_mult": 2,
        "srcs": TLB_SRCS,
        "params": [],
    },
    {
        "id": "l1i_64k",
        "group": "l1_cache",
        "sku": "W4_STD",
        "top": "mosaic_l1_cache_path",
        "clk": "clk",
        "mode": "sram_cut",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": L1_SRCS,
        "params": ["IS_FETCH=1", "LINE_BYTES=64", "SETS=256", "WAYS=4", "MSHR_ENTRIES=4", "ADDR_WIDTH=64", "CPU_DATA_WIDTH=64"],
    },
    {
        "id": "l1i_32k",
        "group": "l1_cache",
        "sku": "W4_130NM",
        "top": "mosaic_l1_cache_path",
        "clk": "clk",
        "mode": "sram_cut",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": L1_SRCS,
        "params": ["IS_FETCH=1", "LINE_BYTES=64", "SETS=128", "WAYS=4", "MSHR_ENTRIES=4", "ADDR_WIDTH=64", "CPU_DATA_WIDTH=64"],
    },
    {
        "id": "l1d_64k",
        "group": "l1_cache",
        "sku": "W4_STD",
        "top": "mosaic_l1_cache_path",
        "clk": "clk",
        "mode": "sram_cut",
        "abc": "fast",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 0,
        "srcs": L1_SRCS,
        "params": ["IS_FETCH=0", "LINE_BYTES=64", "SETS=256", "WAYS=4", "MSHR_ENTRIES=4", "ADDR_WIDTH=64", "CPU_DATA_WIDTH=64", "NB_L1D_EN=1", "DUAL_BANK_EN=1", "PIPE_BRIDGE_EN=1"],
    },
    {
        "id": "l1d_32k",
        "group": "l1_cache",
        "sku": "W4_130NM",
        "top": "mosaic_l1_cache_path",
        "clk": "clk",
        "mode": "sram_cut",
        "abc": "fast",
        "sta": "std",
        "run_sta": True,
        "std_mult": 0,
        "c130_mult": 1,
        "srcs": L1_SRCS,
        "params": ["IS_FETCH=0", "LINE_BYTES=64", "SETS=128", "WAYS=4", "MSHR_ENTRIES=4", "ADDR_WIDTH=64", "CPU_DATA_WIDTH=64", "NB_L1D_EN=1", "DUAL_BANK_EN=1", "PIPE_BRIDGE_EN=1"],
    },
    {
        "id": "ztso_snoop",
        "group": "core_shared",
        "sku": "W4_130NM",
        "top": "mosaic_ztso_snoop",
        "clk": "clk_i",
        "mode": "ff_honest",
        "abc": "std",
        "sta": "std",
        "run_sta": False,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": [R("rtl/core/lsu_cache/mosaic_ztso_snoop.sv")],
        "params": [],
    },
    # --- Group E: Chimera v2.5 Frontend (W4_130NM Target Configuration) ---
    {
        "id": "v25_seqcam32_1w_256",
        "group": "chimera_fe",
        "sku": "W4_130NM",
        "top": "mosaic_chimera_v25_fe",
        "clk": "clk_i",
        "mode": "sram_cut",
        "abc": "std",
        "sta": "o4_mcp2",
        "run_sta": True,
        "std_mult": 1,
        "c130_mult": 1,
        "srcs": V25_SRCS,
        "params": [
            "EMIT_W=4", "COLD_EMIT_W=1", "UOC_ENTRIES=256", "UOC_WAYS=4", "FRAME_WIN=8",
            "LOCAL_DEPTH=24", "DUC_EN=0", "CAM_ENTRIES=32", "CAM_MATCH_W=32", "CAM_SEQ_SRAM=1",
            "SKEWED_XOR_WAYS=1", "TPL_XOR_COMPACT=0", "LUT_XOR_COMPACT=1",
            "SYNC_UOC_RD=1", "COLD_MCP2_EN=1",
        ],
    },
]

TCL_PARTITION_O4 = r"""
set cold_regs {}
set iso_regs {}
set warm_regs {}
array set cold_map {}
array set iso_map {}
set base_port_patterns {
  {*i_base_fe.*}
  {o_fold_ctr_o*} {o_emit_ctr_o*} {o_emit_uop_ctr_o*} {o_guest_op_ctr_o*} {o_trap_ctr_o*} {o_duc_*_o*}
  {f_emit_stack_rat_o*} {cstack_sp_o*} {cstack_br_*_o*} {macro_inflight_o*} {fetch_consumed_*_o*}
  {base_sp_depth_w*} {base_stack_rat_canon_w*} {pack_state_o*} {pack_hash_o*} {decode_epoch_o*}
  {chimera_entered_o*} {ztso_en_o*} {stack_rat_en_o*} {xcmd_ok_o*} {xcmd_err_o*}
  {fe_*_w*} {c_emit_*_w*}
}
foreach pat $base_port_patterns {
  foreach n [get_nets -quiet -hierarchical $pat] {
    foreach p [get_pins -quiet -of_objects $n -filter "direction == output"] {
      set c [get_cells -quiet -of_objects $p]
      if {$c ne ""} { set cold_map([get_full_name $c]) 1 }
    }
  }
}
foreach n [get_nets -quiet -hierarchical {*ciso_*}] {
  foreach p [get_pins -quiet -of_objects $n -filter "direction == output"] {
    set c [get_cells -quiet -of_objects $p]
    if {$c ne ""} { set iso_map([get_full_name $c]) 1 }
  }
}
foreach r [all_registers] {
  set fn [get_full_name $r]
  if {[info exists cold_map($fn)]} {
    lappend cold_regs $r
  } elseif {[info exists iso_map($fn)]} {
    lappend iso_regs $r
  } else {
    lappend warm_regs $r
  }
}
set all_cold [concat $cold_regs $iso_regs]
if {[llength $cold_regs] > 0} {
  set_multicycle_path 2 -setup -from $cold_regs -to $all_cold
  set_multicycle_path 1 -hold  -from $cold_regs -to $all_cold
}
"""


def parse_stat(log: str, nand2: float) -> dict:
    mem_bits, mem_cnt = 0, 0
    pre = re.search(r"PRE_CUT_MEM_STAT(.*?)MEMORY_COLLECT", log, re.S)
    if pre:
        mc = re.search(r"^\s*(\d+)\s+memories\s*$", pre.group(1), re.M)
        mb = re.search(r"^\s*(\d+)\s+memory bits\s*$", pre.group(1), re.M)
        if mc:
            mem_cnt = int(mc.group(1))
        if mb:
            mem_bits = int(mb.group(1))
    m_top = re.search(r"Chip area for top module[^\n]*:\s+([0-9.]+)", log)
    if not m_top:
        ms = re.findall(r"Chip area for module[^\n]*:\s+([0-9.]+)", log)
        area = float(ms[-1]) if ms else 0.0
    else:
        area = float(m_top.group(1))
    if "=== design hierarchy ===" in log:
        tail = log.split("=== design hierarchy ===")[-1].split("End of script")[0]
    else:
        tail = re.split(r"=== [^\n]+ ===", log)[-1].split("End of script")[0]
    ffs = 0
    for m in re.finditer(r"^\s*(\d+)\s+[0-9.E+\-]+\s+([A-Za-z0-9_$\-]+)\s*$", tail, re.M):
        if any(k in m.group(2).upper() for k in ("DFF", "DFR", "DFB", "DFQ", "DFX", "SDFF")):
            ffs += int(m.group(1))
    wide_mems = re.findall(r"parameter \\WIDTH (\d+)", log)
    max_mem_w = max((int(x) for x in wide_mems), default=0)
    return {
        "area_um2": round(area, 2),
        "kge": round(area / nand2 / 1000.0, 2) if area > 0 else 0.0,
        "ffs": ffs,
        "sram_arrays": mem_cnt,
        "sram_bits": mem_bits,
        "sram_kib": round(mem_bits / 8192.0, 2),
        "max_mem_w": max_mem_w,
    }


def synth_one(d: dict, pdk_key: str) -> dict:
    pdk = SYNTH_PDKS[pdk_key]
    tag = f"{d['id']}__{pdk_key}"
    net = OUT_DIR / f"{tag}.v"
    log_p = OUT_DIR / f"{tag}.yosys.log"
    incs = " ".join(f"-I {i}" for i in sku_incs(d["sku"]))
    prms = " ".join(f"-G {p}" for p in d["params"])
    files = " ".join(d["srcs"])
    abc_scr = OUT_DIR / f"{tag}.abc"
    abc_mode = d.get("abc", "std")
    if abc_mode == "fast_nodch":
        abc_scr.write_text(f"strash; &get -n; &st; &nf -D {pdk['abc_d_ps']}; &put\n")
    elif abc_mode == "fast":
        abc_scr.write_text(
            f"strash; &get -n; &st; &nf -D {pdk['abc_d_ps']}; &put; buffer -N 16 -c; topo; upsize -c; dnsize -c\n"
        )
    else:
        abc_scr.write_text(
            f"strash; &get -n; &st; &dch -f; &nf -D {pdk['abc_d_ps']}; &put; buffer -N 16 -c; topo; upsize -c; dnsize -c\n"
        )

    if d["mode"] == "sram_cut":
        clk_cut = f"w:{d['clk']} %d" if d["clk"] else ""
        mem_flow = (
            f"memory_dff; memory_share; opt_mem; "
            f"log PRE_CUT_MEM_STAT; stat -top {d['top']}; "
            f"memory_collect; dump t:$mem_v2; "
            f"expose -cut t:$mem_v2 %co1; "
            f"expose t:$mem_v2 %ci1 {clk_cut}; "
            f"delete t:$mem_v2; opt_clean; "
        )
    else:
        mem_flow = "memory_dff; memory_share; opt_mem; memory_map; opt -fast; "

    assert_cells = "t:$dlatch" if d.get("allow_divmod") else "t:$dlatch t:$mod t:$div"
    script = (
        f"read_slang --std 1800-2017 --single-unit --unroll-limit 65536 -D SYNTHESIS "
        f"{incs} {prms} --top {d['top']} {files}; "
        f"hierarchy -check -top {d['top']}; "
        f"flatten; proc; opt -fast; fsm; opt -fast; "
        f"chformal -remove; delete t:$print; "
        f"select -assert-none {assert_cells}; "
        f"{mem_flow}"
        f"techmap; opt -fast; "
        f"dfflibmap -liberty {pdk['host_lib']}; "
        f"abc -liberty {pdk['host_lib']} -script {abc_scr}; "
        f"opt_clean -purge; "
        f"stat -top {d['top']} -liberty {pdk['host_lib']}; "
        f"write_verilog -noattr -noexpr {net}"
    )
    t0 = time.monotonic()
    p = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-p", script],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt = round(time.monotonic() - t0, 1)
    log_p.write_text(p.stdout)
    if p.returncode != 0:
        return {"status": "FAIL", "dt": dt, "err": "\n".join(p.stdout.splitlines()[-25:])}
    st = parse_stat(p.stdout, pdk["nand2_um2"])
    st["status"] = "PASS"
    st["dt"] = dt
    st["netlist"] = net.name
    return st


def synth_design_both_pdks(
    d: dict,
    pdks_needed: list[str],
) -> dict[str, dict]:
    """Run front-end read_slang + memory_dff/opt_mem/memory_map (or sram_cut) +
    techmap ONCE per design, then map each needed PDK sequentially from the
    shared RTLIL snapshot to cut peak RAM and runtime in half."""
    if not pdks_needed:
        return {}
    did = d["id"]
    elab_il = OUT_DIR / f"{did}__elab.il"
    elab_log = OUT_DIR / f"{did}__elab.yosys.log"
    incs = " ".join(f"-I {i}" for i in sku_incs(d["sku"]))
    prms = " ".join(f"-G {p}" for p in d["params"])
    files = " ".join(d["srcs"])

    if d["mode"] == "sram_cut":
        clk_cut = f"w:{d['clk']} %d" if d["clk"] else ""
        mem_flow = (
            f"memory_dff; memory_share; opt_mem; "
            f"log PRE_CUT_MEM_STAT; stat -top {d['top']}; "
            f"memory_collect; dump t:$mem_v2; "
            f"expose -cut t:$mem_v2 %co1; "
            f"expose t:$mem_v2 %ci1 {clk_cut}; "
            f"delete t:$mem_v2; opt_clean; "
        )
    else:
        mem_flow = "memory_dff; memory_share; opt_mem; memory_map; opt -fast; "

    assert_cells = "t:$dlatch" if d.get("allow_divmod") else "t:$dlatch t:$mod t:$div"
    elab_script = (
        f"read_slang --std 1800-2017 --single-unit --unroll-limit 65536 -D SYNTHESIS "
        f"{incs} {prms} --top {d['top']} {files}; "
        f"hierarchy -check -top {d['top']}; "
        f"flatten; proc; opt -fast; fsm; opt -fast; "
        f"chformal -remove; delete t:$print; "
        f"select -assert-none {assert_cells}; "
        f"{mem_flow}"
        f"techmap; opt -fast; "
        f"write_rtlil {elab_il}"
    )
    t_e0 = time.monotonic()
    pe = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-p", elab_script],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt_e = round(time.monotonic() - t_e0, 1)
    elab_log.write_text(pe.stdout)
    if pe.returncode != 0:
        err = "\n".join(pe.stdout.splitlines()[-25:])
        if elab_il.exists():
            elab_il.unlink()
        return {pk: {"status": "FAIL", "dt": dt_e, "err": err} for pk in pdks_needed}

    # Parse pre-cut SRAM stats from the elaboration log
    elab_pre = parse_stat(pe.stdout, 1.0)
    results: dict[str, dict] = {}
    for pk in pdks_needed:
        pdk = SYNTH_PDKS[pk]
        tag = f"{did}__{pk}"
        net = OUT_DIR / f"{tag}.v"
        log_p = OUT_DIR / f"{tag}.yosys.log"
        abc_scr = OUT_DIR / f"{tag}.abc"
        abc_mode = d.get("abc", "std")
        if abc_mode == "fast_nodch":
            abc_scr.write_text(f"strash; &get -n; &st; &nf -D {pdk['abc_d_ps']}; &put\n")
        elif abc_mode == "fast":
            abc_scr.write_text(
                f"strash; &get -n; &st; &nf -D {pdk['abc_d_ps']}; &put; buffer -N 16 -c; topo; upsize -c; dnsize -c\n"
            )
        else:
            abc_scr.write_text(
                f"strash; &get -n; &st; &dch -f; &nf -D {pdk['abc_d_ps']}; &put; buffer -N 16 -c; topo; upsize -c; dnsize -c\n"
            )
        map_script = (
            f"read_rtlil {elab_il}; "
            f"dfflibmap -liberty {pdk['host_lib']}; "
            f"abc -liberty {pdk['host_lib']} -script {abc_scr}; "
            f"opt_clean -purge; "
            f"stat -top {d['top']} -liberty {pdk['host_lib']}; "
            f"write_verilog -noattr -noexpr {net}"
        )
        t0 = time.monotonic()
        pm = subprocess.run(
            ["yosys", "-p", map_script],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        dt = round(time.monotonic() - t0 + dt_e / len(pdks_needed), 1)
        # Prepend elab SRAM stats header if sram_cut so log is self-contained on resume
        full_log = pm.stdout
        if d["mode"] == "sram_cut":
            pre_m = re.search(r"PRE_CUT_MEM_STAT.*?MEMORY_COLLECT", pe.stdout, re.S)
            if pre_m:
                full_log = pre_m.group(0) + "\n" + full_log
        log_p.write_text(full_log)
        if pm.returncode != 0:
            results[pk] = {"status": "FAIL", "dt": dt, "err": "\n".join(pm.stdout.splitlines()[-25:])}
            continue
        st = parse_stat(full_log, pdk["nand2_um2"])
        if d["mode"] == "sram_cut":
            st["sram_arrays"] = elab_pre["sram_arrays"]
            st["sram_bits"] = elab_pre["sram_bits"]
            st["sram_kib"] = elab_pre["sram_kib"]
            st["max_mem_w"] = elab_pre["max_mem_w"]
        st["status"] = "PASS"
        st["dt"] = dt
        st["netlist"] = net.name
        results[pk] = st

    if elab_il.exists():
        elab_il.unlink()
    return results


def measure_inline_unconv_diff() -> dict:
    """Measure exact inline always_ff state bits & multiply operators inside
    mosaic_core.g_unconv gated out by GENERATE_UNCONV=1 -> 0 via Verilator
    --json-only AST elaboration (2.7s, <500MB RAM, zero double-counting of
    the 10 u_uc_* submodules synthesized individually)."""
    out_json = OUT_DIR / "_tmp_core_uc1.json"
    out_meta = OUT_DIR / "_tmp_core_uc1.meta.json"
    t0 = time.monotonic()
    cmd = [
        "verilator",
        "--json-only",
        "--json-only-output",
        str(out_json),
        "--json-only-meta-output",
        str(out_meta),
        "-Wno-DECLFILENAME",
        "-DW4_ENFORCE_SKU_GEOM",
        "-GGENERATE_UNCONV=1",
        "--top-module",
        "w4_chimera_mpu_top",
        f"-I{R('products/w4_chimera_mpu/build/sku_W4_STD/rtl')}",
        f"-I{R('rtl/common')}",
        f"-I{R('rtl/core')}",
        f"-I{R('products/w4_chimera_mpu/rtl')}",
        "-y",
        R("rtl/core"),
        "-y",
        R("rtl/common"),
        R("products/w4_chimera_mpu/verify/mosaic_core_lint.vlt"),
        R("rtl/common/mosaic_pkg.sv"),
        R("rtl/common/mosaic_uop_pkg.sv"),
        R("products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv"),
        R("rtl/core/lsu_cache/mosaic_ztso_snoop.sv"),
        R("rtl/core/backend/mosaic_core.sv"),
        R("products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv"),
    ]
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.returncode != 0 or not out_json.exists():
        return {"status": "FAIL", "err": p.stdout[-1000:]}

    d = json.loads(out_json.read_text())
    if out_json.exists():
        out_json.unlink()
    if out_meta.exists():
        out_meta.unlink()

    types: dict[str, dict] = {}

    def collect_types(n: object) -> None:
        if isinstance(n, dict):
            if "DTYPE" in n.get("type", "") and "addr" in n:
                types[n["addr"]] = n
            for v in n.values():
                collect_types(v)
        elif isinstance(n, list):
            for item in n:
                collect_types(item)

    collect_types(d)

    def parse_sv_const(s: str) -> int:
        m = re.search(r"'s?([hdob])([0-9a-fA-F_]+)$", s)
        if not m:
            return int(s)
        base = {"h": 16, "d": 10, "o": 8, "b": 2}[m.group(1)]
        return int(m.group(2).replace("_", ""), base)

    def range_len(t: dict) -> int:
        rng = t.get("range", "")
        if rng and ":" in rng:
            a, b = rng.split(":", 1)
            return abs(int(a) - int(b)) + 1
        rp = t.get("rangep", [])
        if rp and rp[0].get("leftp") and rp[0].get("rightp"):
            l_v = parse_sv_const(rp[0]["leftp"][0]["name"])
            r_v = parse_sv_const(rp[0]["rightp"][0]["name"])
            return abs(l_v - r_v) + 1
        dr = t.get("declRange", "")
        m = re.match(r"\[(\d+):(\d+)\]", dr)
        if m:
            return abs(int(m.group(1)) - int(m.group(2))) + 1
        return 1

    def dtype_bits(addr: str | None) -> int:
        if not addr:
            return 1
        t = types.get(addr, {})
        tp = t.get("type", "")
        if tp == "BASICDTYPE":
            return range_len(t)
        if tp in ("UNPACKARRAYDTYPE", "PACKARRAYDTYPE"):
            return range_len(t) * dtype_bits(t.get("refDTypep") or t.get("subDTypep"))
        if "refDTypep" in t:
            return dtype_bits(t["refDTypep"])
        return range_len(t)

    mc = next(
        m for m in d["modulesp"] if m.get("origName") == "mosaic_core" or m.get("name") == "mosaic_core"
    )
    uc_vars: dict[str, int] = {}
    reg_vars: set[str] = set()
    uc_muls = [0]

    def walk(n: object, in_ff: bool = False, in_uc: bool = False) -> None:
        if isinstance(n, dict):
            tp = n.get("type", "")
            nm = n.get("name", "")
            if nm == "g_unconv":
                in_uc = True
            if tp == "VAR" and in_uc:
                uc_vars[nm] = dtype_bits(n.get("dtypep"))
            if tp == "ALWAYS" and n.get("keyword") == "always_ff":
                in_ff = True
            elif tp == "ASSIGNDLY" and in_ff and in_uc:
                def lhs(x: object) -> None:
                    if isinstance(x, dict):
                        if x.get("type") == "VARREF":
                            reg_vars.add(x.get("name", ""))
                        for v in x.values():
                            lhs(v)
                    elif isinstance(x, list):
                        for item in x:
                            lhs(item)

                lhs(n.get("lhsp"))
            elif tp in ("MUL", "MULS") and in_uc:
                uc_muls[0] += 1
            for k, v in n.items():
                if k != "lhsp":
                    walk(v, in_ff, in_uc)
        elif isinstance(n, list):
            for item in n:
                walk(item, in_ff, in_uc)

    walk(mc)
    reg_items = sorted(
        [(uc_vars[k], k) for k in reg_vars if k in uc_vars], reverse=True
    )
    delta_bits = sum(b for b, _ in reg_items)
    dt = round(time.monotonic() - t0, 1)
    return {
        "status": "PASS",
        "method": "verilator_json_ast_g_unconv_always_ff",
        "dt": dt,
        "reg_count": len(reg_items),
        "top_regs": [{"name": nm, "bits": b} for b, nm in reg_items[:12]],
        "delta": {
            "pruned_inline_state_bits": delta_bits,
            "pruned_inline_mul_cells": uc_muls[0],
            "n45_ff_only_lb_kge": round(delta_bits * SYNTH_PDKS["nangate45"]["dff_ge"] / 1000.0, 2),
            "sg13g2_ff_only_lb_kge": round(delta_bits * SYNTH_PDKS["ihp_sg13g2"]["dff_ge"] / 1000.0, 2),
        },
    }


def parse_sta_block(blk: str, period: float) -> dict:
    arr = re.search(r"([0-9.\-]+)\s+data arrival time", blk)
    req = re.search(r"([0-9.\-]+)\s+data required time", blk)
    slk = re.search(r"([0-9.\-]+)\s+slack", blk)
    sp = re.search(r"Startpoint:\s+([^\n]+)", blk)
    ep = re.search(r"Endpoint:\s+([^\n]+)", blk)
    if not arr or not req or not slk:
        return {}
    arrival = float(arr.group(1))
    required = float(req.group(1))
    slack = float(slk.group(1))
    eff_mult = 2 if (required > 1.5 * period) else 1
    min_period = (eff_mult * period - slack) / eff_mult
    fmax = (1000.0 / min_period) if min_period > 0.01 else 0.0
    return {
        "arrival_ns": round(arrival, 4),
        "required_ns": round(required, 4),
        "slack_ns": round(slack, 4),
        "mcp_mult": eff_mult,
        "min_period_ns": round(min_period, 4),
        "fmax_mhz": round(fmax, 2),
        "startpoint": sp.group(1).strip() if sp else "",
        "endpoint": ep.group(1).strip() if ep else "",
    }


def make_sta_body(d: dict) -> str:
    if d["sta"] == "o4_mcp2":
        return """
puts "CNT cold=[llength $cold_regs] iso=[llength $iso_regs] warm=[llength $warm_regs]"
puts "--- CHIP_R2R ---"
report_checks -path_delay max -from [all_registers] -to [all_registers] -digits 4
puts "--- WARM_1C ---"
report_checks -path_delay max -from $warm_regs -to $warm_regs -digits 4
puts "--- COLD_2C ---"
report_checks -path_delay max -from $cold_regs -to $all_cold -digits 4
"""
    return """
puts "--- CHIP_R2R ---"
report_checks -path_delay max -from [all_registers] -to [all_registers] -digits 4
puts "--- ALL_MAX ---"
report_checks -path_delay max -digits 4
"""


def run_all_sta(synth_res: dict, sta_designs: list[dict], lima_vm: str) -> dict:
    cmds, meta = [], []
    for d in sta_designs:
        if not d.get("clk") or d.get("sta") == "none":
            continue
        did = d["id"]
        part_tcl = TCL_PARTITION_O4 if d["sta"] == "o4_mcp2" else ""
        body_tcl = make_sta_body(d)
        for pdk_key, pdk in SYNTH_PDKS.items():
            sr = synth_res.get(did, {}).get(pdk_key, {})
            if sr.get("status") != "PASS":
                continue
            lef_cmds = "\n".join(f"read_lef {lef}" for lef in pdk["orfs_lefs"])
            if pdk_key == "nangate45":
                c = pdk["corners"]["n45_tt"]
                tag = f"{did}__n45_tt"
                tcl = f"""
{lef_cmds}
read_liberty {c['lib']}
read_verilog /work/{sr['netlist']}
link_design {d['top']}
create_clock -name core_clk -period {c['period_ns']} [get_ports {d['clk']}]
set_input_delay 0.0 -clock core_clk [all_inputs]
set_output_delay 0.0 -clock core_clk [all_outputs]
set_max_fanout 16 [current_design]
{part_tcl}
set_wire_rc -layer metal3
repair_design -max_wire_length 0
repair_timing -setup -skip_gate_cloning -max_buffer_percent 5 -setup_margin 0.0
puts "=== BEGIN {tag} ==="
{body_tcl}
puts "=== END {tag} ==="
exit
"""
                tf = OUT_DIR / f"{tag}.tcl"
                tf.write_text(tcl)
                cmds.append(f"openroad -exit /work/{tf.name}")
                meta.append((did, "n45_tt", c["period_ns"], tag, d["sta"]))
            else:
                ctt, css = pdk["corners"]["sg13g2_tt"], pdk["corners"]["sg13g2_ss"]
                tag_tt, tag_ss = f"{did}__sg13g2_tt", f"{did}__sg13g2_ss"
                tcl_tt = f"""
{lef_cmds}
read_liberty {ctt['lib']}
read_verilog /work/{sr['netlist']}
link_design {d['top']}
create_clock -name core_clk -period {ctt['period_ns']} [get_ports {d['clk']}]
set_input_delay 0.0 -clock core_clk [all_inputs]
set_output_delay 0.0 -clock core_clk [all_outputs]
set_max_fanout 16 [current_design]
{part_tcl}
set_wire_rc -layer Metal3
repair_design
repair_timing -setup -skip_gate_cloning -max_buffer_percent 5 -setup_margin 0.0
write_verilog /tmp/{did}_rep.v
puts "=== BEGIN {tag_tt} ==="
{body_tcl}
puts "=== END {tag_tt} ==="
exit
"""
                tcl_ss = f"""
{lef_cmds}
read_liberty {css['lib']}
read_verilog /tmp/{did}_rep.v
link_design {d['top']}
create_clock -name core_clk -period {css['period_ns']} [get_ports {d['clk']}]
set_input_delay 0.0 -clock core_clk [all_inputs]
set_output_delay 0.0 -clock core_clk [all_outputs]
{part_tcl}
puts "=== BEGIN {tag_ss} ==="
{body_tcl}
puts "=== END {tag_ss} ==="
exit
"""
                tf1, tf2 = OUT_DIR / f"{tag_tt}.tcl", OUT_DIR / f"{tag_ss}.tcl"
                tf1.write_text(tcl_tt)
                tf2.write_text(tcl_ss)
                cmds.append(f"openroad -exit /work/{tf1.name} && openroad -exit /work/{tf2.name}")
                meta.append((did, "sg13g2_tt", ctt["period_ns"], tag_tt, d["sta"]))
                meta.append((did, "sg13g2_ss", css["period_ns"], tag_ss, d["sta"]))

    if not cmds:
        return {"wall_s": 0.0, "corners": {}}

    sh = OUT_DIR / "run_sta_w19b.sh"
    sh.write_text(
        "#!/usr/bin/env bash\n"
        "export PATH=/OpenROAD-flow-scripts/tools/install/OpenROAD/bin:$PATH\n"
        + "\n".join(cmds)
        + "\n"
    )
    sh.chmod(0o755)
    t0 = time.monotonic()
    p = subprocess.run(
        [
            "limactl",
            "shell",
            lima_vm,
            "--",
            "bash",
            "-lc",
            f"docker run --rm -v {OUT_DIR}:/work:ro {ORFS_IMAGE} bash /work/run_sta_w19b.sh",
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    dt = round(time.monotonic() - t0, 1)
    (OUT_DIR / "w19b_sta.log").write_text(p.stdout)

    out = {"wall_s": dt, "corners": {}}
    for did, ck, per, tag, smode in meta:
        m = re.search(
            rf"=== BEGIN {re.escape(tag)} ===(.*?)=== END {re.escape(tag)} ===",
            p.stdout,
            re.S,
        )
        txt = m.group(1) if m else ""
        entry = {}
        secs = (
            [("CHIP_R2R", "chip_r2r"), ("WARM_1C", "warm_1c"), ("COLD_2C", "cold_2c")]
            if smode == "o4_mcp2"
            else [("CHIP_R2R", "chip_r2r"), ("ALL_MAX", "all_max")]
        )
        for sec, key in secs:
            sm = re.search(rf"--- {sec} ---(.*?)(?:--- [A-Z0-9_]+ ---|\Z)", txt, re.S)
            if sm:
                entry[key] = parse_sta_block(sm.group(1), per)
        out["corners"].setdefault(did, {})[ck] = entry
    return out


def compile_ledger(synth_res: dict, inline_diff: dict) -> dict:
    """Compile honest bottom-up W4_STD vs W4_130NM area/FF/SRAM ledger
    and Chimera frontend share percentage."""
    ledger = {}
    for pdk_key, pdk in SYNTH_PDKS.items():
        std_logic = 0.0
        std_ffs = 0
        std_sram_bits = 0
        c130_logic = 0.0
        c130_ffs = 0
        c130_sram_bits = 0
        unconv_sub_logic = 0.0
        unconv_sub_ffs = 0
        unconv_sub_sram_bits = 0
        chim_logic = 0.0
        chim_ffs = 0
        chim_sram_bits = 0

        for d in DESIGNS:
            r = synth_res.get(d["id"], {}).get(pdk_key, {})
            if r.get("status") != "PASS":
                continue
            sm, cm = d["std_mult"], d["c130_mult"]
            std_logic += sm * r["kge"]
            std_ffs += sm * r["ffs"]
            std_sram_bits += sm * r["sram_bits"]
            c130_logic += cm * r["kge"]
            c130_ffs += cm * r["ffs"]
            c130_sram_bits += cm * r["sram_bits"]
            if d["group"] == "unconv_pruned":
                unconv_sub_logic += sm * r["kge"]
                unconv_sub_ffs += sm * r["ffs"]
                unconv_sub_sram_bits += sm * r["sram_bits"]
            if d["group"] == "chimera_fe":
                chim_logic += cm * r["kge"]
                chim_ffs += cm * r["ffs"]
                chim_sram_bits += cm * r["sram_bits"]

        # Include exact inline mosaic_core pruned state bits (FF-only lower bound) in W4_STD
        inl_bits = inline_diff.get("delta", {}).get("pruned_inline_state_bits", 0)
        inl_kge = inline_diff.get("delta", {}).get(
            "n45_ff_only_lb_kge" if pdk_key == "nangate45" else "sg13g2_ff_only_lb_kge", 0.0
        )
        std_logic_with_inline = std_logic + inl_kge
        std_ffs_with_inline = std_ffs + inl_bits

        sram_ge_b = pdk["sram_ge_per_bit"]
        std_sram_kge = std_sram_bits * sram_ge_b / 1000.0
        c130_sram_kge = c130_sram_bits * sram_ge_b / 1000.0
        chim_sram_kge = chim_sram_bits * sram_ge_b / 1000.0

        std_total_kge = std_logic_with_inline + std_sram_kge
        c130_total_kge = c130_logic + c130_sram_kge
        chim_total_kge = chim_logic + chim_sram_kge

        ledger[pdk_key] = {
            "w4_std_logic_kge": round(std_logic_with_inline, 2),
            "w4_std_submod_logic_kge": round(std_logic, 2),
            "w4_std_inline_uc_ff_lb_kge": round(inl_kge, 2),
            "w4_std_ffs": std_ffs_with_inline,
            "w4_std_sram_kib": round(std_sram_bits / 8192.0, 2),
            "w4_std_sram_est_kge": round(std_sram_kge, 2),
            "w4_std_total_est_kge": round(std_total_kge, 2),
            "w4_130nm_logic_kge": round(c130_logic, 2),
            "w4_130nm_ffs": c130_ffs,
            "w4_130nm_sram_kib": round(c130_sram_bits / 8192.0, 2),
            "w4_130nm_sram_est_kge": round(c130_sram_kge, 2),
            "w4_130nm_total_est_kge": round(c130_total_kge, 2),
            "logic_reduction_kge": round(std_logic_with_inline - c130_logic, 2),
            "logic_reduction_pct": round(
                100.0 * (std_logic_with_inline - c130_logic) / std_logic_with_inline, 2
            )
            if std_logic_with_inline > 0
            else 0.0,
            "total_reduction_pct": round(
                100.0 * (std_total_kge - c130_total_kge) / std_total_kge, 2
            )
            if std_total_kge > 0
            else 0.0,
            "unconv_total_pruned_logic_kge": round(unconv_sub_logic + inl_kge, 2),
            "unconv_submod_logic_kge": round(unconv_sub_logic, 2),
            "unconv_total_pruned_ffs": unconv_sub_ffs + inl_bits,
            "unconv_pruned_sram_kib": round(unconv_sub_sram_bits / 8192.0, 2),
            "chimera_fe_logic_kge": round(chim_logic, 2),
            "chimera_fe_ffs": chim_ffs,
            "chimera_fe_sram_kib": round(chim_sram_bits / 8192.0, 2),
            "chimera_fe_logic_share_of_w4_130nm_pct": round(
                100.0 * chim_logic / c130_logic, 2
            )
            if c130_logic > 0
            else 0.0,
            "chimera_fe_total_share_of_w4_130nm_pct": round(
                100.0 * chim_total_kge / c130_total_kge, 2
            )
            if c130_total_kge > 0
            else 0.0,
            "chimera_fe_logic_share_of_w4_std_pct": round(
                100.0 * chim_logic / std_logic_with_inline, 2
            )
            if std_logic_with_inline > 0
            else 0.0,
        }
    return ledger


def write_markdown_report(summary: dict) -> str:
    synth_res = summary["synth"]
    sta_c = summary["sta"]["corners"]
    inline_diff = summary["inline_unconv_diff"]
    ledger = summary["ledger"]

    lines = [
        "# Wave 19B Honest Silicon Census: `W4_130NM` vs `W4_STD`",
        "",
        "Measured via Yosys (`read_slang` + honest FF `memory_map`, `sram_cut` ONLY on genuine compiled SRAM macros) + 3-corner OpenROAD STA (`n45_tt`, `sg13g2_tt`, `sg13g2_ss`, no fake SDC).",
        "",
        "## 1. Block-Level Synthesis & Multi-Corner STA Table",
        "",
        "| Block ID | Group | Mode | Mult (STD/130) | N45 kGE | SG13G2 kGE | FFs | SRAM KiB | R2R Fmax N45/TT/SS (MHz) |",
        "| :--- | :--- | :--- | :---: | ---: | ---: | ---: | ---: | :---: |",
    ]
    for d in DESIGNS:
        did = d["id"]
        n = synth_res.get(did, {}).get("nangate45", {})
        s = synth_res.get(did, {}).get("ihp_sg13g2", {})
        if n.get("status") != "PASS" or s.get("status") != "PASS":
            lines.append(
                f"| `{did}` | {d['group']} | {d['mode']} | {d['std_mult']}/{d['c130_mult']} | FAIL | FAIL | - | - | - |"
            )
            continue
        sc = sta_c.get(did, {})
        if sc:
            f_n45 = sc.get("n45_tt", {}).get("chip_r2r", {}).get("fmax_mhz", 0.0)
            f_tt = sc.get("sg13g2_tt", {}).get("chip_r2r", {}).get("fmax_mhz", 0.0)
            f_ss = sc.get("sg13g2_ss", {}).get("chip_r2r", {}).get("fmax_mhz", 0.0)
            fstr = f"{f_n45:.1f} / {f_tt:.1f} / {f_ss:.1f}"
        else:
            fstr = "-"
        lines.append(
            f"| `{did}` | {d['group']} | {d['mode']} | {d['std_mult']}/{d['c130_mult']} "
            f"| {n['kge']:.2f} | {s['kge']:.2f} | {s['ffs']:,} | {s['sram_kib']:.2f} | {fstr} |"
        )

    inl = inline_diff.get("delta", {})
    lines += [
        "",
        "## 2. Inline `mosaic_core` `GENERATE_UNCONV=1 -> 0` State Pruning (Non-Submodule)",
        "",
        f"- Eliminated inline register/memory state bits (`uc_vrf_mirror_q`, `uc_arch_regs_q`, `uc_rob_*_mem`, etc.): **{inl.get('pruned_inline_state_bits', 0):,} FFs**",
        f"- Eliminated inline `$mul` operators in `mosaic_core`: **{inl.get('pruned_inline_mul_cells', 0)}**",
        f"- FF-only area lower bound (excluding combinational muxes): **{inl.get('n45_ff_only_lb_kge', 0.0):.2f} kGE** (N45) / **{inl.get('sg13g2_ff_only_lb_kge', 0.0):.2f} kGE** (SG13G2)",
        "",
        "## 3. Bottom-Up `W4_130NM` vs `W4_STD` Area & Chimera Frontend Share Ledger",
        "",
        "| Metric | Nangate45 (45nm TT) | IHP SG13G2 (130nm TT) |",
        "| :--- | ---: | ---: |",
    ]
    ln, ls = ledger["nangate45"], ledger["ihp_sg13g2"]
    rows = [
        ("`W4_STD` Core+FE Logic (incl. inline UC FF LB)", f"{ln['w4_std_logic_kge']:.2f} kGE", f"{ls['w4_std_logic_kge']:.2f} kGE"),
        ("`W4_STD` Total FFs (submodules + inline UC)", f"{ln['w4_std_ffs']:,}", f"{ls['w4_std_ffs']:,}"),
        ("`W4_STD` Compiled SRAM Macros", f"{ln['w4_std_sram_kib']:.2f} KiB (~{ln['w4_std_sram_est_kge']:.1f} kGE)", f"{ls['w4_std_sram_kib']:.2f} KiB (~{ls['w4_std_sram_est_kge']:.1f} kGE)"),
        ("`W4_130NM` Core+FE Logic (honest FF)", f"{ln['w4_130nm_logic_kge']:.2f} kGE", f"{ls['w4_130nm_logic_kge']:.2f} kGE"),
        ("`W4_130NM` Total FFs", f"{ln['w4_130nm_ffs']:,}", f"{ls['w4_130nm_ffs']:,}"),
        ("`W4_130NM` Compiled SRAM Macros", f"{ln['w4_130nm_sram_kib']:.2f} KiB (~{ln['w4_130nm_sram_est_kge']:.1f} kGE)", f"{ls['w4_130nm_sram_kib']:.2f} KiB (~{ls['w4_130nm_sram_est_kge']:.1f} kGE)"),
        ("**Total Logic Reduction (`W4_STD -> W4_130NM`)**", f"**-{ln['logic_reduction_kge']:.2f} kGE (-{ln['logic_reduction_pct']:.1f}%)**", f"**-{ls['logic_reduction_kge']:.2f} kGE (-{ls['logic_reduction_pct']:.1f}%)**"),
        ("`GENERATE_UNCONV=0` Total Pruned (10 submods + inline FFs)", f"-{ln['unconv_total_pruned_logic_kge']:.2f} kGE ({ln['unconv_total_pruned_ffs']:,} FF, {ln['unconv_pruned_sram_kib']:.1f} KiB)", f"-{ls['unconv_total_pruned_logic_kge']:.2f} kGE ({ls['unconv_total_pruned_ffs']:,} FF, {ls['unconv_pruned_sram_kib']:.1f} KiB)"),
        ("Chimera `v25_seqcam32_1w_256` Frontend Logic", f"{ln['chimera_fe_logic_kge']:.2f} kGE ({ln['chimera_fe_ffs']:,} FF, {ln['chimera_fe_sram_kib']:.2f} KiB)", f"{ls['chimera_fe_logic_kge']:.2f} kGE ({ls['chimera_fe_ffs']:,} FF, {ls['chimera_fe_sram_kib']:.2f} KiB)"),
        ("**Chimera Frontend Share of `W4_130NM` Logic**", f"**{ln['chimera_fe_logic_share_of_w4_130nm_pct']:.2f}%**", f"**{ls['chimera_fe_logic_share_of_w4_130nm_pct']:.2f}%**"),
        ("**Chimera Frontend Share of `W4_130NM` Total (Logic+SRAM)**", f"**{ln['chimera_fe_total_share_of_w4_130nm_pct']:.2f}%**", f"**{ls['chimera_fe_total_share_of_w4_130nm_pct']:.2f}%**"),
    ]
    for label, vn, vs in rows:
        lines.append(f"| {label} | {vn} | {vs} |")
    lines.append("")
    md = "\n".join(lines)
    (OUT_DIR / "w19b_w4_130nm_census.md").write_text(md)
    return md


def main() -> int:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    ensure_manifests()

    sta_only = "--sta-only" in sys.argv
    no_resume = "--no-resume" in sys.argv
    workers = 1
    only_ids: set[str] | None = None
    for i, a in enumerate(sys.argv):
        if a == "--only" and i + 1 < len(sys.argv):
            only_ids = {s.strip() for s in sys.argv[i + 1].split(",") if s.strip()}
        elif a == "--workers" and i + 1 < len(sys.argv):
            workers = max(1, int(sys.argv[i + 1]))

    active = [d for d in DESIGNS if (only_ids is None or d["id"] in only_ids)]
    prev_path = OUT_DIR / "w19b_w4_130nm_census.json"
    prev = json.loads(prev_path.read_text()) if (not no_resume and prev_path.exists()) else {}

    synth_res: dict[str, dict] = dict(prev.get("synth", {}))
    synth_wall = prev.get("synth_wall_s", 0.0)

    if not sta_only:
        design_jobs: list[tuple[dict, list[str]]] = []
        for d in active:
            did = d["id"]
            synth_res.setdefault(did, {})
            pdks_needed = []
            for pk in ("nangate45", "ihp_sg13g2"):
                prev_r = synth_res[did].get(pk, {})
                net_f = OUT_DIR / f"{did}__{pk}.v"
                log_f = OUT_DIR / f"{did}__{pk}.yosys.log"
                if (not no_resume) and prev_r.get("status") == "PASS" and net_f.exists():
                    continue
                if (not no_resume) and net_f.exists() and log_f.exists():
                    txt = log_f.read_text(errors="ignore")
                    if "End of script." in txt and "Chip area for" in txt:
                        st = parse_stat(txt, SYNTH_PDKS[pk]["nand2_um2"])
                        if st["area_um2"] > 0:
                            st["status"] = "PASS"
                            st["dt"] = 0.0
                            st["netlist"] = net_f.name
                            synth_res[did][pk] = st
                            print(
                                f"[REUSE] {did:<22} {pk:<10} PASS "
                                f"{st['kge']:7.2f} kGE  {st['ffs']:6d} FF  "
                                f"{st['sram_kib']:5.2f} KiB",
                                flush=True,
                            )
                            continue
                pdks_needed.append(pk)
            if pdks_needed:
                design_jobs.append((d, pdks_needed))
        total_targets = sum(len(pks) for _, pks in design_jobs)
        print(
            f"Synthesizing {total_targets} targets across {len(design_jobs)} designs sequentially (workers={workers})...",
            flush=True,
        )
        t0 = time.monotonic()
        if workers == 1:
            for d, pdks_needed in design_jobs:
                did = d["id"]
                res_map = synth_design_both_pdks(d, pdks_needed)
                for pk, r in res_map.items():
                    synth_res[did][pk] = r
                    print(
                        f"[SYNTH] {did:<22} {pk:<10} {r['status']} "
                        f"{r.get('kge', 0):7.2f} kGE  {r.get('ffs', 0):6d} FF  "
                        f"{r.get('sram_kib', 0):5.2f} KiB ({r['dt']}s)",
                        flush=True,
                    )
                prev_path.write_text(
                    json.dumps(
                        {
                            "synth_wall_s": round(time.monotonic() - t0, 1),
                            "synth": synth_res,
                            "inline_unconv_diff": prev.get("inline_unconv_diff", {}),
                            "sta": prev.get("sta", {"wall_s": 0.0, "corners": {}}),
                            "ledger": prev.get("ledger", {}),
                        },
                        indent=2,
                    )
                )
        else:
            jobs = [(d, pk) for d, pks in design_jobs for pk in pks]
            with ThreadPoolExecutor(max_workers=workers) as ex:
                futs = {ex.submit(synth_one, d, pk): (d["id"], pk) for d, pk in jobs}
                for fut in as_completed(futs):
                    did, pk = futs[fut]
                    r = fut.result()
                    synth_res[did][pk] = r
                    print(
                        f"[SYNTH] {did:<22} {pk:<10} {r['status']} "
                        f"{r.get('kge', 0):7.2f} kGE  {r.get('ffs', 0):6d} FF  "
                        f"{r.get('sram_kib', 0):5.2f} KiB ({r['dt']}s)",
                        flush=True,
                    )
        if design_jobs:
            synth_wall = round(time.monotonic() - t0, 1)

    inline_diff = prev.get("inline_unconv_diff")
    if no_resume or not inline_diff or "delta" not in inline_diff:
        print("\nMeasuring exact inline mosaic_core GENERATE_UNCONV=1 vs 0 state diff...", flush=True)
        inline_diff = measure_inline_unconv_diff()
        print(f"[INLINE_UC] {json.dumps(inline_diff.get('delta', {}))}", flush=True)

    sta_targets = [d for d in active if d.get("run_sta")]
    merged_corners = dict(prev.get("sta", {}).get("corners", {}))
    sta_wall = prev.get("sta", {}).get("wall_s", 0.0)
    if sta_targets:
        lima_vm = detect_lima_vm()
        print(f"\nRunning 3-corner OpenROAD STA on {len(sta_targets)} blocks (VM={lima_vm})...", flush=True)
        sta_new = run_all_sta(synth_res, sta_targets, lima_vm)
        merged_corners.update(sta_new["corners"])
        sta_wall = sta_new["wall_s"]

    ledger = compile_ledger(synth_res, inline_diff)
    summary = {
        "synth_wall_s": synth_wall,
        "synth": synth_res,
        "inline_unconv_diff": inline_diff,
        "sta": {"wall_s": sta_wall, "corners": merged_corners},
        "ledger": ledger,
    }
    prev_path.write_text(json.dumps(summary, indent=2))
    md = write_markdown_report(summary)
    print("\n" + md)
    return 0


if __name__ == "__main__":
    sys.exit(main())
