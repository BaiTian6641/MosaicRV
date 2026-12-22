#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 27 Phase 27.3 Track 27.3B reproducible orchestrator.

Runs the complete Chimera hot-path audit, UOC stride/ASLR/hotspot/SMC/ASID
stress matrix (comparing stock UOC_WAY4_HI_XOR_EN=0, 0-HW-cost software layout
stagger, and toggled hardware Way-4 PC[26:20] XOR UOC_WAY4_HI_XOR_EN=1),
SymbiYosys formal proofs, Verilator -Wall + Yosys read_slang synthesis gates,
and tool/fixture/R01/docs checks.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import shlex
import subprocess
import sys
from typing import Dict, List, Optional

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
PROD_DIR = REPO_ROOT / "products" / "w4_chimera_mpu"
BUILD_DIR = REPO_ROOT / "build" / "w27_273b"
YOSYS_BIN = os.environ.get("YOSYS_BIN", "/opt/homebrew/bin/yosys")
SLANG_SO = os.environ.get("YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")


def run_cmd(argv: List[str], *, cwd: pathlib.Path = REPO_ROOT, check: bool = True,
            env: Optional[Dict[str, str]] = None) -> subprocess.CompletedProcess:
    print(f"+ {shlex.join(argv)}", flush=True)
    proc = subprocess.run(argv, cwd=str(cwd), env=env)
    if check and proc.returncode != 0:
        raise SystemExit(f"Command failed (rc={proc.returncode}): {shlex.join(argv)}")
    return proc


def ensure_generated_inputs() -> None:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    sku_dir = BUILD_DIR / "sku"
    packs_dir = BUILD_DIR / "packs"
    wasm_hdr = REPO_ROOT / "build" / "wave16b_chimera" / "wasm_std_chimera_data.h"

    if not (sku_dir / "sim" / "w4_sku_expected.h").exists():
        run_cmd([
            sys.executable, "-B", "tools/gen_sku_manifest.py",
            "--sku", "W4_STD_PROD", "--out-dir", str(sku_dir),
        ])
    if not (packs_dir / "aarch64_v82a_v1_hw.h").exists() or not (packs_dir / "x86_64_modern_v1_hw.h").exists():
        packs_dir.mkdir(parents=True, exist_ok=True)
        run_cmd([
            sys.executable, "-B", "tools/chimera/multi_isa_packs.py",
            "--no-write-packs", "--emit-dir", str(packs_dir),
        ])
    if not wasm_hdr.exists():
        run_cmd([sys.executable, "-B", "tools/chimera/emit_wasm_std_chimera_header.py"])


