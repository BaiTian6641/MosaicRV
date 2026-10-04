#!/usr/bin/env python3
"""CSR-only H-coupled Sstc controls in hypervisor.csr_block (p3).

Run after generating p3: python3 tools/run_vs_timer_controls.py
Each fresh mutant must differ from the shipping binary, exit 1, and name its
consumer failure on the first MISMATCH. This is timer CSR/arming evidence,
not core virtual-interrupt acceptance or a full-H claim.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import subprocess

import run_hypervisor_controls as hcsr

# Reuse the existing H CSR build/run contract; there is no second case alias.
MUTANTS = [
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_ALIAS_TO_HS", "rtl",
     "guest stimecmp uses the old HS bank",
     "the guest read/write alias uses HS stimecmp instead of vstimecmp",
     "timer-alias guest read"),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_HGATE", "rtl",
     "H STCE no longer disables the virtual timer",
     "automatic VSTIP ignores henvcfg.STCE",
     "timer-hierarchy H STCE disables automatic pending"),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_OFFSET", "rtl",
     "timer compares host time instead of guest time",
     "automatic VSTIP ignores htimedelta",
     "timer-offset-positive equality"),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_SIGNED_COMPARE", "rtl",
     "timer uses signed ordering",
     "the full64 virtual timer comparison treats bit63 as a sign bit",
     "timer-unsigned compare across bit63"),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_MANUAL_CLOBBER", "rtl",
     "automatic pending replaces manual injection",
     "the enabled virtual timer source masks off independent hvip.VSTIP",
     "timer-manual injection survives future compare"),
]


def digest(path: str) -> str:
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", help="select a mutant by define substring")
    args = parser.parse_args()
    selected = [m for m in MUTANTS if args.only is None or args.only in m[0]]
    if not selected:
        parser.error("--only selected no VS timer control")
    entry = hcsr.run_unit.load_registry()["cases"][hcsr.CASE]
    root = os.path.join(hcsr.REPO_ROOT, "build", hcsr.PROFILE, "vs_timer_controls")
    max_cycles = entry.get("max_cycles", 200000)
    shipping_dir = os.path.join(root, "shipping")
    hcsr.build(entry, hcsr.CASE, [], shipping_dir)
    shipping = os.path.join(shipping_dir, hcsr.CASE)
    shipping_hash = digest(shipping)
    baseline = hcsr.run_case(shipping, os.path.join(root, "out-shipping"), max_cycles)
    baseline_log = baseline.stdout.decode("utf-8", "replace")
    with open(os.path.join(shipping_dir, "run.log"), "w") as handle:
        handle.write(baseline_log)
    print("shipping sha256=%s exit=%d %s" %
          (shipping_hash, baseline.returncode, hcsr.first_line(baseline_log, "RESULT ")))
    if baseline.returncode != 0 or "RESULT PASS" not in baseline_log:
        print("BASELINE FAILED: shipping must pass before controls are evidence")
        return 1
    failures = 0
    for mutant in selected:
        define, _kind, mode, defect, expected = mutant
        build_dir = os.path.join(root, define)
        try:
            hcsr.build(entry, hcsr.CASE, [mutant], build_dir)
        except RuntimeError as error:
            print("%s BUILD FAILED: %s" % (define, error))
            failures += 1
            continue
        binary = os.path.join(build_dir, hcsr.CASE)
        mutant_hash = digest(binary)
        differs = subprocess.run(["cmp", "-s", shipping, binary]).returncode == 1
        result = hcsr.run_case(binary, os.path.join(root, "out-" + define), max_cycles)
        log = result.stdout.decode("utf-8", "replace")
        with open(os.path.join(build_dir, "run.log"), "w") as handle:
            handle.write(log)
        first = hcsr.first_line(log, "MISMATCH ")
        caught = (differs and mutant_hash != shipping_hash and result.returncode == 1
                  and "RESULT FAIL" in log and expected in first)
        print("%s sha256=%s exit=%d %s" %
              (define, mutant_hash, result.returncode, "OK" if caught else "MISS"))
        print("  %s: %s" % (mode, defect))
        print("  %s" % first)
        if not caught:
            failures += 1
    print("%d/%d controls caught" % (len(selected) - failures, len(selected)))
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
