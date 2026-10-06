#!/usr/bin/env python3
"""Negative controls for CASE=h.exec_environment (I-093 H execution/environment).

Each control builds the direct H decision-table case once from an empty
directory with one defect injected into mosaic_h_exec.sv, runs it, and requires
the run to

  * exit 1,
  * print ``RESULT FAIL``, and
  * name the clause it breaks on the *first* ``MISMATCH`` line.

The driver is ordered so that every mutant breaks exactly one early named check
before any later check; the expected substring below is that check's name. The
binary is compared byte-for-byte against the shipping build, so a control that
changed nothing cannot be counted as caught.

The defects are the ways an H implementation can be plausible and wrong: the
V=1 virtual-instruction refusals, the U-mode HU rule, the TVM/VTVM split, the
VTSR/VTW intercepts, the VU supervisor rules, SPVP-driven privilege, vsatp
activity, HLVX execute permission, the menvcfg hierarchical zero, the guest CBO
enables and the HLV pointer-masking selection.

Usage:
    python3 tools/run_h_exec_controls.py
    python3 tools/run_h_exec_controls.py --only VTVM
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT
CASE = "h.exec_environment"
PROFILE = "p3"

# (define, kind, fail mode, defect, text the first MISMATCH must contain)
MUTANTS = [
    (
        "MOSAIC_H_EXEC_MUTANT_VM_V_LEGAL",
        "rtl",
        "HLV/HLVX/HSV execute when V=1",
        "the V=1 virtual-instruction refusal of the virtual-machine load/store "
        "instructions is dropped, so a guest runs a hypervisor access instead of "
        "raising cause 22",
        "hlv-v1-virtual",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_VM_HU_IGNORED",
        "rtl",
        "a U-mode HLV with HU=0 executes",
        "the hstatus.HU gate is dropped, so U-mode can use HLV/HLVX/HSV while "
        "HU=0 instead of raising an illegal instruction",
        "hlv-u-hu0-illegal",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_HFENCE_V_LEGAL",
        "rtl",
        "HFENCE.VVMA/GVMA execute when V=1",
        "the V=1 virtual-instruction refusal of HFENCE is dropped, so a guest "
        "executes a hypervisor fence instead of trapping",
        "hfence-vvma-v1-virtual",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_HFENCE_TVM_OFF",
        "rtl",
        "mstatus.TVM does not refuse HFENCE.GVMA in HS-mode",
        "the HFENCE.GVMA TVM intercept is removed while HFENCE.VVMA stays "
        "unaffected by TVM, so GVMA executes in HS-mode with TVM=1",
        "hfence-gvma-hs-tvm-illegal",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_VTVM_IGNORED",
        "rtl",
        "hstatus.VTVM does not intercept VS-mode satp/SFENCE",
        "the VTVM term is removed, so SFENCE.VMA, SINVAL.VMA and a satp access "
        "in VS-mode execute instead of raising cause 22",
        "fence-vs-vtvm-virtual",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_VTW_IGNORED",
        "rtl",
        "hstatus.VTW does not intercept VS-mode WFI",
        "the VTW term is removed, so a VS-mode WFI with VTW=1 halts instead of "
        "raising a virtual instruction",
        "wfi-vs-vtw-virtual",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_VTSR_IGNORED",
        "rtl",
        "hstatus.VTSR does not intercept VS-mode SRET",
        "the VTSR term is removed, so a VS-mode SRET with VTSR=1 returns "
        "instead of raising a virtual instruction",
        "sret-vs-vtsr-virtual",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_VU_SUPER_LEGAL",
        "rtl",
        "VU-mode SRET/WFI/SFENCE execute",
        "the VU-mode refused-supervisor-instruction rule is removed, so VU-mode "
        "SRET (and the other supervisor instructions) execute",
        "sret-vu-virtual",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_SPVP_ALWAYS_VS",
        "rtl",
        "HLV/HSV always use VS privilege",
        "the hstatus.SPVP selection is dropped and every guest access is treated "
        "as VS, so a VU access skips the U-permission rules",
        "guest-priv-spvp0",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_HLVX_READ",
        "rtl",
        "HLVX checks read instead of execute permission",
        "HLVX's execute-permission substitution is dropped, so a "
        "non-executable page satisfies it",
        "hlvx-exec-perm",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_HLV_PMM_IGNORED",
        "rtl",
        "HLV/HSV ignore the guest pointer-masking mode",
        "the PMM selection is tied to zero, so a guest's pointer masking is "
        "silently disabled for HLV/HSV",
        "hlv-pmm-vs-henvcfg",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_ENVCFG_NO_MGATE",
        "rtl",
        "henvcfg is not hierarchically zeroed by menvcfg",
        "the menvcfg gates are removed, so a guest sees Svpbmt/CBO enables "
        "M-mode never granted",
        "pbmte-vs-gated",
    ),
    (
        "MOSAIC_H_EXEC_MUTANT_CBO_NO_HGATE",
        "rtl",
        "guest CBO instructions are never intercepted",
        "the henvcfg CBO verdicts are forced to none, so VS/VU execute "
        "CBO.CLEAN/FLUSH/INVAL/ZERO regardless of the enables",
        "cbo-cf-vs-illegal-no-mgate",
    ),
]


def build(entry: dict, case_id: str, mutants: list, build_dir: str) -> str:
    """Build one configuration from an empty directory; returns the log."""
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
    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", PROFILE, "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "core")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", PROFILE, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", PROFILE, "sim")]
    for define, kind, _mode, _defect, _expected in mutants:
        if kind == "rtl":
            cmd += ["-D%s" % define]
        else:
            cmd += ["-CFLAGS", "-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, case_id)]
    cmd += sources

    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0:
        raise RuntimeError("build failed for %s\n%s" % (mutants, log))
    return log


def run_case(binary: str, out_dir: str, max_cycles: int) -> subprocess.CompletedProcess:
    os.makedirs(out_dir, exist_ok=True)
    return subprocess.run(
        [binary, "--case", CASE, "--out", out_dir, "--seed", "1",
         "--max-cycles", str(max_cycles)],
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def first_line(log: str, prefix: str) -> str:
    for line in log.splitlines():
        if line.startswith(prefix):
            return line
    return "(no %s line)" % prefix


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    if CASE not in registry:
        print("no such case: %s (register sim/tb/mosaic_h_exec_tb.sv + "
              "sim/unit/tb_h_exec.cpp first)" % CASE)
        return 2
    entry = registry[CASE]
    max_cycles = entry.get("max_cycles", 200000)

    root = os.path.join(REPO_ROOT, "build", PROFILE, "h_exec_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    build(entry, CASE, [], shipping_dir)
    shipping = os.path.join(shipping_dir, CASE)
    result = run_case(shipping, os.path.join(root, "out-shipping"), max_cycles)
    log = result.stdout.decode("utf-8", "replace")
    baseline_ok = result.returncode == 0 and "RESULT PASS" in log
    print("  baseline exit=%d %s" % (result.returncode, first_line(log, "RESULT ")))
    if not baseline_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        return 1

    print()
    print("%-42s %-7s %-5s %s" % ("mutant", "kind", "exit", "result"))
    print("-" * 112)
    failures = 0
    ran = 0
    for define, kind, mode, defect, expected in MUTANTS:
        if args.only is not None and args.only not in define:
            continue
        ran += 1
        mutant_dir = os.path.join(root, define)
        try:
            build(entry, CASE, [(define, kind, mode, defect, expected)], mutant_dir)
        except RuntimeError as error:
            print("%-42s %-7s BUILD FAILED" % (define, kind))
            print(error)
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, CASE)
        differs = subprocess.run(["cmp", "-s", shipping, mutant]).returncode != 0
        result = run_case(mutant, os.path.join(root, "out-" + define), max_cycles)
        mlog = result.stdout.decode("utf-8", "replace")
        first = first_line(mlog, "MISMATCH ")
        caught = (result.returncode == 1 and "RESULT FAIL" in mlog
                  and expected in first)
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical to shipping)"
        if result.returncode == 0:
            status += " (exit 0: unobservable)"
        elif result.returncode != 1:
            status += " (exit %d)" % result.returncode
        if result.returncode == 1 and expected not in first:
            status += " (first mismatch does not name %r)" % expected
        print("%-42s %-7s %-5d %s" % (define, kind, result.returncode, status))
        print("    fail mode: %s" % mode)
        print("    injects:   %s" % defect)
        print("    build:     %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_line(mlog, "RESULT "))
        print("    first:     %s" % first)
        if not (differs and caught):
            failures += 1

    print("-" * 112)
    if failures:
        print("%d of %d mutant(s) were not caught as required" % (failures, ran))
        return 1
    print("all %d mutants mutate the binary, exit 1 and name the check they break "
          "on the first mismatch" % ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