def write_obs_vlt() -> tuple[pathlib.Path, pathlib.Path]:
    audit_vlt = BUILD_DIR / "audit_obs.vlt"
    audit_vlt.write_text(
        "`verilator_config\n"
        'public_flat_rd -module "mosaic_chimera_ctrl" -var "reject_ctr_q"\n'
        'public_flat_rd -module "mosaic_chimera_ctrl" -var "pack_state_q"\n'
        'public_flat_rd -module "mosaic_chimera_ctrl" -var "active_valid_q"\n'
        'public_flat_rd -module "mosaic_chimera_ctrl" -var "chimera_entered_q"\n'
        'public_flat_rd -module "mosaic_chimera_ctrl" -var "active_pack_hash_q"\n'
        'public_flat_rd -module "mosaic_chimera_uop_cache" -var "o_uc_hit_ctr_o"\n'
        'public_flat_rd -module "mosaic_chimera_uop_cache" -var "o_uc_miss_ctr_o"\n'
        'public_flat_rd -module "mosaic_chimera_uop_cache" -var "o_uc_fill_ctr_o"\n'
        'public_flat_rd -module "mosaic_chimera_uop_cache" -var "o_uc_inv_ctr_o"\n'
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "guest_uc_hit_fire_c"\n'
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "af_commit_q"\n'
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "uoc_hit_o"\n'
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "cold_tick_c"\n'
        'public_flat_rd -module "mosaic_chimera_parsevm" -var "state_q"\n'
        'public_flat_rd -module "mosaic_chimera_parsevm" -var "cam_hit_ctr_q"\n'
        'public_flat_rd -module "mosaic_chimera_parsevm" -var "vm_accept_ctr_q"\n'
        'public_flat_rd -module "mosaic_core" -var "dbuf_room"\n'
        'public_flat_rd -module "mosaic_core" -var "dbuf_occupancy"\n'
        'public_flat_rd -module "mosaic_core" -var "rob_occupied"\n'
        'public_flat_rd -module "mosaic_core" -var "fe_pf_cnt_q"\n'
        'public_flat_rd -module "mosaic_core" -var "iq_push_valid"\n'
        'public_flat_rd -module "mosaic_core" -var "iq_push_count"\n'
        'public_flat_rd -module "mosaic_core" -var "br_rec_fire_c"\n'
        'public_flat_rd -module "mosaic_core" -var "fetch_redir_valid"\n'
        'public_flat_rd -module "mosaic_core" -var "rob_flush_pulse"\n'
        'public_flat_rd -module "mosaic_core" -var "aux6_alloc_stall_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_free_cnt_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_alloc_wr_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_alloc_rd_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_ret_wr_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_rd0_used_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_rd1_used_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_exec_rd0_ready_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*aux6_exec_rd1_ready_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_st_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_redir_valid_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*uoc_stream_en_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*uoc_s2_valid_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*uoc_s2_squashed_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*uoc_s2_pc_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*uoc_s2_nbtb_hit_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_nbtb_exact_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_hit_good_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_hit_usable_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_anchor_short_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_trap_or_sys_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_xpage_16b_ok_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_has_br_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*s2_next_same_page_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_miss_v_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_probing_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_lk_hold_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_br_emit_ready_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_eff_emit_valid_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_guest_bytes_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_tail_kind_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_emit_wr_aux6_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_emit_rd_aux6_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_fault_sent_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_oob_sent_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_stream_exit_redir_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_cold_sync_pend_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_fe_need_more_w"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_need_more_c"\n',
        encoding="utf-8",
    )
    stress_vlt = BUILD_DIR / "stress_obs.vlt"
    stress_vlt.write_text(
        "`verilator_config\n"
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "guest_uc_hit_fire_c"\n'
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "af_commit_q"\n'
        'public_flat_rd -module "mosaic_chimera_v25_fe" -var "uoc_hit_o"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_probing_q"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_uoc_lk_hold_c"\n'
        'public_flat_rd -module "mosaic_core" -var "*cvm_redir_valid_c"\n',
        encoding="utf-8",
    )
    return audit_vlt, stress_vlt


def build_verilator_tb(mdir: pathlib.Path, tb_cpp: pathlib.Path, vlt: pathlib.Path,
                       extra_vflags: List[str], jobs: int) -> pathlib.Path:
    cflags = (
        f"-O1 -std=c++17 -I{BUILD_DIR / 'packs'} "
        f"-I{REPO_ROOT / 'build' / 'wave16b_chimera'} "
        f"-I{BUILD_DIR / 'sku' / 'sim'}"
    )
    cmd = [
        "verilator", "--cc", "--exe", "--build", "-j", str(jobs),
        "--output-split", "15000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
        "-Wno-fatal", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
        "-DW4_ENFORCE_SKU_GEOM", "-DW4_DEFAULT_SKU_STD_PROD",
        "-GENABLE_TILE_L0=1",
        *extra_vflags,
        f"-I{BUILD_DIR / 'sku' / 'rtl'}", "-Irtl/core", "-Irtl/common", f"-I{PROD_DIR / 'rtl'}",
        "-y", "rtl/core", "-y", "rtl/common",
        str(PROD_DIR / "verify" / "mosaic_core_lint.vlt"), str(vlt),
        "--top-module", "w4_chimera_mpu_top", "--Mdir", str(mdir),
        "-CFLAGS", cflags,
        "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
        str(PROD_DIR / "rtl" / "w4_chimera_mpu_pkg.sv"),
        "rtl/core/lsu_cache/mosaic_ztso_snoop.sv", "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
        "rtl/core/backend/mosaic_core.sv", str(PROD_DIR / "rtl" / "w4_chimera_mpu_top.sv"),
        str(tb_cpp),
    ]
    run_cmd(cmd)
    return mdir / "Vw4_chimera_mpu_top"


def run_audit(jobs: int) -> pathlib.Path:
    ensure_generated_inputs()
    audit_vlt, _ = write_obs_vlt()
    bin_path = build_verilator_tb(
        BUILD_DIR / "obj_audit",
        REPO_ROOT / "sim" / "tb" / "tb_w27_273b_hotpath_audit.cpp",
        audit_vlt,
        ["-GENABLE_TMA_PMU=1"],
        jobs,
    )
    out_json = BUILD_DIR / "hotpath_audit.json"
    run_cmd([str(bin_path), "--json-out", str(out_json)])
    return out_json


