#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Runs Suite 2 (Nested-JIT + 32-Epoch PIC SMC) on Vw4_chimera_mpu_top."""
from __future__ import annotations

import concurrent.futures
import json
import os
import pathlib
import subprocess
import sys

BASE = pathlib.Path(os.environ.get("W4_BENCH_OUT", "/tmp/w4_largeapp_jit_bench"))
MANIFEST = json.loads((BASE / "suite2_bins/suite2_manifest.json").read_text())


def run_one(job: tuple[str, list[str]]) -> tuple[str, int, str, str]:
    name, cmd = job
    r = subprocess.run(cmd, capture_output=True, text=True)
    return name, r.returncode, r.stdout.strip(), r.stderr.strip()


def analyze_jit_markers(rec: dict) -> dict:
    cold = rec.get("cold", {})
    markers = cold.get("markers", [])
    coh_events = cold.get("coh_events", [])
    by_va = {int(m["va"], 16): m for m in markers}
    out = {}
    if all(va in by_va for va in (0x880, 0x888, 0x890, 0x898, 0x8A0)):
        m_cg = by_va[0x880]
        m_wm = by_va[0x888]
        m_cr = by_va[0x890]
        m_sm = by_va[0x898]
        m_en = by_va[0x8A0]
        out["codegen_cycles"] = m_wm["cyc"] - m_cg["cyc"]
        out["warm_2calls_cycles"] = m_cr["cyc"] - m_wm["cyc"]
        out["coresident_cl8_cycles"] = m_sm["cyc"] - m_cr["cyc"]
        out["coresident_cl8_coh_inv"] = m_sm["coh"] - m_cr["coh"]
        out["coresident_cl8_uoc_hits"] = m_sm["hits"] - m_cr["hits"]
        out["coresident_cl8_uoc_misses"] = m_sm["miss"] - m_cr["miss"]
        out["smc32_total_cycles"] = m_en["cyc"] - m_sm["cyc"]
        out["smc32_coh_inv"] = m_en["coh"] - m_sm["coh"]
        out["smc32_uoc_fills"] = m_en["fills"] - m_sm["fills"]
        out["smc32_uoc_misses"] = m_en["miss"] - m_sm["miss"]
        out["smc32_uoc_hits"] = m_en["hits"] - m_sm["hits"]

        # Per-epoch breakdown (0..31)
        ep_patch_cycs = []
        ep_exec_cycs = []
        ep_coh_counts = []
        ep_fills = []
        for e in range(32):
            v_pre = 0x900 + e * 8
            v_post = 0xA00 + e * 8
            v_done = 0xB00 + e * 8
            if v_pre in by_va and v_post in by_va and v_done in by_va:
                p_cyc = by_va[v_post]["cyc"] - by_va[v_pre]["cyc"]
                e_cyc = by_va[v_done]["cyc"] - by_va[v_post]["cyc"]
                c_cnt = by_va[v_done]["coh"] - by_va[v_pre]["coh"]
                f_cnt = by_va[v_done]["fills"] - by_va[v_post]["fills"]
                ep_patch_cycs.append(p_cyc)
                ep_exec_cycs.append(e_cyc)
                ep_coh_counts.append(c_cnt)
                ep_fills.append(f_cnt)
        if ep_exec_cycs:
            # Estimate warm single-call baseline from co-resident phase (4 calls + 64 stores)
            warm_single_est = out["coresident_cl8_cycles"] / 4.0
            avg_patch_cyc = sum(ep_patch_cycs) / len(ep_patch_cycs)
            avg_exec_cyc = sum(ep_exec_cycs) / len(ep_exec_cycs)
            out["per_epoch_avg_patch_store_cycles"] = round(avg_patch_cyc, 2)
            out["per_epoch_avg_reexec_cycles"] = round(avg_exec_cyc, 2)
            out["warm_single_call_cycles_est"] = round(warm_single_est, 2)
            out["per_patch_smc_inv_plus_refill_overhead_cycles"] = round(
                avg_patch_cyc + (avg_exec_cyc - warm_single_est), 2
            )
            out["epochs_with_coh_inv"] = sum(1 for c in ep_coh_counts if c > 0)
            out["per_epoch_avg_fills_after_patch"] = round(sum(ep_fills) / len(ep_fills), 2)
            out["coh_events_logged"] = len(coh_events)
    return out


def main() -> int:
    args = sys.argv[1:]
    sim = str(BASE / "sim_largeapp_h0")
    if "--h1" in args:
        sim = str(BASE / "sim_largeapp_h1")
        args = [a for a in args if a != "--h1"]
    only = set(args) if args else None

    gsig = MANIFEST["golden_sig"]
    jobs: list[tuple[str, list[str]]] = []

    for mode_tag in ("interp", "jit"):
        m = MANIFEST["modes"][mode_tag]
        rv_name = f"rv64_{mode_tag}"
        if only is None or rv_name in only:
            jobs.append((rv_name, [sim, "--elf", m["rv64"]["path"], "--label", f"s2_{rv_name}", "--exp-sig", gsig]))
        a64_name = f"a64_{mode_tag}"
        if only is None or a64_name in only:
            a = m["aarch64"]
            cmd = [
                sim, "--flat-bin", a["path"], "--isa", "aarch64",
                "--label", f"s2_{a64_name}", "--sha256", a["sha256"],
                "--exp-sig", gsig, "--single-pass",
            ]
            if mode_tag == "jit":
                cmd += ["--dump-markers", "--dump-coh"]
            jobs.append((a64_name, cmd))
        x64_name = f"x64_{mode_tag}"
        if only is None or x64_name in only:
            x = m["x86_64"]
            cmd = [
                sim, "--flat-bin", x["path"], "--isa", "x86_64",
                "--label", f"s2_{x64_name}", "--sha256", x["sha256"],
                "--exp-sig", gsig, "--single-pass",
            ]
            if mode_tag == "jit":
                cmd += ["--dump-markers", "--dump-coh"]
            jobs.append((x64_name, cmd))

    results = {}
    rc_all = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(jobs))) as ex:
        for name, rc, out, err in ex.map(run_one, jobs):
            print(f"=== {name} (rc={rc}) ===", flush=True)
            try:
                obj = json.loads(out)
                if name.endswith("_jit") and obj.get("mode") == "chimera_hw":
                    obj["jit_breakdown"] = analyze_jit_markers(obj)
                    # Compact print without giant marker dump
                    summary = {k: v for k, v in obj.items() if k != "cold"}
                    summary["cold"] = {k: v for k, v in obj["cold"].items() if k not in ("markers", "coh_events")}
                    print(json.dumps(summary), flush=True)
                else:
                    print(out, flush=True)
                results[name] = obj
            except Exception:
                print(out, flush=True)
                results[name] = {"raw": out, "rc": rc}
            if err:
                print("STDERR:", err[:600], flush=True)
            if rc != 0:
                rc_all = 1

    tag = "h1" if sim.endswith("_h1") else "h0"
    suffix = "_".join(sorted(only)) if only else "all"
    out_p = BASE / f"suite2_results_{tag}_{suffix}.json"
    out_p.write_text(json.dumps(results, indent=2), encoding="utf-8")
    print(f"Wrote {out_p}", flush=True)
    return rc_all


if __name__ == "__main__":
    raise SystemExit(main())
