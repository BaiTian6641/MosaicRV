#!/usr/bin/env python3
"""Prove full retirement counts and explicit instret write precedence."""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import run_unit

CASE = "csr.precise_trap_mret"
CONTROLS = ("MOSAIC_CSR_MUTANT_INSTRET_WRITE_COUNTS", "MOSAIC_CSR_MUTANT_INSTRET_GROUP_BOOL")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p0")
    args = parser.parse_args()
    root = Path(run_unit.REPO_ROOT)
    manifest = json.loads((root / "build" / args.profile / "manifest.json").read_text())
    if manifest["profile"] != "p0":
        parser.error("this independent M-mode CSR model requires logical profile p0")
    entry = run_unit.load_registry()["cases"][CASE]
    records = []
    shipping_hash = ""
    for define in [None] + list(CONTROLS):
        label = define or "shipping"
        build_id = CASE + ".count_control." + label
        directory = root / "build" / args.profile / "unit" / build_id
        shutil.rmtree(directory, ignore_errors=True)
        flags = run_unit.VERILATOR_FLAGS
        run_unit.VERILATOR_FLAGS = flags + (["-D" + define] if define else [])
        try:
            log, _ = run_unit.build_case(args.profile, build_id, entry)
        except RuntimeError as error:
            print("FAIL: " + str(error))
            return 1
        finally:
            run_unit.VERILATOR_FLAGS = flags
        (directory / "build.log").write_text(log)
        binary = directory / build_id
        with binary.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        out = root / "results" / "controls" / "csr_counts" / args.profile / label
        out.mkdir(parents=True, exist_ok=True)
        command = [str(binary), "--case", CASE, "--out", str(out), "--seed", "1",
                   "--max-cycles", str(entry["max_cycles"])]
        run = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600)
        (out / "run.log").write_text(run.stdout.decode("utf-8", "replace"))
        data = json.loads((out / "result.json").read_text())
        first = data.get("first_mismatch", "")
        build_command = (directory / "build_command.txt").read_text()
        if define is None:
            shipping_hash = digest
            caught = run.returncode == 0 and data["verdict"] == "PASS"
        else:
            caught = (run.returncode == 1 and data["verdict"] == "FAIL" and digest != shipping_hash and
                      "-D" + define in build_command and "counters" in first and "minstret" in first)
        records.append({"label": label, "sha256": digest, "build_command": build_command,
                        "run_command": command, "exit": run.returncode, "caught": caught, "result": data})
        (out.parent / "summary.json").write_text(json.dumps(
            {"case": CASE, "variant": args.profile, "retire_width": manifest["geometry"]["rob"].get(
                "commit_width", manifest["geometry"]["rename"]["dispatch_width"]), "runs": records}, indent=2) + "\n")
        print(label + ": " + ("PASS" if caught else "MISS") + " exit=" + str(run.returncode), flush=True)
        if define: print(first, flush=True)
        if not caught: return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
