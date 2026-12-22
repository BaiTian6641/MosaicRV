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
    line (`build_command.txt` next to the binary and in the JSON record);
  * produce a binary that differs from the shipping one;
  * exit 1 with `RESULT FAIL <case>` and the named check as the FIRST failure.

A generic timeout or an aggregate failure (exit status other than 1, no
matching RESULT line, or the expected check not being the first failure) is a
MISS, never evidence. Each cell records the build command, the exact
define-token presence in its named source, design/source hashes taken at
compile time, and an after-run re-check that the inputs did not change, so the
JSON binds the observed behavior to the sources that were actually compiled.

The shipping build is built and run first, from an empty directory: mutants
mean nothing if the case does not pass in the first place.

Usage: run_zfa_controls.py [--profile p2] [--case core.zfa_program] [--only SUB]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402
from mosaic import build_identity  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT

# (define, source file, defect, expected first-failure text), keyed by case.
MUTANTS = {
    "core.zfhmin_program": [
        (
            "MOSAIC_FPU_MUTANT_FMV_X_H_NOEXT",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "fmv.x.h zero-extends instead of sign-extending, so a negative half "
            "loses its sign",
            "fmv.x.h x10, f2",
        ),
        (
            "MOSAIC_FPU_MUTANT_CVT_H_ALWAYS_RNE",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "the narrowing half conversion ignores the instruction's rm field "
            "and always rounds to nearest-ties-to-even",
            "fcvt.h.s f3, f21, rup",
        ),
        (
            "MOSAIC_CORE_MUTANT_FP_HALF_NOBOX",
            "rtl/core/backend/mosaic_core.sv",
            "an flh's 16-bit result is not NaN-boxed, so the f-register holds a "
            "value the register-file rule itself reads back as a half NaN",
            "flh f1, 0(x9)",
        ),
        (
            "MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL",
            "rtl/core/backend/mosaic_core.sv",
            "the reserved rounding modes 101/110 are accepted, so a form whose "
            "rm field names one executes instead of being refused",
            "fcvt.s.h rm=101",
        ),
    ],
    "core.zfa_program": [
        (
            "MOSAIC_FPU_MUTANT_FLEQ_SIGNALLING",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "fleq/fltq raise NV for *any* NaN operand, the way fle/flt do, "
            "instead of only for a signalling NaN",
            "after fleq.s x25, qNaN, 1.0",
        ),
        (
            "MOSAIC_FPU_MUTANT_FMINM_NAN",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "fminm/fmaxm return the non-NaN operand when one input is NaN, "
            "exactly like fmin/fmax, instead of the canonical NaN",
            "fminm.s f23, qNaN, 1.0",
        ),
        (
            "MOSAIC_FPU_MUTANT_MINM_ZERO_SIGN",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "the signed-zero rule of fminm/fmaxm is swapped, so fminm(+0,-0) "
            "returns +0 and fmaxm returns -0",
            "fminm.s f27, +0, -0",
        ),
        (
            "MOSAIC_FPU_MUTANT_FLI_WRONG",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "fli.s entry 9 is the wrong constant (0.375 for 0.3125)",
            "fli.s f3, 0.3125",
        ),
        (
            "MOSAIC_FPU_MUTANT_CVTMOD_SATURATE",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "fcvtmod.w.d saturates like fcvt.w.d instead of taking the low 32 "
            "bits of the unbounded result",
            "fcvtmod.w.d x10, 2^31",
        ),
        (
            "MOSAIC_FPU_MUTANT_ROUND_NX",
            "rtl/core/fpu_vpu/mosaic_fpu.sv",
            "fround sets NX whenever the input was inexact, exactly like "
            "froundnx, instead of never",
            "after fround.s f8, 1.5, rne",
        ),
        (
            "MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL",
            "rtl/core/backend/mosaic_core.sv",
            "the reserved rounding modes 101/110 are accepted, so fround.s with "
            "rm=101 executes instead of being refused",
            "fround.s rm=101",
        ),
    ],
}

# A run that produces no verdict within this budget is a timeout, and a timeout
# is never evidence of anything except that the harness stopped waiting.
RUN_TIMEOUT_S = 1800


def _define_presence(define: str, source_rel: str) -> dict:
    """Exact token presence of `define` in the named source, with the
    offending lines. A substring of a longer identifier does not count."""
    pattern = re.compile(r"\b%s\b" % re.escape(define))
    lines = []
    try:
        with open(os.path.join(REPO_ROOT, source_rel)) as handle:
            for number, line in enumerate(handle, start=1):
                if pattern.search(line):
                    lines.append({"line": number, "text": line.rstrip("\n")})
    except OSError:
        return {"present": False, "readable": False, "lines": []}
    return {"present": bool(lines), "readable": True, "lines": lines}


