#!/usr/bin/env python3
"""Negative controls for CASE=pointer_mask.supm_ssnpm (work package I-094).

    python3 tools/run_pointer_masking_controls.py --profile p3

The case proves the mandatory Supm/Ssnpm pointer-masking set: senvcfg.PMM
selects PMLEN, the data path transforms the effective address of an explicit
access, and the field is WARL over the PMLEN values this profile implements.

This script builds the shipping case and each control from its own *empty*
directory, and requires, for every control:

  * a binary that differs from the shipping binary (`cmp -s` + sha256),
  * exit status exactly 1,
  * the expected first-failure text in the run log,

exactly as tools/run_zihpm_controls.py does for pmu.zihpm_counts.

The two RTL controls re-inject the two failure modes the card names: a data path
that ignores the field (masks when disabled is fine, but never when enabled),
and one that masks unconditionally (masks when it should not). The CSR control
removes the WARL canonicalisation, so a reserved PMM reads back as written.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT
CASE_ID = "pointer_mask.supm_ssnpm"

# (define, kind, source, defect, expected first-failure text)
MUTANTS = [
    (
        "MOSAIC_CORE_MUTANT_PMM_IGNORE",
        "rtl",
        "rtl/common/mosaic_pkg.sv",
        "the shared ignore rule is disabled, so the enabled case's tagged load "
        "is not transformed: it stays outside the PMP-allowed RAM and faults, "
        "instead of reaching the masked word",
        "PMM=10 masks the tagged effective address into RAM",
    ),
    (
        "MOSAIC_CORE_MUTANT_PMM_ALWAYS",
        "rtl",
        "rtl/common/mosaic_pkg.sv",
        "the shared ignore rule transforms every address regardless of PMM and "
        "privilege, so the disabled case's tagged address is masked into RAM and "
        "stops faulting",
        "PMM=00 leaves the tagged address alone so the access faults",
    ),
    (
        "MOSAIC_CORE_MUTANT_PMM_VEC_IGNORE",
        "rtl",
        "rtl/core/backend/mosaic_core.sv",
        "only the vector LSU is handed PMM=00, so the scalar scenarios pass and "
        "the vector load's tagged base is not transformed -- the vector scenario "
        "is the first to fail",
        "PMM=10 masks a vector load's tagged effective address",
    ),
    (
        "MOSAIC_CSR_MUTANT_PMM_NO_WARL",
        "rtl",
        "rtl/core/backend/mosaic_csr.sv",
        "senvcfg.PMM accepts the reserved 01 and the unimplemented PMLEN=16 "
        "encoding 11, so a write reads back an undefined PMM",
        "writing PMM=11 (PMLEN=16, unimplemented) reads back disabled",
    ),
]


def build(entry: dict, defines: list, profile: str, build_dir: str) -> str:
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
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    for define, kind, _source, _defect, _expected in MUTANTS:
        if define not in defines:
            continue
        if kind == "driver":
            cmd += ["-CFLAGS", "-D%s" % define]
        else:
            cmd += ["-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, CASE_ID)]
    cmd += sources

    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0:
        raise RuntimeError("build failed for %s\n%s" % (defines, log))
    return log


def run_case(binary: str, out_dir: str, max_cycles: int):
    os.makedirs(out_dir, exist_ok=True)
    return subprocess.run(
        [binary, "--case", CASE_ID, "--out", out_dir, "--seed", "1",
         "--max-cycles", str(max_cycles)],
        cwd=REPO_ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )


def sha256_of(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def first_result_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("RESULT "):
            return line
    return "(no RESULT line)"


def first_failure_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("MISMATCH ") or line.startswith("CHECK FAILED:"):
            return line
    return "(no failure line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p3")
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    if CASE_ID not in registry:
        print("no such case: %s" % CASE_ID)
        return 2
    entry = registry[CASE_ID]
    max_cycles = entry.get("max_cycles", 400000)

    for define, _kind, source, _defect, _expected in MUTANTS:
        path = os.path.join(REPO_ROOT, source)
        with open(path) as handle:
            text = handle.read()
        if text.count(define) < 1:
            print("FAIL: %s does not occur in %s" % (define, source))
            return 1

    root = os.path.join(REPO_ROOT, "build", args.profile, "pointer_masking_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    build(entry, [], args.profile, shipping_dir)
    shipping = os.path.join(shipping_dir, CASE_ID)
    result = run_case(shipping, os.path.join(root, "out-shipping"), max_cycles)
    baseline_ok = result.returncode == 0 and b"RESULT PASS" in result.stdout
    print("  baseline exit=%d %s" % (
        result.returncode, first_result_line(result.stdout.decode("utf-8", "replace"))))
    if not baseline_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        return 1

    failures = 0
    print("shipping binary sha256: %s" % sha256_of(shipping))
    print()
    print("%-40s %-5s %s" % ("mutant", "exit", "result"))
    print("-" * 110)
    for define, kind, _source, defect, expected in MUTANTS:
        if args.only is not None and args.only not in define:
            continue
        mutant_dir = os.path.join(root, define)
        try:
            build(entry, [define], args.profile, mutant_dir)
        except RuntimeError as error:
            print("%-40s BUILD FAILED" % define)
            print(error)
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, CASE_ID)
        differs = subprocess.run(["cmp", "-s", shipping, mutant]).returncode != 0
        mutant_hash = sha256_of(mutant)
        result = run_case(mutant, os.path.join(root, "out-" + define), max_cycles)
        log = result.stdout.decode("utf-8", "replace")
        caught = result.returncode == 1 and expected in log
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical to shipping)"
        if result.returncode == 0:
            status += " (exit 0: unobservable or no check can fail)"
        elif result.returncode != 1:
            status += " (exit %d)" % result.returncode
        if result.returncode == 1 and not caught:
            status += " (expected %r)" % expected
        print("%-40s %-5d %s" % (define, result.returncode, status))
        print("    kind:   %s" % kind)
        print("    injects: %s" % defect)
        print("    sha256:  %s" % mutant_hash)
        print("    build:   %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_failure_line(log))
        if not (differs and caught):
            failures += 1

    print("-" * 110)
    if failures:
        print("%d control(s) did not fail as required" % failures)
        return 1
    print("all %d control(s) failed as required" % len(MUTANTS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
