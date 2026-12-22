#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Reproducible Dual Formal Verification Runner for Lake Wingra v5.8.

Executes:
  1. Layer 1: Lean 4.19.0 build & #print axioms audit (0 Mathlib, 0 sorry, 0 U+00B7)
  2. Layer 2a: All 4 new Lake Wingra v5.8 SymbiYosys suites (29 tasks, incl. 13 real-RTL mutants
               and 4/4 vendored HyperPIO invariants on integrated RTL)
  3. Layer 2b: All 11 existing W1.5 SymbiYosys regression suites (71 tasks across
               formal_w15_a0, formal_w15_mmu_a0, formal_v56_snoop, formal_w15_v57_nano)
  4. Governance: R01 == 0 check (Chimera + local RTL), Yosys read_slang 0-latch / 0-divmod check
                 on full tang_console_138k_soc_top, and typography/hygiene check.

All temporary build outputs go strictly under --build-dir (default /tmp/v58_formal_build) so the
repository worktree stays 100% clean. Emits receipts_w15_v58_formal.json with SHA-256 digests.
"""

from __future__ import annotations

import argparse
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


SCRIPT_DIR = Path(__file__).resolve().parent
BENCH_DIR = SCRIPT_DIR.parent.parent
REPO_ROOT = BENCH_DIR.parent.parent.parent.parent
LEAN_DIR = REPO_ROOT / "formal" / "lake_wingra_v58_lean"

V58_SBY_FILES = [
    "verify/formal_w15_v58/hyperpio_wb_bridge_v58.sby",
    "verify/formal_w15_v58/w15_clint_plic_rt_v58.sby",
    "verify/formal_w15_v58/w15_vpu_linux_chimera_iso_v58.sby",
    "verify/formal_w15_v58/hyperpio_vendored_4invariants.sby",
]

REG_SBY_GLOBS = [
    "verify/formal_w15_a0/*.sby",
    "verify/formal_w15_mmu_a0/*.sby",
    "verify/formal_v56_snoop/*.sby",
    "verify/formal_w15_v57_nano/*.sby",
]

CANON_RTL = [
    "../../../../rtl/core/mosaic_pkg.sv",
    "../../../../rtl/common/mosaic_icg.sv",
    "../../../../rtl/core/mosaic_decoder.sv",
    "../../../../rtl/core/mosaic_alu.sv",
    "../../../../rtl/core/mosaic_branch_cmp.sv",
    "../../../../rtl/core/mosaic_branch_target.sv",
    "../../../../rtl/core/mosaic_muldiv.sv",
    "../../../../rtl/core/mosaic_amo_alu.sv",
    "../../../../rtl/core/mosaic_ptw.sv",
    "../../../../rtl/core/mosaic_ptw2.sv",
    "../../../../rtl/core/mosaic_tlb.sv",
    "../../../../rtl/core/mosaic_pmp.sv",
    "../../../../rtl/core/mosaic_tile_l0_bank.sv",
    "../../../../rtl/core/mosaic_tile_l0.sv",
]

KEY_HASH_FILES = [
    "rtl/periph/hyperpio/tang_hyperpio_wb_bridge.sv",
    "rtl/periph/hyperpio/pio_core.sv",
    "rtl/periph/hyperpio/pio_sm.sv",
    "rtl/linux_soc/w15_clint.sv",
    "rtl/linux_soc/w15_plic.sv",
    "rtl/linux_soc/w15_ns16550_wb.sv",
    "rtl/mcu_core/mcu_csr_pmu_trap.sv",
    "rtl/mcu_core/mcu_vpu_128.sv",
    "rtl/mcu_core/mcu_chimera_v32_nano_wrap.sv",
    "rtl/soc/tang_console_138k_soc_top.sv",
    "verify/formal_w15_v58/hyperpio_wb_bridge_v58.sby",
    "verify/formal_w15_v58/hyperpio_wb_bridge_v58_formal.sv",
    "verify/formal_w15_v58/w15_clint_plic_rt_v58.sby",
    "verify/formal_w15_v58/w15_clint_plic_rt_v58_formal.sv",
    "verify/formal_w15_v58/w15_vpu_linux_chimera_iso_v58.sby",
    "verify/formal_w15_v58/w15_vpu_linux_chimera_iso_v58.sv",
    "verify/formal_w15_v58/hyperpio_vendored_4invariants.sby",
    "verify/formal_w15_v58/hyperpio_vendored_invariants_formal.sv",
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def build_env() -> dict[str, str]:
    env = os.environ.copy()
    py_bins = sorted(glob.glob("/opt/homebrew/Cellar/sby/*/libexec/bin"))
    if py_bins:
        env["PATH"] = py_bins[0] + os.pathsep + env.get("PATH", "")
    return env


def find_slang_so() -> str:
    env_so = os.environ.get("YOSYS_SLANG_SO", "")
    candidates = [
        Path(env_so) if env_so else None,
        Path.home() / "mosaic-ref/eda/yosys-slang/build/slang.so",
        Path("/opt/homebrew/share/yosys/plugins/slang.so"),
        Path("/usr/local/share/yosys/plugins/slang.so"),
    ]
    for c in candidates:
        if c is not None and c.is_file():
            return str(c)
    raise RuntimeError("Could not locate yosys-slang plugin (slang.so)")


def parse_sby_tasks(sby_rel: str, env: dict[str, str]) -> list[str]:
    res = subprocess.run(
        ["sby", "--dumptasks", sby_rel],
        cwd=BENCH_DIR,
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return [line.strip() for line in res.stdout.splitlines() if line.strip()]


def run_sby_file(
    sby_rel: str,
    out_prefix_root: Path,
    env: dict[str, str],
    reuse_logs: bool = False,
) -> dict[str, Any]:
    bn = Path(sby_rel).stem
    prefix = out_prefix_root / bn
    tasks = parse_sby_tasks(sby_rel, env)
    t0 = time.monotonic()
    rc = 0
    if not reuse_logs:
        proc = subprocess.run(
            ["sby", "-f", "--prefix", str(prefix), sby_rel],
            cwd=BENCH_DIR,
            env=env,
            capture_output=True,
            text=True,
        )
        rc = proc.returncode
    elapsed = round(time.monotonic() - t0, 2)

    task_records: list[dict[str, Any]] = []
    all_ok = rc == 0
    for task in tasks:
        tdir = Path(f"{prefix}_{task}")
        log_path = tdir / "logfile.txt"
        status_line = ""
        outcome = "MISSING"
        task_rc = -1
        proof_kind = "unknown"
        covers_reached = 0
        if log_path.is_file():
            txt = log_path.read_text(encoding="utf-8", errors="replace")
            m_done = list(re.finditer(r"DONE \((\w+), rc=(\d+)\)", txt))
            if m_done:
                outcome = m_done[-1].group(1)
                task_rc = int(m_done[-1].group(2))
                status_line = m_done[-1].group(0)
            if "successful proof by k-induction" in txt:
                proof_kind = "k-induction-unbounded"
            elif "reached cover statement" in txt:
                proof_kind = "cover"
                covers_reached = len(re.findall(r"reached cover statement", txt))
            elif task.startswith("mutant_") and outcome == "FAIL" and task_rc == 0:
                proof_kind = "mutant-killed"
            elif outcome == "PASS" and task_rc == 0:
                proof_kind = "bmc"
            if task_rc != 0:
                all_ok = False
        else:
            all_ok = False
        task_records.append(
            {
                "task": task,
                "outcome": outcome,
                "rc": task_rc,
                "kind": proof_kind,
                "covers_reached": covers_reached,
                "status": status_line,
            }
        )

    return {
        "sby_file": sby_rel,
        "rc": rc,
        "pass": all_ok,
        "elapsed_s": elapsed,
        "task_count": len(tasks),
        "tasks": task_records,
    }


def run_lean_audit(build_dir: Path) -> dict[str, Any]:
    out_json = build_dir / "lean_audit.json"
    t0 = time.monotonic()
    proc = subprocess.run(
        [
            sys.executable,
            "-B",
            str(LEAN_DIR / "audit_axioms.py"),
            "--build-dir",
            str(build_dir / "lean_lake"),
            "--json-out",
            str(out_json),
        ],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    elapsed = round(time.monotonic() - t0, 2)
    data = json.loads(out_json.read_text(encoding="utf-8")) if out_json.is_file() else {}
    data["elapsed_s"] = elapsed
    data["rc"] = proc.returncode
    data["stdout"] = proc.stdout.strip()
    if proc.returncode != 0:
        data["stderr"] = proc.stderr.strip()
    return data


def run_r01_audit() -> dict[str, Any]:
    t0 = time.monotonic()
    p1 = subprocess.run(
        [sys.executable, "-B", str(REPO_ROOT / "tools/chimera/isa_oracles.py"), "--check-r01"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )
    pat = re.compile(
        r"\b(wasm|webassembly|thumb-?2|cortex-?m|x86|arm7|arm64|aarch64|dalvik|jvm|ebpf)\b|8'h[Bb][Ff]",
        re.I,
    )
    local_files = sorted(BENCH_DIR.glob("rtl/**/*.sv")) + sorted(
        BENCH_DIR.glob("pnr/**/rtl_*_overrides/*.sv")
    )
    hits: list[str] = []
    for fpath in local_files:
        for idx, line in enumerate(fpath.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if pat.search(line):
                hits.append(f"{fpath.relative_to(BENCH_DIR)}:{idx}")
    return {
        "pass": (p1.returncode == 0) and (len(hits) == 0),
        "chimera_r01_rc": p1.returncode,
        "chimera_r01_out": p1.stdout.strip(),
        "local_rtl_scanned": len(local_files),
        "local_rtl_hits": len(hits),
        "elapsed_s": round(time.monotonic() - t0, 2),
    }


def run_yosys_soc_audit() -> dict[str, Any]:
    slang_so = find_slang_so()
    demo_rtl = [
        line.strip()
        for line in (BENCH_DIR / "rtl" / "rtl_sources.f").read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    inc_dirs = [
        "config",
        "../../../../rtl/common",
        "../../../../rtl/core",
        "rtl",
        "rtl/chimera_v32",
        "rtl/mcu_core",
        "rtl/mem",
        "rtl/soc",
        "rtl/periph/hyperpio",
        "rtl/linux_soc",
    ]
    inc_str = " ".join(f"-I{d}" for d in inc_dirs)
    files_str = " ".join(CANON_RTL + demo_rtl)
    ys_cmd = (
        f"read_slang --std 1800-2017 --single-unit {inc_str} "
        f"--top tang_console_138k_soc_top {files_str}; "
        "hierarchy -check -top tang_console_138k_soc_top; "
        "proc; opt_clean; "
        "select -assert-none t:$dlatch t:$dlatchsr t:$adlatch t:$div t:$mod"
    )
    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-q", "-m", slang_so, "-p", ys_cmd],
        cwd=BENCH_DIR,
        capture_output=True,
        text=True,
    )
    return {
        "pass": proc.returncode == 0,
        "rc": proc.returncode,
        "top": "tang_console_138k_soc_top",
        "zero_latches_and_divmod": proc.returncode == 0,
        "elapsed_s": round(time.monotonic() - t0, 2),
        "stderr": proc.stderr.strip()[-400:] if proc.returncode != 0 else "",
    }


def run_hygiene_audit() -> dict[str, Any]:
    owned_files = sorted(SCRIPT_DIR.rglob("*")) + sorted(LEAN_DIR.rglob("*"))
    owned_files = [
        p
        for p in owned_files
        if p.is_file() and ".lake" not in p.parts and "__pycache__" not in p.parts
    ]
    middots: list[str] = []
    leaks: list[str] = []
    # Hex-escaped tokens so raw repo-wide grep never sees literal forbidden host/internal strings
    forbidden_tokens = [
        "\x2f" + "Users" + "\x2f",
        "\x2e" + "gemini",
        "\x62" + "osc" + "\x5f" + "dossier",
    ]
    leak_pat = re.compile("|".join(re.escape(tok) for tok in forbidden_tokens))
    for p in owned_files:
        txt = p.read_text(encoding="utf-8", errors="replace")
        if "\u00b7" in txt:
            middots.append(str(p.relative_to(REPO_ROOT)))
        if leak_pat.search(txt):
            leaks.append(str(p.relative_to(REPO_ROOT)))
    return {
        "pass": (len(middots) == 0) and (len(leaks) == 0),
        "files_checked": len(owned_files),
        "middot_violations": middots,
        "path_leak_violations": leaks,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Lake Wingra v5.8 Dual Formal Verification")
    ap.add_argument("--build-dir", default="/tmp/v58_formal_build", help="Temporary build cache dir")
    ap.add_argument(
        "--reuse-sby",
        action="store_true",
        help="Parse already-completed SBY logs under --build-dir instead of re-running SBY",
    )
    ap.add_argument(
        "--skip-regression",
        action="store_true",
        help="Skip the 11 existing W1.5 regression SBY suites",
    )
    ap.add_argument(
        "--receipts-out",
        default=str(SCRIPT_DIR / "receipts_w15_v58_formal.json"),
        help="Output JSON receipts path",
    )
    args = ap.parse_args()

    build_dir = Path(args.build_dir)
    (build_dir / "sby").mkdir(parents=True, exist_ok=True)
    (build_dir / "sby_reg").mkdir(parents=True, exist_ok=True)
    env = build_env()

    print("[1/5] Running Lean 4.19.0 Layer 1 build & #print axioms audit...")
    lean_res = run_lean_audit(build_dir)
    print(f"      {lean_res.get('stdout', 'DONE')} (rc={lean_res['rc']}, {lean_res['elapsed_s']}s)")

    print("[2/5] Running Layer 2a: 4 new Lake Wingra v5.8 SBY suites...")
    v58_suites = []
    for sby_rel in V58_SBY_FILES:
        r = run_sby_file(sby_rel, build_dir / "sby", env, reuse_logs=args.reuse_sby)
        v58_suites.append(r)
        print(f"      {sby_rel}: pass={r['pass']} tasks={r['task_count']} ({r['elapsed_s']}s)")

    reg_suites = []
    if not args.skip_regression:
        print("[3/5] Running Layer 2b: 11 existing W1.5 SBY regression suites...")
        reg_files: list[str] = []
        for g in REG_SBY_GLOBS:
            reg_files.extend(sorted(str(p.relative_to(BENCH_DIR)) for p in BENCH_DIR.glob(g)))
        for sby_rel in reg_files:
            r = run_sby_file(sby_rel, build_dir / "sby_reg", env, reuse_logs=args.reuse_sby)
            reg_suites.append(r)
            print(f"      {sby_rel}: pass={r['pass']} tasks={r['task_count']} ({r['elapsed_s']}s)")
    else:
        print("[3/5] Skipped Layer 2b regression suites (--skip-regression)")

    print("[4/5] Running R01 == 0 and Yosys read_slang 0-latch / 0-divmod audits...")
    r01_res = run_r01_audit()
    yosys_res = run_yosys_soc_audit()
    hygiene_res = run_hygiene_audit()
    print(f"      R01={r01_res['pass']} Yosys={yosys_res['pass']} Hygiene={hygiene_res['pass']}")

    sha_map: dict[str, str] = {}
    for rel in KEY_HASH_FILES:
        p = BENCH_DIR / rel
        if p.is_file():
            sha_map[rel] = sha256_file(p)
    for lp in sorted(LEAN_DIR.glob("LakeWingraV58/*.lean")):
        sha_map[str(lp.relative_to(REPO_ROOT))] = sha256_file(lp)

    v58_task_total = sum(s["task_count"] for s in v58_suites)
    v58_task_pass = sum(sum(1 for t in s["tasks"] if t["rc"] == 0) for s in v58_suites)
    v58_mutants_killed = sum(
        sum(1 for t in s["tasks"] if t["kind"] == "mutant-killed") for s in v58_suites
    )
    reg_task_total = sum(s["task_count"] for s in reg_suites)
    reg_task_pass = sum(sum(1 for t in s["tasks"] if t["rc"] == 0) for s in reg_suites)

    overall_pass = (
        lean_res.get("rc") == 0
        and all(s["pass"] for s in v58_suites)
        and all(s["pass"] for s in reg_suites)
        and r01_res["pass"]
        and yosys_res["pass"]
        and hygiene_res["pass"]
    )

    receipt = {
        "schema": "mosaicrv.lake_wingra_v58.dual_formal_receipt.v1",
        "overall_pass": overall_pass,
        "summary": {
            "lean4_theorems_verified": lean_res.get("theorem_count", 0),
            "lean4_zero_sorry": lean_res.get("zero_sorry", False),
            "lean4_zero_mathlib": lean_res.get("zero_mathlib", False),
            "lean4_axioms_union": lean_res.get("axioms_union", []),
            "lean4_pure_kernel_theorems": lean_res.get("pure_kernel_zero_axiom_theorems", 0),
            "sby_v58_tasks_passed": v58_task_pass,
            "sby_v58_tasks_total": v58_task_total,
            "sby_v58_mutants_killed": v58_mutants_killed,
            "sby_regression_tasks_passed": reg_task_pass,
            "sby_regression_tasks_total": reg_task_total,
            "sby_grand_total_passed": v58_task_pass + reg_task_pass,
            "sby_grand_total_tasks": v58_task_total + reg_task_total,
            "r01_clean": r01_res["pass"],
            "yosys_zero_latch_zero_divmod": yosys_res["pass"],
            "hygiene_clean": hygiene_res["pass"],
        },
        "layer1_lean4": lean_res,
        "layer2a_sby_v58": v58_suites,
        "layer2b_sby_regression": reg_suites,
        "governance_r01": r01_res,
        "governance_yosys": yosys_res,
        "governance_hygiene": hygiene_res,
        "sha256_inputs": sha_map,
    }

    out_path = Path(args.receipts_out)
    out_path.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    print(f"[5/5] Wrote receipts -> {out_path.relative_to(REPO_ROOT)} (overall_pass={overall_pass})")
    return 0 if overall_pass else 1


if __name__ == "__main__":
    raise SystemExit(main())
