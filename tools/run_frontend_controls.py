#!/usr/bin/env python3
"""Architectural negative controls for generated scalar widths.

The registered retire.width_and_order case uses an independent per-instruction
oracle, delayed load head and independent ALUs. Shipping must demonstrate the
generated allocation and retirement opportunities first. Collapse controls must
lose a genuine width opportunity; lost-tail, reorder and RAW-bypass controls
must break the architectural PC/value model. A compile error, assertion abort,
timeout, identical binary or unrelated failure is never a caught control.

Generate a p0 candidate with allocation width three or four before running this
suite; no new machine profile is introduced here.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import os
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT
CASE_ID = "retire.width_and_order"

MUTANTS = [
    ("MOSAIC_DISPATCH_MUTANT_NO_PAIR", "rtl",
     "collapse allocation and physical insertion to one",
     ("genuine generated-width",)),
    ("MOSAIC_DISPATCH_MUTANT_GROUP2_ONLY", "rtl",
     "collapse generated three/four-wide allocation to two",
     ("genuine generated-width scalar allocation",)),
    ("MOSAIC_DISPATCH_MUTANT_DROP_PAIR_TAIL", "rtl",
     "consume an eligible younger decoded instruction without allocating it",
     ("the retirement stream follows the program-order model",)),
    ("MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER", "rtl",
     "allocate the first two members of a scalar group in reverse order",
     ("the retirement stream follows the program-order model",)),
    ("MOSAIC_RENAME_MUTANT_NO_BYPASS", "rtl",
     "read an obsolete mapping for a same-group RAW source",
     ("the retirement stream follows the program-order model",)),
]


def build(entry, define, kind, profile, build_dir):
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)
    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    sources = [os.path.join(REPO_ROOT, p) for p in
               (packages + rest + entry.get("sv", []) + entry.get("cpp", []) +
                run_unit.SHARED_CPP)]
    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    if define:
        if kind == "driver":
            cmd += ["-CFLAGS", "-D%s" % define]
        else:
            cmd += ["-D%s" % define]
    binary = os.path.join(build_dir, CASE_ID)
    cmd += ["-o", binary]
    cmd += sources
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed:\n" + result.stdout.decode("utf-8", "replace"))
    with open(binary, "rb") as handle:
        digest = hashlib.sha256(handle.read()).hexdigest()[:16]
    return binary, digest


def run_case(binary, out_dir, max_cycles):
    os.makedirs(out_dir, exist_ok=True)
    cmd = [binary, "--case", CASE_ID, "--out", out_dir, "--seed", "1",
           "--max-cycles", str(max_cycles)]
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    with open(os.path.join(out_dir, "run.log"), "w") as handle:
        handle.write("$ " + " ".join(cmd) + "\n" + log)
    return result.returncode, log


def first_failure(log):
    for line in log.splitlines():
        if line.startswith("CHECK FAILED"):
            return line
        if line.startswith("MISMATCH"):
            return line
    return log.strip().splitlines()[-1] if log.strip() else "<no output>"




def acquire_run_lock(profile):
    """An exclusive lock for this profile's controls run, or None if one is held.

    The suite builds into fixed directories (`build/<profile>/unit/frontend_ship`
    and `frontend_mut`) and writes into a fixed results directory, so two runs at
    once overwrite each other's binaries and logs. A second run is refused
    instead of silently sharing state; the kernel releases flock at exit.
    """
    lock_dir = os.path.join(REPO_ROOT, "build", profile, "unit")
    os.makedirs(lock_dir, exist_ok=True)
    path = os.path.join(lock_dir, "frontend_controls.lock")
    handle = open(path, "w")
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    handle.write("%d\n" % os.getpid())
    handle.flush()
    return handle


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--only", default="")
    parser.add_argument("--out", default=os.path.join(REPO_ROOT, "results", "controls",
                                                     "frontend_width"))
    args = parser.parse_args()

    lock = acquire_run_lock(args.profile)
    if lock is None:
        print("REFUSED: another front-end controls run holds "
              "build/%s/unit/frontend_controls.lock. This suite builds into fixed "
              "directories, so two runs at once corrupt each other's binaries and "
              "measurements; re-run when the other finishes." % args.profile)
        return 2

    registry = run_unit.load_registry()
    entry = registry["cases"][CASE_ID]
    max_cycles = entry.get("max_cycles", 4000000)

    status = 0
    ship_dir = os.path.join(REPO_ROOT, "build", args.profile, "unit", "frontend_ship")
    ship_bin, ship_hash = build(entry, None, "", args.profile, ship_dir)
    code, log = run_case(ship_bin, os.path.join(args.out, "shipping"), max_cycles)
    print("shipping  hash=%s exit=%d" % (ship_hash, code))
    if code != 0 or "RESULT PASS " + CASE_ID not in log:
        print("  shipping prerequisite failed; controls have no verdict")
        return 1

    geometry = re.search(r"scalar opportunity geometry: alloc=(\d+) retire=(\d+)", log)
    if geometry is None or int(geometry.group(1)) < 3:
        print("  this suite requires a generated p0 candidate with allocation width >=3")
        return 1

    required = 0
    caught_count = 0
    for define, kind, defect, expected in MUTANTS:
        if args.only and args.only not in define:
            continue
        required += 1
        mdir = os.path.join(REPO_ROOT, "build", args.profile, "unit", "frontend_mut")
        try:
            binary, digest = build(entry, define, kind, args.profile, mdir)
        except RuntimeError as exc:
            print("FAIL   %-38s build error (not a control verdict): %s"
                  % (define, str(exc)[-1200:]))
            status = 1
            continue
        code, log = run_case(binary, os.path.join(args.out, define), max_cycles)
        ff = first_failure(log)
        same_hash = (digest == ship_hash)
        caught = (code == 1 and "RESULT FAIL " + CASE_ID in log and
                  any(text in ff for text in expected) and not same_hash)
        if caught:
            caught_count += 1
        else:
            status = 1
        print("%s %-38s hash=%s exit=%d\n        defect: %s\n        first failure: %s"
              % ("CAUGHT" if caught else "NOT CAUGHT", define, digest, code, defect, ff))
        if same_hash:
            print("        (hash matches the shipping binary: the -D did not take)")
    print("RESULT frontend controls: required=%d caught=%d" %
          (required, caught_count))
    return status


if __name__ == "__main__":
    sys.exit(main())
