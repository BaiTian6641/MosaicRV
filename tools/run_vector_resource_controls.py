#!/usr/bin/env python3
"""Clean vector pool and packet controls; no timing/counter-only defect accepted."""
from __future__ import annotations
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import run_unit

CONTROLS = {
    "rvv.exec_pool": (
        ("MOSAIC_VEC_POOL_MUTANT_LOST_LANE", "rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv", "alias-vadd-full: architectural-byte v4"),
        ("MOSAIC_VEC_POOL_MUTANT_ALIAS_CLOBBER", "rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv", "alias-vadd-full: architectural-byte v4"),
        ("MOSAIC_VEC_POOL_MUTANT_NEWFP_SERIAL", "rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv",
         "fp-fma-wave-overlap: simultaneous genuine granted VRF reads"),
    ),
    "rvv.packet_width": (
        ("MOSAIC_VEC_CHAIN_MUTANT_STALE_PACKET", "rtl/core/fpu_vpu/mosaic_vec_chain.sv", "current-generation-forwarded-byte: architectural-byte producer[3]"),
    ),
}

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True)
    parser.add_argument("--case", choices=tuple(CONTROLS), default="rvv.exec_pool")
    parser.add_argument("--only")
    args = parser.parse_args()
    root = Path(run_unit.REPO_ROOT)
    manifest = json.loads((root / "build" / args.profile / "manifest.json").read_text())
    geometry = manifest["geometry"]
    if args.case == "rvv.exec_pool" and geometry["fabric"].get("vec_units", 1) * geometry["vector"].get("lanes", 1) < 2:
        parser.error("pool controls require at least two generated physical slots")
    entry = run_unit.load_registry()["cases"][args.case]
    selected = [c for c in CONTROLS[args.case] if args.only is None or args.only in c[0]]
    if not selected:
        parser.error("no control matches --only")
    for define, source, _ in selected:
        source_text = (root / source).read_text()
        if source not in entry["rtl"] or not any(
            "`" + directive + " " + define in source_text for directive in ("ifdef", "ifndef", "elsif")
        ):
            parser.error("consumer sources do not read " + define)
    records = []
    shipping_hash = ""
    for define, source, expected in [(None, "shipping", "")] + selected:
        label = define or "shipping"
        build_id = args.case + ".resource_control." + label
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
        out = root / "results" / "controls" / "vector_resources" / args.case / args.profile / (label + "." + digest[:16])
        out.mkdir(parents=True, exist_ok=True)
        command = [str(binary), "--case", args.case, "--out", str(out), "--seed", "1", "--max-cycles", str(entry["max_cycles"])]
        result = subprocess.run(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=600)
        run_log = result.stdout.decode("utf-8", "replace")
        (out / "run.log").write_text(run_log)
        data = json.loads((out / "result.json").read_text()) if (out / "result.json").exists() else {}
        first = data.get("first_mismatch", "")
        if not first and data.get("failed_checks"):
            first = data["failed_checks"][0]
        build_command = (directory / "build_command.txt").read_text()
        if define is None:
            shipping_hash = digest
            caught = result.returncode == 0 and data.get("verdict") == "PASS" and data.get("case") == args.case
        else:
            caught = (result.returncode == 1 and data.get("verdict") == "FAIL" and data.get("case") == args.case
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
