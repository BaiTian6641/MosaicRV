#!/usr/bin/env python3
"""Meaningful timing-only control for I-093 CASE=diel.scalar_core.

Build shipping and the zero-operand RTL multiply early-out in separate, empty
build directories. Shipping must pass first. The mutant must differ, exit 1,
and fail the named latency check after correct ISA results have been checked.
This never substitutes a compile failure, protocol timeout, or wrong result
for evidence that the data-dependent timing difference was detected.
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
import run_unit  # noqa: E402

CASE_ID = "diel.scalar_core"
DEFINE = "MOSAIC_MULDIV_MUTANT_DATA_EARLYOUT"
SOURCE = "rtl/core/backend/mosaic_muldiv.sv"
CHECK = "CHECK FAILED: scalar-diel latency invariant mul "
ROOT = run_unit.REPO_ROOT


def build(entry: dict, profile: str, directory: str, mutant: bool) -> str:
    shutil.rmtree(directory, ignore_errors=True)
    os.makedirs(directory)
    rtl = entry["rtl"]
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    sources = packages + [p for p in rtl if p not in packages]
    sources += entry.get("sv", []) + entry.get("cpp", []) + run_unit.SHARED_CPP
    binary = os.path.join(directory, CASE_ID)
    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(directory, "obj_dir")]
    for rel in ["build/%s/sim" % profile, "rtl/core", "rtl/common", "build/%s/rtl" % profile]:
        cmd += ["-I" + os.path.join(ROOT, rel)]
    cmd += ["-CFLAGS", "-I" + run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I" + os.path.join(ROOT, "build", profile, "sim")]
    if mutant:
        cmd += ["-D" + DEFINE]
    cmd += ["-o", binary] + [os.path.join(ROOT, p) for p in sources]
    with open(os.path.join(directory, "build_command.txt"), "w") as out:
        out.write(" ".join(cmd) + "\n")
    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    with open(os.path.join(directory, "build.log"), "w") as out:
        out.write(log)
    if result.returncode:
        raise RuntimeError("build failed: %s (see build.log)" % directory)
    return binary


def digest(path: str) -> str:
    with open(path, "rb") as source:
        return hashlib.sha256(source.read()).hexdigest()


def execute(binary: str, out: str, max_cycles: int):
    os.makedirs(out, exist_ok=True)
    result = subprocess.run([binary, "--case", CASE_ID, "--out", out,
                             "--seed", "1", "--max-cycles", str(max_cycles)],
                            cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    with open(os.path.join(out, "run.log"), "w") as handle:
        handle.write(log)
    return result.returncode, log


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["p2", "p3"], default="p2")
    args = parser.parse_args()
    entry = run_unit.load_registry()["cases"].get(CASE_ID)
    if not entry or SOURCE not in entry.get("rtl", []):
        print("FAIL: canonical scalar DIEL case/muldiv RTL is not registered")
        return 1
    with open(os.path.join(ROOT, SOURCE)) as source:
        if "`ifdef " + DEFINE not in source.read():
            print("FAIL: missing actual RTL timing mutation hook")
            return 1
    root = os.path.join(ROOT, "build", args.profile, "scalar_diel_controls")
    max_cycles = entry["max_cycles"]
    try:
        shipping = build(entry, args.profile, os.path.join(root, "shipping"), False)
        code, log = execute(shipping, os.path.join(root, "out-shipping"), max_cycles)
        if code != 0 or "RESULT PASS " + CASE_ID not in log:
            print("BASELINE FAILED: clean shipping prerequisite exit=%d; see out-shipping/run.log" % code)
            return 1
        mutant = build(entry, args.profile, os.path.join(root, DEFINE), True)
        different = digest(shipping) != digest(mutant)
        code, log = execute(mutant, os.path.join(root, "out-" + DEFINE), max_cycles)
        first_check = next((line for line in log.splitlines() if line.startswith("CHECK FAILED:")), "")
        caught = different and code == 1 and first_check.startswith(CHECK) and "RESULT FAIL " + CASE_ID in log
        record = {"case": CASE_ID, "profile": args.profile, "shipping_pass": True,
                  "shipping_sha256": digest(shipping), "mutant": DEFINE,
                  "mutant_sha256": digest(mutant), "different_binary": different,
                  "mutant_exit": code, "first_failed_check": first_check,
                  "named_latency_check": first_check.startswith(CHECK), "caught": caught}
        with open(os.path.join(root, "control_result.json"), "w") as out:
            json.dump(record, out, indent=2)
            out.write("\n")
        print(json.dumps(record, indent=2))
        return 0 if caught else 1
    except RuntimeError as error:
        print("FAIL: %s" % error)
        return 1


if __name__ == "__main__":
    sys.exit(main())
