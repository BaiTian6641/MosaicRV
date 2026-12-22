#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 27 Phase 27.3 Track 27.3A Driver:
  1. Apples-to-Apples Shared-L2 Dual-Task Shootout (2x Standalone W4 vs W8 Pod SPLIT
     vs W8 Pod FUSED + W27_CORE_WCB_EN=1 sensitivity) behind real RTL 256 KiB 4-bank
     MoXOR-L2 (`mosaic_l2_coh_dir`) + single shared 64-bit outer AXI4 DRAM channel
     at dram_latency in {18, 40} cycles.
  2. Runtime Fusion Hysteresis Policy & Cooldown Anti-Thrashing Evaluation.
  3. Controlled Minimal Remote-ALU Steer A/B (`W27_POD_REMOTE_ALU_EN=0 vs 1`).
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys
import time
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
PROD = ROOT / "products/w4_chimera_mpu"
BUILD_DIR = ROOT / "build/w27_273a_shootout"
WORK_DIR = BUILD_DIR / "work"
RUNS_DIR = BUILD_DIR / "runs"
REPORT_DIR = ROOT / "results/reports/w27_closure"

CANONICAL_BENCHES = ("coremark", "dhrystone", "ilp4", "fp_vec", "general_stress")
DUAL_WORKLOADS = (
    ("2x_coremark", "coremark", "coremark", "homogeneous"),
    ("2x_dhrystone", "dhrystone", "dhrystone", "homogeneous"),
    ("2x_ilp4", "ilp4", "ilp4", "homogeneous"),
    ("2x_general_stress", "general_stress", "general_stress", "homogeneous"),
    ("mix_coremark_gstress", "coremark", "general_stress", "mixed"),
    ("mix_fpvec_dhrystone", "fp_vec", "dhrystone", "mixed"),
)
DRAM_LATENCIES = (18, 40)

# Astra w26_width_review.md frozen baselines (private RAM, lat=18)
ASTRA_PRIV_W4 = {
    "coremark": 132756,
    "dhrystone": 46411,
    "ilp4": 15068,
    "fp_vec": 23320,
    "general_stress": 268129,
}
ASTRA_PRIV_W8_SPLIT = {
    "coremark": 138867,
    "dhrystone": 49298,
    "ilp4": 16144,
    "fp_vec": 24689,
    "general_stress": 286507,
}
ASTRA_PRIV_W8_FUSED = {
    "coremark": 144337,
    "dhrystone": 49187,
    "ilp4": 15467,
    "fp_vec": 26301,
    "general_stress": 291949,
}

# Measured Wave 26/27 mode-switch overheads (run_w26_pod_dirty_origin.py / w26_width_review.md)
CLEAN_SWITCH_ENTER = 21
CLEAN_SWITCH_EXIT = 26
CLEAN_SWITCH_TOTAL = CLEAN_SWITCH_ENTER + CLEAN_SWITCH_EXIT  # 47c
DIRTY_SWITCH_ENTER = 952
DIRTY_SWITCH_EXIT = 2421
DIRTY_SWITCH_TOTAL = DIRTY_SWITCH_ENTER + DIRTY_SWITCH_EXIT  # 3,373c


def build_env() -> dict[str, str]:
    env = dict(os.environ)
    ccache_bin = "/opt/homebrew/opt/ccache/libexec"
    if Path(ccache_bin).is_dir() and ccache_bin not in env.get("PATH", ""):
        env["PATH"] = f"{ccache_bin}:{env.get('PATH', '')}"
    env.setdefault("CCACHE_DIR", "/Users/flare/MosaicRV/build/.ccache")
    return env


