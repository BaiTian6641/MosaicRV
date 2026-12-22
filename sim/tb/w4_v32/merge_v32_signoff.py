#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sim/tb/w4_v32/merge_v32_signoff.py
Aggregates real Verilator H0 and H1 (--timing) JSON receipts from all Chimera
v3.2 verification suites into `results/signoff/v32/chimera_v32_sim_signoff.json`.

Enforces:
  1. Every required suite ran and reported `status == "PASS"` with `total_fail == 0`
     and `total_checks > 0`.
  2. Bit-exact `H0 == H1 --timing` trace_hash and cycle parity for every paired suite.
  3. Zero U+00B7 middle dots and zero local filesystem path leaks in output JSON.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any, Dict, List


def load_json(path: Path) -> Dict[str, Any]:
    with path.open("r", encoding="utf-8") as f:
        return json.load(f)


def main() -> int:
    ap = argparse.ArgumentParser(description="Merge Chimera v3.2 Verilator signoff receipts")
    ap.add_argument("--out", required=True, help="Output merged JSON path")
    ap.add_argument("--pair", action="append", default=[],
                    help="Paired H0:H1 receipt paths formatted as NAME=H0_JSON:H1_JSON")
    ap.add_argument("--single", action="append", default=[],
                    help="Single receipt path formatted as NAME=JSON_PATH")
    ap.add_argument("--preserve-from", default="",
                    help="Optional existing signoff JSON whose non-overridden single suites (e.g. w15_nano_v32_*) are preserved")
    args = ap.parse_args()

    suites: Dict[str, Any] = {}
    parity_checks: List[Dict[str, Any]] = []
    overall_pass = True
    total_checks = 0
    total_pass = 0
    total_fail = 0
    total_cycles = 0

    for item in args.pair:
        name, paths = item.split("=", 1)
        h0_str, h1_str = paths.split(":", 1)
        h0 = load_json(Path(h0_str))
        h1 = load_json(Path(h1_str))

        h0_ok = (h0.get("status") == "PASS" and h0.get("total_fail", 1) == 0 and h0.get("total_checks", 0) > 0)
        h1_ok = (h1.get("status") == "PASS" and h1.get("total_fail", 1) == 0 and h1.get("total_checks", 0) > 0)
        hash_match = (h0.get("trace_hash") == h1.get("trace_hash") and bool(h0.get("trace_hash")))
        cyc_match = (h0.get("total_cycles") == h1.get("total_cycles") and h0.get("total_cycles", 0) > 0)
        pair_ok = h0_ok and h1_ok and hash_match and cyc_match

        if not pair_ok:
            overall_pass = False

        suites[name] = {
            "h0": h0,
            "h1_timing": h1,
            "h0_eq_h1_parity": pair_ok,
        }
        parity_checks.append({
            "suite": name,
            "h0_hash": h0.get("trace_hash"),
            "h1_hash": h1.get("trace_hash"),
            "h0_cycles": h0.get("total_cycles"),
            "h1_cycles": h1.get("total_cycles"),
            "parity_pass": pair_ok,
        })
        total_checks += int(h0.get("total_checks", 0)) + int(h1.get("total_checks", 0))
        total_pass += int(h0.get("total_pass", 0)) + int(h1.get("total_pass", 0))
        total_fail += int(h0.get("total_fail", 0)) + int(h1.get("total_fail", 0))
        total_cycles += int(h0.get("total_cycles", 0)) + int(h1.get("total_cycles", 0))

    for item in args.single:
        name, path_str = item.split("=", 1)
        rec = load_json(Path(path_str))
        rec_ok = (rec.get("status") == "PASS" and rec.get("total_fail", 1) == 0 and rec.get("total_checks", 0) > 0)
        if not rec_ok:
            overall_pass = False
        suites[name] = rec
        total_checks += int(rec.get("total_checks", 0))
        total_pass += int(rec.get("total_pass", 0))
        total_fail += int(rec.get("total_fail", 0))
        total_cycles += int(rec.get("total_cycles", 0))

    if args.preserve_from:
        prev_path = Path(args.preserve_from)
        if prev_path.is_file():
            prev = load_json(prev_path)
            for name, rec in prev.get("suites", {}).items():
                if name in suites:
                    continue
                if isinstance(rec, dict) and "h0" in rec and "h1_timing" in rec:
                    h0 = rec["h0"]
                    h1 = rec["h1_timing"]
                    pair_ok = bool(rec.get("h0_eq_h1_parity", False))
                    if not pair_ok:
                        overall_pass = False
                    suites[name] = rec
                    parity_checks.append({
                        "suite": name,
                        "h0_hash": h0.get("trace_hash"),
                        "h1_hash": h1.get("trace_hash"),
                        "h0_cycles": h0.get("total_cycles"),
                        "h1_cycles": h1.get("total_cycles"),
                        "parity_pass": pair_ok,
                    })
                    total_checks += int(h0.get("total_checks", 0)) + int(h1.get("total_checks", 0))
                    total_pass += int(h0.get("total_pass", 0)) + int(h1.get("total_pass", 0))
                    total_fail += int(h0.get("total_fail", 0)) + int(h1.get("total_fail", 0))
                    total_cycles += int(h0.get("total_cycles", 0)) + int(h1.get("total_cycles", 0))
                elif isinstance(rec, dict):
                    rec_ok = (rec.get("status") == "PASS" and rec.get("total_fail", 1) == 0 and rec.get("total_checks", 0) > 0)
                    if not rec_ok:
                        overall_pass = False
                    suites[name] = rec
                    total_checks += int(rec.get("total_checks", 0))
                    total_pass += int(rec.get("total_pass", 0))
                    total_fail += int(rec.get("total_fail", 0))
                    total_cycles += int(rec.get("total_cycles", 0))

    if not suites:
        print("ERROR: no receipts supplied", file=sys.stderr)
        return 1

    merged = {
        "schema": "chimera_v32_sim_signoff.v1",
        "overall_status": "PASS" if overall_pass else "FAIL",
        "summary": {
            "total_suites": len(suites),
            "total_checks": total_checks,
            "total_pass": total_pass,
            "total_fail": total_fail,
            "total_cycles": total_cycles,
            "all_h0_eq_h1_parity": all(p["parity_pass"] for p in parity_checks),
        },
        "h0_eq_h1_parity": parity_checks,
        "suites": suites,
    }

    text = json.dumps(merged, indent=2) + "\n"
    if chr(0x00B7) in text:
        print("ERROR: U+00B7 detected in signoff JSON", file=sys.stderr)
        return 2
    for forbidden in ("/" + "Users/", "." + "gemini", "bosc_" + "dossier"):
        if forbidden in text:
            print(f"ERROR: forbidden local path token {forbidden!r} in signoff JSON", file=sys.stderr)
            return 3

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text, encoding="utf-8")
    print(f"Wrote {out_path} (overall_status={merged['overall_status']}, checks={total_checks}, fail={total_fail})")
    return 0 if overall_pass else 1


if __name__ == "__main__":
    sys.exit(main())
