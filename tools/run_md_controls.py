#!/usr/bin/env python3
"""Rebuild real MD resource/identity defects against the consumer bench.

Requires an already-generated profile with 2..4 MUL/DIV engines. Every build is
isolated and clean; shipping must pass, and each real RTL mutant must change the
binary, exit 1, and name its consumer-visible admission or identity failure.

    python3 tools/run_md_controls.py --profile COUNT2_PROFILE
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

import run_unit

CASE = "muldiv.engine_arbitration"
SOURCE = "rtl/core/backend/mosaic_md_unit.sv"
CONTROLS = (
    (
        "MOSAIC_CORE_MUTANT_MD_EXTRA_ENGINE_DISABLED",
        "only engine 0 admits work; the younger independent operation cannot overlap the older division",
        "overlap: a second independent operation is accepted while division executes",
    ),
    (
        "MOSAIC_CORE_MUTANT_MD_RESULT_IDENTITY",
        "the younger engine's result carries engine 0's destination tag/generation",
        "out-of-order word multiply: completion preserves hart, ROB/uop and PRF generations",
    ),
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--only", default=None)
    args = parser.parse_args()
    root = Path(run_unit.REPO_ROOT)
    manifest = json.loads((root / "build" / args.profile / "manifest.json").read_text())
    engines = manifest["geometry"]["fabric"]["mul_div_units"]
    if not 2 <= engines <= 4:
        parser.error("the controls require a generated 2..4-engine MD profile")
    entry = run_unit.load_registry()["cases"][CASE]
    if SOURCE not in entry["rtl"]:
        parser.error(SOURCE + " is not in the consumer case's RTL sources")
    selected = [control for control in CONTROLS if args.only is None or args.only in control[0]]
    if not selected:
        parser.error("no control matches --only")
    source = (root / SOURCE).read_text()
    for define, _, _ in selected:
        if "`ifdef " + define not in source:
            parser.error("the real RTL does not read " + define)

    records = []
    shipping_hash = ""
    controls = [(None, "shipping", "")] + selected
    for define, defect, expected in controls:
        label = define or "shipping"
        build_id = CASE + ".md_control." + label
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
        out = root / "results" / "controls" / "md_engines" / args.profile / label
        shutil.rmtree(out, ignore_errors=True)
        out.mkdir(parents=True)
        command = [str(binary), "--case", CASE, "--out", str(out), "--seed", "1",
                   "--max-cycles", str(entry["max_cycles"])]
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, timeout=600)
        run_log = result.stdout.decode("utf-8", "replace")
        (out / "run.log").write_text(run_log)
        result_path = out / "result.json"
        data = json.loads(result_path.read_text()) if result_path.exists() else {}
        first = data.get("first_mismatch", "")
        build_command = (directory / "build_command.txt").read_text()
        attributed = data.get("case") == CASE
        if define is None:
            shipping_hash = digest
            caught = (result.returncode == 0 and attributed and data.get("verdict") == "PASS" and
                      data.get("detail", "").startswith("engines=" + str(engines) + " ") and
                      "RESULT PASS " + CASE + " " in run_log)
        else:
            caught = (result.returncode == 1 and attributed and data.get("verdict") == "FAIL" and
                      digest != shipping_hash and "-D" + define in build_command and
                      expected in first and "CHECK FAILED: " + expected in run_log)
        records.append({"label": label, "defect": defect, "sha256": digest,
                        "build_command": build_command, "run_command": command,
                        "exit": result.returncode, "caught": caught, "result": data})
        (out.parent / "summary.json").write_text(json.dumps(
            {"case": CASE, "variant": args.profile, "md_engines": engines, "runs": records},
            indent=2) + "\n")
        print(label + ": " + ("PASS" if caught else "MISS") +
              " exit=" + str(result.returncode), flush=True)
        if define:
            print(first, flush=True)
        if not caught:
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
