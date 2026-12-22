#!/usr/bin/env python3
"""Negative controls for CASE=hypervisor.two_stage (I-093, two-stage translation).

Each control builds the case once from an empty directory with one defect
injected, runs it, and requires the run to

  * exit 1,
  * print ``RESULT FAIL``, and
  * name the check it breaks on the *first* ``MISMATCH`` line.

The last is deliberately stricter than "the expected substring appears
somewhere in the log": a mutant is only evidence if the failure it produces is
the failure the control is about, and the first mismatch is the one the case
reports. The binary is also compared byte-for-byte against the shipping build,
so a control that changed nothing cannot be counted as caught.

The defects mirror the ways two-stage translation can be wrong:

  * NO_IMPLICIT_G      the VS-level page-table reads are not G-stage translated,
                       so the implicit accesses are served from raw guest
                       physical addresses
  * NO_G_DATA          the data access's G-stage walk is skipped, so a guest
                       physical address is returned as host physical
  * GUEST_CAUSE_OFF    a two-stage page fault keeps its page-fault class and is
                       not reported as a guest-page fault
  * HTVAL_ZERO         htval is never written with the faulting GPA, so Shtvala
                       is violated
  * G_CANONICAL_OFF    an out-of-range guest physical address is walked instead
                       of raising the Sv39x4 guest-page fault
  * G_ROOT_UNALIGNED   the Sv39x4 root PPN is not masked to its 16 KiB
                       alignment

Usage:
    python3 tools/run_two_stage_controls.py
    python3 tools/run_two_stage_controls.py --only NO_IMPLICIT_G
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
CASE = "hypervisor.two_stage"
PROFILE = "p3"

# (define, kind, fail mode, defect, text the first MISMATCH must contain)
MUTANTS = [
    (
        "MOSAIC_PTW2_MUTANT_NO_IMPLICIT_G",
        "rtl",
        "the VS-level page-table reads are not G-stage translated",
        "the S_VS_WAIT intercept is disabled, so a VS walker's PTE request is "
        "forwarded to the physical port at its raw guest physical address "
        "(0x4000_0000, which is not RAM). The two-stage-load scenario faults "
        "where it must translate, and its no-fault check fails first.",
        "two-stage-load",
    ),
    (
        "MOSAIC_PTW2_MUTANT_NO_G_DATA",
        "rtl",
        "the data access's G-stage walk is skipped",
        "hgatp paged is treated as Bare for the data path, so the guest "
        "physical address is returned as the host physical address and the "
        "cache never sees the supervisor address. The gstage-only scenario's "
        "physical-address check fails first.",
        "gstage-only",
    ),
    (
        "MOSAIC_PTW2_MUTANT_GUEST_CAUSE_OFF",
        "rtl",
        "a two-stage page fault is not reported as a guest-page fault",
        "the guest-cause mapping and the guest flag are removed, so a G-stage "
        "failure reads back as an ordinary page fault (class 12/13/15 with no "
        "guest indication) instead of 20/21/23. The gstage-data-fault "
        "cause-class check fails first.",
        "gstage-data-fault",
    ),
    (
        "MOSAIC_PTW2_MUTANT_HTVAL_ZERO",
        "rtl",
        "htval is never written with the faulting guest physical address",
        "the htval present term is removed, so every guest-page fault reports "
        "zero. Shtvala requires the faulting GPA, and the gstage-data-fault "
        "htval check fails first.",
        "gstage-data-fault",
    ),
    (
        "MOSAIC_PTW_MUTANT_G_CANONICAL_OFF",
        "rtl",
        "an out-of-range guest physical address is walked",
        "the Sv39x4 bits 63:41 test is dropped, so a guest physical address "
        "above the 41-bit space is walked. The out-of-range-GPA scenario then "
        "succeeds where the Sv39x4 guest-page fault is required, and its fault "
        "check fails first.",
        "gpa-out-of-range",
    ),
    (
        "MOSAIC_PTW_MUTANT_G_ROOT_UNALIGNED",
        "rtl",
        "the Sv39x4 root PPN is not aligned to 16 KiB",
        "the root PPN is taken unmasked, so a root page table that is not "
        "16 KiB aligned is walked from the wrong base. The hgatp-root-align "
        "scenario faults where it must translate.",
        "hgatp-root-align",
    ),
    (
        "MOSAIC_PTW2_MUTANT_VS_AS_GUEST",
        "rtl",
        "a VS-stage page fault is misclassified as a G-stage guest-page fault",
        "first-stage invalid PTEs use causes20/21/23 instead of ordinary12/13/15, "
        "preventing their normal guest exception delegation",
        "vsstage-fault-kind0/cause-class",
    ),
    (
        "MOSAIC_PTW_MUTANT_HLVX_PRIV_AS_FETCH",
        "rtl",
        "HLVX incorrectly receives instruction-fetch U-page exclusion",
        "the R/X permission selector is also used as the privilege access kind, "
        "so a legal VS HLVX load from an executable U page fails despite SUM=1",
        "hlvx-vs-u-sum/no-fault",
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
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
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
        print("no such case: %s" % CASE)
        return 2
    entry = registry[CASE]
    max_cycles = entry.get("max_cycles", 200000)

    root = os.path.join(REPO_ROOT, "build", PROFILE, "two_stage_controls")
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
