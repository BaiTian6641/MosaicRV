#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parallel SymbiYosys mutant-killer audit for Tile-L0 (9/9 security mutants +
2/2 ICS55 1RW hard-SRAM mutants) against `formal/tile_l0_security.sby`.

Every mutant MUST fail (SBY exit code 2 / DONE (FAIL) -> KILLED).
Any mutant that survives (rc == 0) or errors out fails this script loudly!
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "../../../.."))

# 9/9 canonical Tile-L0 security mutants + 2/2 ICS55 hard-SRAM wrapper mutants
MUTANTS = [
    ("banked4",     "MOSAIC_L0_MUTANT_IGNORE_INV"),
    ("banked4",     "MOSAIC_L0_MUTANT_STALE_VER"),
    ("banked4",     "MOSAIC_L0_MUTANT_NO_SCRUB"),
    ("banked4",     "MOSAIC_L0_MUTANT_SPEC_EVICT_COMMITTED"),
    ("banked4",     "MOSAIC_L0_MUTANT_IGNORE_PIN"),
    ("banked4",     "MOSAIC_L0_MUTANT_CROSS_PRIV_HIT"),
    ("banked4",     "MOSAIC_L0_MUTANT_ST_UPD_WRONG_BYTE"),
    ("banked4",     "MOSAIC_L0_MUTANT_ST_UPD_ON_EXT_SNOOP"),
    ("banked4",     "MOSAIC_L0_MUTANT_L0_BANK_NO_DOMAIN_CHECK"),
    ("banked4_1rw", "MOSAIC_L0_ICS55_MUTANT_BAD_WEB"),
    ("banked4_1rw", "MOSAIC_L0_ICS55_MUTANT_BAD_LAT"),
]


def run_mutant(base_sby_text: str, task: str, macro: str, out_root: str) -> dict:
    t0 = time.monotonic()
    # Inject -D<macro> into the target task's read -formal line
    pat = re.compile(rf"^({re.escape(task)}:\s*read\s+-formal\b)", re.MULTILINE)
    patched, n = pat.subn(rf"\1 -D{macro}", base_sby_text, count=1)
    if n != 1:
        return {
            "task": task, "mutant": macro, "ok": False,
            "verdict": "PATCH_ERR", "rc": -1, "seconds": 0.0,
        }

    # Mutants only need BMC (or prove) to find counterexample quickly; keep mode prove
    # so we prove against the exact same harness & depth without weakening anything.
    mut_dir = os.path.join(out_root, f"{task}__{macro}")
    os.makedirs(mut_dir, exist_ok=True)
    mut_sby = os.path.join(mut_dir, "mutant.sby")
    with open(mut_sby, "w", encoding="utf-8") as fh:
        fh.write(patched)

    work_dir = os.path.join(mut_dir, "work")
    if os.path.exists(work_dir):
        shutil.rmtree(work_dir, ignore_errors=True)

    cmd = ["sby", "-f", "-d", work_dir, mut_sby, task]
    proc = subprocess.run(
        cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, timeout=300,
    )
    elapsed = round(time.monotonic() - t0, 2)
    log_path = os.path.join(mut_dir, "sby.log")
    with open(log_path, "w", encoding="utf-8") as lfh:
        lfh.write(proc.stdout)

    if proc.returncode == 2 or "DONE (FAIL" in proc.stdout:
        verdict, ok = "KILLED", True
    elif proc.returncode == 4 and "failed assertion" in proc.stdout:
        verdict, ok = "KILLED", True
    elif proc.returncode == 0:
        verdict, ok = "SURVIVED", False
    else:
        verdict, ok = f"ERROR(rc={proc.returncode})", False

    return {
        "task": task,
        "mutant": macro,
        "ok": ok,
        "verdict": verdict,
        "rc": proc.returncode,
        "seconds": elapsed,
        "log": os.path.relpath(log_path, REPO_ROOT),
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--out", default=os.path.join(REPO_ROOT, "build", "sby_l0_mutants"))
    args = ap.parse_args()

    sby_path = os.path.join(REPO_ROOT, "formal", "tile_l0_security.sby")
    with open(sby_path, "r", encoding="utf-8") as fh:
        base_text = fh.read()

    os.makedirs(args.out, exist_ok=True)
    t_start = time.monotonic()
    print(f"=== Tile-L0 Formal Mutant Audit: {len(MUTANTS)} mutants, jobs={args.jobs} ===", flush=True)

    results = []
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        futs = [pool.submit(run_mutant, base_text, task, macro, args.out) for task, macro in MUTANTS]
        for fut in as_completed(futs):
            res = fut.result()
            results.append(res)
            print(f"  [{res['verdict']:8s}] {res['seconds']:6.2f}s  {res['task']}:{res['mutant']}", flush=True)

    results.sort(key=lambda r: (r["task"], r["mutant"]))
    killed = sum(1 for r in results if r["ok"])
    wall = round(time.monotonic() - t_start, 2)
    summary = {
        "killed": killed,
        "total": len(results),
        "wall_seconds": wall,
        "results": results,
    }
    with open(os.path.join(args.out, "summary.json"), "w", encoding="utf-8") as fh:
        json.dump(summary, fh, indent=2)
        fh.write("\n")

    print("========================================================================")
    print(f"L0 FORMAL MUTANT SUMMARY: {killed}/{len(results)} KILLED (wall={wall}s)")
    print("========================================================================")
    return 0 if killed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main())
