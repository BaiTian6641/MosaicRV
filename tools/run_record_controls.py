#!/usr/bin/env python3
"""Exercise canonical-task rejection in the real record and coverage commands.

Malformed record snapshots are preserved under results/controls/record_ownership;
no processor corpus, goldens, live configuration or delivery record is changed.
"""

from __future__ import annotations

import copy
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "results" / "controls" / "record_ownership"


def save(path: Path, value: dict) -> str:
    path.parent.mkdir(parents=True, exist_ok=True)
    data = (json.dumps(value, indent=1, ensure_ascii=False) + "\n").encode()
    path.write_bytes(data)
    return hashlib.sha256(data).hexdigest()


def invoke(checker: str, registry: Path, status: Path) -> subprocess.CompletedProcess:
    # Run a fresh interpreter for every input: the checker reads the supplied
    # files normally; only input paths differ from its shipping CLI defaults.
    if checker == "records":
        setup = (
            "import sys; sys.path.insert(0, sys.argv[1]); import check_records; "
            "check_records.REGISTRY=sys.argv[2]; check_records.STATUS=sys.argv[3]; "
            "sys.argv=['check_records.py']; sys.exit(check_records.main())"
        )
    else:
        setup = (
            "import sys; sys.path.insert(0, sys.argv[1]); import check_coverage; "
            "check_coverage.config_check.CONFIG_ROOT=sys.argv[2]; "
            "sys.argv=['check_coverage.py']; sys.exit(check_coverage.main())"
        )
    args = [str(ROOT / "tools"), str(registry), str(status)]
    if checker == "coverage":
        args = [str(ROOT / "tools"), str(status.parent.parent)]
    return subprocess.run([sys.executable, "-c", setup, *args], cwd=ROOT,
                          text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=60)


def main() -> int:
    registry = json.loads((ROOT / "tests/unit/registry.json").read_text())
    status = json.loads((ROOT / "config/status/implementation_status.json").read_text())
    ladder = json.loads((ROOT / "config/capability_ladder.json").read_text())
    names = list(registry["cases"])
    if not names:
        print("FAIL no registered case available for the owner control")
        return 1
    rows = []
    baseline_hashes = None
    scenarios = [
        ("shipping", None, None),
        ("registry_alias", "registry", "I-059a"),
        ("delivered_unknown", "delivered_tasks", "I-999"),
        ("evidence_unknown", "evidence", "I-999"),
        ("blocked_unknown", "blocked_tasks", "I-999"),
        ("resolved_unknown", "resolved_blocks", "I-999"),
    ]
    for name, field, task in scenarios:
        candidate_registry = copy.deepcopy(registry)
        candidate_status = copy.deepcopy(status)
        if field == "registry":
            candidate_registry["cases"][names[0]]["task"] = task
        elif field == "delivered_tasks":
            candidate_status[field].append(task)
        elif field is not None:
            candidate_status.setdefault(field, {})[task] = {}
        directory = OUT / name
        registry_path = directory / "registry.json"
        status_path = directory / "config/status/implementation_status.json"
        hashes = (save(registry_path, candidate_registry),
                  save(status_path, candidate_status))
        save(directory / "config/capability_ladder.json", ladder)
        if field is None:
            baseline_hashes = hashes
        checkers = ["records", "coverage"] if field in (None, "delivered_tasks") else ["records"]
        for checker in checkers:
            run = invoke(checker, registry_path, status_path)
            (directory / (checker + ".log")).write_text(run.stdout)
            expected = 0 if field is None else 1
            named = field is None or ("undefined task" in run.stdout and task in run.stdout)
            differs = field is None or hashes != baseline_hashes
            ok = run.returncode == expected and named and differs
            first = next((line.strip() for line in run.stdout.splitlines()
                          if "undefined task" in line), "shipping input accepted")
            rows.append({"scenario": name, "checker": checker,
                         "exit": run.returncode, "expected_exit": expected,
                         "input_hashes": hashes, "first_failure": first,
                         "verdict": "PASS" if ok else "FAIL"})
            print("%s %s/%s exit=%d %s" %
                  ("PASS" if ok else "FAIL", name, checker, run.returncode, first))
    save(OUT / "result.json", {"scope": "canonical record namespace rejection",
                              "results": rows})
    return 0 if all(row["verdict"] == "PASS" for row in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
