#!/usr/bin/env python3
"""Negative controls for the I-093 floating-point scalar slice.

CASE=core.zfhmin_program claims that the half-precision data transfer and
conversion instructions (flh/fsh, fmv.x.h/fmv.h.x, fcvt.s.h/h.s/d.h/h.d)
execute through the integrated core with the ISA's NaN-boxing, sign-extension
and single-rounding rules, and that every reserved encoding of those forms is
refused. CASE=core.zfa_program makes the analogous claim for the Zfa additions
(fli, fminm/fmaxm, fround/froundnx, fcvtmod.w.d, fleq/fltq) and for the two
RV32-only Zfa encodings that are reserved on RV64.

A claim like that is evidence only if the defects it excludes would be caught,
so this tool rebuilds one case with exactly one defect injected through a
`-DMOSAIC_*_MUTANT_*` define -- from an empty build directory, so a mutant can
never reuse the shipping object files -- and runs it. Every mutant must:

  * build cleanly into its own directory, with its `-D` on the recorded command
    line (`build_command.txt` next to the binary);
  * produce a binary that differs from the shipping one (`cmp`);
  * exit 1, with the named check the mutation breaks as the first failure.

The shipping build is built and run first, from an empty directory: mutants mean
nothing if the case does not pass in the first place.

Usage: run_zfa_controls.py [--profile p2] [--case core.zfa_program] [--only SUB]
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

# (define, source file, defect, expected first-failure text), keyed by case.
MUTANTS = {
    "core.zfhmin_program": [
        (
            "MOSAIC_FPU_MUTANT_FMV_X_H_NOEXT",
            "rtl/core/mosaic_fpu.sv",
            "fmv.x.h zero-extends instead of sign-extending, so a negative half "
            "loses its sign",
            "fmv.x.h x10, f2",
        ),
        (
            "MOSAIC_FPU_MUTANT_CVT_H_ALWAYS_RNE",
            "rtl/core/mosaic_fpu.sv",
            "the narrowing half conversion ignores the instruction's rm field "
            "and always rounds to nearest-ties-to-even",
            "fcvt.h.s f3, f21, rup",
        ),
        (
            "MOSAIC_CORE_MUTANT_FP_HALF_NOBOX",
            "rtl/core/mosaic_core.sv",
            "an flh's 16-bit result is not NaN-boxed, so the f-register holds a "
            "value the register-file rule itself reads back as a half NaN",
            "flh f1, 0(x9)",
        ),
        (
            "MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL",
            "rtl/core/mosaic_core.sv",
            "the reserved rounding modes 101/110 are accepted, so a form whose "
            "rm field names one executes instead of being refused",
            "fcvt.s.h rm=101",
        ),
    ],
    "core.zfa_program": [
        (
            "MOSAIC_FPU_MUTANT_FLEQ_SIGNALLING",
            "rtl/core/mosaic_fpu.sv",
            "fleq/fltq raise NV for *any* NaN operand, the way fle/flt do, "
            "instead of only for a signalling NaN",
            "after fleq.s x25, qNaN, 1.0",
        ),
        (
            "MOSAIC_FPU_MUTANT_FMINM_NAN",
            "rtl/core/mosaic_fpu.sv",
            "fminm/fmaxm return the non-NaN operand when one input is NaN, "
            "exactly like fmin/fmax, instead of the canonical NaN",
            "fminm.s f23, qNaN, 1.0",
        ),
        (
            "MOSAIC_FPU_MUTANT_MINM_ZERO_SIGN",
            "rtl/core/mosaic_fpu.sv",
            "the signed-zero rule of fminm/fmaxm is swapped, so fminm(+0,-0) "
            "returns +0 and fmaxm returns -0",
            "fminm.s f27, +0, -0",
        ),
        (
            "MOSAIC_FPU_MUTANT_FLI_WRONG",
            "rtl/core/mosaic_fpu.sv",
            "fli.s entry 9 is the wrong constant (0.375 for 0.3125)",
            "fli.s f3, 0.3125",
        ),
        (
            "MOSAIC_FPU_MUTANT_CVTMOD_SATURATE",
            "rtl/core/mosaic_fpu.sv",
            "fcvtmod.w.d saturates like fcvt.w.d instead of taking the low 32 "
            "bits of the unbounded result",
            "fcvtmod.w.d x10, 2^31",
        ),
        (
            "MOSAIC_FPU_MUTANT_ROUND_NX",
            "rtl/core/mosaic_fpu.sv",
            "fround sets NX whenever the input was inexact, exactly like "
            "froundnx, instead of never",
            "after fround.s f8, 1.5, rne",
        ),
        (
            "MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL",
            "rtl/core/mosaic_core.sv",
            "the reserved rounding modes 101/110 are accepted, so fround.s with "
            "rm=101 executes instead of being refused",
            "fround.s rm=101",
        ),
    ],
}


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
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "core")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    for define in defines:
        # The mutation is in the RTL, so the define goes to Verilator and not to
        # the generated C++.
        cmd += ["-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, entry["_case_id"])]
    cmd += sources

    # The directory was deleted above, so this build cannot reuse a shipping
    # object; the command is written next to it so a mutant's `-D` is on the
    # record for whoever reads the evidence later.
    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0:
        raise RuntimeError("build failed for %s\n%s" % (defines, log))
    return log


def run_case(binary: str, case_id: str, out_dir: str, max_cycles: int):
    os.makedirs(out_dir, exist_ok=True)
    return subprocess.run(
        [binary, "--case", case_id, "--out", out_dir, "--seed", "1",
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


def run_one(case_id: str, mutants: list, profile: str, only: str) -> int:
    registry = run_unit.load_registry()["cases"]
    if case_id not in registry:
        print("no such case: %s" % case_id)
        return 2
    entry = dict(registry[case_id])
    entry["_case_id"] = case_id
    max_cycles = entry.get("max_cycles", 200000)

    # The mutation must exist in the source before it is claimed to have been
    # built: a `-D` that no `ifdef` reads would build a shipping binary under a
    # mutant's name.
    for define, source_rel, _defect, _expected in mutants:
        with open(os.path.join(REPO_ROOT, source_rel)) as handle:
            if define not in handle.read():
                print("FAIL: %s does not occur in %s" % (define, source_rel))
                return 1

    root = os.path.join(REPO_ROOT, "build", profile, "zfa_controls", case_id)
    shipping_dir = os.path.join(root, "shipping")
    print("== %s (profile %s) ==" % (case_id, profile))
    print("building the shipping case from an empty directory...")
    build(entry, [], profile, shipping_dir)
    shipping = os.path.join(shipping_dir, case_id)
    result = run_case(shipping, case_id, os.path.join(root, "out-shipping"), max_cycles)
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
    print("%-44s %-5s %s" % ("mutant", "exit", "result"))
    print("-" * 110)
    for define, _source_rel, defect, expected in mutants:
        if only is not None and only not in define:
            continue
        mutant_dir = os.path.join(root, define)
        try:
            build(entry, [define], profile, mutant_dir)
        except RuntimeError as error:
            print("%-44s BUILD FAILED" % define)
            print(error)
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, case_id)
        differs = subprocess.run(["cmp", "-s", shipping, mutant]).returncode != 0
        result = run_case(mutant, case_id, os.path.join(root, "out-" + define), max_cycles)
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
        print("%-44s %-5d %s" % (define, result.returncode, status))
        print("    injects: %s" % defect)
        print("    sha256:  %s" % sha256_of(mutant))
        print("    build:   %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_failure_line(log))
        if not (differs and caught):
            failures += 1

    print("-" * 110)
    if failures:
        print("%d mutant(s) were not caught as required" % failures)
        return 1
    print("all mutants mutate the binary, exit 1 and name the check they break")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p2")
    parser.add_argument("--case", default=None,
                        help="one case id, or omit for both")
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    cases = [args.case] if args.case else list(MUTANTS)
    status = 0
    for case_id in cases:
        if case_id not in MUTANTS:
            print("no mutants for %s" % case_id)
            return 2
        if run_one(case_id, MUTANTS[case_id], args.profile, args.only) != 0:
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main())