def run_cmd(cmd: list[str], log_path: Path | None = None, env: dict[str, str] | None = None) -> str:
    proc = subprocess.run(
        cmd,
        cwd=ROOT,
        env=env or build_env(),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    if log_path is not None:
        log_path.parent.mkdir(parents=True, exist_ok=True)
        log_path.write_text(proc.stdout)
    if proc.returncode != 0:
        tail = proc.stdout[-2000:] if len(proc.stdout) > 2000 else proc.stdout
        raise RuntimeError(f"Command failed (rc={proc.returncode}): {' '.join(cmd)}\n{tail}")
    return proc.stdout


def ensure_l2_lib(rebuild: bool = False) -> Path:
    obj_l2 = BUILD_DIR / "obj_l2"
    lib_a = obj_l2 / "Vmosaic_l2_coh_dir__ALL.a"
    if lib_a.exists() and not rebuild:
        return lib_a
    obj_l2.mkdir(parents=True, exist_ok=True)
    run_cmd([
        "verilator", "--cc", "--build", "-j", "12",
        "--output-split", "18000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
        "-Wno-fatal", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
        "-Irtl/core", "-Irtl/common",
        "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc",
        "--top-module", "mosaic_l2_coh_dir", "--Mdir", str(obj_l2),
        "-GNUM_MASTERS=2", "-GNUM_BANKS=4", "-GNUM_SETS=256",
        "-GTAG_WAYS=4", "-GDATA_WAYS=4", "-GPA_W=48",
        "-GAXI_DATA_W=64", "-GECC_EN=1",
        "rtl/common/mosaic_pkg.sv", "rtl/core/lsu_cache/mosaic_l2_coh_dir.sv",
    ], log_path=BUILD_DIR / "bld_l2.log")
    return lib_a


def ensure_skus(rebuild: bool = False) -> tuple[Path, Path]:
    sku_w8 = BUILD_DIR / "sku_w8"
    sku_w4 = BUILD_DIR / "sku_w4"
    if rebuild or not (sku_w8 / "rtl/mosaic_cfg_pkg.sv").exists():
        run_cmd([
            "python3", "-B", str(PROD / "fpga/aws_f2/scripts/gen_f2_pod_manifest.py"),
            "--profile", "W8_POD_F2", "--rob", "128", "--prf", "192", "--iq", "16",
            "--lq", "32", "--sq", "24", "--l1-sets", "128", "--mshrs", "8",
            "--vec-enable", "1", "--br-ckpts", "8", "--tlb-sets", "16",
            "--tlb-ways", "4", "--enable-pg16k", "1", "--out", str(sku_w8),
        ], log_path=BUILD_DIR / "gen_w8.log")
    if rebuild or not (sku_w4 / "rtl/mosaic_cfg_pkg.sv").exists():
        run_cmd([
            "python3", "-B", str(PROD / "scripts/gen_product_manifest.py"),
            "--sku", "W4_STD_PROD", "--out", str(sku_w4),
        ], log_path=BUILD_DIR / "gen_w4.log")
    return sku_w4, sku_w8


def binary_spec() -> dict[str, dict[str, Any]]:
    return {
        "w4_wcb0": {
            "top": "w4_pod_top", "sku": "w4", "target_macro": "SHOOT_TARGET_W4_DUAL",
            "defs": [],
            "generics": dict(
                ENABLE_TMA_PMU=1, VEC_ENABLE=1, ENABLE_CHIMERA_VM_FETCH=1,
                BASE_WIDTH=4, TRUE_DONOR_POD_EN=0, BR_CKPTS=8, PMM_PMLEN16_EN=1,
                ENABLE_PG16K=1, ENABLE_W22_CSRS=1, ENABLE_AUX6_RENAME=1, SYNC_PRED_SRAM=1,
            ),
        },
        "w4_wcb1": {
            "top": "w4_pod_top", "sku": "w4", "target_macro": "SHOOT_TARGET_W4_DUAL",
            "defs": ["-DW27_CORE_WCB_EN_OVERRIDE=1"],
            "generics": dict(
                ENABLE_TMA_PMU=1, VEC_ENABLE=1, ENABLE_CHIMERA_VM_FETCH=1,
                BASE_WIDTH=4, TRUE_DONOR_POD_EN=0, BR_CKPTS=8, PMM_PMLEN16_EN=1,
                ENABLE_PG16K=1, ENABLE_W22_CSRS=1, ENABLE_AUX6_RENAME=1, SYNC_PRED_SRAM=1,
            ),
        },
        "w8_rem0_wcb0": {
            "top": "w8_pod_top", "sku": "w8", "target_macro": "SHOOT_TARGET_W8_POD",
            "defs": [],
            "generics": dict(ENABLE_TMA_PMU=1, VEC_ENABLE=1, ENABLE_CHIMERA_VM_FETCH=0),
        },
        "w8_rem1_wcb0": {
            "top": "w8_pod_top", "sku": "w8", "target_macro": "SHOOT_TARGET_W8_POD",
            "defs": ["-DW27_POD_REMOTE_ALU_EN_OVERRIDE=1"],
            "generics": dict(ENABLE_TMA_PMU=1, VEC_ENABLE=1, ENABLE_CHIMERA_VM_FETCH=0),
        },
        "w8_rem0_wcb1": {
            "top": "w8_pod_top", "sku": "w8", "target_macro": "SHOOT_TARGET_W8_POD",
            "defs": ["-DW27_CORE_WCB_EN_OVERRIDE=1"],
            "generics": dict(ENABLE_TMA_PMU=1, VEC_ENABLE=1, ENABLE_CHIMERA_VM_FETCH=0),
        },
    }


def ensure_binaries(rebuild: bool = False, jobs: int = 8) -> dict[str, Path]:
    lib_a = ensure_l2_lib(rebuild=rebuild)
    sku_w4, sku_w8 = ensure_skus(rebuild=rebuild)
    abs_l2 = lib_a.parent.resolve()
    specs = binary_spec()
    bins: dict[str, Path] = {}
    to_build: list[tuple[str, dict[str, Any]]] = []
    for name, sp in specs.items():
        obj = BUILD_DIR / f"obj_{name}"
        exe = obj / f"V{sp['top']}"
        bins[name] = exe
        if rebuild or not exe.exists():
            to_build.append((name, sp))

    def _build_one(item: tuple[str, dict[str, Any]]) -> None:
        name, sp = item
        obj = BUILD_DIR / f"obj_{name}"
        sku = sku_w4 if sp["sku"] == "w4" else sku_w8
        cmd = [
            "verilator", "--cc", "--exe", "--build", "-j", str(max(2, jobs // max(1, len(to_build)))),
            "--output-split", "18000", "--output-split-cfuncs", "500",
            "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
            "-Wno-fatal", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
            *sp["defs"],
            f"-I{sku}/rtl", "-Irtl/core", "-Irtl/common", f"-I{PROD}/rtl",
            "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc",
            "-y", str(PROD / "rtl"), "-y", str(PROD / "cluster"),
            str(PROD / "verify/mosaic_core_lint.vlt"),
            "--top-module", sp["top"], "--Mdir", str(obj),
            *(f"-G{k}={v}" for k, v in sp["generics"].items()),
            "-CFLAGS", f"-O1 -std=c++17 -D{sp['target_macro']} -I{ROOT}/sim/tb -I{abs_l2}",
            "-LDFLAGS", str(lib_a.resolve()),
            "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
            str(PROD / "rtl/w4_chimera_mpu_pkg.sv"),
            "rtl/core/backend/mosaic_core.sv", str(PROD / f"rtl/{sp['top']}.sv"),
            "archive/sim_prototypes/tb_w27_273a_w8pod_l2_shootout.cpp",
        ]
        run_cmd(cmd, log_path=BUILD_DIR / f"bld_{name}.log")

    if to_build:
        with ThreadPoolExecutor(max_workers=min(3, len(to_build))) as ex:
            futs = [ex.submit(_build_one, it) for it in to_build]
            for f in as_completed(futs):
                f.result()
    return bins


def ensure_ilp4_elf(bins: dict[str, Path]) -> None:
    WORK_DIR.mkdir(parents=True, exist_ok=True)
    elf = WORK_DIR / "ilp4_matvec_rva23.elf"
    sig = WORK_DIR / "ilp4_matvec_rva23.spike.sig"
    if elf.exists() and sig.exists():
        return
    # Single quick private split1 run builds ilp4 ELF + Spike signature cleanly
    run_cmd([
        str(bins["w4_wcb0"]),
        "--label", "prep_ilp4", "--mode", "split1", "--mem", "private",
        "--dram-latency", "18", "--bench0", "ilp4", "--work-dir", str(WORK_DIR),
    ])


def exec_case(
    exe: Path,
    run_id: str,
    mode: str,
    mem: str,
    dram_lat: int,
    bench0: str,
    bench1: str | None = None,
    force: bool = False,
) -> dict[str, Any]:
    RUNS_DIR.mkdir(parents=True, exist_ok=True)
    out_json = RUNS_DIR / f"{run_id}.json"
    if out_json.exists() and not force:
        return json.loads(out_json.read_text())
    cmd = [
        str(exe),
        "--label", run_id,
        "--mode", mode,
        "--mem", mem,
        "--dram-latency", str(dram_lat),
        "--bench0", bench0,
        "--work-dir", str(WORK_DIR),
        "--json-out", str(out_json),
    ]
    if bench1 is not None:
        cmd.extend(["--bench1", bench1])
    t0 = time.monotonic()
    stdout = run_cmd(cmd, log_path=RUNS_DIR / f"{run_id}.log")
    dt = time.monotonic() - t0
    data = json.loads(out_json.read_text())
    data["wall_sec"] = round(dt, 2)
    out_json.write_text(json.dumps(data, indent=2) + "\n")
    print(f"[{dt:5.1f}s] {stdout.strip()}", flush=True)
    return data


def geomean(vals: list[float]) -> float:
    return math.exp(sum(math.log(v) for v in vals) / len(vals))


def pct_sorted(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = p * (len(s) - 1)
    lo = int(math.floor(idx))
    hi = min(len(s) - 1, lo + 1)
    frac = idx - lo
    return s[lo] * (1.0 - frac) + s[hi] * frac


def evaluate_fusion_hysteresis(single_l2: dict[str, Any]) -> dict[str, Any]:
    """Validate runtime fusion hysteresis policy:
        N * (C_split/f_split - C_fused/f_fused) > T_enter + T_exit + T_drain + T_opp
    across clean (47c) vs dirty (3,373c) transitions, iso-freq vs 5% fused freq derate,
    idle-H1 (T_opp=0) vs contending-H1 (T_opp=C_fused), plus discrete cooldown simulation.
    """
    per_bench: dict[str, Any] = {}
    for mem_key, lat_label, split_map, fused_map in (
        ("private_18c", 18, ASTRA_PRIV_W8_SPLIT, ASTRA_PRIV_W8_FUSED),
        (
            "shared_l2_18c",
            18,
            {b: single_l2[f"w8_split1_wcb0_l2_18_{b}"]["h0"]["timed_cycles"] for b in CANONICAL_BENCHES},
            {b: single_l2[f"w8_fused_wcb0_l2_18_{b}"]["h0"]["timed_cycles"] for b in CANONICAL_BENCHES},
        ),
        (
            "shared_l2_40c",
            40,
            {b: single_l2[f"w8_split1_wcb0_l2_40_{b}"]["h0"]["timed_cycles"] for b in CANONICAL_BENCHES},
            {b: single_l2[f"w8_fused_wcb0_l2_40_{b}"]["h0"]["timed_cycles"] for b in CANONICAL_BENCHES},
        ),
    ):
        rows = {}
        for b in CANONICAL_BENCHES:
            cs = split_map[b]
            cf = fused_map[b]
            save_iso = cs - cf  # >0 iff fused is faster at iso-freq
            # 5% fused frequency derate (f_fused = 0.95 * f_split -> effective C_fused / 0.95)
            save_f95 = cs - (cf / 0.95)
            n_clean_iso = math.ceil(CLEAN_SWITCH_TOTAL / save_iso) if save_iso > 0 else None
            n_dirty_iso = math.ceil(DIRTY_SWITCH_TOTAL / save_iso) if save_iso > 0 else None
            n_dirty_f95 = math.ceil(DIRTY_SWITCH_TOTAL / save_f95) if save_f95 > 0 else None
            # With a ready second task on H1, T_opp >= C_fused (or min(C_split, C_fused)) per segment
            # Even 1 segment loses full H1 work: net = N*(C_split - C_fused) - T_sw - N*C_fused = N*(C_split - 2*C_fused) - T_sw
            # Since C_split < 2*C_fused always, contending-H1 NEVER breaks even on throughput!
            contend_net_per_seg = cs - 2 * cf
            rows[b] = {
                "c_split": cs,
                "c_fused": cf,
                "fused_speedup_iso": round(cs / cf, 5),
                "save_cyc_per_seg_iso": save_iso,
                "save_cyc_per_seg_f95": round(save_f95, 1),
                "min_segments_clean_47c_iso": n_clean_iso,
                "min_segments_dirty_3373c_iso": n_dirty_iso,
                "min_segments_dirty_3373c_f95": n_dirty_f95,
                "contending_h1_net_per_seg_cyc": contend_net_per_seg,
                "fuse_when_h1_ready": False,
            }
        per_bench[mem_key] = rows

    # Discrete-event hysteresis + cooldown controller simulation on shared_l2_18c
    # Policies compared:
    #   - always_split: stay SPLIT
    #   - naive_oracle_0cool: switch immediately whenever bench has save>0 (no hysteresis/cooldown)
    #   - hyst_dirty_cool: enter FUSED only after K_enter=2 consecutive eligible segments
    #     when H1 is idle AND predicted remaining gain > DIRTY_SWITCH_TOTAL, with cooldown=4 segments
    #     after any exit to prevent boundary thrashing.
    s18 = per_bench["shared_l2_18c"]
    sequences = {
        "short_bursts_ilp4_2x": [("ilp4", 2, False), ("coremark", 2, False)] * 10,
        "boundary_thrash_1x": [("ilp4", 1, False), ("coremark", 1, False)] * 20,
        "medium_phase_ilp4_10x": [("ilp4", 10, False), ("coremark", 4, False)] * 4,
        "long_phase_ilp4_50x": [("ilp4", 50, False), ("coremark", 10, False)] * 2,
        "long_phase_dhry_60x": [("dhrystone", 60, False), ("coremark", 10, False)] * 2,
        "mixed_h1_ready_bursts": [("ilp4", 12, True), ("ilp4", 12, False), ("coremark", 6, True)] * 3,
    }

    def sim_policy(seq: list[tuple[str, int, bool]], policy: str, sw_cost: int) -> dict[str, Any]:
        # Expand segments: list of (bench, h1_ready)
        segs: list[tuple[str, bool]] = []
        for b, cnt, h1r in seq:
            segs.extend([(b, h1r)] * cnt)
        mode = "SPLIT"
        total_cyc = 0
        switches = 0
        fused_segs = 0
        consec_elig = 0
        cooldown = 0
        # Lookahead window estimate (bounded history/phase-predictor: uses current run length if known or hysteresis)
        # To avoid unrealistic oracle lookahead, hyst_dirty_cool uses ONLY past observations:
        #   - enter FUSED after consec_elig >= k_enter (2 for ILP4-class >=400c/seg, 8 for small-gain >=50c/seg)
        #   - immediately exit FUSED if h1_ready becomes True or bench is negative-gain
        #   - enforce cooldown=4 segments after exit before re-entering
        for b, h1r in segs:
            save = s18[b]["save_cyc_per_seg_iso"]
            cs = s18[b]["c_split"]
            cf = s18[b]["c_fused"]
            if policy == "always_split":
                total_cyc += cs
                continue
            if policy == "naive_no_hyst":
                want_fused = (not h1r) and (save > 0)
                if want_fused and mode == "SPLIT":
                    total_cyc += DIRTY_SWITCH_ENTER if sw_cost == DIRTY_SWITCH_TOTAL else CLEAN_SWITCH_ENTER
                    mode = "FUSED"
                    switches += 1
                elif (not want_fused) and mode == "FUSED":
                    total_cyc += DIRTY_SWITCH_EXIT if sw_cost == DIRTY_SWITCH_TOTAL else CLEAN_SWITCH_EXIT
                    mode = "SPLIT"
                    switches += 1
                if mode == "FUSED":
                    total_cyc += cf
                    fused_segs += 1
                else:
                    total_cyc += cs
                continue
            # policy == "hyst_cooldown"
            if h1r or save <= 0:
                consec_elig = 0
                if mode == "FUSED":
                    total_cyc += DIRTY_SWITCH_EXIT if sw_cost == DIRTY_SWITCH_TOTAL else CLEAN_SWITCH_EXIT
                    mode = "SPLIT"
                    switches += 1
                    cooldown = 4
                elif cooldown > 0:
                    cooldown -= 1
                total_cyc += cs
            else:
                consec_elig += 1
                # Required confirmation segments before fusing scales with sw_cost / save
                min_n = math.ceil(sw_cost / save)
                k_enter = min(8, max(3, min_n))
                if mode == "SPLIT":
                    if cooldown > 0:
                        cooldown -= 1
                        total_cyc += cs
                    elif consec_elig >= k_enter:
                        total_cyc += DIRTY_SWITCH_ENTER if sw_cost == DIRTY_SWITCH_TOTAL else CLEAN_SWITCH_ENTER
                        mode = "FUSED"
                        switches += 1
                        total_cyc += cf
                        fused_segs += 1
                    else:
                        total_cyc += cs
                else:
                    total_cyc += cf
                    fused_segs += 1
        # Close out any active fused session at end of sequence
        if mode == "FUSED":
            total_cyc += DIRTY_SWITCH_EXIT if sw_cost == DIRTY_SWITCH_TOTAL else CLEAN_SWITCH_EXIT
            switches += 1
        return {
            "total_cycles": total_cyc,
            "switches": switches,
            "fused_segments": fused_segs,
            "total_segments": len(segs),
        }

    seq_results: dict[str, Any] = {}
    for sname, seq in sequences.items():
        base = sim_policy(seq, "always_split", DIRTY_SWITCH_TOTAL)
        naive_dirty = sim_policy(seq, "naive_no_hyst", DIRTY_SWITCH_TOTAL)
        hyst_dirty = sim_policy(seq, "hyst_cooldown", DIRTY_SWITCH_TOTAL)
        hyst_clean = sim_policy(seq, "hyst_cooldown", CLEAN_SWITCH_TOTAL)
        seq_results[sname] = {
            "always_split": base,
            "naive_dirty_3373c": {
                **naive_dirty,
                "delta_vs_split_cyc": naive_dirty["total_cycles"] - base["total_cycles"],
                "pct_vs_split": round(100.0 * (base["total_cycles"] - naive_dirty["total_cycles"]) / base["total_cycles"], 3),
            },
            "hyst_cooldown_dirty_3373c": {
                **hyst_dirty,
                "delta_vs_split_cyc": hyst_dirty["total_cycles"] - base["total_cycles"],
                "pct_vs_split": round(100.0 * (base["total_cycles"] - hyst_dirty["total_cycles"]) / base["total_cycles"], 3),
            },
            "hyst_cooldown_clean_47c": {
                **hyst_clean,
                "delta_vs_split_cyc": hyst_clean["total_cycles"] - base["total_cycles"],
                "pct_vs_split": round(100.0 * (base["total_cycles"] - hyst_clean["total_cycles"]) / base["total_cycles"], 3),
            },
        }

    return {
        "switch_costs_cycles": {
            "clean_enter": CLEAN_SWITCH_ENTER,
            "clean_exit": CLEAN_SWITCH_EXIT,
            "clean_total": CLEAN_SWITCH_TOTAL,
            "dirty_enter": DIRTY_SWITCH_ENTER,
            "dirty_exit": DIRTY_SWITCH_EXIT,
            "dirty_total": DIRTY_SWITCH_TOTAL,
        },
        "policy_inequality": "N * (C_split/f_split - C_fused/f_fused) > T_enter + T_exit + T_drain + T_opp",
        "per_workload_breakeven": per_bench,
        "phase_sequence_simulation_shared_l2_18c": seq_results,
    }


def analyze_all(
    rem_ab_priv: dict[str, Any],
    rem_ab_l2: dict[str, Any],
    single_l2: dict[str, Any],
    dual_l2: dict[str, Any],
    priv_parity: dict[str, Any],
) -> dict[str, Any]:
    # 1. Verify bit-exact private parity against Astra
    parity_checks = {}
    for b in CANONICAL_BENCHES:
        w4_got = priv_parity[f"w4_split1_priv_18_{b}"]["h0"]["timed_cycles"]
        w8sp_got = priv_parity[f"w8_split1_priv_18_{b}"]["h0"]["timed_cycles"]
        w8fu_got = rem_ab_priv[f"rem0_{b}"]["h0"]["timed_cycles"]
        parity_checks[b] = {
            "w4_astra": ASTRA_PRIV_W4[b],
            "w4_got": w4_got,
            "w4_exact": (w4_got == ASTRA_PRIV_W4[b]),
            "w8_split_astra": ASTRA_PRIV_W8_SPLIT[b],
            "w8_split_got": w8sp_got,
            "w8_split_exact": (w8sp_got == ASTRA_PRIV_W8_SPLIT[b]),
            "w8_fused_astra": ASTRA_PRIV_W8_FUSED[b],
            "w8_fused_got": w8fu_got,
            "w8_fused_exact": (w8fu_got == ASTRA_PRIV_W8_FUSED[b]),
        }

    # 2. Remote-ALU Steer A/B summary (private 18c & shared L2 18c)
    def summarize_rem_ab(bag: dict[str, Any], prefix: str) -> dict[str, Any]:
        rows = {}
        ratios = []
        regressions = 0
        improvements = 0
        for b in CANONICAL_BENCHES:
            d0 = bag[f"{prefix}0_{b}"]
            d1 = bag[f"{prefix}1_{b}"]
            c0 = d0["h0"]["timed_cycles"]
            c1 = d1["h0"]["timed_cycles"]
            r0 = d0["remote_alu_telemetry"]
            r1 = d1["remote_alu_telemetry"]
            ratio = c0 / c1
            ratios.append(ratio)
            if c1 > c0:
                regressions += 1
            elif c1 < c0:
                improvements += 1
            rows[b] = {
                "rem0_cycles": c0,
                "rem1_cycles": c1,
                "delta_cycles": c1 - c0,
                "speedup_pct": round(100.0 * (c0 - c1) / c0, 3),
                "rem0_ipc": round(d0["h0"]["ipc"], 4),
                "rem1_ipc": round(d1["h0"]["ipc"], 4),
                "rem0_sig_ok": d0["h0"]["sig_ok"],
                "rem1_sig_ok": d1["h0"]["sig_ok"],
                "rem0_telem": r0,
                "rem1_telem": r1,
            }
        gm = geomean(ratios)
        promote = (gm > 1.0005) and (regressions < 3)
        return {
            "per_bench": rows,
            "geomean_ratio": round(gm, 5),
            "geomean_speedup_pct": round((gm - 1.0) * 100.0, 3),
            "improvements": improvements,
            "regressions": regressions,
            "promotion_gate_pass": promote,
        }

    rem_priv_sum = summarize_rem_ab(rem_ab_priv, "rem")
    rem_l2_sum = summarize_rem_ab(rem_ab_l2, "l2rem")

    # 3. Shared-L2 Dual-Task Shootout Analysis across {18, 40} x {WCB=0, WCB=1}
    shootout_summary: dict[str, Any] = {}
    for lat in DRAM_LATENCIES:
        lat_entry: dict[str, Any] = {}
        # Single-hart Shared-L2 baselines
        sh_rows = {}
        for b in CANONICAL_BENCHES:
            w4_0 = single_l2[f"w4_split1_wcb0_l2_{lat}_{b}"]
            w4_1 = single_l2[f"w4_split1_wcb1_l2_{lat}_{b}"]
            w8s_0 = single_l2[f"w8_split1_wcb0_l2_{lat}_{b}"]
            w8s_1 = single_l2[f"w8_split1_wcb1_l2_{lat}_{b}"]
            w8f_0 = single_l2[f"w8_fused_wcb0_l2_{lat}_{b}"]
            w8f_1 = single_l2[f"w8_fused_wcb1_l2_{lat}_{b}"]
            sh_rows[b] = {
                "w4_wcb0_tc": w4_0["h0"]["timed_cycles"],
                "w4_wcb1_tc": w4_1["h0"]["timed_cycles"],
                "w8_split1_wcb0_tc": w8s_0["h0"]["timed_cycles"],
                "w8_split1_wcb1_tc": w8s_1["h0"]["timed_cycles"],
                "w8_fused_wcb0_tc": w8f_0["h0"]["timed_cycles"],
                "w8_fused_wcb1_tc": w8f_1["h0"]["timed_cycles"],
                "w8_split1_vs_w4_wcb0": round(w4_0["h0"]["timed_cycles"] / w8s_0["h0"]["timed_cycles"], 5),
                "w8_fused_vs_w8_split1_wcb0": round(w8s_0["h0"]["timed_cycles"] / w8f_0["h0"]["timed_cycles"], 5),
                "w8_fused_vs_w4_wcb0": round(w4_0["h0"]["timed_cycles"] / w8f_0["h0"]["timed_cycles"], 5),
                "w4_wcb1_gain_pct": round(100.0 * (w4_0["h0"]["timed_cycles"] - w4_1["h0"]["timed_cycles"]) / w4_0["h0"]["timed_cycles"], 3),
                "w8_split1_wcb1_gain_pct": round(100.0 * (w8s_0["h0"]["timed_cycles"] - w8s_1["h0"]["timed_cycles"]) / w8s_0["h0"]["timed_cycles"], 3),
                "w8_fused_wcb1_gain_pct": round(100.0 * (w8f_0["h0"]["timed_cycles"] - w8f_1["h0"]["timed_cycles"]) / w8f_0["h0"]["timed_cycles"], 3),
                "w4_wcb0_l2_hr_pct": round(w4_0["shared_l2"]["hit_rate_pct"], 2),
                "w8_split1_wcb0_l2_hr_pct": round(w8s_0["shared_l2"]["hit_rate_pct"], 2),
                "w8_fused_wcb0_l2_hr_pct": round(w8f_0["shared_l2"]["hit_rate_pct"], 2),
            }
        lat_entry["single_hart"] = sh_rows

        # Dual-task comparisons for WCB=0 and WCB=1
        for wcb in (0, 1):
            wcb_key = f"wcb{wcb}"
            dt_rows = {}
            tp_ratios_all = []
            tp_ratios_hom4 = []
            tp_ratios_astra3 = []
            tp_ratios_mixed = []
            mk_ratios_all = []
            mk_ratios_hom4 = []
            mk_ratios_astra3 = []
            w4_task_norm_lats = []
            w8_task_norm_lats = []
            w4_task_abs_tc = []
            w8_task_abs_tc = []
            w4_l2_p99s = []
            w8_l2_p99s = []

            for wname, b0, b1, kind in DUAL_WORKLOADS:
                d_w4 = dual_l2[f"w4_split2_wcb{wcb}_l2_{lat}_{wname}"]
                d_w8 = dual_l2[f"w8_split2_wcb{wcb}_l2_{lat}_{wname}"]
                # Reference solo W4 (same WCB & lat) for normalized weighted throughput
                ref0 = single_l2[f"w4_split1_wcb{wcb}_l2_{lat}_{b0}"]["h0"]["timed_cycles"]
                ref1 = single_l2[f"w4_split1_wcb{wcb}_l2_{lat}_{b1}"]["h0"]["timed_cycles"]
                # Reference W8 FUSED solo (same WCB & lat) for serial fused 2-task baseline
                fu0 = single_l2[f"w8_fused_wcb{wcb}_l2_{lat}_{b0}"]["h0"]["timed_cycles"]
                fu1 = single_l2[f"w8_fused_wcb{wcb}_l2_{lat}_{b1}"]["h0"]["timed_cycles"]
                fu0_tot = single_l2[f"w8_fused_wcb{wcb}_l2_{lat}_{b0}"]["h0"]["total_cycles"]
                fu1_tot = single_l2[f"w8_fused_wcb{wcb}_l2_{lat}_{b1}"]["h0"]["total_cycles"]

                w4_h0_tc, w4_h1_tc = d_w4["h0"]["timed_cycles"], d_w4["h1"]["timed_cycles"]
                w8_h0_tc, w8_h1_tc = d_w8["h0"]["timed_cycles"], d_w8["h1"]["timed_cycles"]
                w4_mk_tc, w8_mk_tc = d_w4["makespan_timed_cycles"], d_w8["makespan_timed_cycles"]
                w4_mk_tot, w8_mk_tot = d_w4["makespan_total_cycles"], d_w8["makespan_total_cycles"]

                # Weighted speedup (aggregate normalized throughput relative to 1x W4 solo):
                # WS(P) = (C_solo_W4(b0)/C_P(H0)) + (C_solo_W4(b1)/C_P(H1))
                ws_w4 = (ref0 / w4_h0_tc) + (ref1 / w4_h1_tc)
                ws_w8 = (ref0 / w8_h0_tc) + (ref1 / w8_h1_tc)
                agg_tp_ratio = ws_w8 / ws_w4  # W8 Pod SPLIT vs 2x Standalone W4 aggregate throughput!
                mk_tc_ratio = w4_mk_tc / w8_mk_tc
                mk_tot_ratio = w4_mk_tot / w8_mk_tot
                # Dual-task SPLIT vs Serial FUSED (2 tasks back-to-back on FUSED)
                split_vs_serial_fused_tc = (fu0 + fu1) / w8_mk_tc
                split_vs_serial_fused_tot = (fu0_tot + fu1_tot) / w8_mk_tot

                tp_ratios_all.append(agg_tp_ratio)
                mk_ratios_all.append(mk_tc_ratio)
                if kind == "homogeneous":
                    tp_ratios_hom4.append(agg_tp_ratio)
                    mk_ratios_hom4.append(mk_tc_ratio)
                    if wname in ("2x_coremark", "2x_dhrystone", "2x_ilp4"):
                        tp_ratios_astra3.append(agg_tp_ratio)
                        mk_ratios_astra3.append(mk_tc_ratio)
                else:
                    tp_ratios_mixed.append(agg_tp_ratio)

                # Per-task completion latency (normalized to W4 solo = co-runner slowdown)
                w4_task_norm_lats.extend([w4_h0_tc / ref0, w4_h1_tc / ref1])
                w8_task_norm_lats.extend([w8_h0_tc / ref0, w8_h1_tc / ref1])
                w4_task_abs_tc.extend([w4_h0_tc, w4_h1_tc])
                w8_task_abs_tc.extend([w8_h0_tc, w8_h1_tc])
                w4_l2_p99s.extend([d_w4["h0"]["dmem_line_lat"]["p99"], d_w4["h1"]["dmem_line_lat"]["p99"]])
                w8_l2_p99s.extend([d_w8["h0"]["dmem_line_lat"]["p99"], d_w8["h1"]["dmem_line_lat"]["p99"]])

                dt_rows[wname] = {
                    "kind": kind,
                    "b0": b0,
                    "b1": b1,
                    "w4_dual": {
                        "h0_tc": w4_h0_tc, "h1_tc": w4_h1_tc,
                        "h0_tot": d_w4["h0"]["total_cycles"], "h1_tot": d_w4["h1"]["total_cycles"],
                        "h0_ipc": round(d_w4["h0"]["ipc"], 4), "h1_ipc": round(d_w4["h1"]["ipc"], 4),
                        "agg_ipc": round(d_w4["h0"]["ipc"] + d_w4["h1"]["ipc"], 4),
                        "makespan_tc": w4_mk_tc, "makespan_tot": w4_mk_tot,
                        "weighted_speedup_vs_1xW4": round(ws_w4, 5),
                        "l2_hits": d_w4["shared_l2"]["hits"],
                        "l2_misses": d_w4["shared_l2"]["misses"],
                        "l2_hit_rate_pct": round(d_w4["shared_l2"]["hit_rate_pct"], 2),
                        "l2_bank_conflict_cyc": d_w4["shared_l2"]["bank_conflict_cyc"],
                        "dram_rd_bursts": d_w4["shared_l2"]["dram_rd_bursts"],
                        "dram_wr_bursts": d_w4["shared_l2"]["dram_wr_bursts"],
                        "dram_rd_qwait_cyc": d_w4["shared_l2"]["dram_rd_queue_wait_cyc"],
                        "dram_wr_qwait_cyc": d_w4["shared_l2"]["dram_wr_queue_wait_cyc"],
                        "h0_dmem_lat": d_w4["h0"]["dmem_line_lat"],
                        "h1_dmem_lat": d_w4["h1"]["dmem_line_lat"],
                    },
                    "w8_pod_split": {
                        "h0_tc": w8_h0_tc, "h1_tc": w8_h1_tc,
                        "h0_tot": d_w8["h0"]["total_cycles"], "h1_tot": d_w8["h1"]["total_cycles"],
                        "h0_ipc": round(d_w8["h0"]["ipc"], 4), "h1_ipc": round(d_w8["h1"]["ipc"], 4),
                        "agg_ipc": round(d_w8["h0"]["ipc"] + d_w8["h1"]["ipc"], 4),
                        "makespan_tc": w8_mk_tc, "makespan_tot": w8_mk_tot,
                        "weighted_speedup_vs_1xW4": round(ws_w8, 5),
                        "l2_hits": d_w8["shared_l2"]["hits"],
                        "l2_misses": d_w8["shared_l2"]["misses"],
                        "l2_hit_rate_pct": round(d_w8["shared_l2"]["hit_rate_pct"], 2),
                        "l2_bank_conflict_cyc": d_w8["shared_l2"]["bank_conflict_cyc"],
                        "dram_rd_bursts": d_w8["shared_l2"]["dram_rd_bursts"],
                        "dram_wr_bursts": d_w8["shared_l2"]["dram_wr_bursts"],
                        "dram_rd_qwait_cyc": d_w8["shared_l2"]["dram_rd_queue_wait_cyc"],
                        "dram_wr_qwait_cyc": d_w8["shared_l2"]["dram_wr_queue_wait_cyc"],
                        "h0_dmem_lat": d_w8["h0"]["dmem_line_lat"],
                        "h1_dmem_lat": d_w8["h1"]["dmem_line_lat"],
                    },
                    "w8_split_vs_2xW4_agg_throughput": round(agg_tp_ratio, 5),
                    "w8_split_vs_2xW4_makespan_tc_ratio": round(mk_tc_ratio, 5),
                    "w8_split_vs_2xW4_makespan_tot_ratio": round(mk_tot_ratio, 5),
                    "w8_split_vs_serial_fused_tc": round(split_vs_serial_fused_tc, 4),
                    "w8_split_vs_serial_fused_tot": round(split_vs_serial_fused_tot, 4),
                }

            gm_all = geomean(tp_ratios_all)
            gm_hom4 = geomean(tp_ratios_hom4)
            gm_astra3 = geomean(tp_ratios_astra3)
            gm_mixed = geomean(tp_ratios_mixed)
            # Iso-freq area break-even ratio (Area(W8 Pod) / Area(1x W4)) so that
            # Throughput(W8 Pod)/Area(W8 Pod) > Throughput(2x W4)/(2 * Area(1x W4))
            # => Area(W8 Pod)/Area(1x W4) < 2.0 * (Throughput(W8 Pod) / Throughput(2x W4))
            lat_entry[wcb_key] = {
                "workloads": dt_rows,
                "geomean_agg_throughput_vs_2xW4": {
                    "all_6_workloads": round(gm_all, 5),
                    "homogeneous_4": round(gm_hom4, 5),
                    "astra_3_subset": round(gm_astra3, 5),
                    "mixed_2": round(gm_mixed, 5),
                },
                "geomean_makespan_tc_vs_2xW4": {
                    "all_6_workloads": round(geomean(mk_ratios_all), 5),
                    "homogeneous_4": round(geomean(mk_ratios_hom4), 5),
                    "astra_3_subset": round(geomean(mk_ratios_astra3), 5),
                },
                "iso_freq_area_breakeven_vs_1xW4": {
                    "all_6_workloads": round(2.0 * gm_all, 4),
                    "homogeneous_4": round(2.0 * gm_hom4, 4),
                    "astra_3_subset": round(2.0 * gm_astra3, 4),
                    "mixed_2": round(2.0 * gm_mixed, 4),
                    "astra_private_ram_baseline": 1.8871,
                    "required_area_discount_vs_2xW4_all6_pct": round((1.0 - gm_all) * 100.0, 2),
                    "required_area_discount_vs_2xW4_astra3_pct": round((1.0 - gm_astra3) * 100.0, 2),
                },
                "task_completion_latency_12_instances": {
                    "w4_norm_vs_solo_p50": round(pct_sorted(w4_task_norm_lats, 0.50), 4),
                    "w4_norm_vs_solo_p99": round(pct_sorted(w4_task_norm_lats, 0.99), 4),
                    "w8_norm_vs_w4solo_p50": round(pct_sorted(w8_task_norm_lats, 0.50), 4),
                    "w8_norm_vs_w4solo_p99": round(pct_sorted(w8_task_norm_lats, 0.99), 4),
                    "w4_abs_tc_p50": round(pct_sorted(w4_task_abs_tc, 0.50), 1),
                    "w4_abs_tc_p99": round(pct_sorted(w4_task_abs_tc, 0.99), 1),
                    "w8_abs_tc_p50": round(pct_sorted(w8_task_abs_tc, 0.50), 1),
                    "w8_abs_tc_p99": round(pct_sorted(w8_task_abs_tc, 0.99), 1),
                    "w4_dmem_l2_lat_p99_max": max(w4_l2_p99s) if w4_l2_p99s else 0,
                    "w8_dmem_l2_lat_p99_max": max(w8_l2_p99s) if w8_l2_p99s else 0,
                },
            }

        # WCB shift between WCB=0 and WCB=1 on dual-task
        g0 = lat_entry["wcb0"]["geomean_agg_throughput_vs_2xW4"]["all_6_workloads"]
        g1 = lat_entry["wcb1"]["geomean_agg_throughput_vs_2xW4"]["all_6_workloads"]
        w4_wcb_gains = []
        w8_wcb_gains = []
        for wname, _, _, _ in DUAL_WORKLOADS:
            r0 = lat_entry["wcb0"]["workloads"][wname]
            r1 = lat_entry["wcb1"]["workloads"][wname]
            w4_wcb_gains.append(r0["w4_dual"]["makespan_tc"] / r1["w4_dual"]["makespan_tc"])
            w8_wcb_gains.append(r0["w8_pod_split"]["makespan_tc"] / r1["w8_pod_split"]["makespan_tc"])
        lat_entry["wcb_shift_analysis"] = {
            "w4_dual_makespan_geomean_gain_pct": round((geomean(w4_wcb_gains) - 1.0) * 100.0, 3),
            "w8_pod_split_makespan_geomean_gain_pct": round((geomean(w8_wcb_gains) - 1.0) * 100.0, 3),
            "pod_vs_2xW4_gap_wcb0_pct": round((g0 - 1.0) * 100.0, 3),
            "pod_vs_2xW4_gap_wcb1_pct": round((g1 - 1.0) * 100.0, 3),
            "gap_shift_pp": round((g1 - g0) * 100.0, 3),
        }
        shootout_summary[f"dram_{lat}c"] = lat_entry

    hysteresis = evaluate_fusion_hysteresis(single_l2)

    return {
        "meta": {
            "wave": "Wave 27 Phase 27.3 Track 27.3A",
            "shared_l2_rtl": {
                "module": "mosaic_l2_coh_dir",
                "capacity_kib": 256,
                "banks": 4,
                "sets_per_bank": 256,
                "ways": 4,
                "line_bytes": 64,
                "ecc_en": 1,
                "bank_hash": "bijective_xor",
                "outer_dram_bus": "single_shared_64bit_axi4_8beat",
                "dram_latencies_cycles": list(DRAM_LATENCIES),
            },
            "configs": {
                "2x_standalone_w4": "w4_pod_top (W4_STD_PROD, BASE_WIDTH=4, TRUE_DONOR_POD_EN=0, I64/D64, ROB128, PRF160, IQ 2x16, MSHR4)",
                "w8_pod": "w8_pod_top (W8_POD_F2, I32/D32 + Pod L0, ROB128, PRF192, IQ 4x16, LQ32, SQ24, MSHR8)",
            },
        },
        "private_ram_parity_vs_astra": parity_checks,
        "remote_alu_ab": {
            "private_18c": rem_priv_sum,
            "shared_l2_18c": rem_l2_sum,
            "recommended_default_W27_POD_REMOTE_ALU_EN": 1 if rem_priv_sum["promotion_gate_pass"] else 0,
        },
        "shared_l2_shootout": shootout_summary,
        "runtime_fusion_hysteresis": hysteresis,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--phase", choices=["build", "rem_ab", "shootout", "all"], default="all")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--rebuild", action="store_true")
    ap.add_argument("--force", action="store_true")
    args = ap.parse_args()

    bins = ensure_binaries(rebuild=args.rebuild, jobs=max(4, args.jobs))
    ensure_ilp4_elf(bins)
    if args.phase == "build":
        print("All Track 27.3A shootout binaries ready.")
        return 0

    tasks: list[tuple[str, str, Path, str, str, int, str, str | None]] = []

    if args.phase in ("rem_ab", "all"):
        for b in CANONICAL_BENCHES:
            tasks.append(("rem_ab_priv", f"rem0_{b}", bins["w8_rem0_wcb0"], "fused", "private", 18, b, None))
            tasks.append(("rem_ab_priv", f"rem1_{b}", bins["w8_rem1_wcb0"], "fused", "private", 18, b, None))
            tasks.append(("rem_ab_l2", f"l2rem0_{b}", bins["w8_rem0_wcb0"], "fused", "shared_l2", 18, b, None))
            tasks.append(("rem_ab_l2", f"l2rem1_{b}", bins["w8_rem1_wcb0"], "fused", "shared_l2", 18, b, None))

    if args.phase in ("shootout", "all"):
        # Private-RAM parity baselines (W4 solo + W8 Pod SPLIT solo at 18c)
        for b in CANONICAL_BENCHES:
            tasks.append(("priv_parity", f"w4_split1_priv_18_{b}", bins["w4_wcb0"], "split1", "private", 18, b, None))
            tasks.append(("priv_parity", f"w8_split1_priv_18_{b}", bins["w8_rem0_wcb0"], "split1", "private", 18, b, None))

        # Shared-L2 single-hart baselines (5 benches x 2 lats x 6 configs)
        for lat in DRAM_LATENCIES:
            for b in CANONICAL_BENCHES:
                tasks.append(("single_l2", f"w4_split1_wcb0_l2_{lat}_{b}", bins["w4_wcb0"], "split1", "shared_l2", lat, b, None))
                tasks.append(("single_l2", f"w4_split1_wcb1_l2_{lat}_{b}", bins["w4_wcb1"], "split1", "shared_l2", lat, b, None))
                tasks.append(("single_l2", f"w8_split1_wcb0_l2_{lat}_{b}", bins["w8_rem0_wcb0"], "split1", "shared_l2", lat, b, None))
                tasks.append(("single_l2", f"w8_split1_wcb1_l2_{lat}_{b}", bins["w8_rem0_wcb1"], "split1", "shared_l2", lat, b, None))
                tasks.append(("single_l2", f"w8_fused_wcb0_l2_{lat}_{b}", bins["w8_rem0_wcb0"], "fused", "shared_l2", lat, b, None))
                tasks.append(("single_l2", f"w8_fused_wcb1_l2_{lat}_{b}", bins["w8_rem0_wcb1"], "fused", "shared_l2", lat, b, None))

        # Shared-L2 dual-task matrix (6 workloads x 2 lats x 4 configs)
        for lat in DRAM_LATENCIES:
            for wname, b0, b1, _ in DUAL_WORKLOADS:
                tasks.append(("dual_l2", f"w4_split2_wcb0_l2_{lat}_{wname}", bins["w4_wcb0"], "split2", "shared_l2", lat, b0, b1))
                tasks.append(("dual_l2", f"w4_split2_wcb1_l2_{lat}_{wname}", bins["w4_wcb1"], "split2", "shared_l2", lat, b0, b1))
                tasks.append(("dual_l2", f"w8_split2_wcb0_l2_{lat}_{wname}", bins["w8_rem0_wcb0"], "split2", "shared_l2", lat, b0, b1))
                tasks.append(("dual_l2", f"w8_split2_wcb1_l2_{lat}_{wname}", bins["w8_rem0_wcb1"], "split2", "shared_l2", lat, b0, b1))

    # Longest-Processing-Time-First (LPT) scheduling to eliminate tail stragglers
    cost_rank = {"general_stress": 5, "coremark": 4, "dhrystone": 3, "fp_vec": 2, "ilp4": 1}
    tasks.sort(
        key=lambda t: (
            max(cost_rank.get(t[6], 0), cost_rank.get(t[7] or "", 0)),
            1 if t[4] == "shared_l2" else 0,
            1 if t[3] == "split2" else 0,
            t[5],
        ),
        reverse=True,
    )

    buckets: dict[str, dict[str, Any]] = {
        "rem_ab_priv": {}, "rem_ab_l2": {}, "priv_parity": {}, "single_l2": {}, "dual_l2": {},
    }
    print(f"Dispatching {len(tasks)} runs across {args.jobs} workers...", flush=True)
    with ThreadPoolExecutor(max_workers=args.jobs) as ex:
        fut_map = {
            ex.submit(exec_case, exe, rid, mode, mem, lat, b0, b1, args.force): (bkt, rid)
            for bkt, rid, exe, mode, mem, lat, b0, b1 in tasks
        }
        for f in as_completed(fut_map):
            bkt, rid = fut_map[f]
            buckets[bkt][rid] = f.result()

    if args.phase == "rem_ab":
        for label, bkt, pref in (("PRIVATE 18c", "rem_ab_priv", "rem"), ("SHARED-L2 18c", "rem_ab_l2", "l2rem")):
            print(f"\n=== REMOTE-ALU A/B ({label}) ===")
            ratios = []
            for b in CANONICAL_BENCHES:
                d0, d1 = buckets[bkt][f"{pref}0_{b}"], buckets[bkt][f"{pref}1_{b}"]
                c0, c1 = d0["h0"]["timed_cycles"], d1["h0"]["timed_cycles"]
                r0, r1 = d0["remote_alu_telemetry"], d1["remote_alu_telemetry"]
                ratios.append(c0 / c1)
                print(
                    f"  {b:<15} REM0={c0:>7} REM1={c1:>7} delta={c1-c0:>+6} ({100*(c0-c1)/c0:>+6.2f}%) | "
                    f"ins={r0['rem_ins_cnt']}->{r1['rem_ins_cnt']} bor={r1['rem_borrow_cnt']} "
                    f"ret={r0['rem_retired_cnt']}->{r1['rem_retired_cnt']} "
                    f"sq={r0['rem_squashed_cnt']}->{r1['rem_squashed_cnt']} "
                    f"cw={r0['rem_cons_wait_cyc']}->{r1['rem_cons_wait_cyc']} "
                    f"locSt={r0['loc_iq_stall_cyc']}->{r1['loc_iq_stall_cyc']}"
                )
            gm = geomean(ratios)
            print(f"  Geomean speedup: {(gm-1)*100:+.3f}% (ratio={gm:.5f})")
        return 0

    if args.phase == "all":
        summary = analyze_all(
            buckets["rem_ab_priv"], buckets["rem_ab_l2"],
            buckets["single_l2"], buckets["dual_l2"], buckets["priv_parity"],
        )
        REPORT_DIR.mkdir(parents=True, exist_ok=True)
        out_path = REPORT_DIR / "phase27_3a_w8pod_l2_report.json"
        out_path.write_text(json.dumps(summary, indent=2) + "\n")
        print(f"\nWrote {out_path}", flush=True)
        print(json.dumps({
            "remote_alu_ab_priv_geomean_pct": summary["remote_alu_ab"]["private_18c"]["geomean_speedup_pct"],
            "remote_alu_ab_l2_geomean_pct": summary["remote_alu_ab"]["shared_l2_18c"]["geomean_speedup_pct"],
            "recommended_default_W27_POD_REMOTE_ALU_EN": summary["remote_alu_ab"]["recommended_default_W27_POD_REMOTE_ALU_EN"],
            "dram_18c_wcb0_breakeven": summary["shared_l2_shootout"]["dram_18c"]["wcb0"]["iso_freq_area_breakeven_vs_1xW4"],
            "dram_18c_wcb1_breakeven": summary["shared_l2_shootout"]["dram_18c"]["wcb1"]["iso_freq_area_breakeven_vs_1xW4"],
            "dram_40c_wcb0_breakeven": summary["shared_l2_shootout"]["dram_40c"]["wcb0"]["iso_freq_area_breakeven_vs_1xW4"],
            "dram_40c_wcb1_breakeven": summary["shared_l2_shootout"]["dram_40c"]["wcb1"]["iso_freq_area_breakeven_vs_1xW4"],
        }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
