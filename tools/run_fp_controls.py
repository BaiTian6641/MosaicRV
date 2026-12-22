#!/usr/bin/env python3
"""Negative controls for precise FP state and real per-core FP engine ownership.

The core case claims that the integrated core keeps FP state *precise*: an FP
operation's flags reach the architectural `fflags` only when it retires, a
squashed operation contributes nothing architectural (neither flags nor
destination), an unboxed single-precision operand is the canonical quiet NaN, a
single-precision result is NaN-boxed, and an FP-state-modifying instruction
dirties `mstatus.FS`. The engine case claims the FP unit's own resource and
cancellation contracts at its own ports. A claim like that is evidence only if
the defect it excludes would be caught, so this tool rebuilds a case with
exactly one defect injected through a `-D` define -- from an empty build
directory, so a mutant can never reuse the shipping object files -- and runs
it. Every mutant must:

  * build cleanly into its own directory, with its `-D` on the recorded command
    line (`build_command.txt` next to the binary);
  * produce a binary that differs from the shipping one (`cmp`), so a stale
    build cannot masquerade as a mutant;
  * exit 1, and its log must contain the named check the mutation breaks. The
    first failure is printed for each mutant; for most of them that first
    failure *is* the named check, and where a defect breaks several checks at
    once (FFLAGS_EARLY) the intended one is named and required to be present.

A mutant that exits 0 is either an unobservable defect or a check that cannot
fail; this tool reports it as MISS rather than counting it.

Scope split: the FP unit's cancellation defect (MOSAIC_CORE_MUTANT_FP_SQUASH_
WRITES) is controlled on the engine case, whose FlushAndRecovery phase observes
the unit's own ports while it cancels an executing and a held operation. The
core case keeps only the consumer half -- a squashed operation has no
architectural effect -- because the core's redundant WB guards legally reject a
late result even when the unit failed to cancel, so the core case cannot and
must not claim sensitivity to that leaf defect. No post-handler counter stands
in for a trap-time observation there: the core phase samples the FP issue and
completion counters on the cycle the trap is signaled.

The shipping build is built and run first, from an empty directory: mutants mean
nothing if the case does not pass in the first place.

Usage:
  run_fp_controls.py [--profile PROFILE] [--only SUBSTRING]
  run_fp_controls.py --profile COUNT2_PROFILE --case fp.engine_arbitration

The engine case requires a generated multi-engine profile to exercise its
resource/identity controls and the relocated cancellation control (the
singleton build takes a different path through FlushAndRecovery). Count means
engines per mosaic_core instance, not the aggregate number of engines in a
multi-hart chip.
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
STATE_CASE = "fp.precise_flags_and_boxing"
ENGINE_CASE = "fp.engine_arbitration"

# Each mutant: the define, the source file that must read it, the defect it
# injects, and the text of the first failure the mutation must produce.
STATE_MUTANTS = [
    (
        "MOSAIC_CORE_MUTANT_FFLAGS_EARLY",
        "rtl/core/backend/mosaic_core.sv",
        "the operation's flags are written into the architectural fcsr when the "
        "FP unit signals done, instead of when the operation retires, so a "
        "squashed operation has already leaked its flags -- the card's fail mode",
        "contributes no fflags",
    ),
    (
        "MOSAIC_CORE_MUTANT_FP_NO_UNBOX",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "an unboxed single-precision operand is treated as a number instead of "
        "the canonical quiet NaN",
        "an unboxed operand is the canonical quiet NaN",
    ),
    (
        "MOSAIC_CORE_MUTANT_FP_NO_BOX",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "a single-precision result is not NaN-boxed on the way to the register "
        "file",
        "boxes the destination",
    ),
    (
        "MOSAIC_CSR_MUTANT_FS_NO_DIRTY",
        "rtl/core/backend/mosaic_csr.sv",
        "an instruction that modifies FP state does not set mstatus.FS = Dirty",
        "an FP destination write establishes FS=Dirty",
    ),
    (
        "MOSAIC_CORE_MUTANT_FP_FS_OFF_IGNORED",
        "rtl/core/backend/mosaic_core.sv",
        "FS-Off FP instructions bypass the precise illegal-instruction traps, "
        "including the rejected MMIO load and the arithmetic retry boundary",
        "FP_FS_OFF_TRAP",
    ),
]

ENGINE_MUTANTS = [
    (
        "MOSAIC_CORE_MUTANT_FP_SQUASH_WRITES",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "at the FP unit's own ports: a flush neither cancels the executing "
        "operation nor invalidates the held destination, so a squashed "
        "operation completes afterwards and its stale writeback is published "
        "-- the cancellation contract of CASE=fp.engine_arbitration's "
        "FlushAndRecovery (executing/held cancellation, simultaneous "
        "request/WB, new-generation recovery). The integrated core masks the "
        "same defect with redundant WB guards, so CASE=fp.precise_flags_and_"
        "boxing claims only the consumer half -- no architectural effect from "
        "a squashed operation -- and is deliberately not this mutant's oracle",
        "FP_ENGINE_CANCEL",
    ),
    (
        "MOSAIC_CORE_MUTANT_FP_EXTRA_ENGINE_DISABLED",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "only engine 0 can receive a request, so an independent short operation "
        "cannot issue while a long division executes on that engine",
        "overlap: a second independent operation is accepted while division executes",
    ),
    (
        "MOSAIC_CORE_MUTANT_FP_RESULT_IDENTITY",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "the result arbiter attaches engine 0's destination/boxing metadata to "
        "a result selected from another engine",
        "out-of-order fast operation: completion preserves hart, ROB/uop and PRF generations",
    ),
]


def build(profile: str, case_id: str, entry: dict, defines: list, build_dir: str) -> str:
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
    cmd += ["-o", os.path.join(build_dir, case_id)]
    cmd += sources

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
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def sha256_of(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def first_failure(log: str) -> str:
    """The first CHECK FAILED line, which names the check the mutation breaks."""
    for line in log.splitlines():
        if line.startswith("CHECK FAILED"):
            return line
    for line in log.splitlines():
        if line.startswith("MISMATCH"):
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
    parser.add_argument("--case", choices=[STATE_CASE, ENGINE_CASE], default=STATE_CASE)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    case_id = args.case
    mutants = ENGINE_MUTANTS if case_id == ENGINE_CASE else STATE_MUTANTS
    selected = [m for m in mutants if args.only is None or args.only in m[0]]
    if not selected:
        print("no mutant matches --only for case %s" % case_id)
        return 2
    if case_id not in registry:
        print("no such case: %s" % case_id)
        return 2
    entry = registry[case_id]
    max_cycles = entry.get("max_cycles", 200000)

    # The mutation must exist in the source before it is claimed to have been
    # built: a `-D` that no `ifdef` reads would build a shipping binary under a
    # mutant's name.
    for define, source_rel, _defect, _expected in selected:
        source = os.path.join(REPO_ROOT, source_rel)
        if source_rel not in entry.get("rtl", []):
            print("FAIL: %s is not in the case's RTL list" % source_rel)
            return 1
        with open(source) as handle:
            if define not in handle.read():
                print("FAIL: %s does not occur in %s" % (define, source))
                return 1

    root = os.path.join(REPO_ROOT, "build", args.profile, "fp_controls", case_id)
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    build(args.profile, case_id, entry, [], shipping_dir)
    shipping = os.path.join(shipping_dir, case_id)
    result = run_case(shipping, case_id, os.path.join(root, "out-shipping"), max_cycles)
    baseline_log = result.stdout.decode("utf-8", "replace")
    baseline_ok = (result.returncode == 0 and
                   first_result_line(baseline_log).startswith("RESULT PASS " + case_id + " "))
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
            build(args.profile, case_id, entry, [define], mutant_dir)
        except RuntimeError as error:
            print("%-42s BUILD FAILED" % define)
            print(error)
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, case_id)
        differs = subprocess.run(["cmp", "-s", shipping, mutant]).returncode != 0
        mutant_hash = sha256_of(mutant)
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