def run_stress(jobs: int) -> tuple[pathlib.Path, pathlib.Path]:
    ensure_generated_inputs()
    _, stress_vlt = write_obs_vlt()
    out0 = BUILD_DIR / "uoc_stress_xor0.json"
    out1 = BUILD_DIR / "uoc_stress_xor1.json"

    b0 = build_verilator_tb(
        BUILD_DIR / "obj_stress_xor0",
        REPO_ROOT / "sim" / "tb" / "tb_w27_273b_uoc_stress.cpp",
        stress_vlt,
        [],
        jobs,
    )
    run_cmd([str(b0), "--variant", "stock_xor0", "--json-out", str(out0)])

    b1 = build_verilator_tb(
        BUILD_DIR / "obj_stress_xor1",
        REPO_ROOT / "sim" / "tb" / "tb_w27_273b_uoc_stress.cpp",
        stress_vlt,
        ["-DMOSAIC_UOC_WAY4_HI_XOR_EN"],
        jobs,
    )
    run_cmd([str(b1), "--variant", "way4_xor1", "--json-out", str(out1)])

    d0 = json.loads(out0.read_text(encoding="utf-8"))
    d1 = json.loads(out1.read_text(encoding="utf-8"))
    m0 = {(r["group"], r["name"]): r for r in d0["records"]}
    m1 = {(r["group"], r["name"]): r for r in d1["records"]}
    print("\n=== UOC Stress A/B Summary (stock XOR=0 vs Way-4 XOR=1) ===")
    for k in [r for r in d0["records"] if r["group"] in ("S1_stride", "S3_hotspot")]:
        key = (k["group"], k["name"])
        r0, r1 = m0[key], m1[key]
        spd = r0["guest_cycles"] / max(1, r1["guest_cycles"])
        print(f"  {r0['name']:26s} | XOR=0: {r0['guest_cycles']:6d}c (fills={r0['uc_fills']:3d}) | "
              f"XOR=1: {r1['guest_cycles']:6d}c (fills={r1['uc_fills']:3d}) | ratio={spd:.2f}x")
    return out0, out1


def run_tools_tests() -> None:
    run_cmd([sys.executable, "-B", "tools/chimera/pack_compiler.py", "--self-test"])
    run_cmd([sys.executable, "-B", "tools/chimera/multi_isa_packs.py", "--self-test", "--no-write-packs"])
    run_cmd([sys.executable, "-B", "tools/chimera/uoc_layout_stagger.py", "--self-test"])
    run_cmd([sys.executable, "-B", "formal/chimera_frontend/check_pack_fixtures.py"])


def run_formal() -> None:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    run_cmd(["sby", "-f", "-d", str(BUILD_DIR / "sby_uoc_equiv"), "formal/w27_273b_uoc_equiv.sby"])
    run_cmd(["sby", "-f", "--prefix", str(BUILD_DIR / "sby_uoc_sec"),
             "formal/chimera_v25_uoc_security.sby", "bmc", "mutant_bounds", "mutant_mode_key"])
    run_cmd(["sby", "-f", "--prefix", str(BUILD_DIR / "sby_uoc_wl"),
             "formal/chimera_uoc_waylock.sby", "bmc", "mutant_skip_way_lock"])


