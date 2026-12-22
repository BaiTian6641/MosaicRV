#!/usr/bin/env python3
"""Functional controls for the per-lane allocation affinity and bank hint
(dispatch cluster walk + rename per-lane I-032 preference).

    python3 tools/run_alloc_hint_controls.py
    python3 tools/run_alloc_hint_controls.py --only c4
    python3 tools/run_alloc_hint_controls.py --profile p1

What it holds the machine to, and why a whole runner rather than registry cases:

  * **The walk visits every built queue.** With MOSAIC_CLUSTERS=4 and a repeated
    {MUL, ADD} bundle, the shared MUL consumes no walk slot, so the ADD lane
    must visit clusters 0, 1, 2, 3 in turn. The pre-fix rule (advance by the
    raw accepted bundle width) sent every ADD to clusters 1 and 3 only and
    starved cluster 2 outright. CASE=dispatch.cluster_affinity drives exactly
    that program through a standalone `mosaic_dispatch` with accepting
    rename/ROB stubs and checks the whole chain: the per-lane allocation-time
    target export, the per-lane home-bank hint (`target % banks`), and the
    insert port each queued macro actually leaves through.

  * **The bank hint follows each lane's own affinity.** With three clusters and
    two banks, the two lanes of an {ADD, ADD} bundle at cursor 1 hint banks 1
    and 0. The pre-fix interface exported only lane 0's cluster, so every lane
    of the group was biased to lane 0's bank. The rename half is
    CASE=rename.bank_bias_exhaustion under several PRF bank counts (2, 3, 4, 6
    over the 96-entry file); its directed per-lane divergence section biases
    the two lanes of one group to two different banks and requires each tag to
    land in its own lane's bank.

  * **The controls bite.** `-DMOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER` (the
    never-advancing affinity) must fail the cluster-coverage check on any
    multi-cluster build; on a one-cluster build it has no subject and is not
    run there by construction.

Geometry variety comes from rewritten *scratch* packages: `build/<profile>/rtl`
is copied to a temporary directory and the MOSAIC_CLUSTERS / MOSAIC_PRF_BANKS /
MOSAIC_PRF_BANK_W constants are rewritten before the build, exactly the way
`tools/run_cfg_axis_controls.py` mutates a package for lint -- so the shipping
generated files are never touched and no mutant can reuse a shipping object
(each configuration builds from an empty directory).

The rename case definition is read from tests/unit/registry.json (the case
entry, not the tooling); the dispatch case is defined here because it is this
runner's own fixture.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT

# The standalone dispatch fixture: real decoder, real dispatch, accepting
# stubs. The source order mirrors the registry's core cases (packages first).
DISPATCH_ENTRY = {
    "top": "mosaic_dispatch_tb",
    "rtl": [
        "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv",
        "rtl/core/frontend/mosaic_decoder.sv",
        "rtl/core/backend/mosaic_dispatch.sv",
    ],
    "sv": ["sim/tb/unit_sv/mosaic_dispatch_tb.sv"],
    "cpp": ["sim/unit/tb_dispatch.cpp"],
    "max_cycles": 200000,
}
DISPATCH_CASE = "dispatch.cluster_affinity"
RENAME_CASE = "rename.bank_bias_exhaustion"

# (label, geometry overrides, defines, must_pass, expected failure texts).
# A must-fail control bites when the run fails with one of the listed texts in
# its first MISMATCH. `dispatch.mutant_single_cluster` may bite on either
# surface: the per-lane walk export (the stuck cursor returns lane 0's target
# for a lane the model walks to another cluster) or the end-of-case cluster
# coverage check.
CONTROLS = [
    ("dispatch.shipping_c2_b4", {}, [], True, ""),
    ("dispatch.c1_b4", {"MOSAIC_CLUSTERS": 1}, [], True, ""),
    ("dispatch.c2_b2", {"MOSAIC_PRF_BANKS": 2}, [], True, ""),
    ("dispatch.c3_b2", {"MOSAIC_CLUSTERS": 3, "MOSAIC_PRF_BANKS": 2}, [], True, ""),
    ("dispatch.c3_b4", {"MOSAIC_CLUSTERS": 3}, [], True, ""),
    ("dispatch.c4_b2", {"MOSAIC_CLUSTERS": 4, "MOSAIC_PRF_BANKS": 2}, [], True, ""),
    ("dispatch.c4_b3", {"MOSAIC_CLUSTERS": 4, "MOSAIC_PRF_BANKS": 3}, [], True, ""),
    ("dispatch.mutant_single_cluster", {}, ["MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER"],
     False, ("mixed-shared-alu", "coverage")),
    ("dispatch.mutant_walk_by_bundle", {}, ["MOSAIC_DISPATCH_MUTANT_WALK_BY_BUNDLE"],
     False, ("mixed-shared-alu",)),
    ("rename.bank_bias_b4", {}, [], True, ""),
    ("rename.bank_bias_b2", {"MOSAIC_PRF_BANKS": 2}, [], True, ""),
    ("rename.bank_bias_b3", {"MOSAIC_PRF_BANKS": 3}, [], True, ""),
    ("rename.bank_bias_b6", {"MOSAIC_PRF_BANKS": 6}, [], True, ""),
]


def rewrite_constant(package_path: str, constant: str, value: int) -> None:
    with open(package_path) as handle:
        text = handle.read()
    plain = r"(?m)^(\s*localparam int unsigned %s\s*=\s*)\d+(;)" % re.escape(constant)
    new_text, count = re.subn(plain, r"\g<1>%d\g<2>" % value, text)
    clog = r"(?m)^(\s*localparam int unsigned %s\s*=\s*\$clog2\()\d+(\);)" % re.escape(constant)
    new_text, clog_count = re.subn(clog, r"\g<1>%d\g<2>" % value, new_text)
    if count + clog_count != 1:
        raise RuntimeError(
            "expected exactly one declaration of %s in %s, found %d plain and %d "
            "$clog2 forms" % (constant, package_path, count, clog_count))
    with open(package_path, "w") as handle:
        handle.write(new_text)


def scratch_package(profile: str, overrides: dict) -> str:
    """Copy the generated package directory and rewrite the named constants.

    A MOSAIC_PRF_BANKS override also rewrites the derived MOSAIC_PRF_BANK_W
    (the generated package emits it as `$clog2(<literal>)`, so it would
    otherwise keep the shipping width and break the rename geometry contract
    the moment the row width stopped adding up). Returns the directory to put
    on the include path; the shipping generated files are never modified.
    """
    workdir = tempfile.mkdtemp(prefix="mosaic-alloc-hint-")
    shutil.copytree(os.path.join(REPO_ROOT, "build", profile, "rtl"), workdir + "/rtl")
    pkg = os.path.join(workdir, "rtl", "mosaic_cfg_pkg.svh")
    for constant, value in overrides.items():
        rewrite_constant(pkg, constant, value)
    if "MOSAIC_PRF_BANKS" in overrides:
        rewrite_constant(pkg, "MOSAIC_PRF_BANK_W", overrides["MOSAIC_PRF_BANKS"])
    return os.path.join(workdir, "rtl")


def build(entry: dict, defines: list, include_dir: str, build_dir: str,
          case_id: str) -> str:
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
    cmd += ["-I%s" % include_dir]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    for define in defines:
        cmd += ["-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, case_id)]
    cmd += sources

    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0:
        raise RuntimeError("build failed for %s %s\n%s"
                           % (case_id, defines, log))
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


def first_mismatch(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("MISMATCH"):
            return line
    return "(no MISMATCH line)"


def sha256_of(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--only", default=None,
                        help="substring filter over control labels")
    args = parser.parse_args()

    generated = os.path.join(REPO_ROOT, "build", args.profile, "rtl")
    if not os.path.isfile(os.path.join(generated, "mosaic_cfg_pkg.svh")):
        print("no generated package for profile %s; run `make %s` first"
              % (args.profile, args.profile))
        return 2

    registry = run_unit.load_registry()["cases"]
    if RENAME_CASE not in registry:
        print("no such case: %s" % RENAME_CASE)
        return 2
    rename_entry = registry[RENAME_CASE]

    root = os.path.join(REPO_ROOT, "build", args.profile, "alloc_hint_controls")
    failures = 0
    scratch_dirs = []
    print("%-34s %-6s %-5s %s" % ("control", "built", "exit", "verdict"))
    print("-" * 100)
    for label, overrides, defines, must_pass, expected in CONTROLS:
        if args.only is not None and args.only not in label:
            continue
        if overrides:
            include_dir = scratch_package(args.profile, overrides)
            scratch_dirs.append(include_dir)
        else:
            include_dir = generated
        # The single-cluster control has no subject on a one-cluster build:
        # nothing can starve a second cluster that does not exist.
        if "single_cluster" in label and overrides.get("MOSAIC_CLUSTERS", 2) == 1:
            print("%-34s %-6s %-5s %s" % (label, "-", "-", "skip (one cluster)"))
            continue

        entry = DISPATCH_ENTRY if label.startswith("dispatch") else dict(rename_entry)
        case_id = DISPATCH_CASE if label.startswith("dispatch") else RENAME_CASE
        build_dir = os.path.join(root, label)
        try:
            build(entry, defines, include_dir, build_dir, case_id)
        except RuntimeError as exc:
            print("%-34s %-6s %-5s %s" % (label, "no", "-", "BUILD FAIL"))
            print(exc)
            failures += 1
            continue
        binary = os.path.join(build_dir, case_id)
        result = run_case(binary, case_id, os.path.join(build_dir, "out"),
                          entry.get("max_cycles", 200000))
        log = result.stdout.decode("utf-8", "replace")
        passed = result.returncode == 0 and "RESULT PASS" in log
        if must_pass:
            ok = passed
            verdict = "PASS" if ok else "FAIL (expected pass, got: %s)" % first_mismatch(log)
        else:
            mismatch = first_mismatch(log)
            ok = (not passed) and any(t in mismatch for t in expected) and \
                result.returncode == 1
            verdict = ("bit (MISMATCH as required)"
                       if ok else "DID NOT BITE (exit=%d, %s)"
                       % (result.returncode, mismatch))
        if not ok:
            failures += 1
        print("%-34s %-6s %-5s %s" % (label, "yes", result.returncode, verdict))

    for d in scratch_dirs:
        shutil.rmtree(os.path.dirname(d), ignore_errors=True)

    print()
    if failures:
        print("FAIL: %d control(s) did not hold" % failures)
        return 1
    print("PASS: every allocation-affinity and bank-hint control held")
    return 0


if __name__ == "__main__":
    sys.exit(main())
