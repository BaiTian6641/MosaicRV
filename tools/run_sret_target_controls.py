#!/usr/bin/env python3
"""Negative control for CASE=hypervisor.sret_target (I-097, the SRET target).

One control, and it is the pre-fix shape itself: the return target is re-derived
combinationally from the live v_q. Built from a deleted build directory with the
define on the Verilator command line, it must exit 1, print RESULT FAIL, and name
the SRET check on the first MISMATCH line -- which is the demonstration that the
case catches the bug it was written for.

Usage:
    python3 tools/run_sret_target_controls.py
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import config_check  # noqa: E402

REPO_ROOT = config_check.REPO_ROOT
REGISTRY = os.path.join(REPO_ROOT, "tests", "unit", "registry.json")
CASE = "hypervisor.sret_target"
PROFILE = "p3"

CONTROLS = [
    ("SRET_TARGET_LIVE_V", "MOSAIC_CSR_MUTANT_SRET_TARGET_LIVE_V", "sret.vs_entry"),
]


def sources(entry: dict) -> list:
    rtl = entry["rtl"]
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    listed = packages + rest + entry.get("sv", []) + entry.get("cpp", []) + \
        ["sim/common/sim_common.cpp"]
    return [os.path.join(REPO_ROOT, p) for p in listed]


def build(define, build_dir: str, entry: dict):
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)
    binary = os.path.join(build_dir, "case")
    cmd = ["verilator", "--cc", "--exe", "--build", "-j", "0", "-O2",
           "-CFLAGS", "-O2 -std=c++17 -Wall", "--x-assign", "unique",
           "--x-initial", "unique", "--top-module", entry["top"],
           "-Mdir", os.path.join(build_dir, "obj_dir")]
    if define:
        cmd.append("-D" + define)
        cmd += ["-CFLAGS", "-D" + define]
    cmd += ["-I" + os.path.join(REPO_ROOT, "build", PROFILE, "sim"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "core"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "common"),
            "-I" + os.path.join(REPO_ROOT, "build", PROFILE, "rtl"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "sim", "common"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "build", PROFILE, "sim"),
            "-o", binary]
    cmd += sources(entry)
    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed for %s\n%s" % (define or "shipping", log[-4000:]))
    return binary, log


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    with open(REGISTRY) as handle:
        entry = json.load(handle)["cases"][CASE]

    print("profile %s, case %s" % (PROFILE, CASE))
    root = os.path.join(REPO_ROOT, "build", PROFILE, "sret_target_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    shipping, _ = build(None, shipping_dir, entry)
    out_dir = os.path.join(REPO_ROOT, "results", "unit", CASE + ".shipping")
    os.makedirs(out_dir, exist_ok=True)
    run = subprocess.run([shipping, "--case", CASE, "--out", out_dir, "--seed", "1",
                          "--max-cycles", str(entry.get("max_cycles", 4000000))],
                         cwd=REPO_ROOT, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, timeout=1800)
    log = run.stdout.decode("utf-8", "replace")
    with open(os.path.join(out_dir, "run.log"), "w") as handle:
        handle.write(log)
    if run.returncode != 0 or "RESULT PASS" not in log:
        print("BASELINE FAILED")
        print(log[-2000:])
        return 1
    print("  baseline exit=%d RESULT PASS" % run.returncode)
    print()

    print("%-22s %-12s %-6s %s" % ("control", "sha256", "exit", "status"))
    print("-" * 100)
    failures = 0
    for label, define, expected in CONTROLS:
        if args.only is not None and args.only not in label:
            continue
        binary, _ = build(define, os.path.join(root, label), entry)
        with open(binary, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()[:12]
        differs = subprocess.run(["cmp", "-s", shipping, binary]).returncode != 0
        out_dir = os.path.join(REPO_ROOT, "results", "unit", CASE + "." + label)
        os.makedirs(out_dir, exist_ok=True)
        run = subprocess.run([binary, "--case", CASE, "--out", out_dir, "--seed", "1",
                              "--max-cycles", str(entry.get("max_cycles", 4000000))],
                             cwd=REPO_ROOT, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=1800)
        mlog = run.stdout.decode("utf-8", "replace")
        with open(os.path.join(out_dir, "run.log"), "w") as handle:
            handle.write(mlog)
        first = ""
        for line in mlog.splitlines():
            if line.startswith("MISMATCH"):
                first = line
                break
        caught = (run.returncode == 1 and "RESULT FAIL" in mlog and
                  expected in first)
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical)"
        print("%-22s %-12s %-6d %s" % (label, digest, run.returncode, status))
        print("    injects: %s" % define)
        print("    first:   %s" % (first or "(no MISMATCH line)"))
        if not (differs and caught):
            failures += 1

    print("-" * 100)
    if failures:
        print("%d control(s) were not caught as required" % failures)
        return 1
    print("the control mutates the binary, exits 1 and names the SRET check it breaks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
