#!/usr/bin/env python3
"""Negative controls for CASE=sscofpmf.count_overflow (work package I-093).

    python3 tools/run_sscofpmf_controls.py --profile p1

Each control is the shipping case built from a *deleted* build directory with
exactly one `-D` on the Verilator command line, and each must differ from the
shipping binary, exit exactly 1, and fail on the check the defect names.

The controls are the card's failure modes for Sscofpmf, the sip/sie defect this
case's own supervisor-view check found, and the retirement boundary:

  MOSAIC_CSR_MUTANT_OF_NOT_STICKY       OF follows the overflow pulse instead of
                                        latching, so it is not sticky
  MOSAIC_CSR_MUTANT_LCOFI_ON_WRITE      a software write to mhpmevent/mhpmcounter
                                        raises the request, which the spec forbids
  MOSAIC_CSR_MUTANT_LCOFI_WHEN_OF_SET   the request ignores the previous OF, so a
                                        second overflow re-requests
  MOSAIC_CSR_MUTANT_SCOUNTOVF_NO_GATE   scountovf ignores mcounteren in S-mode
  MOSAIC_CSR_MUTANT_SIP_NO_LCOFI        sip/sie hide bit 13 (the shipped defect:
                                        the view mask stopped at bit 9 while the
                                        write mask already carried bit 13)
  MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED  the younger-lane predicate drops the
                                        "becomes pending at this edge" half. A
                                        counter overflow is not a system macro,
                                        so no other half of the predicate can
                                        cover it: the instruction behind the
                                        overflow's edge now retires in that cycle
                                        and the trap is one instruction late.
  MOSAIC_CORE_MUTANT_IRQ_CSR_BOUNDARY_IGNORED  the whole younger-lane predicate is gone,
                                        with the same consequence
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
CASE = "sscofpmf.count_overflow"

CONTROLS = [
    (None, "-", "the shipping build: a control is only evidence if this passes",
     "RESULT PASS"),
    ("MOSAIC_CSR_MUTANT_OF_NOT_STICKY", "rtl/core/mosaic_csr.sv",
     "OF follows the overflow pulse instead of latching, so the sticky bit "
     "clears itself (the first check to notice is the OF read-back itself)",
     "the overflow set the OF bit"),
    ("MOSAIC_CSR_MUTANT_LCOFI_ON_WRITE", "rtl/core/mosaic_csr.sv",
     "a software write to an event selector or a counter raises a "
     "count-overflow request",
     "does not raise a count-overflow request"),
    ("MOSAIC_CSR_MUTANT_LCOFI_WHEN_OF_SET", "rtl/core/mosaic_csr.sv",
     "the request ignores whether OF was already set, so an overflow re-requests",
     "only when OF was previously zero"),
    ("MOSAIC_CSR_MUTANT_SCOUNTOVF_NO_GATE", "rtl/core/mosaic_csr.sv",
     "scountovf is not gated by mcounteren in S-mode, so S sees the OF bits "
     "with the gate closed",
     "reads as zero when mcounteren bit 3 is clear"),
    ("MOSAIC_CSR_MUTANT_SIP_NO_LCOFI", "rtl/core/mosaic_csr.sv",
     "the supervisor interrupt view stops at bit 9, so LCOFIP/LCOFIE are "
     "invisible in sip/sie (the shipped defect this case found)",
     "LCOFIP is visible in sip"),
    ("MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED", "rtl/core/mosaic_core.sv",
     "the younger-lane predicate drops its \"becomes pending at this edge\" half. A "
     "count overflow is not a system macro, so the older `sys_head && "
     "sys_csr_writes_q && |irq_pending_gate` half cannot cover it; the "
     "instruction behind the overflow's pending edge retires in that cycle and "
     "the trap is taken one instruction late",
     "exactly lane 0 retires at the edge"),
    ("MOSAIC_CORE_MUTANT_IRQ_CSR_BOUNDARY_IGNORED", "rtl/core/mosaic_core.sv",
     "the whole younger-lane retirement-boundary predicate is removed: same "
     "consequence, the instruction behind the overflow's pending edge retires "
     "in that cycle",
     "exactly lane 0 retires at the edge"),
    # The posted-store drain can overflow independently of ordinary ALU
    # retirement. The nonpending twin must publish a multi-lane ordinary prefix
    # at that edge; the pending run must hold every younger member. A missing
    # opportunity fails shipping and never excuses a surviving control.
]


def sources(entry: dict) -> list:
    rtl = entry["rtl"]
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    listed = packages + rest + entry.get("sv", []) + entry.get("cpp", []) + \
        ["sim/common/sim_common.cpp"]
    return [os.path.join(REPO_ROOT, p) for p in listed]


def build(profile: str, define, build_dir: str, entry: dict):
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
    cmd += ["-I" + os.path.join(REPO_ROOT, "build", profile, "sim"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "core"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "common"),
            "-I" + os.path.join(REPO_ROOT, "build", profile, "rtl"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "sim", "common"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "build", profile, "sim"),
            "-o", binary]
    cmd += sources(entry)
    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd) + "\n")
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed for %s\n%s" % (define or "shipping", log[-4000:]))
    return binary, log


def sha256_of(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def first_failure_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("MISMATCH ") or line.startswith("CHECK FAILED:"):
            return line.strip()
    return "(no failure line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p1",
                        help="the profile whose supervisor mode the case needs "
                             "(default p1)")
    parser.add_argument("--only", default=None,
                        help="run one control by define substring")
    args = parser.parse_args()

    with open(REGISTRY) as handle:
        entry = json.load(handle)["cases"][CASE]
    max_cycles = str(entry.get("max_cycles", 200000))
    seed = str(entry.get("seed", 1))

    print("profile %s, case %s" % (args.profile, CASE))
    print("%-42s %-12s %-5s %s" % ("control", "sha256", "exit", "first failure"))
    failures = 0
    shipping_hash = None
    for define, source, defect, expected in CONTROLS:
        if args.only is not None and define is not None and args.only not in define:
            continue
        name = define or "shipping"
        build_dir = os.path.join(REPO_ROOT, "build", args.profile,
                                 "sscofpmf_controls", name)
        try:
            binary, _ = build(args.profile, define, build_dir, entry)
        except RuntimeError as exc:
            print("%-42s BUILD FAILED\n%s" % (name, exc))
            failures += 1
            continue
        digest = sha256_of(binary)[:12]
        if define is None:
            shipping_hash = digest
        out_dir = os.path.join(REPO_ROOT, "results", "unit", CASE + ".control." + name)
        os.makedirs(out_dir, exist_ok=True)
        run = subprocess.run([binary, "--case", CASE, "--out", out_dir,
                              "--seed", seed, "--max-cycles", max_cycles],
                             cwd=REPO_ROOT, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=3600)
        log = run.stdout.decode("utf-8", "replace")
        with open(os.path.join(out_dir, "run.log"), "w") as handle:
            handle.write(log)
        if define is None:
            ok = run.returncode == 0 and "RESULT PASS" in log
            print("%-42s %-12s %-5d %s" % (name, digest, run.returncode,
                                           "baseline PASS" if ok else "BASELINE FAILED"))
        else:
            differs = shipping_hash is not None and digest != shipping_hash
            caught = run.returncode == 1 and expected in log
            ok = differs and caught
            print("%-42s %-12s %-5d %s" % (name, digest, run.returncode,
                                           "OK" if ok else "MISS"))
            print("    injects: %s (%s)" % (defect, source))
            print("    %s" % first_failure_line(log))
            if not differs:
                print("    the binary is identical to the shipping build")
            if run.returncode == 0:
                print("    exit 0: the defect is not observable by this case")
            elif run.returncode == 1 and not caught:
                print("    expected the first failure to contain %r" % expected)
        if not ok:
            failures += 1

    print()
    if failures:
        print("%d control(s) did not behave as the case requires" % failures)
        return 1
    print("all controls failed as required")
    return 0


if __name__ == "__main__":
    sys.exit(main())
