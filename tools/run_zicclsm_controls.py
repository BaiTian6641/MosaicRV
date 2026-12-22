#!/usr/bin/env python3
"""Negative controls for CASE=lsu.misaligned_access (Zicclsm, RVA23U64).

    python3 tools/run_zicclsm_controls.py [--only <substring>]

Each control builds the case from a **deleted** build directory with its own
`-D` on the Verilator command line, runs it, and requires the binary to differ
from the shipping one and to fail in the way the defect says. A control the case
cannot observe is reported NOT MET by name rather than quietly counted as
passing. The case is profile p1 (RAM is cacheable there; p0's frozen policy
traps), so the build uses `build/p1`.

The mutants are RTL mutations of `rtl/core/lsu_cache/mosaic_lsu_endpoint.sv`:

  * `MOSAIC_LSU_MUTANT_TRAP_ALL_MISALIGN` -- Zicclsm's support is removed and
    every misaligned access traps, exactly the blanket refusal the clause
    forbids. The cacheable scenario must fail.
  * `MOSAIC_LSU_MUTANT_MISALIGN_NO_SPLIT` -- a crossing access is issued as one
    misaligned beat, so the bytes beyond the first 8-byte window are lost. The
    block-boundary scenario must fail.
  * `MOSAIC_LSU_MUTANT_NO_MISALIGN_CHECK` -- the remaining fault is removed too,
    so a misaligned access to a non-cacheable region is performed instead of
    trapping. The non-cacheable scenario must fail. (This is the same mutant the
    MMIO side-effect model uses for a misaligned device access.)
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
CASE = "lsu.misaligned_access"
CORE_CASE = "core.zicclsm_misaligned"
PROFILE = "p1"

# (defines, defect, text the first failure must contain, observable, expects_exit)
MUTANTS = [
    (
        ["MOSAIC_LSU_MUTANT_TRAP_ALL_MISALIGN"],
        "the blanket refusal is restored: every misaligned access traps, so a "
        "misaligned load or store in cacheable main memory no longer works",
        "cacheable memory faulted",
        True,
        1,
    ),
    (
        ["MOSAIC_LSU_MUTANT_MISALIGN_NO_SPLIT"],
        "a crossing access is issued as one misaligned beat, so the bytes past "
        "the first 8-byte window are lost; the block-boundary access is wrong",
        "low 7",
        True,
        1,
    ),
    (
        ["MOSAIC_LSU_MUTANT_NO_MISALIGN_CHECK"],
        "the remaining fault is removed as well, so a misaligned access to a "
        "non-cacheable region silently reaches the memory instead of trapping",
        "non-cacheable region did not trap",
        True,
        1,
    ),
]


def build(entry: dict, case_id: str, defines: list, build_dir: str) -> str:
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
    for define in defines:
        cmd += ["-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, case_id)]
    cmd += sources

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


def first_result_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("RESULT "):
            return line
    return "(no RESULT line)"


def first_failure_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("MISMATCH ") or line.startswith("CHECK FAILED"):
            return line
    return "(no failure line)"


def sha256(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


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

    root = os.path.join(REPO_ROOT, "build", PROFILE, "zicclsm_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    try:
        build(entry, CASE, [], shipping_dir)
    except RuntimeError as error:
        print("BASELINE BUILD FAILED")
        print(error)
        return 1
    shipping = os.path.join(shipping_dir, CASE)
    result = run_case(shipping, CASE, os.path.join(root, "out-shipping"), max_cycles)
    baseline_ok = result.returncode == 0 and b"RESULT PASS" in result.stdout
    print("  baseline exit=%d %s" % (
        result.returncode,
        first_result_line(result.stdout.decode("utf-8", "replace"))))
    print("  shipping sha256=%s" % sha256(shipping))
    if not baseline_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        return 1

    failures = 0
    documented = 0
    print()
    print("%-52s %-5s %-9s %s" % ("mutant", "exit", "binary", "result"))
    print("-" * 130)
    for defines, defect, expected, observable, expects_exit in MUTANTS:
        if args.only is not None and not any(args.only in d for d in defines):
            continue
        label = " + ".join(defines)
        mutant_dir = os.path.join(root, "_".join(defines))
        try:
            build(entry, CASE, defines, mutant_dir)
        except RuntimeError as error:
            print("%-52s BUILD FAILED" % label)
            print(str(error)[-2000:])
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, CASE)
        differs = sha256(shipping) != sha256(mutant)
        result = run_case(mutant, CASE, os.path.join(root, "out-" + "_".join(defines)),
                          max_cycles)
        log = result.stdout.decode("utf-8", "replace")
        if expects_exit == 0:
            caught = result.returncode == 0 and "RESULT PASS" in log
        else:
            caught = result.returncode == expects_exit and expected in log
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical to shipping)"
        if result.returncode == 0 and expects_exit != 0:
            status += " (exit 0: unobservable or no check can fail)"
        elif result.returncode != expects_exit:
            status += " (exit %d, wanted %d)" % (result.returncode, expects_exit)
        if differs and result.returncode == expects_exit and not caught:
            status += " (fails, but not on %r)" % expected
        print("%-52s %-5d %-9s %s" % (label, result.returncode,
                                      "differs" if differs else "identical", status))
        print("%-52s       %s" % ("", first_result_line(log)))
        print("%-52s       %s" % ("", first_failure_line(log)))
        if differs and not observable:
            documented += 1
            print("%-52s       DOCUMENTED UNOBSERVABLE: %s" % ("", defect))
            continue
        if not (differs and caught):
            print("%-52s       defect: %s" % ("", defect))
            failures += 1

    # ------------------------------------------------------------------
    # The core-level case: the same clause through dispatch -> queues ->
    # endpoint -> L1 path. Its control removes the dispatch exemption, so the
    # misaligned store traps exactly as it did before Zicclsm landed.
    # ------------------------------------------------------------------
    core_entry = registry.get(CORE_CASE)
    if core_entry is not None:
        core_root = os.path.join(REPO_ROOT, "build", PROFILE, "zicclsm_controls")
        core_ship_dir = os.path.join(core_root, "core-shipping")
        print()
        print("building CASE=%s shipping..." % CORE_CASE)
        try:
            build(core_entry, CORE_CASE, [], core_ship_dir)
        except RuntimeError as error:
            print("CORE BASELINE BUILD FAILED")
            print(error)
            return 1
        core_ship = os.path.join(core_ship_dir, CORE_CASE)
        result = run_case(core_ship, CORE_CASE, os.path.join(core_root, "core-out-shipping"),
                          core_entry.get("max_cycles", 2000000))
        if result.returncode != 0 or b"RESULT PASS" not in result.stdout:
            print("CORE BASELINE FAILED: %s" % first_result_line(
                result.stdout.decode("utf-8", "replace")))
            return 1
        print("  baseline exit=0 %s" % first_result_line(
            result.stdout.decode("utf-8", "replace")))
        define = "MOSAIC_CORE_MUTANT_TRAP_MISALIGN_STORE"
        mutant_dir = os.path.join(core_root, define)
        try:
            build(core_entry, CORE_CASE, [define], mutant_dir)
        except RuntimeError as error:
            print("%-52s BUILD FAILED" % define)
            print(str(error)[-2000:])
            failures += 1
        else:
            mutant = os.path.join(mutant_dir, CORE_CASE)
            differs = sha256(core_ship) != sha256(mutant)
            result = run_case(mutant, CORE_CASE, os.path.join(core_root, "core-out-" + define),
                              core_entry.get("max_cycles", 2000000))
            log = result.stdout.decode("utf-8", "replace")
            expected = "no-trap"
            caught = result.returncode == 1 and expected in log
            status = "OK" if (differs and caught) else "MISS"
            print("%-52s %-5d %-9s %s" % (define, result.returncode,
                                          "differs" if differs else "identical", status))
            print("%-52s       %s" % ("", first_result_line(log)))
            print("%-52s       %s" % ("", first_failure_line(log)))
            if not (differs and caught):
                failures += 1

    print()
    if documented:
        print("%d control(s) documented as unobservable in this case" % documented)
    if failures:
        print("%d control(s) NOT MET" % failures)
        return 1
    print("all observable controls OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