def run_lint_and_synth() -> None:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    stub_y = BUILD_DIR / "ics55_stubs.sv"
    stub_y.write_text(
        "(* blackbox *) module ics55_ecos_sram_256x128_m4 (input logic CLK, CEB, GWEB, "
        "input logic [127:0] WEB, input logic [7:0] A, input logic [127:0] D, "
        "output logic [127:0] Q, input logic MARE, input logic [3:0] MAR); endmodule\n"
        "(* blackbox *) module ics55_ecos_sram_256x64_m4_ww (input logic CLK, CEB, GWEB, "
        "input logic [7:0] A, input logic [63:0] D, output logic [63:0] Q, "
        "input logic MARE, input logic [3:0] MAR); endmodule\n",
        encoding="utf-8",
    )
    stub_v = BUILD_DIR / "ics55_stubs_lint.sv"
    stub_v.write_text(
        "/* verilator lint_off DECLFILENAME */\n"
        "/* verilator lint_off UNUSEDSIGNAL */\n"
        "/* verilator lint_off UNDRIVEN */\n"
        "module ics55_ecos_sram_256x128_m4 (input logic CLK, CEB, GWEB, input logic [127:0] WEB, "
        "input logic [7:0] A, input logic [127:0] D, output logic [127:0] Q, "
        "input logic MARE, input logic [3:0] MAR); endmodule\n"
        "/* verilator lint_on UNDRIVEN */\n"
        "/* verilator lint_on UNUSEDSIGNAL */\n"
        "/* verilator lint_on DECLFILENAME */\n",
        encoding="utf-8",
    )

    for xor_en in (0, 1):
        for sync_rd in (0, 1):
            for ew in (4, 8):
                run_cmd([
                    "verilator", "--lint-only", "-Wall", "--sv",
                    "-GENTRIES=512", "-GWAYS=4", f"-GEMIT_W={ew}",
                    f"-GSYNC_UOC_RD={sync_rd}", "-GUSTATE_TAG_EN=1",
                    "-GUSE_ICS55_HARD_SRAM=0", f"-GUOC_WAY4_HI_XOR_EN={xor_en}",
                    "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
                ])
        run_cmd([
            "verilator", "--lint-only", "-Wall", "-Wno-DECLFILENAME", "--sv",
            "--top-module", "mosaic_chimera_uop_cache", "-DICS55_SRAM_STUB",
            "-GENTRIES=512", "-GWAYS=4", "-GEMIT_W=4", "-GSYNC_UOC_RD=1",
            "-GUSTATE_TAG_EN=1", "-GUSE_ICS55_HARD_SRAM=1", f"-GUOC_WAY4_HI_XOR_EN={xor_en}",
            str(stub_v), str(PROD_DIR / "nodes" / "icsprout55" / "w4_chimera_sram_ics55.sv"),
            "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
        ])

    for xor_en in (0, 1):
        for hs in (0, 1):
            extra = (
                f"{stub_y} {PROD_DIR / 'nodes' / 'icsprout55' / 'w4_chimera_sram_ics55.sv'}"
                if hs else ""
            )
            ys = (
                f"read_slang --std 1800-2017 --single-unit --libraries-inherit-macros "
                f"--unroll-limit=65536 -DSYNTHESIS -DICS55_SRAM_STUB "
                f"-GENTRIES=512 -GWAYS=4 -GEMIT_W=4 -GSYNC_UOC_RD=1 -GUSTATE_TAG_EN=1 "
                f"-GUSE_ICS55_HARD_SRAM={hs} -GCOLD_SHADOW_BANK_EN=1 -GUOC_WAY4_HI_XOR_EN={xor_en} "
                f"{extra} rtl/core/chimera/mosaic_chimera_uop_cache.sv; "
                f"hierarchy -check -top mosaic_chimera_uop_cache; proc; "
                f"select -assert-none t:\\$dlatch t:\\$adlatch t:\\$dlatchsr t:\\$div t:\\$mod t:\\$divfloor t:\\$modfloor;"
            )
            run_cmd([YOSYS_BIN, "-q", "-m", SLANG_SO, "-p", ys])

    # R01 + docs hygiene
    run_cmd([
        sys.executable, "-B", "-c",
        "import sys; sys.path.insert(0, 'tools/chimera'); import isa_oracles as io; "
        "checked = io.check_r01('.'); print(f'R01 PASS: 0 violations across {len(checked)} Chimera RTL files')",
    ])
    run_cmd([sys.executable, "-B", "tools/check_docs.py"])


def main() -> int:
    ap = argparse.ArgumentParser(description="Wave 27.3B Chimera Hot-Path & UOC Stagger/Way4-XOR Runner")
    ap.add_argument("--audit", action="store_true", help="Run hot-path lifecycle audit TB")
    ap.add_argument("--stress", action="store_true", help="Run UOC stress matrix for XOR=0 and XOR=1")
    ap.add_argument("--tools", action="store_true", help="Run chimera tool self-tests & pack fixture checks")
    ap.add_argument("--formal", action="store_true", help="Run SymbiYosys formal proofs")
    ap.add_argument("--lint", action="store_true", help="Run Verilator -Wall, Yosys read_slang, R01, docs")
    ap.add_argument("--all", action="store_true", help="Run everything")
    ap.add_argument("-j", "--jobs", type=int, default=4, help="Parallel compile jobs")
    args = ap.parse_args()

    if not any([args.audit, args.stress, args.tools, args.formal, args.lint, args.all]):
        args.all = True

    if args.all or args.tools:
        run_tools_tests()
    if args.all or args.formal:
        run_formal()
    if args.all or args.lint:
        run_lint_and_synth()
    if args.all or args.audit:
        run_audit(args.jobs)
    if args.all or args.stress:
        run_stress(args.jobs)
    print("\nALL REQUESTED W27.3B CHECKS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
