#!/usr/bin/env python3
"""Negative controls for the memory QoS fabric composition (I-062/V-063).

The composition claims: the WALK class participates in finite progress under
the windowed policy; a prefetch beat keeps its origin identity to the egress;
a tagless return is re-identified from the in-service entry, not aliased; a
withdrawal removes exactly the cancelled queued work and nothing else; and a
scheduling choice never reorders a class's responses. Claims like those are
evidence only if the defect each excludes would be caught, so this tool
rebuilds the case with exactly one defect injected through a
`-DMOSAIC_QF_MUTANT_*` define -- from an empty build directory, so a mutant
can never reuse the shipping object files -- and runs it. Every mutant must:

  * build cleanly into its own directory, with its `-D` on the recorded command
    line (`build_command.txt` next to the binary);
  * produce a binary that differs from the shipping one (`cmp`), so a stale
    build cannot masquerade as a mutant;
  * exit 1, with the named check the mutation breaks as the first failure.

A mutant that exits 0 is either an unobservable defect or a check that cannot
fail; this tool reports it as NOT MET rather than counting it.

The shipping build is built and run first, from an empty directory: mutants
mean nothing if the case does not pass in the first place.

The case entry is taken from `tests/unit/registry.json` when the parent has
registered it (`memory.qos_fabric`); until then an identical embedded entry is
used, so the controls run before the registration lands. The build inputs are
the same either way.

Usage: run_qos_fabric_controls.py [--only SUBSTRING]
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
CASE_ID = "memory.qos_fabric"

# The embedded entry: identical to what the registry entry will list. The
# packages come first, then the modules in dependency order.
EMBEDDED_ENTRY = {
    "task": "I-062",
    "top": "mosaic_qos_fabric_tb",
    "rtl": [
        "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv",
        "rtl/core/lsu_cache/mosaic_mem_bank.sv",
        "rtl/core/lsu_cache/mosaic_mem_fabric.sv",
        "rtl/core/lsu_cache/mosaic_mem_fabric_top.sv",
    ],
    "sv": [
        "sim/tb/unit_sv/mosaic_qos_fabric_tb.sv",
    ],
    "cpp": [
        "sim/unit/tb_qos_fabric.cpp",
    ],
    "max_cycles": 200000,
    "seed": 1,
}

# Each mutant: the define, the defect it injects, and the text of the first
# failure the mutation must produce.
MUTANTS = [
    (
        "MOSAIC_QF_MUTANT_WALK_STARVE",
        "the WALK class is excluded from both the eligible and the aged candidate "
        "sets, so sustained bulk and prefetch permanently preempt the page-table "
        "walkers -- the card's fail mode 'scalar permanently preempts bulk', with "
        "the walkers as the victim, caught by the window reservation check rather "
        "than by a timeout",
        "reservation:",
    ),
    (
        "MOSAIC_QF_MUTANT_LOST_PF_ORIGIN",
        "the PREFETCH lane is classified SCALAR -- precisely the defect of the "
        "unrouted line path this composition replaces, where nothing distinguishes "
        "a prefetch beat from a demand beat -- caught by the dc-egress origin "
        "check, not by a timeout",
        "origin:",
    ),
    (
        "MOSAIC_QF_MUTANT_BANK_RSP_ALIAS",
        "the return's identity is taken from the most recent admission instead of "
        "the in-service register, so a response routes to the wrong owner, class "
        "and tag -- the 'response alias' defect",
        "identity:",
    ),
    (
        "MOSAIC_QF_MUTANT_CANCEL_REUSE",
        "a withdrawal removes only the oldest matching entry, so the rest of a "
        "cancelled prefetch line leaks into service and answers after the line "
        "was declared dead -- the cancelled/reused-id defect",
        "the cancelled line produced",
    ),
    (
        "MOSAIC_QF_MUTANT_ORDER",
        "the selected class serves its newest entry instead of its oldest, so "
        "per-class responses leave out of order -- the walkers' and the "
        "endpoint's in-order contract broken by a scheduling choice",
        "order:",
    ),
]


def load_entry() -> dict:
    registry = run_unit.load_registry()["cases"]
    if CASE_ID in registry:
        return registry[CASE_ID]
    return EMBEDDED_ENTRY


def build(entry: dict, defines: list, build_dir: str) -> str:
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
    missing = [p for p in sources if not os.path.exists(p)]
    if missing:
        raise RuntimeError("missing sources: %s" % ", ".join(missing))

    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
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
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def first_failure(log: str) -> str:
    """The first MISMATCH line, which names the check the mutation breaks."""
    for line in log.splitlines():
        if line.startswith("MISMATCH"):
            return line
    for line in log.splitlines():
        if line.startswith("RESULT"):
            return line
    return "(no MISMATCH or RESULT line)"


def first_result_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("RESULT "):
            return line
    return "(no RESULT line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    entry = load_entry()
    max_cycles = entry.get("max_cycles", 200000)

    # The mutation must exist in the source before it is claimed to have been
    # built: a `-D` that no `ifdef` reads would build a shipping binary under a
    # mutant's name.
    sources = entry.get("rtl", []) + entry.get("sv", [])
    for define, _defect, _expected in MUTANTS:
        found = False
        for rel in sources:
            path = os.path.join(REPO_ROOT, rel)
            if not os.path.exists(path):
                continue
            with open(path) as handle:
                if define in handle.read():
                    found = True
                    break
        if not found:
            print("FAIL: %s does not occur in any case source" % define)
            return 1

    root = os.path.join(REPO_ROOT, "build", "p0", "qos_fabric_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    build(entry, [], shipping_dir)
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
    for define, defect, expected in MUTANTS:
        if args.only and args.only not in define:
            continue
        print("%s" % define)
        print("  defect: %s" % defect)
        mdir = os.path.join(root, define.lower())
        try:
            build(entry, [define], mdir)
        except RuntimeError as err:
            print("  BUILD FAILED: %s" % err)
            failures = failures + 1
            continue
        mutant = os.path.join(mdir, CASE_ID)
        # A stale shipping binary under a mutant's name would pass silently.
        with open(shipping, "rb") as a, open(mutant, "rb") as b:
            if a.read() == b.read():
                print("  NOT MET: the mutant binary is identical to the shipping "
                      "binary; the define never reached the RTL")
                failures = failures + 1
                continue
        result = run_case(mutant, os.path.join(root, "out-%s" % define.lower()),
                          max_cycles)
        log = result.stdout.decode("utf-8", "replace")
        line = first_failure(log)
        caught = result.returncode == 1 and expected in line
        print("  exit=%d first failure: %s" % (result.returncode, line))
        if caught:
            print("  MET: the mutation is caught by the named check")
        else:
            print("  NOT MET: expected exit 1 with '%s' as the first failure" % expected)
            failures = failures + 1

    if failures:
        print("FAIL: %d control(s) not met" % failures)
        return 1
    print("PASS: every defect is caught by the check that excludes it")
    return 0


if __name__ == "__main__":
    sys.exit(main())
