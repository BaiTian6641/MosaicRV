#!/usr/bin/env python3
"""Rebuild VRF grant-event counters with their original frozen-counter defects."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

import run_unit

CASE = "vrf.mapping_aliases"
CONTROLS = (
    ("MOSAIC_VRF_MUTANT_READ_GRANT_COUNTER_FROZEN", "rd_gnt_event_accounting"),
    ("MOSAIC_VRF_MUTANT_WRITE_GRANT_COUNTER_FROZEN", "wr_gnt_event_accounting"),
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p2")
    args = parser.parse_args()
    entry = run_unit.load_registry()["cases"][CASE]
    root = Path(run_unit.REPO_ROOT)
    records = []
    shipping_hash = ""
    for define, expected in ((None, None),) + CONTROLS:
        label = define or "shipping"
        build_id = CASE + ".grant_control." + label
        directory = root / "build" / args.profile / "unit" / build_id
        shutil.rmtree(directory, ignore_errors=True)
        flags = run_unit.VERILATOR_FLAGS
        run_unit.VERILATOR_FLAGS = flags + (["-D" + define] if define else [])
        try:
            build_log, _ = run_unit.build_case(args.profile, build_id, entry)
        except RuntimeError as error:
            print("FAIL: " + str(error))
            return 1
        finally:
            run_unit.VERILATOR_FLAGS = flags
        (directory / "build.log").write_text(build_log)
        binary = directory / build_id
        with binary.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        out = root / "results" / "controls" / "vrf_grants" / args.profile / label
        out.mkdir(parents=True, exist_ok=True)
        command = [str(binary), "--case", CASE, "--out", str(out), "--seed", "1",
                   "--max-cycles", str(entry["max_cycles"])]
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=600)
        log = result.stdout.decode("utf-8", "replace")
        (out / "run.log").write_text(log)
        data = json.loads((out / "result.json").read_text())
        build_command = (directory / "build_command.txt").read_text()
        if define is None:
            shipping_hash = digest
            caught = result.returncode == 0 and data["verdict"] == "PASS"
        else:
            caught = (result.returncode == 1 and data["verdict"] == "FAIL" and
                      digest != shipping_hash and "-D" + define in build_command and
                      expected in data.get("first_mismatch", ""))
        records.append({"label": label, "sha256": digest,
                        "build_command": build_command, "run_command": command,
                        "exit": result.returncode, "caught": caught, "result": data})
        (out.parent / "summary.json").write_text(json.dumps(
            {"case": CASE, "profile": args.profile, "runs": records}, indent=2) + "\n")
        print(label + ": " + ("PASS" if caught else "MISS") +
              " exit=" + str(result.returncode) + " sha256=" + digest)
        if define:
            print(data.get("first_mismatch", ""))
        if not caught:
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
