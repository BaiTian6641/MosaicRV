#!/usr/bin/env python3
"""Clean-build behavioral controls for the configuration-derived IQ oracle."""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import run_unit

CASE = "iq.wakeup_insert_select"
DEFINES = (
    "MOSAIC_IQ_MUTANT_NO_GEN_CHECK",
    "MOSAIC_IQ_MUTANT_NO_SAME_CYCLE_WAKEUP",
    "MOSAIC_IQ_MUTANT_UNSTABLE_GRANT",
    "MOSAIC_IQ_MUTANT_DROP_ON_GRANT",
    "MOSAIC_IQ_MUTANT_NARROW_AGE",
    "MOSAIC_IQ_MUTANT_REFUSED_INSERT_ADVANCES",
    "MOSAIC_IQ_MUTANT_META_SWAP",
    "MOSAIC_IQ_MUTANT_NO_DST_CHECK",
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--only")
    args = parser.parse_args()
    root = Path(run_unit.REPO_ROOT)
    entry = run_unit.load_registry()["cases"][CASE]
    controls = [define for define in DEFINES if args.only is None or args.only in define]
    if not controls:
        parser.error("--only matches no IQ control")
    records = []
    shipping_hash = ""
    for define in [None] + controls:
        label = define or "shipping"
        build_id = CASE + ".control." + label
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
        out = root / "results" / "controls" / "iq" / args.profile / label
        out.mkdir(parents=True, exist_ok=True)
        command = [str(binary), "--case", CASE, "--out", str(out), "--seed", "1",
                   "--max-cycles", str(entry["max_cycles"])]
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=600)
        log = result.stdout.decode("utf-8", "replace")
        (out / "run.log").write_text(log)
        data = json.loads((out / "result.json").read_text())
        first = data.get("first_mismatch") or next(iter(data.get("failed_checks", [])), "")
        build_command = (directory / "build_command.txt").read_text()
        if define is None:
            shipping_hash = digest
            caught = result.returncode == 0 and data["verdict"] == "PASS"
        else:
            caught = (result.returncode == 1 and data["verdict"] == "FAIL" and
                      digest != shipping_hash and "-D" + define in build_command and
                      bool(first) and "max-cycles" not in first)
        records.append({"label": label, "sha256": digest, "first_failure": first,
                        "build_command": build_command, "run_command": command,
                        "exit": result.returncode, "caught": caught, "result": data})
        (out.parent / "summary.json").write_text(json.dumps(
            {"case": CASE, "profile": args.profile, "runs": records}, indent=2) + "\n")
        print(label + ": " + ("PASS" if caught else "MISS") +
              " exit=" + str(result.returncode) + " sha256=" + digest, flush=True)
        if define:
            print(first, flush=True)
        if not caught:
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
