#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parallel SymbiYosys (SBY) runner with LPT scheduling and mutant verification.

Discovers top-level .sby files under formal/ and products/w4_chimera_mpu/verify/,
parses their [tasks] sections, and executes independent tasks concurrently in
isolated work directories under build/sby_parallel/.

Semantics (fail-closed):
  - Any task whose name starts with 'mutant' or contains '_mutant' MUST fail
    (non-zero exit from sby -> KILLED). If a mutant task returns 0 (SURVIVED),
    this runner marks it FAIL and exits non-zero.
  - Every other task (bmc, prove, cover, default) MUST return 0 (PASS).
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from typing import List, Tuple

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@dataclass
class SbyTask:
    sby_rel: str
    task_name: str  # "" for single-task .sby
    is_mutant: bool
    weight: int     # LPT scheduling priority (higher runs earlier)

    @property
    def label(self) -> str:
        base = os.path.splitext(os.path.basename(self.sby_rel))[0]
        return f"{base}:{self.task_name}" if self.task_name else base


def parse_sby_tasks(sby_path: str) -> List[Tuple[str, bool, int]]:
    """Return list of (task_name, is_mutant, weight) for a .sby file."""
    tasks: List[str] = []
    in_tasks = False
    has_prove = False
    with open(sby_path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("[") and line.endswith("]"):
                in_tasks = (line.lower() == "[tasks]")
                continue
            if "mode prove" in line.lower() or "prove" in line.lower():
                has_prove = True
            if in_tasks:
                tok = line.split()[0]
                if tok and not tok.startswith("#"):
                    tasks.append(tok)

    if not tasks:
        w = 30 if has_prove else 10
        return [("", False, w)]

    out: List[Tuple[str, bool, int]] = []
    for t in tasks:
        tl = t.lower()
        is_mut = tl.startswith("mutant") or "_mutant" in tl or "mut_" in tl
        if "prove" in tl:
            w = 30
        elif is_mut:
            w = 20
        elif "bmc" in tl:
            w = 15
        else:
            w = 10
        out.append((t, is_mut, w))
    return out


def discover_sby_files(patterns: List[str], suite_filters: List[str]) -> List[str]:
    files: List[str] = []
    for pat in patterns:
        for path in sorted(glob.glob(os.path.join(REPO_ROOT, pat))):
            # Skip generated workdir config.sby files
            if os.path.basename(path) == "config.sby":
                continue
            rel = os.path.relpath(path, REPO_ROOT)
            if suite_filters:
                stem = os.path.splitext(os.path.basename(rel))[0]
                if not any(f in rel or f == stem for f in suite_filters):
                    continue
            files.append(rel)
    return sorted(set(files))


def detect_sby_cwd(sby_abs: str) -> Tuple[str, str]:
    """Choose cwd (REPO_ROOT vs sby_dir) by checking where [files] entries resolve."""
    sby_dir = os.path.dirname(sby_abs)
    in_files = False
    with open(sby_abs, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("[") and line.endswith("]"):
                in_files = (line.lower() == "[files]")
                continue
            if in_files:
                cand = line.split()[-1]
                if os.path.exists(os.path.join(sby_dir, cand)):
                    return sby_dir, os.path.basename(sby_abs)
                if os.path.exists(os.path.join(REPO_ROOT, cand)):
                    return REPO_ROOT, os.path.relpath(sby_abs, REPO_ROOT)
                break
    return sby_dir, os.path.basename(sby_abs)


def run_one(task: SbyTask, out_root: str, sby_bin: str, timeout_sec: int) -> dict:
    sby_abs = os.path.join(REPO_ROOT, task.sby_rel)
    sby_cwd, sby_arg = detect_sby_cwd(sby_abs)
    safe_id = re.sub(r"[^A-Za-z0-9_.-]+", "_", task.label)
    work_dir = os.path.join(out_root, safe_id)
    if os.path.exists(work_dir):
        shutil.rmtree(work_dir, ignore_errors=True)
    os.makedirs(os.path.dirname(work_dir), exist_ok=True)

    cmd = [sby_bin, "-f", "-d", work_dir, sby_arg]
    if task.task_name:
        cmd.append(task.task_name)

    t0 = time.monotonic()
    timed_out = False
    try:
        proc = subprocess.run(
            cmd,
            cwd=sby_cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=timeout_sec,
            text=True,
        )
        rc = proc.returncode
        output = proc.stdout
    except subprocess.TimeoutExpired as exc:
        timed_out = True
        rc = 124
        output = (exc.stdout or "") if isinstance(exc.stdout, str) else ""

    elapsed = round(time.monotonic() - t0, 2)
    log_path = os.path.join(out_root, f"{safe_id}.log")
    with open(log_path, "w", encoding="utf-8") as lfh:
        lfh.write(f"$ {' '.join(cmd)}  (cwd={sby_cwd})\n")
        lfh.write(output)

    if timed_out:
        verdict = "TIMEOUT"
        ok = False
    elif task.is_mutant:
        # Mutant must fail assertion/proof (rc != 0) without syntax/setup error.
        # SBY returns 2 on FAIL (assertion violated), 16 on ERROR (syntax/tool).
        if rc == 2 or ("DONE (FAIL" in output):
            verdict = "KILLED"
            ok = True
        elif rc == 0:
            verdict = "SURVIVED"
            ok = False
        else:
            verdict = f"ERROR(rc={rc})"
            ok = False
    else:
        if rc == 0 and ("DONE (PASS" in output or "PASS" in output):
            verdict = "PASS"
            ok = True
        else:
            verdict = f"FAIL(rc={rc})"
            ok = False

    return {
        "suite": task.sby_rel,
        "task": task.task_name or "default",
        "label": task.label,
        "is_mutant": task.is_mutant,
        "ok": ok,
        "verdict": verdict,
        "exit_code": rc,
        "seconds": elapsed,
        "log": os.path.relpath(log_path, REPO_ROOT),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--jobs", type=int, default=6, help="Concurrent SBY task workers (default: 6)")
    ap.add_argument("--suite", action="append", default=[], help="Filter by suite name or substring")
    ap.add_argument("--timeout", type=int, default=600, help="Per-task timeout seconds (default: 600)")
    ap.add_argument("--out", default=os.path.join(REPO_ROOT, "build", "sby_parallel"),
                    help="Work and log directory")
    ap.add_argument("--json", default="", help="Optional summary JSON output path")
    ap.add_argument("--sby", default="sby", help="Path to sby executable")
    ap.add_argument("--dry-run", action="store_true", help="List discovered tasks and exit 0")
    args = ap.parse_args()

    sby_files = discover_sby_files(
        ["formal/*.sby", "products/w4_chimera_mpu/verify/*.sby"],
        args.suite,
    )
    tasks: List[SbyTask] = []
    for rel in sby_files:
        for tname, is_mut, weight in parse_sby_tasks(os.path.join(REPO_ROOT, rel)):
            tasks.append(SbyTask(rel, tname, is_mut, weight))

    # LPT scheduling: heaviest prove tasks first, then mutants, then bmc/cover.
    tasks.sort(key=lambda t: (-t.weight, t.sby_rel, t.task_name))

    if not tasks:
        print("FAIL: no SBY tasks matched.", file=sys.stderr)
        return 1

    if args.dry_run:
        mut_n = sum(1 for t in tasks if t.is_mutant)
        print(f"DRY-RUN: {len(sby_files)} suites, {len(tasks)} tasks ({len(tasks)-mut_n} proof/bmc/cover, {mut_n} mutants), jobs={args.jobs}")
        for t in tasks:
            kind = "MUTANT" if t.is_mutant else "PROOF "
            print(f"  [{kind}] w={t.weight:2d}  {t.label:48s} ({t.sby_rel})")
        return 0

    os.makedirs(args.out, exist_ok=True)
    t_start = time.monotonic()
    print(f"=== Parallel SBY Runner: {len(sby_files)} suites, {len(tasks)} tasks, jobs={args.jobs} ===", flush=True)

    results: List[dict] = []
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        futs = {pool.submit(run_one, t, args.out, args.sby, args.timeout): t for t in tasks}
        for fut in as_completed(futs):
            res = fut.result()
            results.append(res)
            tag = res["verdict"]
            print(f"  [{tag:8s}] {res['seconds']:6.2f}s  {res['label']}", flush=True)

    results.sort(key=lambda r: (r["suite"], r["task"]))
    wall = round(time.monotonic() - t_start, 2)
    cpu_sum = round(sum(r["seconds"] for r in results), 2)
    passed = sum(1 for r in results if r["ok"] and not r["is_mutant"])
    non_mut = sum(1 for r in results if not r["is_mutant"])
    killed = sum(1 for r in results if r["ok"] and r["is_mutant"])
    mut_tot = sum(1 for r in results if r["is_mutant"])
    failed = [r for r in results if not r["ok"]]

    summary = {
        "suites": len(sby_files),
        "total_tasks": len(results),
        "non_mutant_passed": passed,
        "non_mutant_total": non_mut,
        "mutants_killed": killed,
        "mutants_total": mut_tot,
        "failures": len(failed),
        "wall_seconds": wall,
        "sum_task_seconds": cpu_sum,
        "speedup": round(cpu_sum / wall, 2) if wall > 0 else 1.0,
        "jobs": args.jobs,
        "results": results,
    }
    json_out = args.json or os.path.join(args.out, "summary.json")
    with open(json_out, "w", encoding="utf-8") as jfh:
        json.dump(summary, jfh, indent=2)
        jfh.write("\n")

    print("========================================================================")
    print(
        f"SBY PARALLEL SUMMARY: {passed}/{non_mut} proof/bmc/cover PASS, "
        f"{killed}/{mut_tot} mutants KILLED, {len(failed)} failures | "
        f"wall={wall}s (sum={cpu_sum}s, {summary['speedup']}x speedup)"
    )
    print("========================================================================")
    if failed:
        for f in failed:
            print(f"  FAILED: {f['label']} -> {f['verdict']} (log: {f['log']})", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
