#!/usr/bin/env python3
"""Actual CLI builds and runs, comparing architectural outputs across model threads."""
import json
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import time

root = Path(__file__).resolve().parents[1]
out = root / "results/controls/verification_threading"
cases = ["core.b_program", "diel.scalar_core"]
records = []
fields = ("case", "verdict", "detail", "seed", "max_cycles", "checks", "failures", "first_mismatch")
expected = {case: json.loads((out / "baseline" / case / "p3/result.json").read_text()) for case in cases}
for label, threads in (("baseline_warm", 1), ("threaded_clean", 2), ("threaded_warm", 2)):
    stage = out / label
    cmd = [sys.executable, str(root / "tools/run_unit.py"), "--profile", "p3",
           "--jobs", "2", "--threads", str(threads), "--build-jobs", "8", "--seed", "0",
           "--out", str(stage)]
    for case in cases:
        cmd += ["--case", case]
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    start = time.perf_counter()
    result = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
    wall = time.perf_counter() - start
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    stage.mkdir(parents=True, exist_ok=True)
    (stage / "command.log").write_text("$ " + " ".join(cmd) + "\n" + result.stdout + result.stderr)
    assert result.returncode == 0, (label, result.stdout, result.stderr)
    compared = []
    for case in cases:
        actual = json.loads((stage / case / "p3/result.json").read_text())
        assert {key: actual[key] for key in fields} == {key: expected[case][key] for key in fields}, case
        provenance = actual["provenance"]
        assert not provenance.get("input_drift"), case
        for key in ("design_build_id", "config_inputs", "production_rtl", "generated_rtl", "source_sha256"):
            assert provenance[key] == expected[case]["provenance"][key], (case, key)
        assert "--threads %d" % threads in provenance["build_command"]
        assert "--build-jobs 8" in provenance["build_command"]
        shutil.copy2(root / "build/p3/unit" / case / "build_identity.json", stage / case / "p3/build_identity.json")
        compared.append({"case": case, "observed": {key: actual[key] for key in fields},
                         "test_binary_sha256": provenance["test_binary_sha256"],
                         "design_build_id": provenance["design_build_id"]})
    records.append({"stage": label, "model_threads": threads, "case_workers": 2,
                    "build_jobs_per_case": 8, "wall_seconds": round(wall, 6),
                    "user_seconds": round(after.ru_utime - before.ru_utime, 6),
                    "system_seconds": round(after.ru_stime - before.ru_stime, 6),
                    "command": cmd, "exit_code": result.returncode, "cases": compared})
    (out / "benchmark.json").write_text(json.dumps({"schema_version": 1, "records": records,
         "scope": "actual unchanged architecture, seed and inputs; cached timings include CLI startup/identity checks",
         "verdict": "PASS" if len(records) == 3 else "IN_PROGRESS"}, indent=2) + "\n")
    print("PASS", label, "wall_seconds=", round(wall, 3), flush=True)
print("PASS one/two-thread architecture and timing comparisons", flush=True)
