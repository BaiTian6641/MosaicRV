#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/chimera_stack/thunklibs/chimera_frame_report.py
W4 Chimera-Omni v3.1 Phase 6A -- Domain 3: ChimeraFrame Live Hardware PMU
Decoder & UEXIT Deopt Profiling JSON Report Emitter.

Decodes exact hardware registers:
  - 0xDC0 (schimera_v31_stat):
      [15:0]  d3_fused
      [31:16] d3_elided
      [47:32] slot0_hook_hits
      [63:48] l1_uoc_hits
  - 0xDC1 (schimera_v31_smt_t1):
      [31:0]  fp_int_borrow
      [47:32] smt_coissue_cyc
      [63:48] smt_t1_issue
  - 0x801 / 0x802 (uchimera_exit_pc / uchimera_exit_info): UEXIT deopt buckets
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys


def decode_v31_pmu(
    raw_dc0: int,
    raw_dc1: int,
    *,
    cycles: int = 0,
    commits: int = 0,
    guest_fetches: int = 0,
    uexits: list[dict[str, int]] | None = None,
) -> dict[str, object]:
    d3_fused = (raw_dc0 >> 0) & 0xFFFF
    d3_elided = (raw_dc0 >> 16) & 0xFFFF
    slot0_hook_hits = (raw_dc0 >> 32) & 0xFFFF
    l1_uoc_hits = (raw_dc0 >> 48) & 0xFFFF
    l1_uoc_misses_est = max(0, guest_fetches - l1_uoc_hits) if guest_fetches > 0 else 0
    l1_uoc_hit_rate = (
        round((l1_uoc_hits / guest_fetches) * 100.0, 2) if guest_fetches > 0 else None
    )

    fp_int_borrow = raw_dc1 & 0xFFFFFFFF
    smt_coissue_cyc = (raw_dc1 >> 32) & 0xFFFF
    smt_t1_issue = (raw_dc1 >> 48) & 0xFFFF
    ipc = round(commits / cycles, 4) if cycles > 0 else None

    buckets: dict[tuple[int, int, int], int] = {}
    for ev in uexits or []:
        pc = int(ev.get("exit_pc", 0))
        info = int(ev.get("exit_info", 0))
        # Hardware UCHIMERA_EXIT_INFO (0x802): [0]=valid, [15:8]=mode_key, [23:16]=reason
        mode_key = (info >> 8) & 0xFF
        reason = (info >> 16) & 0xFF
        buckets[(pc, mode_key, reason)] = buckets.get((pc, mode_key, reason), 0) + int(ev.get("count", 1))

    sorted_buckets = [
        {
            "exit_pc": f"0x{pc:016X}",
            "mode_key": f"0x{mode_key:02X}",
            "reason_code": f"0x{reason:02X}",
            "hit_count": cnt,
        }
        for (pc, mode_key, reason), cnt in sorted(buckets.items(), key=lambda kv: (-kv[1], kv[0]))
    ]

    return {
        "schema": "mosaic.w4.v31.chimera_frame.v1",
        "raw_csrs": {
            "csr_0xDC0_v31_stat": f"0x{raw_dc0:016X}",
            "csr_0xDC1_v31_smt_t1": f"0x{raw_dc1:016X}",
        },
        "counters": {
            "l1_uoc_hits": l1_uoc_hits,
            "l1_uoc_misses_est": l1_uoc_misses_est,
            "l1_uoc_hit_rate_pct": l1_uoc_hit_rate,
            "d3_fused": d3_fused,
            "d3_elided": d3_elided,
            "slot0_hook_hits": slot0_hook_hits,
            "fp_int_borrow": fp_int_borrow,
            "smt_coissue_cyc": smt_coissue_cyc,
            "smt_t1_issue": smt_t1_issue,
        },
        "throughput": {
            "cycles": cycles,
            "commits": commits,
            "measured_ipc": ipc,
        },
        "uexit_deopt_profile": {
            "total_uexits": sum(b["hit_count"] for b in sorted_buckets),
            "unique_sites": len(sorted_buckets),
            "hotspots": sorted_buckets,
        },
    }


def run_self_test() -> int:
    # Pack known bitfields: uoc_hits=120, hook_hits=3, d3_elided=7, d3_fused=42
    dc0 = (120 << 48) | (3 << 32) | (7 << 16) | 42
    # Pack: t1_issue=32, coissue=18, fp_int_borrow=99
    dc1 = (32 << 48) | (18 << 32) | 99
    rep = decode_v31_pmu(
        dc0,
        dc1,
        cycles=1000,
        commits=1850,
        guest_fetches=150,
        uexits=[
            {"exit_pc": 0x80040100, "exit_info": 0x00114101, "count": 4},
            {"exit_pc": 0x80040100, "exit_info": 0x00114101, "count": 2},
            {"exit_pc": 0x80040200, "exit_info": 0x00024101, "count": 1},
        ],
    )
    c = rep["counters"]
    assert c["l1_uoc_hits"] == 120
    assert c["l1_uoc_misses_est"] == 30
    assert c["l1_uoc_hit_rate_pct"] == 80.0
    assert c["slot0_hook_hits"] == 3
    assert c["d3_elided"] == 7
    assert c["d3_fused"] == 42
    assert c["fp_int_borrow"] == 99
    assert c["smt_coissue_cyc"] == 18
    assert c["smt_t1_issue"] == 32
    assert rep["uexit_deopt_profile"]["total_uexits"] == 7
    assert rep["uexit_deopt_profile"]["unique_sites"] == 2
    print(json.dumps({"status": "PASS", "sample_report": rep}, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="W4 Chimera-Omni v3.1 ChimeraFrame PMU Report Emitter")
    parser.add_argument("--self-test", action="store_true", help="Run ChimeraFrame decoder self-tests")
    parser.add_argument("--input-json", type=Path, default=None, help="Input live telemetry JSON")
    parser.add_argument("--dc0", type=lambda s: int(s, 0), default=0)
    parser.add_argument("--dc1", type=lambda s: int(s, 0), default=0)
    parser.add_argument("--cycles", type=int, default=0)
    parser.add_argument("--commits", type=int, default=0)
    parser.add_argument("--guest-fetches", type=int, default=0)
    parser.add_argument("--out", type=Path, default=None, help="Output JSON report file")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    if args.input_json is not None:
        raw = json.loads(args.input_json.read_text(encoding="utf-8"))
        pmu = raw.get("chimera_frame", raw)
        dc0 = int(str(pmu.get("raw_dc0", 0)), 0)
        dc1 = int(str(pmu.get("raw_dc1", 0)), 0)
        report = decode_v31_pmu(
            dc0,
            dc1,
            cycles=int(pmu.get("cycles", 0)),
            commits=int(pmu.get("commits", 0)),
            guest_fetches=int(pmu.get("guest_fetches", 0)),
            uexits=pmu.get("uexits", []),
        )
    else:
        report = decode_v31_pmu(
            args.dc0,
            args.dc1,
            cycles=args.cycles,
            commits=args.commits,
            guest_fetches=args.guest_fetches,
        )

    out_text = json.dumps(report, indent=2) + "\n"
    if args.out is not None:
        args.out.write_text(out_text, encoding="utf-8")
    else:
        sys.stdout.write(out_text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