def _case_sources(entry: dict) -> list:
    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    return [
        os.path.join(REPO_ROOT, p)
        for p in (packages + rest + entry.get("sv", []) + entry.get("cpp", [])
                  + run_unit.SHARED_CPP)
    ]


def _verilator_command(entry: dict, defines: list, profile: str,
                       build_dir: str, binary: str) -> list:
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
    cmd += ["-o", binary]
    cmd += _case_sources(entry)
    return cmd


def run_cell(case_id: str, entry: dict, defines: list, profile: str,
             expected: str | None, source_rel: str | None, defect: str | None) -> dict:
    """Build one configuration from an empty directory, run it, and return the
    full provenance record. `defines` is empty for the shipping cell."""
    run_unit.enforce_acceptance_stop(case_id, entry)
    label = defines[0] if defines else "shipping"
    build_dir = os.path.join(REPO_ROOT, "build", profile, "zfa_controls",
                             case_id, label)
    out_dir = os.path.join(REPO_ROOT, "results", "controls", "zfa_core",
                           case_id, "out-" + label)
    binary = os.path.join(build_dir, case_id)

    # Identity is captured BEFORE verilator runs so a result can never
    # attribute a binary to sources newer than the compile.
    identity = build_identity.design_description(REPO_ROOT, profile)
    source_ids = build_identity.case_source_hashes(REPO_ROOT, entry,
                                                   run_unit.SHARED_CPP)

    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)
    # The directory was deleted above, so this build cannot reuse a shipping
    # object; the command is written next to it so a mutant's `-D` is on the
    # record for whoever reads the evidence later.
    command = _verilator_command(entry, defines, profile, build_dir, binary)
    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(command))

    record = {
        "label": label,
        "case": case_id,
        "profile": profile,
        "defines": list(defines),
        "build_command": command,
        "design_build_id": build_identity.description_id(identity),
        "source_sha256": source_ids,
        "run_timeout_s": RUN_TIMEOUT_S,
    }
    if defines:
        record["define_source"] = source_rel
        record["define_presence"] = _define_presence(defines[0], source_rel)
        record["defect"] = defect
        record["expected_first_failure"] = expected

    compile_run = run_unit.run(command)
    log = compile_run.stdout.decode("utf-8", "replace")
    with open(os.path.join(build_dir, "build.log"), "w") as handle:
        handle.write(log)
    record["build_exit"] = compile_run.returncode
    if compile_run.returncode != 0:
        record["accepted"] = False
        record["miss_reason"] = "build failed"
        return record

    record["binary_sha256"] = _sha256_of(binary)

    max_cycles = entry.get("max_cycles", 200000)
    os.makedirs(out_dir, exist_ok=True)
    run_cmd = [binary, "--case", case_id, "--out", out_dir, "--seed", "1",
               "--max-cycles", str(max_cycles)]
    record["run_command"] = run_cmd
    timed_out = False
    try:
        result = subprocess.run(run_cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT,
                                timeout=RUN_TIMEOUT_S)
        run_log = result.stdout.decode("utf-8", "replace")
        record["observed_exit"] = result.returncode
    except subprocess.TimeoutExpired as exc:
        timed_out = True
        run_log = (exc.stdout or b"").decode("utf-8", "replace")
        record["observed_exit"] = None
        record["timed_out"] = True
    with open(os.path.join(out_dir, "run.log"), "w") as handle:
        handle.write(run_log)
    record["first_failed_check"] = first_failure_line(run_log)
    record["result_line"] = first_result_line(run_log)
    record["matching_result"] = next(
        (line for line in run_log.splitlines()
         if line.startswith("RESULT ") and line.split()[2:3] == [case_id]), "")
    record["inputs_unchanged"] = (
        identity == build_identity.design_description(REPO_ROOT, profile)
        and source_ids == build_identity.case_source_hashes(
            REPO_ROOT, entry, run_unit.SHARED_CPP))
    record["accepted"] = _accepted(record, shipping=not defines, timed_out=timed_out)
    return record


