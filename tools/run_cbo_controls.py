#!/usr/bin/env python3
"""Negative controls for CASE=core.cbo_program (work package I-093, the
Zicbom/Zicbop/Zicboz cache-block group).

    python3 tools/run_cbo_controls.py [--profile p1] [--only CBO_ZERO]

Each control injects exactly one defect into the RTL, rebuilds the case from a
deleted build directory (so the binary is the mutant's, and the `-D` is on the
record next to it), runs it, and requires exit 1 with the named check in the
failure text. The defects are the four directions that matter for this group:

  * a reserved `cbo` encoding executes instead of being refused;
  * an invalidate behaves like a clean (the copy is kept and written back);
  * cbo.zero writes nothing;
  * a cache-block operation's address skips the pointer-masking transform;
  * a cache-block operation that is not block-aligned traps as misaligned.

A mutant that does not change the binary, does not exit 1, or exits 1 without
naming the check it breaks is reported as a MISS and fails the script.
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
CASE_ID = "core.cbo_program"

# (define, source file that defines it, defect, expected first-failure text)
MUTANTS = [
    (
        "MOSAIC_CORE_MUTANT_CBO_RESERVED_LEGAL",
        "rtl/core/backend/mosaic_core.sv",
        "every imm[4:0] on the CBO opcode is accepted, so a reserved encoding "
        "runs as cbo.zero instead of being refused as an illegal instruction",
        "cbo rs2=00011 (reserved) takes exactly one illegal-instruction exception",
    ),
    (
        "MOSAIC_CACHE_MUTANT_CBO_INVAL_AS_CLEAN",
        "rtl/core/lsu_cache/mosaic_cache.sv",
        "cbo.inval is performed as a clean: the modified copy is written back "
        "and KEPT, so it neither drops the line nor skips the write transfer",
        "ld x13, 8(x9)",
    ),
    (
        "MOSAIC_CACHE_MUTANT_CBO_ZERO_NOP",
        "rtl/core/lsu_cache/mosaic_cache.sv",
        "cbo.zero performs no store at all, so the block keeps the bytes it had",
        "ld x10, 0(x9)",
    ),
    (
        "MOSAIC_CORE_MUTANT_CBO_IGNORE_PMM",
        "rtl/core/backend/mosaic_core.sv",
        "a cache-block operation's effective address skips "
        "mosaic_pkg::pmm_data_addr, so a CBO on a tagged address names the "
        "tagged address -- an address in no region -- instead of the block the "
        "program meant",
        "every instruction retires, and nothing else",
    ),
    (
        "MOSAIC_LSU_MUTANT_CBO_TRAP_MISALIGN",
        "rtl/core/lsu_cache/mosaic_lsu_endpoint.sv",
        "a cache-block operation is checked for alignment like a load or store, "
        "so an address that is not block-aligned raises a misaligned exception "
        "instead of naming the block that contains it",
        "ld x15, 0(x14)",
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
    for define in defines:
        # The mutation is in the RTL, so the define goes to Verilator and not to
        # the generated C++.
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
    parser.add_argument("--profile", default="p1")
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    if CASE_ID not in registry:
        print("no such case: %s" % CASE_ID)
        return 2
    entry = registry[CASE_ID]
    max_cycles = entry.get("max_cycles", 200000)

    for define, source, _defect, _expected in MUTANTS:
        with open(os.path.join(REPO_ROOT, source)) as handle:
            text = handle.read()
        if text.count(define) < 1:
            print("FAIL: %s does not occur in %s" % (define, source))
            return 1

    root = os.path.join(REPO_ROOT, "build", args.profile, "cbo_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory (profile %s)..."
          % args.profile)
    build(entry, [], args.profile, shipping_dir)
    shipping = os.path.join(shipping_dir, CASE_ID)
    result = run_case(shipping, os.path.join(root, "out-shipping"), max_cycles)
    baseline_ok = result.returncode == 0 and b"RESULT PASS" in result.stdout
    print("  baseline exit=%d %s" % (
        result.returncode,
        first_result_line(result.stdout.decode("utf-8", "replace"))))
    if not baseline_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        return 1

    failures = 0
    print("shipping binary sha256: %s" % sha256_of(shipping))
    print()
    print("%-46s %-5s %s" % ("mutant", "exit", "result"))
    print("-" * 110)
    for define, _source, defect, expected in MUTANTS:
        if args.only is not None and args.only not in define:
            continue
        mutant_dir = os.path.join(root, define)
        try:
            build(entry, [define], args.profile, mutant_dir)
        except RuntimeError as error:
            print("%-46s BUILD FAILED" % define)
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
        print("%-46s %-5d %s" % (define, result.returncode, status))
        print("    injects: %s" % defect)
        print("    sha256:  %s" % mutant_hash)
        print("    build:   %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_result_line(log))
        print("    %s" % first_failure_line(log))
        if not (differs and caught):
            failures += 1

    print("-" * 110)
    if failures:
        print("%d mutant(s) were not caught as required" % failures)
        return 1
    print("all %d mutants mutate the binary, exit 1 and name the check they break"
          % (len(MUTANTS) if args.only is None else 1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
