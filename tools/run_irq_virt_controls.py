#!/usr/bin/env python3
"""Negative controls for the hypervisor interrupt-virtualisation work (I-093).

Two cases are controlled:

  CASE=hypervisor.interrupt_virtualisation (this card's unit driver) -- four
  RTL mutants of mosaic_interrupt, one per rule the case exists to protect:
  the hie enable, the hideleg destination, the vsstatus.SIE gate, and the
  "never in M-mode" rule.

  CASE=hypervisor.csr_block (the H CSR block) -- six RTL mutants of the CSR
  side: the vsip/vsie alias, preservation of pending alias state, the mideleg
  read-only-one bits, VS-level cause translation, and guest-only time offsets.

Every control is built with the mutant define on the Verilator command line from
a *deleted* build directory, and must exit 1, print RESULT FAIL, and name the
check it breaks (the first failure line). A mutant whose binary is identical to
shipping is reported as MISS too: a control that cannot fail is not evidence.

The core-level retire-boundary half of the card
(MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED / MOSAIC_CORE_MUTANT_IRQ_PENDING_HALF_IGNORED)
is exercised through CASE=interrupt.* by the integration owner's twin; the
mutants live in mosaic_core.sv and are named there.

Usage:
    python3 tools/run_irq_virt_controls.py
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import config_check  # noqa: E402

REPO_ROOT = config_check.REPO_ROOT
PROFILE = "p3"

CASE_UNIT = "hypervisor.interrupt_virtualisation"
UNIT_TOP = "mosaic_interrupt_tb"
UNIT_SOURCES = [
    "rtl/core/mosaic_pkg.sv",
    "rtl/core/mosaic_interrupt.sv",
    "sim/tb/mosaic_interrupt_tb.sv",
    "sim/unit/tb_irq_virt.cpp",
]

CASE_CSR = "hypervisor.csr_block"
CSR_TOP = "mosaic_csr_tb"
CSR_SOURCES = [
    "rtl/core/mosaic_pkg.sv",
    "rtl/core/mosaic_csr.sv",
    "sim/tb/mosaic_csr_tb.sv",
    "sim/unit/tb_csr_h.cpp",
]

# (case, label, define, accepted substrings in the first failure line)
CONTROLS = [
    (CASE_UNIT, "HV_NO_HIE", "MOSAIC_INTERRUPT_MUTANT_HV_NO_HIE",
     ["hie-masked", "invariant"]),
    (CASE_UNIT, "HV_NO_HIDELEG", "MOSAIC_INTERRUPT_MUTANT_HV_NO_HIDELEG",
     ["vsstatus.SIE is clear", "V=0 in U-mode", "invariant"]),
    (CASE_UNIT, "HV_NO_VS_SIE", "MOSAIC_INTERRUPT_MUTANT_HV_NO_VS_SIE",
     ["vsstatus.SIE is clear", "invariant"]),
    (CASE_UNIT, "HV_IN_M", "MOSAIC_INTERRUPT_MUTANT_HV_IN_M",
     ["never offered in M-mode", "invariant"]),
    (CASE_CSR, "VSIE_NO_ALIAS", "MOSAIC_CSR_MUTANT_VSIE_NO_ALIAS",
     ["vsie aliases"]),
    (CASE_CSR, "MIDELEG_NOT_RO_ONE", "MOSAIC_CSR_MUTANT_MIDELEG_NOT_RO_ONE",
     ["mideleg bits 2/6/10 are read-only one", "read-only-one bits"]),
    (CASE_CSR, "VSCAUSE_NO_TRANSLATE", "MOSAIC_CSR_MUTANT_VSCAUSE_NO_TRANSLATE",
     ["translated VSTI cause"]),
    (CASE_CSR, "VSIP_HVIP_CLOBBER", "MOSAIC_CSR_MUTANT_VSIP_HVIP_CLOBBER",
     ["must not touch hvip while hideleg is clear", "must preserve hvip.VSEIP"]),
    (CASE_CSR, "TIME_OFFSET_IGNORED", "MOSAIC_CSR_MUTANT_TIME_OFFSET_IGNORED",
     ["VS time offset"]),
    (CASE_CSR, "TIME_OFFSET_IN_HOST", "MOSAIC_CSR_MUTANT_TIME_OFFSET_IN_HOST",
     ["M time offset"]),
]


def build(label: str, define, top: str, sources, case: str):
    build_dir = os.path.join(REPO_ROOT, "build", PROFILE, "irq_virt_controls",
                             case.replace(".", "_"), label)
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)
    binary = os.path.join(build_dir, "case")
    cmd = ["verilator", "--cc", "--exe", "--build", "-j", "0", "-O2",
           "-CFLAGS", "-O2 -std=c++17 -Wall", "--x-assign", "unique",
           "--x-initial", "unique", "--top-module", top,
           "-Mdir", os.path.join(build_dir, "obj_dir")]
    if define:
        cmd.append("-D" + define)
    cmd += ["-I" + os.path.join(REPO_ROOT, "build", PROFILE, "sim"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "core"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "common"),
            "-I" + os.path.join(REPO_ROOT, "build", PROFILE, "rtl"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "sim", "common"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "build", PROFILE, "sim"),
            "-o", binary]
    cmd += [os.path.join(REPO_ROOT, p) for p in sources]
    cmd.append(os.path.join(REPO_ROOT, "sim", "common", "sim_common.cpp"))
    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd) + "\n")
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed for %s\n%s" % (define or "shipping",
                                                        log[-4000:]))
    return binary


def first_failure(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("MISMATCH") or line.startswith("CHECK FAILED"):
            return line
    return ""


def run_case(label, define, top, sources, case):
    binary = build(label, define, top, sources, case)
    with open(binary, "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()[:12]
    out_dir = os.path.join(REPO_ROOT, "results", "unit",
                           case + ".control." + label)
    os.makedirs(out_dir, exist_ok=True)
    run = subprocess.run([binary, "--case", case, "--out", out_dir, "--seed", "1",
                          "--max-cycles", "200000"],
                         cwd=REPO_ROOT, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, timeout=600)
    log = run.stdout.decode("utf-8", "replace")
    with open(os.path.join(out_dir, "run.log"), "w") as handle:
        handle.write(log)
    return binary, digest, run.returncode, log


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    print("profile %s" % PROFILE)
    failures = 0
    shipping = {}
    for case, top, sources in ((CASE_UNIT, UNIT_TOP, UNIT_SOURCES),
                               (CASE_CSR, CSR_TOP, CSR_SOURCES)):
        print("building the shipping case %s from an empty directory..." % case)
        binary, _, rc, log = run_case("shipping", None, top, sources, case)
        shipping[case] = binary
        if rc != 0 or "RESULT PASS" not in log:
            print("BASELINE FAILED for %s" % case)
            print(log[-2000:])
            return 1
        print("  baseline exit=%d RESULT PASS" % rc)

    print()
    print("%-24s %-8s %-12s %-6s %s" %
          ("control", "case", "sha256", "exit", "status"))
    print("-" * 110)
    for case, label, define, accepted in CONTROLS:
        if args.only is not None and args.only not in label:
            continue
        top, sources = ((UNIT_TOP, UNIT_SOURCES) if case == CASE_UNIT
                        else (CSR_TOP, CSR_SOURCES))
        binary, digest, rc, log = run_case(label, define, top, sources, case)
        differs = subprocess.run(["cmp", "-s", shipping[case], binary]).returncode != 0
        first = first_failure(log)
        caught = (rc == 1 and "RESULT FAIL" in log and
                  any(sub in first for sub in accepted))
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical)"
        print("%-24s %-8s %-12s %-6d %s" %
              (label, case.split(".")[0], digest, rc, status))
        print("    injects: %s" % define)
        print("    first:   %s" % (first or "(no failure line)"))
        if not (differs and caught):
            failures += 1

    print("-" * 110)
    if failures:
        print("%d control(s) were not caught as required" % failures)
        return 1
    print("every control mutates the binary, exits 1 and names the check it breaks")
    return 0


if __name__ == "__main__":
    sys.exit(main())
