#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 27 Phase 27.2 Track 27.2B: Standalone W4 Store-Drain Decomposition &
4-Way A/B Evaluation Driver (Baseline A0_B0, Candidate A A1_B0, Candidate B
A0_B1, Combined A1_B1) across DMEM latencies {18, 40, 80} cycles.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = Path("products/w4_chimera_mpu")

CONFIGS = {
    "A0_B0": (0, 0),
    "A1_B0": (1, 0),
    "A0_B1": (0, 1),
    "A1_B1": (1, 1),
}

CANONICAL_BENCHES = [
    "coremark_perf_rva23",
    "dhrystone_rva23",
    "ilp4_matvec_rva23",
    "fp_vec_bench_rv64gcv",
    "general_stress_rv64gcv",
]


def ccache_env() -> dict[str, str]:
    env = os.environ.copy()
    cc_libexec = Path("/opt/homebrew/opt/ccache/libexec")
    if cc_libexec.is_dir():
        env["PATH"] = f"{cc_libexec}:{env.get('PATH', '')}"
        env.setdefault("CCACHE_DIR", "/Users/flare/MosaicRV/build/.ccache")
        env.setdefault("CCACHE_BASEDIR", "/Users/flare")
        env.setdefault("CCACHE_NOHASHDIR", "1")
        env.setdefault("CCACHE_SLOPPINESS", "time_macros,include_file_mtime")
    return env


def ensure_sku(sku_dir: Path) -> None:
    if (sku_dir / "rtl" / "mosaic_cfg_pkg.svh").is_file():
        return
    sku_dir.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            "python3", "-B",
            str(ROOT / PRODUCT / "scripts/gen_product_manifest.py"),
            "--sku", "W4_STD_PROD",
            "--out", str(sku_dir),
        ],
        cwd=ROOT,
        check=True,
    )


def build_config(cfg_name: str, a_en: int, b_en: int, out_dir: Path, sku_dir: Path, jobs: int) -> Path:
    obj = out_dir / f"obj_{cfg_name}"
    obj.mkdir(parents=True, exist_ok=True)
    cmd = [
        "verilator", "--cc", "--exe", "--build", "-j", str(jobs),
        "--output-split", "18000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O2 OPT_SLOW=-O0",
        "-Wno-fatal", "-Wno-DECLFILENAME",
        f"-I{sku_dir / 'rtl'}",
        f"-I{ROOT / 'rtl/common'}",
        f"-I{ROOT / 'rtl/core'}",
        f"-I{ROOT / PRODUCT / 'rtl'}",
        "-y", str(ROOT / "rtl/core"),
        "-y", str(ROOT / "rtl/common"),
        "-y", str(ROOT / "rtl/soc"),
        "-y", str(ROOT / PRODUCT / "rtl"),
        "-y", str(ROOT / PRODUCT / "cluster"),
        str(ROOT / PRODUCT / "verify/mosaic_core_lint.vlt"),
        "--top-module", "w4_pod_top",
        "--Mdir", str(obj),
        "-GBASE_WIDTH=4",
        "-GTRUE_DONOR_POD_EN=0",
        "-GENABLE_TMA_PMU=1",
        "-GVEC_ENABLE=1",
        "-GBR_CKPTS=8",
        "-GPMM_PMLEN16_EN=1",
        "-GENABLE_PG16K=1",
        "-GENABLE_W22_CSRS=1",
        "-GENABLE_AUX6_RENAME=1",
        "-GENABLE_CHIMERA_VM_FETCH=1",
        "-GSYNC_PRED_SRAM=1",
        f"-DW27_CONFLICT_ST_ARB_EN_OVERRIDE={a_en}",
        f"-DW27_CORE_WCB_EN_OVERRIDE={b_en}",
        "-CFLAGS", "-std=c++17 -O2",
        str(ROOT / "rtl/common/mosaic_pkg.sv"),
        str(ROOT / "rtl/common/mosaic_uop_pkg.sv"),
        str(ROOT / PRODUCT / "rtl/w4_chimera_mpu_pkg.sv"),
        str(ROOT / "rtl/core/backend/mosaic_core.sv"),
        str(ROOT / PRODUCT / "rtl/w4_pod_top.sv"),
        str(ROOT / "archive/sim_prototypes/tb_w27_272b_profile.cpp"),
    ]
    print(f"[BUILD] {cfg_name} (A={a_en}, B={b_en}) -> {obj}", flush=True)
    subprocess.run(cmd, cwd=ROOT, env=ccache_env(), check=True)
    return obj / "Vw4_pod_top"


