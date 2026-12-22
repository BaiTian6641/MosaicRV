#!/usr/bin/env python3
"""Negative-control mutant harness for Stage G3 (V-050..V-060).

Builds and runs one RTL mutant per Stage G3 verification work package against
its dedicated acceptance case (`fp.v050_numerical_acceptance` ..
`rvv.v060_lane_metamorphic`) on profile `p2`, verifying that:
  1. The shipping build of the case already passes in `results/unit/<case>/p2/result.json`.
  2. Each mutant build compiles cleanly from an isolated directory with `-D<DEFINE>`.
  3. The mutant binary SHA-256 differs from the shipping binary SHA-256.
  4. The mutant run exits non-zero (`verdict == "FAIL"`) and reports the
     expected check failure substring.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_unit  # noqa: E402

REPO_ROOT = Path(run_unit.REPO_ROOT)

CONTROLS = [
    (
        "V-050",
        "fp.v050_numerical_acceptance",
        "MOSAIC_FPU_MUTANT_RM_TIE_AWAY",
        "rtl/core/fpu_vpu/mosaic_fpu.sv",
        "ties",
    ),
    (
        "V-050",
        "fp.v050_numerical_acceptance",
        "MOSAIC_FPU_MUTANT_FMA_RS3_IGNORED",
        "rtl/core/fpu_vpu/mosaic_fpu.sv",
        "fma",
    ),
    (
        "V-051",
        "fp.v051_state_acceptance",
        "MOSAIC_CORE_MUTANT_FFLAGS_EARLY",
        "rtl/core/backend/mosaic_core.sv",
        "contributes no fflags",
    ),
    (
        "V-051",
        "fp.v051_state_acceptance",
        "MOSAIC_CORE_MUTANT_FP_NO_UNBOX",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "an unboxed operand is the canonical quiet NaN",
    ),
    (
        "V-052",
        "rvv.v052_wide_transport",
        "MOSAIC_VEC_POOL_MUTANT_LOST_LANE",
        "rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv",
        "alias-vadd-full: architectural-byte v4",
    ),
    (
        "V-053",
        "rvv.v053_vset_acceptance",
        "MOSAIC_VEC_MUTANT_AVL_UNCLAMPED",
        "rtl/core/fpu_vpu/mosaic_vec_cfg.sv",
        "is not a legal choice",
    ),
    (
        "V-054",
        "rvv.v054_arith_acceptance",
        "MOSAIC_VEC_ALU_MUTANT_AGNOSTIC_SOURCE_WIDTH",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "wide-agnostic",
    ),
    (
        "V-055",
        "rvv.v055_permute_reduce_acceptance",
        "MOSAIC_VEC_ALU_MUTANT_PERMUTE_ORDER",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "permute-order",
    ),
    (
        "V-056",
        "rvv.v056_memory_packet_acceptance",
        "MOSAIC_VEC_LSU_MUTANT_MASK_WRONG",
        "rtl/core/fpu_vpu/mosaic_vec_lsu.sv",
        "byte-mask",
    ),
    (
        "V-057",
        "rvv.v057_fof_acceptance",
        "MOSAIC_VEC_RESTART_MUTANT_FOF_TRAPS",
        "rtl/core/fpu_vpu/mosaic_vec_restart.sv",
        "fof later fault",
    ),
    (
        "V-058",
        "rvv.v058_restart_acceptance",
        "MOSAIC_VEC_RESTART_MUTANT_REDO_COMMITTED",
        "rtl/core/fpu_vpu/mosaic_vec_restart.sv",
        "restart point",
    ),
    (
        "V-059",
        "rvv.v059_chaining_acceptance",
        "MOSAIC_VEC_CHAIN_MUTANT_MACRO_READY",
        "rtl/core/fpu_vpu/mosaic_vec_chain.sv",
        "order descending: an element was read before its producer wrote it",
    ),
    (
        "V-060",
        "rvv.v060_lane_metamorphic",
        "MOSAIC_LANE_MUTANT_VLEN_LEAK",
        "rtl/core/backend/mosaic_core.sv",
        "vlenb is 16",
    ),
]


def sha256_file(path: Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p2")
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    records = []
    all_caught = True

    for task_id, case_id, define, rtl_source, expected_substr in CONTROLS:
        if args.only and args.only not in (task_id + " " + case_id + " " + define):
            continue
        entry = registry[case_id]
        shipping_bin = REPO_ROOT / "build" / args.profile / "unit" / case_id / case_id
        shipping_res = REPO_ROOT / "results" / "unit" / case_id / args.profile / "result.json"
        if not shipping_bin.exists() or not shipping_res.exists():
            print(f"MISSING shipping build/result for {case_id} on {args.profile}", flush=True)
            return 1
        shipping_data = json.loads(shipping_res.read_text())
        if shipping_data.get("verdict") != "PASS":
            print(f"SHIPPING FAIL for {case_id}: {shipping_data.get('verdict')}", flush=True)
            return 1
        shipping_sha = sha256_file(shipping_bin)

        build_id = f"{case_id}.mutant.{define}"
        build_dir = REPO_ROOT / "build" / args.profile / "unit" / build_id
        shutil.rmtree(build_dir, ignore_errors=True)

        orig_flags = list(run_unit.VERILATOR_FLAGS)
        run_unit.VERILATOR_FLAGS = orig_flags + [f"-D{define}"]
        try:
            run_unit.build_case(args.profile, build_id, entry)
        finally:
            run_unit.VERILATOR_FLAGS = orig_flags

        mutant_bin = build_dir / build_id
        mutant_sha = sha256_file(mutant_bin)
        out_dir = REPO_ROOT / "build" / args.profile / "unit" / build_id / "out"
        out_dir.mkdir(parents=True, exist_ok=True)
        cmd = [
            str(mutant_bin),
            "--case",
            case_id,
            "--out",
            str(out_dir),
            "--seed",
            "1",
            "--max-cycles",
            str(entry.get("max_cycles", 500000)),
        ]
        proc = subprocess.run(
            cmd,
            cwd=REPO_ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=600,
        )
        run_log = proc.stdout.decode("utf-8", "replace")
        res_path = out_dir / "result.json"
        res_data = json.loads(res_path.read_text()) if res_path.exists() else {}
        first_mismatch = res_data.get("first_mismatch", "")
        if not first_mismatch and res_data.get("failed_checks"):
            first_mismatch = res_data["failed_checks"][0]

        caught = (
            proc.returncode != 0
            and res_data.get("verdict") == "FAIL"
            and mutant_sha != shipping_sha
            and (expected_substr in first_mismatch or expected_substr in run_log)
        )
        shutil.rmtree(build_dir, ignore_errors=True)

        status_str = "CAUGHT" if caught else "MISS"
        print(
            f"[{status_str}] {task_id} {case_id} -D{define}: exit={proc.returncode} first='{first_mismatch}'",
            flush=True,
        )
        records.append(
            {
                "task": task_id,
                "case": case_id,
                "define": define,
                "rtl_source": rtl_source,
                "expected_substring": expected_substr,
                "shipping_binary_sha256": shipping_sha,
                "mutant_binary_sha256": mutant_sha,
                "exit_code": proc.returncode,
                "verdict": res_data.get("verdict", "UNKNOWN"),
                "first_mismatch": first_mismatch,
                "caught": caught,
            }
        )
        if not caught:
            all_caught = False

    out_json = REPO_ROOT / "results" / args.profile / "stage_g3_negative_controls.json"
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_json.write_text(
        json.dumps(
            {
                "stage": "G3",
                "tasks": [f"V-0{i}" for i in range(50, 61)],
                "profile": args.profile,
                "total_controls": len(records),
                "all_caught": all_caught,
                "controls": records,
            },
            indent=2,
        )
        + "\n"
    )
    return 0 if all_caught else 1


if __name__ == "__main__":
    raise SystemExit(main())
