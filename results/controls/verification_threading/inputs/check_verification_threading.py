#!/usr/bin/env python3
"""Throwaway behavioral refusals; no builds or synthetic PASS evidence."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / "tools"))
import verify

out = root / "results/controls/verification_threading"
out.mkdir(parents=True, exist_ok=True)
records = []
cpus = os.cpu_count() or 1
for runner, selection in (("run_unit.py", ["--case", "core.b_program"]),
                          ("verify.py", ["--suite", "scalar-decode-v1"])):
    for flags, diagnostic in ((["--jobs", "0"], "must be positive"),
                              (["--threads", "0"], "must be positive"),
                              (["--build-jobs", "0"], "must be positive"),
                              (["--jobs", str(cpus + 1), "--build-jobs", "1"], "host CPUs")):
        cmd = [sys.executable, str(root / "tools" / runner), *selection, *flags]
        result = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
        assert result.returncode == 2 and diagnostic in result.stderr, (cmd, result)
        records.append({"command": cmd, "exit_code": result.returncode,
                        "diagnostic": diagnostic, "stderr": result.stderr})
cmd = [sys.executable, str(root / "tools/run_unit.py"), "--case", "core.b_program",
       "--case", "core.b_program"]
result = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
assert result.returncode == 2 and "duplicate case IDs" in result.stderr
records.append({"command": cmd, "exit_code": result.returncode, "stderr": result.stderr})
duplicate_out = out / "duplicate_suite_must_not_exist"
assert not duplicate_out.exists()
assert verify.run_suite("p3", "duplicate", {"cases": ["core.b_program", "core.b_program"]},
                        0, str(duplicate_out)) is False
assert not duplicate_out.exists()
records.append({"suite": "duplicate", "verdict": "REFUSED", "output_created": False})
(out / "boundary_checks.json").write_text(json.dumps({"schema_version": 1,
    "host_cpus": cpus, "records": records, "verdict": "PASS"}, indent=2) + "\n")
print("PASS verification concurrency boundaries: 10 observed refusals")