ALL_BENCHES = [
    "coremark_perf_rva23",
    "dhrystone_rva23",
    "ilp4_matvec_rva23",
    "fp_vec_bench_rv64gcv",
    "general_stress_rv64gcv",
    "w27_stream_write_burst",
    "w27_ldst_mix_tail",
]


def run_one(binary: Path, cfg_name: str, lat: int, bench: str, out_dir: Path, work_dir: Path) -> Path:
    jout = out_dir / f"run_{cfg_name}_lat{lat}_{bench}.json"
    cmd = [
        str(binary),
        "--label", f"{cfg_name}_lat{lat}_{bench}",
        "--latencies", str(lat),
        "--benches", bench,
        "--work-dir", str(work_dir),
        "--json-out", str(jout),
    ]
    subprocess.run(cmd, cwd=ROOT, check=True)
    return jout


def summarize(all_data: dict[str, list[dict]], latencies: list[int]) -> dict:
    summary: dict = {"latencies": latencies, "configs": list(all_data.keys()), "comparison": {}}
    base_map: dict[tuple[int, str], dict] = {}
    if "A0_B0" in all_data:
        for r in all_data["A0_B0"]:
            base_map[(r["dmem_latency"], r["bench"])] = r

    for cfg, rows in all_data.items():
        cfg_sum: dict = {"by_latency": {}, "promotion_gate": {}}
        gate_ok = True
        gate_reasons: list[str] = []
        for lat in latencies:
            lat_rows = [r for r in rows if r["dmem_latency"] == lat]
            canon_ratios = []
            lat_entry: dict = {"workloads": {}}
            for r in lat_rows:
                b = r["bench"]
                base = base_map.get((lat, b))
                cyc = r["timed_cycles"]
                p99 = r["load_latency"]["p99"]
                viol = r["load_latency"]["lq_violations"]
                if not (r["tohost_ok"] and r["sig_ok"] and r["win_ok"]):
                    gate_ok = False
                    gate_reasons.append(f"{b}@lat{lat}: functional/window check FAILED")
                entry = {
                    "timed_cycles": cyc,
                    "timed_instret": r["timed_instret"],
                    "sig_ok": r["sig_ok"],
                    "ld_p99": p99,
                    "ld_mean": r["load_latency"]["mean"],
                    "lq_violations": viol,
                }
                if base is not None:
                    bcyc = base["timed_cycles"]
                    bp99 = base["load_latency"]["p99"]
                    bviol = base["load_latency"]["lq_violations"]
                    dcyc = cyc - bcyc
                    dpct = 100.0 * dcyc / bcyc if bcyc else 0.0
                    entry["delta_cycles"] = dcyc
                    entry["delta_pct"] = round(dpct, 4)
                    entry["delta_p99"] = p99 - bp99
                    entry["delta_violations"] = viol - bviol
                    if b in CANONICAL_BENCHES and cyc > 0:
                        canon_ratios.append(float(bcyc) / float(cyc))
                    if b == "dhrystone_rva23" and lat == 18 and cyc > 46411:
                        gate_ok = False
                        gate_reasons.append(f"dhrystone@18 regression: {cyc} > 46411 (+{cyc - 46411}c)")
                    if p99 > bp99:
                        gate_ok = False
                        gate_reasons.append(f"{b}@lat{lat} load p99 regression: {p99} > {bp99}")
                    if viol > bviol:
                        gate_ok = False
                        gate_reasons.append(f"{b}@lat{lat} LQ replay regression: {viol} > {bviol}")
                lat_entry["workloads"][b] = entry
            if canon_ratios:
                gm = math.exp(sum(math.log(x) for x in canon_ratios) / len(canon_ratios))
                lat_entry["canonical_geomean_speedup"] = round(gm, 6)
            cfg_sum["by_latency"][str(lat)] = lat_entry
        cfg_sum["promotion_gate"] = {"pass": gate_ok, "reasons": gate_reasons}
        summary["comparison"][cfg] = cfg_sum
    return summary


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--configs", default="A0_B0,A1_B0,A0_B1,A1_B1")
    ap.add_argument("--latencies", default="18,40,80")
    ap.add_argument("--benches", default="all")
    ap.add_argument("--out", type=Path, default=ROOT / "build/w27_272b_ab")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--sim-workers", type=int, default=6)
    ap.add_argument("--skip-build", action="store_true")
    args = ap.parse_args()

    out_dir = args.out.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    sku_dir = out_dir / "sku_w4"
    ensure_sku(sku_dir)

    cfg_names = [c.strip() for c in args.configs.split(",") if c.strip()]
    latencies = [int(x.strip()) for x in args.latencies.split(",") if x.strip()]
    if args.benches.strip() == "all":
        benches = list(ALL_BENCHES)
    else:
        wanted = [b.strip() for b in args.benches.split(",") if b.strip()]
        benches = [b for b in ALL_BENCHES if any(w in b for w in wanted)]

    binaries: dict[str, Path] = {}
    for c in cfg_names:
        a_en, b_en = CONFIGS[c]
        if args.skip_build:
            binaries[c] = out_dir / f"obj_{c}" / "Vw4_pod_top"
        else:
            binaries[c] = build_config(c, a_en, b_en, out_dir, sku_dir, args.jobs)

    # Pre-compile shared custom ELFs once sequentially to avoid gcc/spike races
    work_dir = out_dir / "bench_elfs"
    work_dir.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            str(binaries[cfg_names[0]]),
            "--label", "prep_elfs",
            "--latencies", "18",
            "--prep-only",
            "--work-dir", str(work_dir),
            "--json-out", str(out_dir / "prep_elfs.json"),
        ],
        cwd=ROOT,
        check=True,
    )

    # Shard parallel runs per (config, latency, bench), slowest workloads first
    bench_order = [
        "general_stress_rv64gcv",
        "w27_stream_write_burst",
        "w27_ldst_mix_tail",
        "coremark_perf_rva23",
        "dhrystone_rva23",
        "fp_vec_bench_rv64gcv",
        "ilp4_matvec_rva23",
    ]
    ordered_benches = [b for b in bench_order if b in benches] + [b for b in benches if b not in bench_order]
    tasks: list[tuple[str, int, str, Path]] = []
    for lat in sorted(latencies, reverse=True):
        for b in ordered_benches:
            for c in cfg_names:
                tasks.append((c, lat, b, binaries[c]))

    all_data: dict[str, list[dict]] = {c: [] for c in cfg_names}
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.sim_workers) as pool:
        futs = {}
        for c, lat, b, bpath in tasks:
            futs[pool.submit(run_one, bpath, c, lat, b, out_dir, work_dir)] = (c, lat, b)
        for fut in concurrent.futures.as_completed(futs):
            c, lat, b = futs[fut]
            jpath = fut.result()
            payload = json.loads(jpath.read_text())
            all_data[c].extend(payload["runs"])

    for c in all_data:
        all_data[c].sort(key=lambda r: (r["dmem_latency"], r["bench"]))

    summary = summarize(all_data, latencies)
    merged = {"summary": summary, "runs_by_config": all_data}
    out_json = out_dir / "ab_results.json"
    out_json.write_text(json.dumps(merged, indent=2) + "\n")
    print(f"\n[WROTE] {out_json}", flush=True)

    # Pretty print concise A/B table
    for lat in latencies:
        print(f"\n=== DMEM Latency = {lat} cyc ===", flush=True)
        for cfg in cfg_names:
            lat_info = summary["comparison"][cfg]["by_latency"].get(str(lat), {})
            gm = lat_info.get("canonical_geomean_speedup", 1.0)
            print(f"  [{cfg}] canonical_geomean={gm:.6f}x", flush=True)
            for b, info in lat_info.get("workloads", {}).items():
                d_str = ""
                if "delta_cycles" in info:
                    d_str = f" ({info['delta_cycles']:+d}c / {info['delta_pct']:+.2f}%, dp99={info['delta_p99']:+d}, dviol={info['delta_violations']:+d})"
                print(
                    f"    {b:24s}: cyc={info['timed_cycles']:7d} p99={info['ld_p99']:3d} "
                    f"viol={info['lq_violations']:4d} sig={'OK' if info['sig_ok'] else 'FAIL'}{d_str}",
                    flush=True,
                )
    return 0


if __name__ == "__main__":
    sys.exit(main())