def _accepted(record: dict, shipping: bool, timed_out: bool) -> bool:
    """Acceptance for one cell. A generic timeout or aggregate failure is a
    MISS; only an exact exit status with the case's own RESULT line counts,
    and only the intended first semantic failure is evidence."""
    if timed_out:
        record["miss_reason"] = "timeout: no verdict within the budget"
        return False
    if not record.get("inputs_unchanged"):
        record["miss_reason"] = "inputs changed during the run; record is stale"
        return False
    want_exit = 0 if shipping else 1
    want_verdict = "RESULT PASS" if shipping else "RESULT FAIL"
    if record.get("observed_exit") != want_exit:
        record["miss_reason"] = "exit %s, expected %d" % (
            record.get("observed_exit"), want_exit)
        return False
    if not record.get("matching_result", "").startswith(want_verdict + " "):
        record["miss_reason"] = "no %s result for this case" % want_verdict
        return False
    if not shipping:
        if record.get("first_failed_check", "").startswith("(no failure line)"):
            record["miss_reason"] = "exit 1 without any recorded failure"
            return False
        if record.get("expected_first_failure") not in record.get("first_failed_check", ""):
            record["miss_reason"] = "first failure is not the intended check"
            return False
    return True


def _sha256_of(path: str) -> str:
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

    # The mutation must exist in the source before it is claimed to have been
    # built: a `-D` that no `ifdef` reads would build a shipping binary under a
    # mutant's name. Checked as an exact preprocessor token, and reported per
    # mutant in the JSON summary.
    for define, source_rel, _defect, _expected in mutants:
        presence = _define_presence(define, source_rel)
        if not presence["present"] or not presence["readable"]:
            print("FAIL: %s does not occur in %s" % (define, source_rel))
            return 1

    selected = [m for m in mutants
                if only is None or only in m[0]]

    root = os.path.join(REPO_ROOT, "results", "controls", "zfa_core", case_id)
    os.makedirs(root, exist_ok=True)
    print("== %s (profile %s) ==" % (case_id, profile))
    print("building the shipping case from an empty directory...")
    shipping = run_cell(case_id, entry, [], profile, None, None, None)
    print("  baseline exit=%s %s" % (
        shipping.get("observed_exit"), shipping.get("result_line")))
    shipping_ok = shipping["accepted"]
    if not shipping_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything (%s)" % shipping.get("miss_reason"))
        records = [shipping]
        _write_summary(root, case_id, shipping_ok, records)
        return 1

    print("shipping binary sha256: %s" % shipping["binary_sha256"])
    print()
    print("%-44s %-5s %s" % ("mutant", "exit", "result"))
    print("-" * 110)

    records = [shipping]
    failures = 0
    for define, _source_rel, defect, expected in selected:
        record = run_cell(case_id, entry, [define], profile, expected,
                          _source_rel, defect)
        if record.get("binary_sha256") == shipping["binary_sha256"]:
            record["distinct_binary"] = False
            if record["accepted"]:
                record["accepted"] = False
                record["miss_reason"] = "binary identical to shipping"
        else:
            record["distinct_binary"] = True
        records.append(record)

        status = "OK" if record["accepted"] else "MISS"
        if not record.get("distinct_binary", True):
            status += " (binary identical to shipping)"
        if record.get("miss_reason"):
            status += " (%s)" % record["miss_reason"]
        print("%-44s %-5s %s" % (define, record.get("observed_exit"), status))
        print("    injects: %s" % defect)
        print("    sha256:  %s" % record.get("binary_sha256"))
        print("    build:   %s" % os.path.relpath(
            os.path.join(os.path.join(REPO_ROOT, "build", profile,
                                      "zfa_controls", case_id, define),
                         "build_command.txt"), REPO_ROOT))
        print("    %s" % record.get("first_failed_check"))
        if not record["accepted"]:
            failures += 1

    print("-" * 110)
    _write_summary(root, case_id, failures == 0, records)
    if failures:
        print("%d mutant(s) were not caught as required" % failures)
        return 1
    print("all mutants mutate the binary, exit 1 and name the check they break")
    return 0


def _write_summary(root: str, case_id: str, ok: bool, records: list) -> None:
    shipping = records[0]
    summary = {
        "schema_version": 1,
        "case": case_id,
        "profile": shipping["profile"],
        "design_build_id": shipping["design_build_id"],
        "source_sha256": shipping["source_sha256"],
        "shipping_sha256": shipping.get("binary_sha256"),
        "shipping_ok": bool(shipping.get("accepted")),
        "all_controls_accepted": ok,
        "shipping": shipping,
        "controls": records[1:],
    }
    with open(os.path.join(root, "summary.json"), "w") as handle:
        handle.write(json.dumps(summary, indent=1) + "\n")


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
