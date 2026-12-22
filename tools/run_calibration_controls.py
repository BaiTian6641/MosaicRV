#!/usr/bin/env python3
"""Positive (P01..P12) and Negative (N01..N24) fault-injection calibration
runner for work packages V-021, V-022, V-023, V-024 (suite calibration-v1).

Builds the 4 shipping cases from clean directories (verifying P01..P12 pass)
and then builds each of the 24 negative controls (MOSAIC_CALIB_MUTANT_N01..N24)
from an empty directory, verifying:
  * binary SHA-256 differs from the shipping binary;
  * the mutant exits 1 with the exact named CHECK FAILED: Nxx: ... line.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
import shutil
import subprocess
import sys
from typing import Dict, List, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import build_identity  # noqa: E402
import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT

CASES = [
    "calibration.integer_csr_faults",
    "calibration.pc_trap_irq_faults",
    "calibration.store_mmio_vec_faults",
    "calibration.trace_integrity_faults",
]

POSITIVE_CONTROLS = [
    ("P01", "calibration.integer_csr_faults", "Simple ADD/ADDI program"),
    ("P02", "calibration.pc_trap_irq_faults", "Branch taken / not-taken + JAL/JALR"),
    ("P03", "calibration.integer_csr_faults", "LW/SW and LD/SD at aligned addresses"),
    ("P04", "calibration.integer_csr_faults", "CSRRW/CSRRS on mscratch/mstatus"),
    ("P05", "calibration.store_mmio_vec_faults", "Store-to-load dependency at same address"),
    ("P06", "calibration.pc_trap_irq_faults", "Illegal instruction trap and MRET"),
    ("P07", "calibration.pc_trap_irq_faults", "ECALL trap and MRET + timer IRQ"),
    ("P08", "calibration.store_mmio_vec_faults", "MMIO non-idempotent access"),
    ("P09", "calibration.integer_csr_faults", "Multi-op same-cycle retirement"),
    ("P10", "calibration.integer_csr_faults", "Clean tohost exit 0"),
    ("P11", "calibration.pc_trap_irq_faults", "Compressed RVC 2-byte step"),
    ("P12", "calibration.store_mmio_vec_faults", "Vector VLEN=128 basic operations"),
]

# (mutant_id, define, case_id, defect_description, expected_check_prefix)
MUTANTS: List[Tuple[str, str, str, str, str]] = [
    ("N01", "MOSAIC_CALIB_MUTANT_N01", "calibration.integer_csr_faults",
     "ALU add result 1-bit flip (^ 64'h1)", "CHECK FAILED: N01:"),
    ("N02", "MOSAIC_CALIB_MUTANT_N02", "calibration.integer_csr_faults",
     "x0 write not ignored on retire/writeback", "CHECK FAILED: N02:"),
    ("N03", "MOSAIC_CALIB_MUTANT_N03", "calibration.integer_csr_faults",
     "LW / ADDW 32-bit sign-extension dropped", "CHECK FAILED: N03:"),
    ("N04", "MOSAIC_CALIB_MUTANT_N04", "calibration.integer_csr_faults",
     "CSR read/write bit-0 flip on mscratch", "CHECK FAILED: N04:"),
    ("N19", "MOSAIC_CALIB_MUTANT_N19", "calibration.integer_csr_faults",
     "FP fflags sticky NX bit not accumulated", "CHECK FAILED: N19:"),

    ("N05", "MOSAIC_CALIB_MUTANT_N05", "calibration.pc_trap_irq_faults",
     "Taken branch target 1-bit flip (^ 64'h4)", "CHECK FAILED: N05:"),
    ("N06", "MOSAIC_CALIB_MUTANT_N06", "calibration.pc_trap_irq_faults",
     "Trap mepc off by +4", "CHECK FAILED: N06:"),
    ("N07", "MOSAIC_CALIB_MUTANT_N07", "calibration.pc_trap_irq_faults",
     "Trap mcause bit-0 flip", "CHECK FAILED: N07:"),
    ("N08", "MOSAIC_CALIB_MUTANT_N08", "calibration.pc_trap_irq_faults",
     "Interrupt taken while mstatus.MIE == 0", "CHECK FAILED: N08:"),
    ("N09", "MOSAIC_CALIB_MUTANT_N09", "calibration.pc_trap_irq_faults",
     "Younger slot-1 instruction retires when older slot-0 traps", "CHECK FAILED: N09:"),

    ("N10", "MOSAIC_CALIB_MUTANT_N10", "calibration.store_mmio_vec_faults",
     "Store byte-enable wstrb rotated by 1 bit", "CHECK FAILED: N10:"),
    ("N11", "MOSAIC_CALIB_MUTANT_N11", "calibration.store_mmio_vec_faults",
     "Store physical address flipped (^ 64'h8)", "CHECK FAILED: N11:"),
    ("N12", "MOSAIC_CALIB_MUTANT_N12", "calibration.store_mmio_vec_faults",
     "Store write data bit-0 flipped (^ 64'h1)", "CHECK FAILED: N12:"),
    ("N13", "MOSAIC_CALIB_MUTANT_N13", "calibration.store_mmio_vec_faults",
     "MMIO side-effect executed twice for one access", "CHECK FAILED: N13:"),
    ("N14", "MOSAIC_CALIB_MUTANT_N14", "calibration.store_mmio_vec_faults",
     "Vector high 64b segment of 128b VRF zeroed on writeback", "CHECK FAILED: N14:"),
    ("N15", "MOSAIC_CALIB_MUTANT_N15", "calibration.store_mmio_vec_faults",
     "Vector mask bit v0[i]==0 ignored", "CHECK FAILED: N15:"),
    ("N16", "MOSAIC_CALIB_MUTANT_N16", "calibration.store_mmio_vec_faults",
     "Vector vstart > 0 ignored (reset to 0)", "CHECK FAILED: N16:"),
    ("N17", "MOSAIC_CALIB_MUTANT_N17", "calibration.store_mmio_vec_faults",
     "Vector undisturbed inactive element overwritten with all-ones", "CHECK FAILED: N17:"),
    ("N18", "MOSAIC_CALIB_MUTANT_N18", "calibration.store_mmio_vec_faults",
     "Fault-only-first load vl trimming off by +1", "CHECK FAILED: N18:"),

    ("N20", "MOSAIC_CALIB_MUTANT_N20", "calibration.trace_integrity_faults",
     "Drop 1 commit event from retirement trace", "CHECK FAILED: N20:"),
    ("N21", "MOSAIC_CALIB_MUTANT_N21", "calibration.trace_integrity_faults",
     "Duplicate 1 store event in retirement trace", "CHECK FAILED: N21:"),
    ("N22", "MOSAIC_CALIB_MUTANT_N22", "calibration.trace_integrity_faults",
     "Swap adjacent same-hart retirement events", "CHECK FAILED: N22:"),
    ("N23", "MOSAIC_CALIB_MUTANT_N23", "calibration.trace_integrity_faults",
     "Wrong hart_id emitted on single-hart event", "CHECK FAILED: N23:"),
    ("N24", "MOSAIC_CALIB_MUTANT_N24", "calibration.trace_integrity_faults",
     "Truncate retirement trace before final tohost event", "CHECK FAILED: N24:"),
]


def build_one(entry: dict, case_id: str, defines: List[str], build_dir: str) -> str:
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)

    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    sources = [
        os.path.join(REPO_ROOT, p)
        for p in (packages + rest + entry.get("sv", []) + entry.get("cpp", [])
                  + run_unit.SHARED_CPP)
    ]
    binary = os.path.join(build_dir, case_id)
    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    for define in defines:
        cmd += ["-D%s" % define]
        cmd += ["-CFLAGS", "-D%s" % define]
    cmd += ["-o", binary]
    cmd += sources

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed for %s (%s)\n%s" % (case_id, defines, log))
    return binary


def run_one(binary: str, case_id: str, out_dir: str) -> Tuple[int, str]:
    shutil.rmtree(out_dir, ignore_errors=True)
    os.makedirs(out_dir, exist_ok=True)
    proc = subprocess.run(
        [binary, "--case", case_id, "--out", out_dir, "--seed", "1",
         "--max-cycles", "500000"],
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    return proc.returncode, proc.stdout.decode("utf-8", "replace")


def first_result_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("RESULT "):
            return line
    return "(no RESULT line)"


def first_failure(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("CHECK FAILED:"):
            return line
    return "(no CHECK FAILED line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    root = os.path.join(REPO_ROOT, "build", "p0", "calibration_controls")
    os.makedirs(root, exist_ok=True)

    shipping_bins: Dict[str, str] = {}
    shipping_shas: Dict[str, str] = {}
    shipping_results: Dict[str, dict] = {}

    print("Building and running 4 shipping calibration cases (P01..P12)...")
    for case_id in CASES:
        entry = registry[case_id]
        s_dir = os.path.join(root, "shipping-" + case_id)
        out_dir = os.path.join(root, "out-shipping-" + case_id)
        binary = build_one(entry, case_id, [], s_dir)
        rc, log = run_one(binary, case_id, out_dir)
        sha = build_identity.sha256_file(binary)
        res_line = first_result_line(log)
        ok = (rc == 0 and "RESULT PASS" in log)
        shipping_bins[case_id] = binary
        shipping_shas[case_id] = sha
        shipping_results[case_id] = {
            "exit_code": rc,
            "result_line": res_line,
            "test_binary_sha256": sha,
            "passed": ok,
        }
        print("  %-38s exit=%d sha256=%s... %s" % (case_id, rc, sha[:16], res_line))
        if not ok:
            print("BASELINE FAILED on %s:\n%s" % (case_id, log))
            return 1

    selected = [
        m for m in MUTANTS
        if args.only is None or args.only in m[0] or args.only in m[1]
    ]

    def _eval_mutant(item: Tuple[str, str, str, str, str]) -> dict:
        mid, define, case_id, defect, expected = item
        entry = registry[case_id]
        m_dir = os.path.join(root, define)
        out_dir = os.path.join(root, "out-" + define)
        binary = build_one(entry, case_id, [define], m_dir)
        sha = build_identity.sha256_file(binary)
        differs = (sha != shipping_shas[case_id])
        rc, log = run_one(binary, case_id, out_dir)
        ff = first_failure(log)
        rl = first_result_line(log)
        caught = (rc == 1 and ff.startswith(expected))
        return {
            "id": mid,
            "define": define,
            "case": case_id,
            "defect": defect,
            "expected_prefix": expected,
            "exit_code": rc,
            "first_failure": ff,
            "result_line": rl,
            "test_binary_sha256": sha,
            "shipping_binary_sha256": shipping_shas[case_id],
            "binary_differs": differs,
            "caught": bool(differs and caught),
        }

    print("\nBuilding and running %d negative controls (N01..N24)..." % len(selected))
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        records = list(pool.map(_eval_mutant, selected))

    failures = 0
    print("%-5s %-28s %-36s %-5s %s" % ("ID", "Define", "Case", "Exit", "Status"))
    print("-" * 110)
    for rec in records:
        status = "OK (caught)" if rec["caught"] else "MISS"
        if not rec["binary_differs"]:
            status += " [binary identical!]"
        print("%-5s %-28s %-36s %-5d %s" % (
            rec["id"], rec["define"], rec["case"], rec["exit_code"], status))
        print("      %s" % rec["first_failure"])
        if not rec["caught"]:
            failures += 1

    out_json = os.path.join(REPO_ROOT, "results", "p0", "calibration_controls.json")
    os.makedirs(os.path.dirname(out_json), exist_ok=True)
    with open(out_json, "w") as handle:
        json.dump({
            "schema_version": 1,
            "suite": "calibration-v1",
            "tasks": ["V-021", "V-022", "V-023", "V-024"],
            "shipping": shipping_results,
            "positive_controls": [
                {"id": pid, "case": cid, "description": desc,
                 "passed": shipping_results[cid]["passed"],
                 "test_binary_sha256": shipping_results[cid]["test_binary_sha256"]}
                for pid, cid, desc in POSITIVE_CONTROLS
            ],
            "negative_controls": records,
            "all_positive_passed": all(v["passed"] for v in shipping_results.values()),
            "all_negative_caught": failures == 0,
        }, handle, indent=2)

    print("-" * 110)
    print("Positive controls: %d/%d PASS; Negative controls: %d/%d CAUGHT" % (
        len(POSITIVE_CONTROLS), len(POSITIVE_CONTROLS),
        len(records) - failures, len(records)))
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
