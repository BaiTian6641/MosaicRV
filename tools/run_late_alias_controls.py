#!/usr/bin/env python3
"""Negative controls for CASE=lsu.late_alias_replay (work package I-036,
load speculation and violation replay).

    python3 tools/run_late_alias_controls.py [--profile p0] [--only NO_LATE]

Each control injects exactly one defect into rtl/core/lsu_cache/mosaic_load_queue.sv,
rebuilds the case from a deleted build directory, runs it, and requires exit 1
with the named check in the failure text.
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
CASE_ID = "lsu.late_alias_replay"

MUTANTS = [
    (
        "MOSAIC_LQ_MUTANT_NO_LATE_ALIAS_REPLAY",
        "rtl/core/lsu_cache/mosaic_load_queue.sv",
        "late store address resolution never triggers a violation replay, so a "
        "speculative load retires stale memory bytes instead of the older store's data",
        "[aliasing-inflight] lq-result-mask: forward mask 0x00000000, expected 0x000000ff",
    ),
    (
        "MOSAIC_LQ_MUTANT_ALIAS_BYTE0_ONLY",
        "rtl/core/lsu_cache/mosaic_load_queue.sv",
        "late-alias detection checks only byte 0 of the load, missing a narrow "
        "store that resolves onto upper bytes of a wider load",
        "[partial-byte-alias] lq-result-mask: forward mask 0x00000000, expected 0x000000c0",
    ),
    (
        "MOSAIC_LQ_MUTANT_ALWAYS_REPLAY_LATE",
        "rtl/core/lsu_cache/mosaic_load_queue.sv",
        "every late older store address resolution is treated as aliasing, "
        "replaying non-aliasing speculative loads unnecessarily",
        "[non-aliasing-late] non-aliasing-no-replay: non-aliasing late store triggered an unnecessary replay",
    ),
    (
        "MOSAIC_LQ_MUTANT_REPLAY_NO_THROTTLE",
        "rtl/core/lsu_cache/mosaic_load_queue.sv",
        "a replayed load does not switch to conservative disambiguation, so "
        "staggered late store resolutions cause repeated speculative re-issue and replay",
        "[loop-prevention] loop-prev-throttled-on-s2: replayed load re-issued speculatively",
    ),
    (
        "MOSAIC_LQ_MUTANT_REPLAY_LOAD_ONLY",
        "rtl/core/lsu_cache/mosaic_load_queue.sv",
        "violation recovery only recomputes the oldest violating load without "
        "invalidating younger issued loads that captured tainted state",
        "[tainted-younger-work] lq-result-mask: forward mask 0x000000ff, expected 0x00000000",
    ),
    (
        "MOSAIC_LQ_MUTANT_NO_REPLAY_CTR",
        "rtl/core/lsu_cache/mosaic_load_queue.sv",
        "o_replay_ctr is not incremented when a late-alias violation fires",
        "[aliasing-inflight] aliasing-inflight-replay-ctr: replay counter did not increment to 1",
    ),
]


def build(entry: dict, defines: list, profile: str, build_dir: str) -> str:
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
    parser.add_argument("--profile", default="p0")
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

    root = os.path.join(REPO_ROOT, "build", args.profile, "late_alias_controls")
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
