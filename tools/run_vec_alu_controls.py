#!/usr/bin/env python3
"""Negative controls for CASE=rvv.integer_mask_permute (work package I-054).

The case claims that the vector integer/mask/permute/reduction unit implements
each declared family over the whole SEW x LMUL scope, that saturation clamps at
the signed/unsigned boundary, that a widening form reads its source at the
source's own width, that a permute orders elements by index, that a masked-off
element neither traps nor accesses, and that a reduction folds its sources in
the declared ascending order. A claim like that is evidence only if the defect
it excludes would be caught, so this tool rebuilds the case with exactly one
defect injected through a `-D` define -- from an empty build directory, so a
mutant can never reuse the shipping object files -- and runs it. Every mutant
must:

  * build cleanly into its own directory, with its `-D` on the recorded command
    line (`build_command.txt` next to the binary);
  * produce a binary that differs from the shipping one (`cmp`), so a stale
    build cannot masquerade as a mutant;
  * exit 1, and its log must contain the named check the mutation breaks.

The shipping build is built and run first, from an empty directory: mutants mean
nothing if the case does not pass in the first place.

Usage: run_vec_alu_controls.py [--only SUBSTRING] [--profile p0]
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
CASE_ID = "rvv.integer_mask_permute"

# Each mutant: the define, the source file that must read it, the defect it
# injects, and the text the failing check must contain.
MUTANTS = [
    (
        "MOSAIC_VEC_ALU_MUTANT_AGNOSTIC_SOURCE_WIDTH",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a widening masked/tail agnostic element receives ones only across the "
        "source SEW instead of across the destination's doubled EEW",
        "wide-agnostic",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_SLIDE1UP_VSTART",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a restarted slide1up inserts its scalar at vstart instead of reading "
        "the preceding source element; the scalar belongs only at element zero",
        "slide1up-vstart",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_SAT_WRAP",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a saturating add/sub/clip wraps at the element boundary instead of "
        "clamping, so vxsat is never set and the value is the wrapped one",
        "sat-boundary",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_WIDE_WIDTH",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a widening form zero-extends both sources, so vwadd/vwsub lose the "
        "sign of a negative source -- the wrong element width is read",
        "wide-width",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_PERMUTE_ORDER",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a permute scales the element index by LMUL, so elements are ordered "
        "by the register grouping instead of by index",
        "permute-order",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_MASKED_ACCESS",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a masked-off element still issues its source access, so an element "
        "the mask disables reads -- and can fault on -- the register file",
        "masked-off",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_REDUCE_ORDER",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a reduction folds the source elements in descending order, so the "
        "declared ascending reduction order is not the one implemented",
        "reduce-order",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_NARROW_TRUNCATE",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a narrowing form masks its 2*SEW source to SEW before the operation, "
        "so the wide bits the form defines are never consumed",
        "wide-width narrow",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_WIDE_SOURCE_TRUNCATE",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "a widening .w operation drops the upper half of its already-wide vs2",
        "wide-source",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_WIDE_NARROW_SIGN",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "signed widening .w operations zero-extend the narrow operand",
        "wide-source",
    ),
    (
        "MOSAIC_VEC_ALU_MUTANT_WIDE_SOURCE_EEW_NARROW",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "the packet reads widening .w source2 at SEW/LMUL instead of double width",
        "wide-source",
    ),
]


def build(entry: dict, profile: str, defines: list, build_dir: str) -> str:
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
        # The mutation is in the RTL, so the define goes to Verilator, not to the
        # generated C++.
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
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def sha256_of(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def first_failure(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("CHECK FAILED"):
            return line
    for line in log.splitlines():
        if line.startswith("RESULT"):
            return line
    return "(no CHECK FAILED or RESULT line)"


def first_result_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("RESULT "):
            return line
    return "(no RESULT line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    parser.add_argument("--profile", default="p0")
    args = parser.parse_args()
    selected = [cell for cell in MUTANTS if args.only is None or args.only in cell[0]]
    if not selected:
        parser.error("--only matches no control; an empty campaign cannot pass")

    registry = run_unit.load_registry()["cases"]
    if CASE_ID not in registry:
        print("no such case: %s" % CASE_ID)
        return 2
    entry = registry[CASE_ID]
    max_cycles = entry.get("max_cycles", 200000)

    # The mutation must exist in the source before it is claimed to have been
    # built: a `-D` that no `ifdef` reads would build a shipping binary under a
    # mutant's name.
    for define, source_rel, _defect, _expected in MUTANTS:
        source = os.path.join(REPO_ROOT, source_rel)
        if source_rel not in entry.get("rtl", []):
            print("FAIL: %s is not in the case's RTL list" % source_rel)
            return 1
        with open(source) as handle:
            if define not in handle.read():
                print("FAIL: %s does not occur in %s" % (define, source))
                return 1

    root = os.path.join(REPO_ROOT, "build", args.profile, "vec_alu_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory (profile %s)..." % args.profile)
    build(entry, args.profile, [], shipping_dir)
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
    print("%-42s %-5s %s" % ("mutant", "exit", "result"))
    print("-" * 118)
    for define, _source_rel, defect, expected in selected:
        mutant_dir = os.path.join(root, define)
        try:
            build(entry, args.profile, [define], mutant_dir)
        except RuntimeError as error:
            print("%-42s BUILD FAILED" % define)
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
        print("%-42s %-5d %s" % (define, result.returncode, status))
        print("    injects: %s" % defect)
        print("    sha256:  %s" % mutant_hash)
        print("    build:   %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_failure(log))
        if not (differs and caught):
            failures += 1

    print("-" * 118)
    if failures:
        print("%d mutant(s) were not caught as required" % failures)
        return 1
    print("all %d mutants mutate the binary, exit 1 and name the check they break"
          % len(selected))
    return 0


if __name__ == "__main__":
    sys.exit(main())
