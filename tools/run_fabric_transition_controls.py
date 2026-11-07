#!/usr/bin/env python3
"""Run positive and negative mutant controls for V-029, V-034, and V-035.

    python3 tools/run_fabric_transition_controls.py
    python3 tools/run_fabric_transition_controls.py --profile p0

Each control is built in a freshly wiped directory under
``build/<profile>/controls/fabric_transition/<case>/<name>`` so Verilator's
generated makefile can never reuse a binary from a previous ``-D`` flag.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REGISTRY = os.path.join(REPO_ROOT, "tests", "unit", "registry.json")
SIM_COMMON = os.path.join(REPO_ROOT, "sim", "common")
SHARED_CPP = ["sim/common/sim_common.cpp"]

VERILATOR_FLAGS = [
    "--cc",
    "--exe",
    "--build",
    "-j",
    "0",
    "-O2",
    "-CFLAGS",
    "-O2 -std=c++17 -Wall",
    "--x-assign",
    "unique",
    "--x-initial",
    "unique",
]

CONTROLS = [
    # Positive controls (shipping RTL must PASS)
    ("V-029_shipping", "fabric.stale_completion_rollback", None, True),
    ("V-034_shipping", "fabric.reconfig_drain_publish", None, True),
    ("V-035_shipping", "fabric.reconfig_exception_cancel_races", None, True),
    # Negative controls for V-029 (must FAIL)
    ("V-029_wb_stale_writes", "fabric.stale_completion_rollback",
     "MOSAIC_WB_MUTANT_STALE_WRITES", False),
    ("V-029_wb_rob_stale_writes", "fabric.stale_completion_rollback",
     "MOSAIC_WB_MUTANT_ROB_STALE_WRITES", False),
    ("V-029_iq_no_gen_check", "fabric.stale_completion_rollback",
     "MOSAIC_IQ_MUTANT_NO_GEN_CHECK", False),
    ("V-029_rlink_no_credit_on_kill", "fabric.stale_completion_rollback",
     "MOSAIC_REMOTE_LINK_MUTANT_NO_CREDIT_ON_KILL", False),
    ("V-029_recovery_apply_stale_rsp", "fabric.stale_completion_rollback",
     "MOSAIC_RECOVERY_MUTANT_APPLY_STALE_RSP", False),
    # Negative controls for V-034 (must FAIL)
    ("V-034_owner_publish_early", "fabric.reconfig_drain_publish",
     "MOSAIC_OWNER_MUTANT_PUBLISH_EARLY", False),
    ("V-034_owner_no_ack", "fabric.reconfig_drain_publish",
     "MOSAIC_OWNER_MUTANT_NO_ACK", False),
    ("V-034_owner_repeat_ctrl", "fabric.reconfig_drain_publish",
     "MOSAIC_OWNER_MUTANT_REPEAT_CTRL", False),
    ("V-034_owner_drop_admit_after_stop", "fabric.reconfig_drain_publish",
     "MOSAIC_OWNER_MUTANT_DROP_ADMIT_AFTER_STOP", False),
    ("V-034_lane_mid_macro", "fabric.reconfig_drain_publish",
     "MOSAIC_LANE_MUTANT_MID_MACRO", False),
    ("V-034_lease_stale_accept", "fabric.reconfig_drain_publish",
     "MOSAIC_LEASE_MUTANT_STALE_ACCEPT", False),
    # Negative controls for V-035 (must FAIL)
    ("V-035_lease_cancel_leak", "fabric.reconfig_exception_cancel_races",
     "MOSAIC_LEASE_MUTANT_CANCEL_LEAK", False),
    ("V-035_rlink_no_credit_on_kill", "fabric.reconfig_exception_cancel_races",
     "MOSAIC_REMOTE_LINK_MUTANT_NO_CREDIT_ON_KILL", False),
    ("V-035_recovery_no_free_restore", "fabric.reconfig_exception_cancel_races",
     "MOSAIC_RECOVERY_MUTANT_NO_FREE_RESTORE", False),
    ("V-035_recovery_wrong_ckpt", "fabric.reconfig_exception_cancel_races",
     "MOSAIC_RECOVERY_MUTANT_WRONG_CHECKPOINT", False),
]


def run_one(profile: str, name: str, case_id: str, define: str | None,
             entry: dict) -> dict:
    build_dir = os.path.join(
        REPO_ROOT, "build", profile, "controls", "fabric_transition", name
    )
    out_dir = os.path.join(
        REPO_ROOT, "results", "controls", "fabric_transition", name
    )
    if os.path.exists(build_dir):
        shutil.rmtree(build_dir)
    if os.path.exists(out_dir):
        shutil.rmtree(out_dir)
    os.makedirs(build_dir, exist_ok=True)
    os.makedirs(out_dir, exist_ok=True)

    binary = os.path.join(build_dir, case_id)
    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    sources = [
        os.path.join(REPO_ROOT, p)
        for p in (packages + rest + entry.get("sv", []) + entry.get("cpp", [])
                  + SHARED_CPP)
    ]

    cmd = ["verilator"] + VERILATOR_FLAGS
    if define is not None:
        cmd.append("-D%s" % define)
    cmd += [
        "--top-module", entry["top"],
        "-Mdir", os.path.join(build_dir, "obj_dir"),
        "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim"),
        "-I%s" % os.path.join(REPO_ROOT, "rtl", "core"),
        "-I%s" % os.path.join(REPO_ROOT, "rtl", "common"),
        "-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl"),
        "-CFLAGS", "-I%s" % SIM_COMMON,
        "-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim"),
        "-o", binary,
    ] + sources

    build = subprocess.run(
        cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    if build.returncode != 0:
        raise RuntimeError(
            "build failed for %s:\n%s"
            % (name, build.stdout.decode("utf-8", errors="replace"))
        )

    run_cmd = [
        binary,
        "--case", case_id,
        "--out", out_dir,
        "--seed", str(entry.get("seed", 1)),
        "--max-cycles", str(entry.get("max_cycles", 200000)),
    ]
    proc = subprocess.run(
        run_cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    )
    text = proc.stdout.decode("utf-8", errors="replace")
    with open(os.path.join(out_dir, "run.log"), "w") as handle:
        handle.write(text)

    manifest_path = os.path.join(out_dir, "result.json")
    manifest = {}
    if os.path.exists(manifest_path):
        with open(manifest_path) as handle:
            manifest = json.load(handle)

    first_fail = ""
    for line in text.splitlines():
        if line.startswith("CHECK FAILED:"):
            first_fail = line[len("CHECK FAILED:"):].strip()
            break

    return {
        "name": name,
        "case": case_id,
        "define": define or "(none -- shipping)",
        "verdict": manifest.get("verdict", "UNKNOWN"),
        "exit": proc.returncode,
        "checks": manifest.get("checks", 0),
        "failures": manifest.get("failures", 0),
        "first_fail": first_fail,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p0")
    args = parser.parse_args()

    with open(REGISTRY) as handle:
        reg = json.load(handle)["cases"]

    all_ok = True
    rows = []
    for name, case_id, define, expect_pass in CONTROLS:
        row = run_one(args.profile, name, case_id, define, reg[case_id])
        rows.append((row, expect_pass))
        if expect_pass:
            ok = row["verdict"] == "PASS" and row["exit"] == 0 and row["failures"] == 0
        else:
            ok = row["verdict"] == "FAIL" and row["exit"] == 1 and row["failures"] > 0
        if not ok:
            all_ok = False

    print("| Control | Case | `-D` | Verdict | Checks | Failures | First Failure |")
    print("|---------|------|------|---------|-------:|---------:|---------------|")
    for row, expect_pass in rows:
        tag = "positive" if expect_pass else "negative"
        print(
            "| %s (%s) | `%s` | `%s` | %s | %d | %d | `%s` |"
            % (
                row["name"],
                tag,
                row["case"],
                row["define"],
                row["verdict"],
                row["checks"],
                row["failures"],
                row["first_fail"] or "-",
            )
        )

    return 0 if all_ok else 1


if __name__ == "__main__":
    sys.exit(main())
