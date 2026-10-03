#!/usr/bin/env python3
"""Negative controls for CASE=sstc.supervisor_timer (work package I-093).

    python3 tools/run_sstc_controls.py --profile p1

Each control is the shipping case built from a *deleted* build directory with
exactly one `-D` on the Verilator command line, and each must:

  * differ from the shipping binary (`cmp -s` plus sha256),
  * exit exactly 1,
  * fail on the check the defect names, quoted from the run log.

The controls are the card's failure modes for Sstc plus the one the whole case
exists for -- the retirement boundary:

  MOSAIC_CSR_MUTANT_STCE_NO_GATE            menvcfg.STCE stops gating the CSR
  MOSAIC_CSR_MUTANT_STIMECMP_TM_NO_GATE     mcounteren.TM stops gating it
  MOSAIC_CSR_MUTANT_STIMECMP_NEVER_PENDING  the compare never becomes pending
  MOSAIC_CSR_MUTANT_STIMECMP_STUCK_PENDING  pending, and never un-pended
  MOSAIC_INTERRUPT_MUTANT_STIP_WRITABLE     software may write mip.STIP under Sstc
  MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED   the lane-1 predicate drops the
                                            "becomes pending at this edge" half,
                                            so the interrupt is taken one
                                            instruction late
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import config_check  # noqa: E402

REPO_ROOT = config_check.REPO_ROOT
REGISTRY = os.path.join(REPO_ROOT, "tests", "unit", "registry.json")
CASE = "sstc.supervisor_timer"

# (define, source, defect, the check the run must fail on)
CONTROLS = [
    (None, "-", "the shipping build: a control is only evidence if this passes",
     "RESULT PASS"),
    ("MOSAIC_CSR_MUTANT_STCE_NO_GATE", "rtl/core/mosaic_csr.sv",
     "menvcfg.STCE no longer gates the stimecmp access, so S-mode may read and "
     "write it with the extension disabled",
     "is an illegal instruction (cause 2)"),
    ("MOSAIC_CSR_MUTANT_STIMECMP_TM_NO_GATE", "rtl/core/mosaic_csr.sv",
     "mcounteren.TM no longer gates the stimecmp access",
     "is an illegal instruction (cause 2)"),
    ("MOSAIC_CSR_MUTANT_STIMECMP_NEVER_PENDING", "rtl/core/mosaic_csr.sv",
     "the comparison never becomes pending: mip.STIP is always zero",
     "mip.STIP is the level"),
    ("MOSAIC_CSR_MUTANT_STIMECMP_STUCK_PENDING", "rtl/core/mosaic_csr.sv",
     "the comparison latches pending and never un-pends, so writing stimecmp "
     "above time no longer clears STIP",
     "mip.STIP is the level"),
    ("MOSAIC_INTERRUPT_MUTANT_STIP_WRITABLE", "rtl/core/mosaic_interrupt.sv",
     "the Sstc lock on mip.STIP is ignored: software writes the pending bit "
     "while menvcfg.STCE is set, and the latch it leaves is visible once STCE "
     "is cleared (while STCE is set the mip read is the comparison either way)",
     "left no pending bit behind"),
    # NOTE, and it is a negative result rather than a control: neither
    # MOSAIC_CORE_MUTANT_IRQ_CSR_BOUNDARY_IGNORED (the whole lane-1 predicate
    # removed, exactly as it stood before `head_sys_irq_boundary` existed) nor
    # MOSAIC_CORE_MUTANT_IRQ_IMMINENT_IGNORED (its "becomes pending at this
    # edge" half removed) makes this case fail. Measured, with the case's own
    # boundary checks in place and exiting 0: `sstc-take-m` still names the
    # instruction after the stimecmp write and `sstc-take-s` still names its
    # S-mode counterpart. So for an stimecmp write this case proves the
    # *behaviour* at the boundary -- the interrupt is taken at the boundary the
    # write creates, and the instruction behind it has not retired by then --
    # but it does not prove that predicate is what provides it: the trap
    # decision's own retirement gate (`ret_req_gated = ret_req[0] &&
    # !trap_decision`) is sufficient for this source, because the write's
    # pending bit is already set by the time the write retires. The controls
    # that DO fail are the two gate mutants, the two level mutants and the
    # mip.STIP lock mutant above.
]


def sources(entry: dict) -> list:
    rtl = entry["rtl"]
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    listed = packages + rest + entry.get("sv", []) + entry.get("cpp", []) + \
        ["sim/common/sim_common.cpp"]
    return [os.path.join(REPO_ROOT, p) for p in listed]


def build(profile: str, define, build_dir: str, entry: dict):
    """Build the case from a deleted directory; returns (binary, log)."""
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)
    binary = os.path.join(build_dir, "case")
    cmd = ["verilator", "--cc", "--exe", "--build", "-j", "0", "-O2",
           "-CFLAGS", "-O2 -std=c++17 -Wall", "--x-assign", "unique",
           "--x-initial", "unique", "--top-module", entry["top"],
           "-Mdir", os.path.join(build_dir, "obj_dir")]
    if define:
        cmd.append("-D" + define)
        cmd += ["-CFLAGS", "-D" + define]
    cmd += ["-I" + os.path.join(REPO_ROOT, "build", profile, "sim"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "core"),
            "-I" + os.path.join(REPO_ROOT, "rtl", "common"),
            "-I" + os.path.join(REPO_ROOT, "build", profile, "rtl"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "sim", "common"),
            "-CFLAGS", "-I" + os.path.join(REPO_ROOT, "build", profile, "sim"),
            "-o", binary]
    cmd += sources(entry)
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed for %s\n%s" % (define or "shipping", log[-4000:]))
    return binary, log


def sha256_of(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def first_failure_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("MISMATCH ") or line.startswith("CHECK FAILED:"):
            return line.strip()
    return "(no failure line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p1",
                        help="the profile whose supervisor mode the case needs "
                             "(default p1)")
    parser.add_argument("--only", default=None,
                        help="run one control by define substring")
    args = parser.parse_args()

    with open(REGISTRY) as handle:
        entry = json.load(handle)["cases"][CASE]
    max_cycles = str(entry.get("max_cycles", 200000))
    seed = str(entry.get("seed", 1))

    print("profile %s, case %s" % (args.profile, CASE))
    print("%-42s %-12s %-5s %s" % ("control", "sha256", "exit", "first failure"))
    failures = 0
    shipping_hash = None
    for define, source, defect, expected in CONTROLS:
        if args.only is not None and (define or "shipping") != args.only and \
                (define is None or args.only not in define):
            continue
        name = define or "shipping"
        build_dir = os.path.join(REPO_ROOT, "build", args.profile, "sstc_controls", name)
        try:
            binary, _ = build(args.profile, define, build_dir, entry)
        except RuntimeError as exc:
            print("%-42s BUILD FAILED\n%s" % (name, exc))
            failures += 1
            continue
        digest = sha256_of(binary)[:12]
        if define is None:
            shipping_hash = digest
        out_dir = os.path.join(REPO_ROOT, "results", "unit", CASE + ".control." + name)
        os.makedirs(out_dir, exist_ok=True)
        run = subprocess.run([binary, "--case", CASE, "--out", out_dir,
                              "--seed", seed, "--max-cycles", max_cycles],
                             cwd=REPO_ROOT, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=3600)
        log = run.stdout.decode("utf-8", "replace")
        with open(os.path.join(out_dir, "run.log"), "w") as handle:
            handle.write(log)
        if define is None:
            ok = run.returncode == 0 and "RESULT PASS" in log
            print("%-42s %-12s %-5d %s" % (name, digest, run.returncode,
                                           "baseline PASS" if ok else "BASELINE FAILED"))
        else:
            differs = shipping_hash is not None and digest != shipping_hash
            caught = run.returncode == 1 and expected in log
            ok = differs and caught
            print("%-42s %-12s %-5d %s" % (name, digest, run.returncode,
                                           "OK" if ok else "MISS"))
            print("    injects: %s (%s)" % (defect, source))
            print("    %s" % first_failure_line(log))
            if not differs:
                print("    the binary is identical to the shipping build")
            if run.returncode == 0:
                print("    exit 0: the defect is not observable by this case")
            elif run.returncode == 1 and not caught:
                print("    expected the first failure to contain %r" % expected)
        if not ok:
            failures += 1

    print()
    if failures:
        print("%d control(s) did not behave as the case requires" % failures)
        return 1
    print("all controls failed as required")
    return 0


if __name__ == "__main__":
    sys.exit(main())
