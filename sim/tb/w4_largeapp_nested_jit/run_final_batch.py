#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parallel runner for final Suite 1 x86-64 M/L, Suite 2 manifest sync, and H1 Sim==ASIC parity."""
from __future__ import annotations

import concurrent.futures
import json
import pathlib
import subprocess
import sys

BASE = pathlib.Path("/tmp/w4_largeapp_jit_bench")
S1 = json.loads((BASE / "suite1_bins/suite1_manifest.json").read_text())
S2 = json.loads((BASE / "suite2_bins/suite2_manifest.json").read_text())
SIM_H0 = str(BASE / "sim_largeapp_h0")
SIM_H1 = str(BASE / "sim_largeapp_h1")


def run_one(job: tuple[str, list[str]]) -> tuple[str, int, str, str]:
    name, cmd = job
    r = subprocess.run(cmd, capture_output=True, text=True)
    return name, r.returncode, r.stdout.strip(), r.stderr.strip()


def main() -> int:
    jobs: list[tuple[str, list[str]]] = []

    # 1. Suite 1 x86-64 Tier M & L on H0 (split stage layout bypassing W4-V27-X64PACK-P0-2)
    for tier in ("M", "L"):
        t = S1[tier]
        x = t["x86_64"]
        jobs.append((
            f"h0_s1_x64_{tier}",
            [
                SIM_H0, "--flat-bin", x["path"], "--isa", "x86_64",
                "--label", f"s1_x64_{tier}", "--sha256", x["sha256"],
                "--exp-sig", t["golden_sig"],
                "--copy-off", hex(x["rw_start_va"]), "--copy-len", hex(x["rw_len"]),
                "--dump-coh",
            ],
        ))

    # 2. Sim==ASIC (USE_ICS55_HARD_SRAM=1) Parity: Tier L AArch64 + Tier L x86-64 (Ztso=1)
    tL = S1["L"]
    aL = tL["aarch64"]
    xL = tL["x86_64"]
    jobs.append((
        "h1_s1_a64_L",
        [
            SIM_H1, "--flat-bin", aL["path"], "--isa", "aarch64",
            "--label", "h1_s1_a64_L", "--sha256", aL["sha256"],
            "--exp-sig", tL["golden_sig"],
            "--copy-off", hex(aL["rw_start_va"]), "--copy-len", hex(aL["rw_len"]),
            "--dump-coh",
        ],
    ))
    jobs.append((
        "h1_s1_x64_L",
        [
            SIM_H1, "--flat-bin", xL["path"], "--isa", "x86_64",
            "--label", "h1_s1_x64_L", "--sha256", xL["sha256"],
            "--exp-sig", tL["golden_sig"],
            "--copy-off", hex(xL["rw_start_va"]), "--copy-len", hex(xL["rw_len"]),
            "--dump-coh",
        ],
    ))

    # 3. Sim==ASIC (USE_ICS55_HARD_SRAM=1) Parity: Suite 2 AArch64 Nested-JIT & x86-64 Nested-JIT (Ztso=1)
    gs2 = S2["golden_sig"]
    aJ = S2["modes"]["jit"]["aarch64"]
    xJ = S2["modes"]["jit"]["x86_64"]
    rvJ = S2["modes"]["jit"]["rv64"]

    jobs.append((
        "h1_s2_a64_jit_pbmt_nc",
        [
            SIM_H1, "--flat-bin", aJ["path"], "--isa", "aarch64",
            "--label", "h1_s2_a64_jit_pbmt_nc", "--sha256", aJ["sha256"],
            "--exp-sig", gs2, "--jit-pbmt-nc", "0x3000",
            "--single-pass", "--dump-markers", "--dump-coh",
        ],
    ))
    jobs.append((
        "h1_s2_x64_jit_pbmt_nc",
        [
            SIM_H1, "--flat-bin", xJ["path"], "--isa", "x86_64",
            "--label", "h1_s2_x64_jit_pbmt_nc", "--sha256", xJ["sha256"],
            "--exp-sig", gs2, "--jit-pbmt-nc", "0x3000",
            "--single-pass", "--dump-markers", "--dump-coh",
        ],
    ))

    # 4. Exact final-manifest sync on H0: Native RV64 JIT + Default cacheable x64_jit (W4-V27-SMC-P0-1 repro)
    jobs.append((
        "h0_s2_rv64_jit",
        [
            SIM_H0, "--elf", rvJ["path"],
            "--label", "s2_rv64_jit", "--exp-sig", gs2,
        ],
    ))
    jobs.append((
        "h0_s2_x64_jit_cacheable_repro",
        [
            SIM_H0, "--flat-bin", xJ["path"], "--isa", "x86_64",
            "--label", "s2_x64_jit_cacheable_repro", "--sha256", xJ["sha256"],
            "--exp-sig", gs2,
            "--single-pass", "--dump-markers", "--dump-coh",
        ],
    ))

    out_p = BASE / "final_batch_results.json"
    results: dict = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
        futs = {ex.submit(run_one, j): j[0] for j in jobs}
        for fut in concurrent.futures.as_completed(futs):
            name, rc, out, err = fut.result()
            try:
                rec = json.loads(out)
            except Exception:
                rec = {"raw": out, "rc": rc}
            results[name] = rec
            out_p.write_text(json.dumps(results, indent=2), encoding="utf-8")
            c = rec.get("cold", {})
            w = rec.get("warm", {})
            sig = rec.get("sig") or c.get("sig", "")
            ok = rec.get("ok", rec.get("sig_ok", False))
            print(
                f"[DONE] {name:30s} rc={rc} ok={ok} sig={sig} "
                f"cold_c={c.get('cycles', 0)} warm_c={w.get('cycles', 0)} "
                f"uops={c.get('retired_uops', c.get('instret', 0))} "
                f"uoc%={c.get('uoc_hit_pct', 0)} coh={c.get('coh_inv', 0)} "
                f"ppn={c.get('ppn_exact_peak', 0)}/{c.get('ppn_bloom_peak', 0)} "
                f"sitlb={c.get('sitlb_evictions', 0)} wall={rec.get('wall_sec', 0)}s",
                flush=True,
            )
            if rc != 0 and err:
                print(f"  STDERR[{name}]: {err[:300]}", flush=True)

    print(f"ALL 8 JOBS COMPLETED -> {out_p}", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
