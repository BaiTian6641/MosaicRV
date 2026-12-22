#!/usr/bin/env python3
"""Clean physical-LSU consumer controls; requires a generated two-pipe fixture."""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import run_unit

CASE = "lsu.physical_count"
CONTROLS = (
    ("MOSAIC_LQ_MUTANT_COMPLETION_FORWARD", "rtl/core/lsu_cache/mosaic_load_queue.sv", "forwarding_snapshot_survives_store_removal_bytes"),
    ("MOSAIC_LQ_MUTANT_RESPONSE_HEAD", "rtl/core/lsu_cache/mosaic_load_queue.sv", "younger_fault_cannot_retire_before_older_load"),
    ("MOSAIC_SQ_MUTANT_INFLIGHT_LIMIT_OFF", "rtl/core/lsu_cache/mosaic_store_queue.sv", "ordinary_stores_keep_final_byte_order"),
    ("MOSAIC_LSU_MUTANT_KILLED_LR_SET", "rtl/core/lsu_cache/mosaic_lsu_endpoint.sv", "killed_lr_cannot_resurrect_reservation"),
    ("MOSAIC_LSU_MUTANT_FREE_ON_FLUSH", "rtl/core/lsu_cache/mosaic_lsu_endpoint.sv", "no_pipe_reuse_before_old_response_absorption"),
    ("MOSAIC_LSU_POOL_MUTANT_HOLD_WITHDRAWN", "rtl/core/lsu_cache/mosaic_lsu_pool.sv", "cancelled_stalled_request_releases_memory_selection"),
)

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--only")
    args = parser.parse_args()
    root = Path(run_unit.REPO_ROOT)
    manifest = json.loads((root / "build" / args.profile / "manifest.json").read_text())
    if manifest["geometry"]["lsu"]["units"] != 2:
        parser.error("physical controls require a generated two-pipe fixture")
    entry = run_unit.load_registry()["cases"][CASE]
    selected = [c for c in CONTROLS if args.only is None or args.only in c[0]]
    if not selected:
        parser.error("no control matches --only")
    for define, source, _ in selected:
        if source not in entry["rtl"] or "`ifdef " + define not in (root / source).read_text():
            parser.error("consumer sources do not read " + define)
    records = []
    shipping_hash = ""
    for define, source, expected in [(None, "shipping", "")] + selected:
        label = define or "shipping"
        build_id = CASE + ".resource_control." + label
        directory = root / "build" / args.profile / "unit" / build_id
        shutil.rmtree(directory, ignore_errors=True)
        flags = run_unit.VERILATOR_FLAGS
        run_unit.VERILATOR_FLAGS = flags + (["-D" + define] if define else [])
        try:
            log, _ = run_unit.build_case(args.profile, build_id, entry)
        except RuntimeError as error:
            print("BUILD FAIL " + label + "\n" + str(error))
            return 1
        finally:
            run_unit.VERILATOR_FLAGS = flags
        (directory / "build.log").write_text(log)
        binary = directory / build_id
        with binary.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        out = root / "results" / "controls" / "lsu_pipes" / args.profile / (label + "." + digest[:16])
        out.mkdir(parents=True, exist_ok=True)
        command = [str(binary), "--case", CASE, "--out", str(out), "--seed", "1", "--max-cycles", str(entry["max_cycles"])]
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600)
        run_log = result.stdout.decode("utf-8", "replace")
        (out / "run.log").write_text(run_log)
        data = json.loads((out / "result.json").read_text()) if (out / "result.json").exists() else {}
        first = data.get("first_mismatch", "")
        build_command = (directory / "build_command.txt").read_text()
        if define is None:
            shipping_hash = digest
            caught = result.returncode == 0 and data.get("verdict") == "PASS" and data.get("case") == CASE
        else:
            caught = (result.returncode == 1 and data.get("verdict") == "FAIL" and data.get("case") == CASE
                      and digest != shipping_hash and "-D" + define in build_command and expected in first)
        records.append({"define": define, "source": source, "expected": expected, "binary_sha256": digest,
                        "build_command": build_command, "run_command": command, "exit": result.returncode,
                        "caught": caught, "result": data})
        (out.parent / "summary.json").write_text(json.dumps(records, indent=2) + "\n")
        print(label + ": " + ("CAUGHT" if define and caught else "PASS" if caught else "MISS") + " exit=" + str(result.returncode), flush=True)
        if define:
            print(first, flush=True)
        if not caught:
            return 1
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
