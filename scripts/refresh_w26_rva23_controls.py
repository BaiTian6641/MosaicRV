#!/usr/bin/env python3
"""Run the M25/M53 controls and publish their observed build-bound summaries."""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import run_unit
import run_scalar_diel_controls as scalar
import run_vs_timer_controls as timer

PROFILE = "p3"
SCALAR_CMD = ["python3", "-B", "tools/run_scalar_diel_controls.py", "--profile", PROFILE]
TIMER_CMD = ["python3", "-B", "tools/run_vs_timer_controls.py"]


def input_snapshot():
    cases = run_unit.load_registry()["cases"]
    return {case: run_unit._case_identity(PROFILE, case, cases[case], "")
            for case in (scalar.CASE_ID, timer.hcsr.CASE)}


def save_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(".new")
    temporary.write_text(json.dumps(data, indent=1) + "\n")
    temporary.replace(path)


def summarize(before, timer_output):
    if before != input_snapshot():
        raise RuntimeError("Design inputs changed while the controls were running")
    build = ROOT / "build" / PROFILE
    scalar_dir = build / "scalar_diel_controls"
    record = json.loads((scalar_dir / "control_result.json").read_text())
    sha = run_unit.build_identity.sha256_file
    if (not record["caught"] or record["mutant_exit"] != 1 or
            sha(scalar_dir / "shipping" / scalar.CASE_ID) != record["shipping_sha256"] or
            sha(scalar_dir / scalar.DEFINE / scalar.CASE_ID) != record["mutant_sha256"]):
        raise RuntimeError("M25 binary hashes or detection outcome disagree")
    record.update(design_build_id=before[scalar.CASE_ID]["design_build_id"],
                  source_sha256=before[scalar.CASE_ID]["source_sha256"],
                  build_command=(scalar_dir / scalar.DEFINE / "build_command.txt").read_text().strip(),
                  inputs_unchanged=True, command=" ".join(SCALAR_CMD))

    timer_dir = build / "vs_timer_controls"
    cases = [("shipping", "", "", "shipping", "RESULT PASS"), *timer.MUTANTS]
    timer_rows = []
    for define, _, _, defect, expected in cases:
        directory = timer_dir / define
        case = timer.hcsr.CASE
        observation = re.search(rf"^{define} sha256=([a-f0-9]{{64}}) exit=(\d+) ", timer_output, re.M)
        if not observation:
            raise RuntimeError(f"Missing parent observation of {define}")
        digest, exit_code = observation[1], int(observation[2])
        command = (directory / "build_command.txt").read_text().strip()
        result = json.loads((timer_dir / f"out-{define}" / "result.json").read_text())
        run_log = (directory / "run.log").read_text()
        if digest != sha(directory / case) or exit_code != int(define != "shipping"):
            raise RuntimeError(f"Observed exit or binary digest disagrees for {define}")
        row = dict(define=define, defect=defect, expected=expected, sha256=digest,
                   result=result, command=command, run_log=run_log, parent_observed_exit=exit_code)
        if define == "shipping":
            if result["verdict"] != "PASS" or result["failures"] or not result["checks"]:
                raise RuntimeError("The M53 shipping prerequisite did not pass")
            row["provenance"] = dict(before[case], build_command=command,
                                     test_binary_sha256=digest, observed_exit=exit_code)
        else:
            first = next((line for line in run_log.splitlines() if line.startswith("MISMATCH ")), "")
            if (result["verdict"] != "FAIL" or digest == timer_rows[0]["sha256"] or
                    f"-D{define}" not in command.split() or expected not in first):
                raise RuntimeError(f"M53 control {define} did not catch the named first failure")
        timer_rows.append(row)
    save_json(ROOT / "results/controls/scalar_diel/p3/summary.json", record)
    save_json(ROOT / "results/controls/hypervisor_vs_timer/summary.json", timer_rows)


def main():
    before = input_snapshot()
    subprocess.run(SCALAR_CMD, cwd=ROOT, check=True)
    result = subprocess.run(TIMER_CMD, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(result.stdout, end="")
    result.check_returncode()
    summarize(before, result.stdout)


if __name__ == "__main__":
    main()
