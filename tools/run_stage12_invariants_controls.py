#!/usr/bin/env python3
"""Positive and negative RTL mutant controls for V-026, V-027, V-030, V-031, V-032, V-033."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import run_unit

CONTROLS = {
    "muldiv.long_latency_and_reuse": (
        ("MOSAIC_MULDIV_MUTANT_DIV0_ZERO", "rtl/core/backend/mosaic_muldiv.sv", ""),
        ("MOSAIC_MULDIV_MUTANT_FLUSH_IGNORED", "rtl/core/backend/mosaic_muldiv.sv", ""),
        ("MOSAIC_WB_MUTANT_STALE_WRITES", "rtl/core/backend/mosaic_wb_arbiter.sv", ""),
    ),
    "rename.prf_unique_producer": (
        ("MOSAIC_RENAME_MUTANT_X0_ALLOC", "rtl/core/backend/mosaic_rename.sv", ""),
        ("MOSAIC_RENAME_MUTANT_SAME_TAG_LANE1", "rtl/core/backend/mosaic_rename.sv", ""),
        ("MOSAIC_PRF_MUTANT_IGNORE_STORED_GEN", "rtl/core/backend/mosaic_prf.sv", ""),
        ("MOSAIC_WB_MUTANT_DUP_WRITES", "rtl/core/backend/mosaic_wb_arbiter.sv", ""),
    ),
    "recovery.checkpoint_nested_branches": (
        ("MOSAIC_RECOVERY_MUTANT_WRONG_CHECKPOINT", "rtl/core/backend/mosaic_recovery.sv", ""),
        ("MOSAIC_RECOVERY_MUTANT_NO_FREE_RESTORE", "rtl/core/backend/mosaic_recovery.sv", ""),
        ("MOSAIC_RECOVERY_MUTANT_RESTORE_SELF_ONLY", "rtl/core/backend/mosaic_recovery.sv", ""),
    ),
    "epoch.lease_generation_wraparound": (
        ("MOSAIC_LEASE_MUTANT_STALE_ACCEPT", "rtl/core/backend/mosaic_lease_alloc.sv", ""),
        ("MOSAIC_RECOVERY_MUTANT_APPLY_STALE_RSP", "rtl/core/backend/mosaic_recovery.sv", ""),
        ("MOSAIC_OWNER_MUTANT_PUBLISH_EARLY", "rtl/core/lsu_cache/mosaic_owner_fsm.sv", ""),
    ),
    "fabric.credit_conservation_backpressure": (
        ("MOSAIC_RESULT_FIFO_MUTANT_EXC_DROPPED", "rtl/common/mosaic_result_fifo.sv", ""),
        ("MOSAIC_REMOTE_LINK_MUTANT_NO_CREDIT_ON_KILL", "rtl/core/backend/mosaic_remote_link.sv", ""),
        ("MOSAIC_LEASE_MUTANT_DOUBLE_RELEASE", "rtl/core/backend/mosaic_lease_alloc.sv", ""),
    ),
    "fabric.bounded_forward_progress": (
        ("MOSAIC_ARB_MUTANT_STARVE", "rtl/common/mosaic_arbiter.sv", ""),
        ("MOSAIC_ARB_MUTANT_DROP_ON_QUOTA", "rtl/common/mosaic_arbiter.sv", ""),
        ("MOSAIC_ARB_MUTANT_REQ_ID_SERVICE", "rtl/common/mosaic_arbiter.sv", ""),
    ),
}


def run_case_controls(root: Path, profile: str, case_name: str, only: str | None) -> int:
    entry = run_unit.load_registry()["cases"][case_name]
    selected = [c for c in CONTROLS[case_name] if only is None or only in c[0]]
    if not selected:
        raise ValueError(f"no control matches --only for {case_name}")
    for define, source, _ in selected:
        source_text = (root / source).read_text()
        if source not in entry["rtl"] or not any(
            "`" + directive + " " + define in source_text for directive in ("ifdef", "ifndef", "elsif")
        ):
            raise ValueError(f"consumer sources for {case_name} do not read {define}")

    records = []
    shipping_hash = ""
    for define, source, expected in [(None, "shipping", "")] + selected:
        label = define or "shipping"
        build_id = case_name + ".s12_control." + label
        directory = root / "build" / profile / "unit" / build_id
        shutil.rmtree(directory, ignore_errors=True)
        flags = run_unit.VERILATOR_FLAGS
        run_unit.VERILATOR_FLAGS = flags + (["-D" + define] if define else [])
        try:
            log, _ = run_unit.build_case(profile, build_id, entry)
        except RuntimeError as error:
            print(f"BUILD FAIL {case_name} {label}\n{error}")
            return 1
        finally:
            run_unit.VERILATOR_FLAGS = flags
        (directory / "build.log").write_text(log)
        binary = directory / build_id
        with binary.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        out = (
            root
            / "results"
            / "controls"
            / "stage12_invariants"
            / case_name
            / profile
            / (label + "." + digest[:16])
        )
        out.mkdir(parents=True, exist_ok=True)
        command = [
            str(binary),
            "--case",
            case_name,
            "--out",
            str(out),
            "--seed",
            "1",
            "--max-cycles",
            str(entry["max_cycles"]),
        ]
        result = subprocess.run(
            command,
            cwd=root,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=600,
        )
        run_log = result.stdout.decode("utf-8", "replace")
        (out / "run.log").write_text(run_log)
        data = json.loads((out / "result.json").read_text()) if (out / "result.json").exists() else {}
        first = data.get("first_mismatch", "")
        if not first and data.get("failed_checks"):
            first = data["failed_checks"][0]
        build_command = (directory / "build_command.txt").read_text()
        if define is None:
            shipping_hash = digest
            caught = (
                result.returncode == 0
                and data.get("verdict") == "PASS"
                and data.get("case") == case_name
            )
        else:
            caught = (
                result.returncode == 1
                and data.get("verdict") == "FAIL"
                and data.get("case") == case_name
                and digest != shipping_hash
                and "-D" + define in build_command
                and (not expected or expected in first)
            )
        records.append(
            {
                "define": define,
                "source": source,
                "expected": expected or first,
                "first_failure": first,
                "binary_sha256": digest,
                "build_command": build_command,
                "run_command": command,
                "exit": result.returncode,
                "caught": caught,
                "result": data,
            }
        )
        (out.parent / "summary.json").write_text(json.dumps(records, indent=2) + "\n")
        unit_out = root / "results" / "unit" / case_name
        unit_out.mkdir(parents=True, exist_ok=True)
        (unit_out / "controls.json").write_text(json.dumps(records, indent=2) + "\n")
        status = "CAUGHT" if define and caught else ("PASS" if caught else "MISS")
        print(f"[{case_name}] {label}: {status} exit={result.returncode}", flush=True)
        if define:
            print(f"  first_failure: {first}", flush=True)
        if not caught:
            return 1
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--case", choices=tuple(CONTROLS.keys()) + ("all",), default="all")
    parser.add_argument("--only")
    args = parser.parse_args()
    root = Path(run_unit.REPO_ROOT)
    cases = tuple(CONTROLS.keys()) if args.case == "all" else (args.case,)
    for case_name in cases:
        rc = run_case_controls(root, args.profile, case_name, args.only)
        if rc != 0:
            return rc
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
