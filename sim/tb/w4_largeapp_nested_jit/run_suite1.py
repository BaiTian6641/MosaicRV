#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Runs Suite 1 (Large Multi-Page Application) tiers on Vw4_chimera_mpu_top."""
from __future__ import annotations

import concurrent.futures
import json
import os
import pathlib
import subprocess
import sys

BASE = pathlib.Path(os.environ.get("W4_BENCH_OUT", "/tmp/w4_largeapp_jit_bench"))
MANIFEST = json.loads((BASE / "suite1_bins/suite1_manifest.json").read_text())


def run_one(job: tuple[str, list[str]]) -> tuple[str, int, str, str]:
    name, cmd = job
    r = subprocess.run(cmd, capture_output=True, text=True)
    return name, r.returncode, r.stdout.strip(), r.stderr.strip()


def main() -> int:
    tiers = sys.argv[1:] if len(sys.argv) > 1 else ["S", "M", "L"]
    sim = str(BASE / "sim_largeapp_h0")
    if "--h1" in tiers:
        sim = str(BASE / "sim_largeapp_h1")
        tiers = [t for t in tiers if t != "--h1"]
    isa_filter = None
    filtered_tiers = []
    for t in tiers:
        if t.startswith("--isa="):
            isa_filter = t.split("=", 1)[1]
        else:
            filtered_tiers.append(t)
    tiers = filtered_tiers or ["S", "M", "L"]

    for k in tiers:
        t = MANIFEST[k]
        print(
            f"[MANIFEST TIER {k}] golden={t['golden_sig']} | "
            f"RV64={t['rv64']['text_bytes']}B({t['rv64']['text_pages']}p) | "
            f"A64={t['aarch64']['text_bytes']}B({t['aarch64']['text_pages']}p) | "
            f"X64={t['x86_64']['text_bytes']}B({t['x86_64']['text_pages']}p)",
            flush=True,
        )

    jobs: list[tuple[str, list[str]]] = []
    for k in tiers:
        t = MANIFEST[k]
        gsig = t["golden_sig"]
        if isa_filter in (None, "rv64"):
            jobs.append((
                f"rv64_{k}",
                [sim, "--elf", t["rv64"]["path"], "--label", f"s1_rv64_{k}", "--exp-sig", gsig],
            ))
        if isa_filter in (None, "aarch64"):
            a = t["aarch64"]
            jobs.append((
                f"a64_{k}",
                [
                    sim, "--flat-bin", a["path"], "--isa", "aarch64",
                    "--label", f"s1_a64_{k}", "--sha256", a["sha256"],
                    "--exp-sig", gsig,
                    "--copy-off", hex(a["rw_start_va"]), "--copy-len", hex(a["rw_len"]),
                    "--dump-coh",
                ],
            ))
        if isa_filter in (None, "x86_64"):
            x = t["x86_64"]
            jobs.append((
                f"x64_{k}",
                [
                    sim, "--flat-bin", x["path"], "--isa", "x86_64",
                    "--label", f"s1_x64_{k}", "--sha256", x["sha256"],
                    "--exp-sig", gsig,
                    "--copy-off", hex(x["rw_start_va"]), "--copy-len", hex(x["rw_len"]),
                    "--dump-coh",
                ],
            ))

    results = {}
    rc_all = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(jobs))) as ex:
        for name, rc, out, err in ex.map(run_one, jobs):
            print(f"=== {name} (rc={rc}) ===", flush=True)
            print(out, flush=True)
            if err:
                print("STDERR:", err[:600], flush=True)
            if rc != 0:
                rc_all = 1
            try:
                results[name] = json.loads(out)
            except Exception:
                results[name] = {"raw": out, "rc": rc}

    tag = "h1" if sim.endswith("_h1") else "h0"
    out_p = BASE / f"suite1_results_{tag}_{'_'.join(tiers)}.json"
    out_p.write_text(json.dumps(results, indent=2), encoding="utf-8")
    print(f"Wrote {out_p}", flush=True)
    return rc_all


if __name__ == "__main__":
    raise SystemExit(main())
