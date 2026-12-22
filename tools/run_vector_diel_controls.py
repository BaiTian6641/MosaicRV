#!/usr/bin/env python3
"""Shipping/correct-result timing controls for CASE=diel.zvkt_executor (I-082).

Build fresh shipping, zero-vadd-source and old-destination-RMW bubble binaries.
Both controls must preserve the complete planned operation/region intersection
and functional/credit checks, while failing only latency/progress equivalence.
This executor boundary does not attest core timing or the full RVA23 profile.
Actual commands, source/binary hashes, exits and results are archived per run.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_unit

CASE_ID = "diel.zvkt_executor"
DEFINES = ("MOSAIC_VEC_ALU_MUTANT_DIEL_ZERO_BUBBLE",
           "MOSAIC_VEC_ALU_MUTANT_DIEL_OLD_DST_BUBBLE")
SOURCE = "rtl/core/fpu_vpu/mosaic_vec_alu.sv"
TIMING_CHECK = "diel-latency-equivalence"
PROGRESS_CHECK = "diel-packet-progress-equivalence"
REGIONS = ("active", "masked", "prestart", "tail", "wide_high",
           "source_padding_vs2", "source_padding_vs1", "old_active",
           "old_masked", "old_prestart", "old_tail", "old_padding", "old_neighbor")


def build(entry: dict, profile: str, target: Path, define: str | None) -> Path:
    shutil.rmtree(target, ignore_errors=True)
    target.mkdir(parents=True)
    root = Path(run_unit.REPO_ROOT)
    rtl = entry["rtl"]
    packages = [p for p in rtl if Path(p).name == "mosaic_pkg.sv"]
    sources = packages + [p for p in rtl if p not in packages]
    sources += entry.get("sv", []) + entry.get("cpp", []) + run_unit.SHARED_CPP
    binary = target / CASE_ID
    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", str(target / "obj_dir")]
    for include in (root / "build" / profile / "sim", root / "rtl" / "core",
                    root / "rtl" / "common", root / "build" / profile / "rtl"):
        cmd.append("-I" + str(include))
    cmd += ["-CFLAGS", "-I" + run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I" + str(root / "build" / profile / "sim")]
    if define:
        cmd.append("-D" + define)
    cmd += ["-o", str(binary)] + [str(root / p) for p in sources]
    (target / "build_command.txt").write_text(shlex.join(cmd) + "\n")
    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    (target / "build.log").write_text(log)
    (target / "build_result.json").write_text(json.dumps({
        "command": cmd, "exit": result.returncode,
        "binary_sha256": digest(binary) if binary.is_file() else None,
    }, indent=2) + "\n")
    if result.returncode != 0 or not binary.is_file():
        raise RuntimeError("build failed: " + str(target / "build.log") + "\n" + log[-6000:])
    return binary


def execute(binary: Path, out: Path, entry: dict) -> tuple[int, str]:
    out.mkdir(parents=True, exist_ok=True)
    cmd = [str(binary), "--case", CASE_ID, "--out", str(out), "--seed", "1",
           "--max-cycles", str(entry["max_cycles"])]
    (out / "run_command.txt").write_text(shlex.join(cmd) + "\n")
    result = subprocess.run(cmd, cwd=run_unit.REPO_ROOT,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    log = result.stdout.decode("utf-8", "replace")
    (out / "run.log").write_text(log)
    (out / "run_result.json").write_text(json.dumps({
        "command": cmd, "exit": result.returncode, "binary_sha256": digest(binary),
    }, indent=2) + "\n")
    return result.returncode, log


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            value.update(chunk)
    return value.hexdigest()


def coverage(log: str) -> dict:
    """Validate the case's semantic plan, never an incidental packet total."""
    lines = log.splitlines()
    summaries = [line for line in lines if line.startswith("DIEL COVERAGE ")]
    if len(summaries) != 1 or lines.count("DIEL SEMANTIC_COVERAGE PASS") != 1:
        raise RuntimeError("missing successful semantic coverage check")
    totals = {key: int(value) for key, value in
              re.findall(r"(\w+)=(\d+)", summaries[0])}
    ops = [line for line in lines if line.startswith("DIEL OP ")]
    cells = [line.split(" accept_to_done=", 1)[0]
             for line in lines if line.startswith("DIEL CELL ")]
    if (totals.get("ops") != 54 or totals.get("forms") != 111 or
            totals.get("cells") != 11405 or len(ops) != 54 or
            len(set(ops)) != 54 or len(cells) != 11405 or len(set(cells)) != 11405):
        raise RuntimeError("incomplete normative operation/form/control intersection")
    packets = 0
    for cell in cells:
        fields = {key: int(value) for key, value in re.findall(r"(\w+)=(\d+)", cell)}
        if (fields.get("planned", 0) == 0 or fields.get("reached") != fields["planned"] or
                fields.get("variants") != bin(fields["planned"]).count("1")):
            raise RuntimeError("incomplete planned DATA region sweep: " + cell)
        packets += fields["variants"]
    if (totals.get("packets") != packets or totals.get("planned_packets") != packets or
            any(totals.get(region, 0) <= 0 for region in REGIONS)):
        raise RuntimeError("incomplete physical source/old-destination region coverage")
    return {"totals": totals, "operations": ops, "cells": cells}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["p2", "p3"], default="p2")
    args = parser.parse_args()
    entry = run_unit.load_registry()["cases"].get(CASE_ID)
    if entry is None or args.profile not in entry.get("profiles", []):
        print("FAIL: executor case not registered for " + args.profile)
        return 1
    source = Path(run_unit.REPO_ROOT) / SOURCE
    if SOURCE not in entry["rtl"] or any("`ifdef " + define not in source.read_text()
                                        for define in DEFINES):
        print("FAIL: timing controls are absent from the registered executor")
        return 1
    root = Path(run_unit.REPO_ROOT) / "build" / args.profile / "vector_diel_controls"
    root.mkdir(parents=True, exist_ok=True)
    record = {"case": CASE_ID, "profile": args.profile,
              "command": [sys.executable] + sys.argv,
              "source_sha256": {path: digest(Path(run_unit.REPO_ROOT) / path) for path in
                                (SOURCE, "sim/unit/tb_vec.cpp", "tools/run_vector_diel_controls.py")},
              "shipping": {}, "controls": []}
    try:
        shipping = build(entry, args.profile, root / "shipping", None)
        code, log = execute(shipping, root / "out-shipping", entry)
        shipping_hash = digest(shipping)
        record["shipping"] = {"sha256": shipping_hash, "exit": code,
                              "pass": code == 0 and "RESULT PASS " + CASE_ID in log}
        if not record["shipping"]["pass"]:
            raise RuntimeError("shipping boundary/functional checks failed; see out-shipping/run.log")
        shipping_coverage = coverage(log)
        record["shipping"]["coverage"] = shipping_coverage["totals"]
        for define in DEFINES:
            mutant = build(entry, args.profile, root / define, define)
            mutant_hash = digest(mutant)
            code, log = execute(mutant, root / ("out-" + define), entry)
            failures = [line for line in log.splitlines() if line.startswith("CHECK FAILED")]
            latency = [line for line in failures if ": " + TIMING_CHECK + " " in line]
            progress = [line for line in failures if ": " + PROGRESS_CHECK + " " in line]
            non_timing = [line for line in failures if line not in latency and line not in progress]
            try:
                mutant_coverage = coverage(log)
                full_coverage = mutant_coverage == shipping_coverage
                coverage_error = "" if full_coverage else "shipping/mutant plans or reached regions differ"
            except RuntimeError as error:
                full_coverage, coverage_error = False, str(error)
            # Old-vd packets freeze source DATA at baseline, so a failure in
            # variants 11..20 independently proves the RMW old-DATA sweep bites.
            if define == DEFINES[1]:
                operand_caught = any(re.search(r" variant(?:1[1-9]|20):", line) for line in latency)
            else:
                operand_caught = any(re.search(r" vadd form.* variant[1-8]:", line) for line in latency)
            caught = (shipping_hash != mutant_hash and code == 1 and
                      "RESULT FAIL " + CASE_ID in log and full_coverage and
                      bool(latency) and bool(progress) and operand_caught and not non_timing)
            control = {"mutant": define, "sha256": mutant_hash,
                       "different_binary": shipping_hash != mutant_hash, "exit": code,
                       "full_planned_record_region_coverage": full_coverage,
                       "coverage_error": coverage_error, "latency_failures": len(latency),
                       "progress_failures": len(progress), "non_timing_failures": len(non_timing),
                       "independent_operand_caught": operand_caught,
                       "first_latency_failure": latency[0] if latency else "", "caught": caught}
            record["controls"].append(control)
            print(json.dumps(control, indent=2))
        passed = all(control["caught"] for control in record["controls"])
        record["pass"] = passed
        print(("PASS" if passed else "FAIL") +
              ": both timing controls must preserve full results/credits/semantic coverage")
        print("LIMIT: core accept/complete/arbitration and missing mandatory V functionality remain open")
        return 0 if passed else 1
    except (OSError, RuntimeError) as error:
        record["pass"], record["error"] = False, str(error)
        print("FAIL: " + str(error))
        return 1
    finally:
        (root / "control_result.json").write_text(json.dumps(record, indent=2) + "\n")


if __name__ == "__main__":
    sys.exit(main())
