#!/usr/bin/env python3
"""Clean integrated I-093 virtual-source controls.

A control requires a clean compile, its recorded -D, a distinct binary, exit1,
a matching RESULT FAIL and the intended semantic identifier in the first
failure. Timeouts/other failures are MISS, never evidence. Old CSR-only
suppression controls were redundant under special-head retirement isolation.
CSR-head isolation is checked by the architectural programs; an attempted
guard-removal control survived because the precise system service also enforces
the boundary. That inert control is removed, not counted or forced to bite.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

import run_unit
from mosaic import build_identity

ROOT = Path(run_unit.REPO_ROOT)
CASE = "hypervisor.core_interrupt_boundary"
CONTROLS = [
    ("MOSAIC_INTERRUPT_MUTANT_HV_NO_HIE", ("HV_IRQ_PENDING_WINDOW", "HV_IRQ_PREARM")),
    ("MOSAIC_INTERRUPT_MUTANT_HV_NO_HIDELEG", ("HV_IRQ_VS_SIE", "HV_IRQ_DESTINATION")),
    ("MOSAIC_INTERRUPT_MUTANT_HV_NO_VS_SIE", ("HV_IRQ_VS_SIE", "HV_IRQ_PREARM")),
    ("MOSAIC_INTERRUPT_MUTANT_HV_IN_M", ("HV_IRQ_M_MODE",)),
    ("MOSAIC_INTERRUPT_MUTANT_IRQ_OUTSIDE_BOUNDARY", ("HV_IRQ_PREARM", "HV_IRQ_EPC", "HV_IRQ_TRAP_RETIRE")),
    ("MOSAIC_CSR_MUTANT_VSCAUSE_NO_TRANSLATE", ("HV_IRQ_TRANSLATED_CAUSE",)),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_SIGNED_COMPARE", ("HV_TIMER_UNSIGNED_WRAP", "HV_TIMER_EQUALITY_TAKE", "HV_IRQ_VS_SIE")),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_OFFSET", ("HV_TIMER_OFFSET_ZERO", "HV_TIMER_EQUALITY_TAKE")),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_IGNORE_HGATE", ("HV_TIMER_HGATE",)),
    ("MOSAIC_CSR_MUTANT_VSTIMECMP_MANUAL_CLOBBER", ("HV_TIMER_MANUAL_PENDING",)),
]


def first_failure(log: str) -> str:
    return next((line for line in log.splitlines()
                 if line.startswith(("CHECK FAILED", "MISMATCH"))), "")


def run_cell(profile: str, entry: dict, define: str | None) -> dict:
    run_unit.enforce_acceptance_stop(CASE, entry)
    label = define or "shipping"
    build = ROOT / "build" / profile / "virtual_irq_controls" / label
    out = ROOT / "results/controls/virtual_irq_core" / label
    shutil.rmtree(build, ignore_errors=True)
    build.mkdir(parents=True)
    out.mkdir(parents=True, exist_ok=True)
    rtl = entry["rtl"]
    packages = [p for p in rtl if Path(p).name == "mosaic_pkg.sv"]
    sources = packages + [p for p in rtl if p not in packages] + entry.get("sv", []) + entry.get("cpp", []) + run_unit.SHARED_CPP
    command = ["verilator", *run_unit.VERILATOR_FLAGS, "--top-module", entry["top"], "-Mdir", str(build / "obj_dir")]
    for directory in (ROOT / "build" / profile / "sim", ROOT / "rtl/core", ROOT / "rtl/common", ROOT / "build" / profile / "rtl"):
        command.append("-I" + str(directory))
    for directory in (ROOT / "sim/common", ROOT / "build" / profile / "sim"):
        command += ["-CFLAGS", "-I" + str(directory)]
    if define:
        command.append("-D" + define)
    binary = build / CASE
    command += ["-o", str(binary), *[str(ROOT / p) for p in sources]]
    identity = build_identity.design_description(str(ROOT), profile)
    source_ids = build_identity.case_source_hashes(str(ROOT), entry, run_unit.SHARED_CPP)
    record = {"define": define, "profile": profile, "case": CASE,
              "build_command": command, "design_build_id": build_identity.description_id(identity),
              "source_sha256": source_ids}
    compile_run = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
    (out / "build.log").write_text(compile_run.stdout + compile_run.stderr)
    record["build_exit"] = compile_run.returncode
    if compile_run.returncode:
        return record
    record["binary_sha256"] = hashlib.sha256(binary.read_bytes()).hexdigest()
    command = [str(binary), "--case", CASE, "--out", str(out), "--seed", str(entry.get("seed", 1)), "--max-cycles", str(entry["max_cycles"])]
    record["run_command"] = command
    try:
        observed = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=180)
        log = observed.stdout + observed.stderr
        record.update(observed_exit=observed.returncode, first_failure=first_failure(log),
                      matching_result=next((line for line in log.splitlines() if line.startswith("RESULT ") and line.split()[2:3] == [CASE]), ""))
    except subprocess.TimeoutExpired as exc:
        log = (exc.stdout or b"").decode() + (exc.stderr or b"").decode()
        record.update(observed_exit=None, timed_out=True, first_failure=first_failure(log))
    (out / "run.log").write_text(log)
    record["inputs_unchanged"] = identity == build_identity.design_description(str(ROOT), profile) and source_ids == build_identity.case_source_hashes(str(ROOT), entry, run_unit.SHARED_CPP)
    (out / "observation.json").write_text(json.dumps(record, indent=1) + "\n")
    return record


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p3", choices=["p3"])
    parser.add_argument("--only")
    args = parser.parse_args()
    selected = [(define, rules) for define, rules in CONTROLS if args.only is None or args.only in define]
    if not selected:
        parser.error("no matching controls")
    entry = run_unit.load_registry()["cases"][CASE]
    shipping = run_cell(args.profile, entry, None)
    records = [shipping]
    shipping_ok = shipping.get("observed_exit") == 0 and shipping.get("matching_result", "").startswith("RESULT PASS ") and shipping.get("inputs_unchanged")
    print("shipping", "PASS" if shipping_ok else "FAIL", flush=True)
    if shipping_ok:
        for define, rules in selected:
            record = run_cell(args.profile, entry, define)
            record["expected_rules"] = list(rules)
            record["accepted"] = (record.get("observed_exit") == 1 and record.get("matching_result", "").startswith("RESULT FAIL ") and record.get("inputs_unchanged") and record.get("binary_sha256") != shipping["binary_sha256"] and any(rule in record.get("first_failure", "") for rule in rules))
            records.append(record)
            print(define, "PASS" if record["accepted"] else "MISS", record.get("first_failure", "build/timeout failure"), flush=True)
    summary = {"scope": "integrated guest virtual-source controls; CSR isolation is positive-only, not full H/Sha", "shipping": shipping_ok, "records": records}
    (ROOT / "results/controls/virtual_irq_core/summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    return 0 if shipping_ok and len(records) == len(selected) + 1 and all(record["accepted"] for record in records[1:]) else 1


if __name__ == "__main__":
    raise SystemExit(main())
