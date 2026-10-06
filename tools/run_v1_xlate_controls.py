#!/usr/bin/env python3
"""Negative controls for CASE=hypervisor.v1_translation (I-097, V=1 two-stage).

Each control builds the case from a **deleted** build directory with one defect
injected on the Verilator command line, and requires the run to exit 1, print
``RESULT FAIL``, and name the check it breaks on the *first* ``MISMATCH`` line.
The binary is compared against the shipping build, so a control that changed
nothing cannot be counted as caught.

The defects are the ways the V=1 translation path can be wrong:

  XL_V_IGNORED        the V bit the translation path consumes is forced to 0, so
                      a V=1 access is translated under satp (Bare) instead of
                      vsatp/hgatp. The core wiring under test.
  FETCH_XLATE_OFF     the fetch translation stage is bypassed again, so a V=1
                      fetch uses the virtual PC as a physical address.
  NO_G_DATA           the data access's G-stage walk is skipped and its guest
                      physical address is returned as the host physical address.
  GUEST_CAUSE_OFF     a two-stage page fault keeps the page-fault class and is
                      not reported as a guest-page fault.
  HTVAL_ZERO          htval is never written with the faulting guest physical
                      address -- the Shtvala clause removed.
  NO_IMPLICIT_G       the implicit VS-level PTE reads are not G-stage translated.

Usage:
    python3 tools/run_v1_xlate_controls.py
    python3 tools/run_v1_xlate_controls.py --only HTVAL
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
CASE = "hypervisor.v1_translation"
PROFILE = "p3"

# (label, -D define, text the first MISMATCH must contain)
#
# Several controls name the same first check, and that is not a defect in the
# controls: a fault in the shared translation path surfaces at the *earliest*
# translated access, which is the V=1 fetch immediately after the SRET. With
# XL_V_IGNORED, NO_G_DATA and NO_IMPLICIT_G the code page never becomes
# reachable, so the data phase takes a trap before it can store -- the named
# check is "v1.data.traps" for all three. FETCH_XLATE_OFF is the one that does
# not trap: the fetch is drawn at the VA, the image has no word there, and the
# machine spins on a `jal x0,0`, so the store simply never happens and the check
# that names it is "v1.data.pa". Each still mutates the binary, exits 1 and
# fails on its named first mismatch.
CONTROLS = [
    ("XL_V_IGNORED", "MOSAIC_CORE_MUTANT_XL_V_IGNORED", "v1.data.traps"),
    ("FETCH_XLATE_OFF", "MOSAIC_CORE_MUTANT_FETCH_XLATE_OFF", "v1.data.pa"),
    ("NO_G_DATA", "MOSAIC_PTW2_MUTANT_NO_G_DATA", "v1.data.traps"),
    ("GUEST_CAUSE_OFF", "MOSAIC_PTW2_MUTANT_GUEST_CAUSE_OFF", "v1.gpf.load"),
    ("HTVAL_ZERO", "MOSAIC_PTW2_MUTANT_HTVAL_ZERO", "v1.gpf.load"),
    ("NO_IMPLICIT_G", "MOSAIC_PTW2_MUTANT_NO_IMPLICIT_G", "v1.data.traps"),
    ("HLVX_READ", "MOSAIC_H_EXEC_MUTANT_HLVX_READ", "h.guest.vs"),
    ("VU_VSATP_BYPASS", "MOSAIC_H_EXEC_MUTANT_VU_VSATP_BYPASS", "h.guest.vu"),
    ("SPVP_ALWAYS_VS", "MOSAIC_H_EXEC_MUTANT_SPVP_ALWAYS_VS", "h.guest.vu"),
    ("VM_V_LEGAL", "MOSAIC_H_EXEC_MUTANT_VM_V_LEGAL", "h.virtual"),
]


def sources(entry: dict) -> list:
    rtl = entry["rtl"]
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    listed = packages + rest + entry.get("sv", []) + entry.get("cpp", []) + \
        ["sim/common/sim_common.cpp"]
    return [os.path.join(REPO_ROOT, p) for p in listed]


def build(define, build_dir: str, entry: dict):
    """Build the case from a deleted directory; returns (binary, log)."""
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
    root = os.path.join(REPO_ROOT, "build", PROFILE, "v1_xlate_controls")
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
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        print(log[-2000:])
        return 1
    print("  baseline exit=%d RESULT PASS" % run.returncode)
    print()

    print("%-18s %-12s %-6s %s" % ("control", "sha256", "exit", "first failure"))
    print("-" * 100)
    failures = 0
    ran = 0
    for label, define, expected in CONTROLS:
        if args.only is not None and args.only not in label:
            continue
        ran += 1
        try:
            binary, _ = build(define, os.path.join(root, label), entry)
        except RuntimeError as exc:
            print("%-18s BUILD FAILED\n%s" % (label, exc))
            failures += 1
            continue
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
            status += " (binary identical to shipping)"
        if run.returncode == 0:
            status += " (exit 0: unobservable)"
        elif run.returncode != 1:
            status += " (exit %d)" % run.returncode
        if run.returncode == 1 and expected not in first:
            status += " (first mismatch does not name %r)" % expected
        print("%-18s %-12s %-6d %s" % (label, digest, run.returncode, status))
        print("    injects: %s" % define)
        print("    first:   %s" % (first or "(no MISMATCH line)"))
        if not (differs and caught):
            failures += 1

    print("-" * 100)
    if failures:
        print("%d of %d control(s) were not caught as required" % (failures, ran))
        return 1
    print("all %d controls mutate the binary, exit 1 and name the check they break "
          "on the first mismatch" % ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
