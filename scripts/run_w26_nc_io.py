#!/usr/bin/env python3
"""Run the W4 NC/IO two-hart A/B, C8 and the sentinel timing diagnostics."""
import argparse
import concurrent.futures
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

from run_w26_nc_formal import ROOT, CLUSTER, BEFORE

CORE = "rtl/core/mosaic_core.sv"
BUILDER = "scripts/run_w26_moxor_cluster.py"
TB = "sim/tb/tb_w24_top0_cluster_dma_coh.cpp"
HISTORICAL = (CORE, CLUSTER, "rtl/core/mosaic_l2_bank.sv", "rtl/core/mosaic_l2_coh_dir.sv")
SUITES = ("clamp-dirty", "clamp-local", "clamp-flight", "nc-lanes", "nc-misaligned", "pbmt-width", "t4-t11", "c8")
PAIRS = [(version, w) for version in ("before", "after") for w in (4, 2)]


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, text=True).strip()


def digest(path):
    return hashlib.sha256((ROOT / path).read_bytes()).hexdigest()


def run(cmd, log):
    with log.open("w") as f:
        p = subprocess.run(cmd, cwd=ROOT, stdout=f, stderr=subprocess.STDOUT)
    if p.returncode not in (0, 1):
        raise RuntimeError(f"Unexpected return code {p.returncode}, see {log}")
    return p.returncode


def require(ok, where):
    if not ok:
        raise RuntimeError(f"Unexpected outcome, see {where}")


def run_one(out, v, ways, jobs, reuse):
    root = out / v
    dest = root / f"4x{ways}"
    dest.mkdir(parents=True, exist_ok=True)
    report = root / f"4x{ways}.json"
    old = v == "before"
    if not reuse:
        cmd = [sys.executable, "-B", BUILDER, "--out", root, "--report", report,
               "--data-ways", str(ways), "--jobs", str(jobs)]
        if old:
            cmd += ["--nc-from", BEFORE]
        log = dest / "cluster.log"
        require(run(cmd, log) == 0, log)
    obj = (root / ("nc_" + BEFORE[:12]) if old else root) / dest.name / "obj"
    cluster = json.loads(report.read_text())
    require(cluster["data_ways"] == ways and cluster["passed"] == 275 and cluster["failed"] == 0 and
            cluster["binary_sha256"] == digest(obj / "sim") and
            cluster["runner_sha256"] == digest(BUILDER) and
            cluster.get("historical_nc_rtl") == (BEFORE if old else None), report)
    inc = Path(output("verilator", "--getenv", "VERILATOR_ROOT")) / "include"
    for name, sha in cluster["source_sha256"].items():
        if name.startswith("generated_sku/"):
            path = obj.parent / "sku" / name.split("/", 1)[1]
        elif name.startswith("verilator/"):
            path = inc.parent / name.split("/", 1)[1]
        elif old and name in HISTORICAL:
            path = obj.parent / Path(name).name
        else:
            path = ROOT / name
        require(digest(path) == sha, path)
    exe = dest / "nc_sim"
    archive = obj / "Vw4_cluster_top__ALL.a"
    cmd = ["c++", "-O1", "-std=c++17", "-DTB_MODE_CLUSTER_2C", "-DW26_NC_AUDIT",
           f"-I{obj}", f"-I{inc}", f"-I{inc}/vltstd", TB, archive, obj / "verilated.o",
           obj / "verilated_dpi.o", obj / "verilated_threads.o", "-pthread", "-o", exe]
    require(run(cmd, dest / "link.log") == 0, dest / "link.log")

    def suite(mode):
        cmd = [obj / "sim", "--second-dirty-only"] if mode == "c8" else [exe]
        if mode not in ("c8", "t4-t11"):
            cmd.append("--" + mode)
        log = dest / (mode + ".log")
        status = run(cmd, log)
        print(f"{v} 4:{ways} {mode} rc={status}", flush=True)
        return mode, status

    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        codes = dict(pool.map(suite, SUITES))
    meta = {"exit_codes": codes, "model_sha256": digest(archive), "nc_binary_sha256": digest(exe)}
    (dest / "tests.json").write_text(json.dumps(meta, indent=2) + "\n")
    return cluster, meta


def records(path, prefix):
    rows = []
    for line in path.read_text().splitlines():
        if line.startswith(prefix + " "):
            row = {}
            for item in line.split()[1:]:
                k, value = item.split("=", 1)
                row[k] = int(value) if value.isdecimal() and k not in ("pc", "nc_data", "sba_data") else value
            rows.append(row)
    return rows


def collect(out):
    report = {"branch": output("git", "branch", "--show-current"), "before": BEFORE,
              "rtl_commit": output("git", "log", "-1", "--format=%H", "--", *HISTORICAL),
              "bench": {p: digest(p) for p in (TB, "sim/tb/w26_nc_io.hpp", BUILDER)},
              "simulations": {}, "open": []}
    for v, ways in PAIRS:
        d = out / v / f"4x{ways}"
        old = v == "before"
        item = json.loads((d / "tests.json").read_text())
        raw = json.loads(d.with_suffix(".json").read_text())
        codes = item["exit_codes"]
        for suite in SUITES:
            if suite != "clamp-flight" or old:
                require(codes[suite] == int(old and suite != "c8"), d / (suite + ".log"))
        item["logs_sha256"] = {s: digest(d / (s + ".log")) for s in SUITES}
        item["matrix"], = records(d / "nc-lanes.log", "MATRIX")
        item["misaligned"], = records(d / "nc-misaligned.log", "MISALIGN")
        item["owner"] = records(d / "clamp-dirty.log", "DIRTY")
        item["clamp"] = records(d / "clamp-local.log", "CLAMP")
        item["flight"] = records(d / "clamp-flight.log", "CLAMP")
        m = item["matrix"]
        require((m["rows"], m["in"], m["out"], m["ar_bad"], m["aw_bad"], m["protocol"]) ==
                (60, 176, 176, 112 * old, 56 * old, 0), d)
        require(item["misaligned"]["in"] == 112 * old, d)
        require(len(item["owner"]) == 2 and item["owner"][0]["ok"] == 1 and
                item["owner"][1]["deny"] == 8 and item["owner"][1]["ok"] == int(not old), d)
        if old:
            require(item["owner"][1]["nc_data"] == item["owner"][1]["sba_data"] == "67564534231201ef", d)
        require(len(item["clamp"]) == 18 and sum(1 - row["ok"] for row in item["clamp"]) == 7 * old, d)
        require(len(item["flight"]) == 6, d)
        if not old:
            report["open"].extend(f"4:{ways} {r['src']} {r['phase']}" for r in item["flight"] if not r["ok"])
        item["t9"] = (d / "pbmt-width.log").read_text().splitlines()[-4:]
        item["directed"] = next(line.strip() for line in (d / "t4-t11.log").read_text().splitlines()
                                if " RESULT:" in line)
        require(("T9 7 passed, 2 failed" if old else "T9 9 passed, 0 failed") in item["t9"], d)
        require(("31/33" if old else "33/33") in item["directed"], d)
        require("AUDIT SUMMARY: 48 passed, 0 failed" in (d / "c8.log").read_text(), d)
        require(raw["passed"] == 275 and not raw["failed"] and len(raw["second_dirty_cases"]) == 12, d)
        if not old:
            pre = json.loads((out / "before" / f"4x{ways}.json").read_text())
            a, b = pre["source_sha256"], raw["source_sha256"]
            require(set(a) == set(b) and {p for p in a if a[p] != b[p]} == set(HISTORICAL), d)
            require(raw["second_dirty_cases"] == pre["second_dirty_cases"], d)
            for p in HISTORICAL:
                require(b[p] == digest(p), p)
            item["c8_matched"] = True
        item["c8_clamped"] = [{k: row[k] for k in ("B", "X_bank", "Y_bank", "Y_deny", "Y_OLD",
                                                   "Y_fault", "Y_AR_after_X_error")}
                              for row in raw["second_dirty_cases"] if row["sentinel"] and row["B"]]
        require(len(item["c8_clamped"]) == 4 and all(r["Y_deny"] == 8 and not r["Y_OLD"]
                and not r["Y_AR_after_X_error"] and r["Y_fault"] >= 2 for r in item["c8_clamped"]), d)
        item.update({"c8": "48/48", "c1_c8": "275/275", "verilator": raw["verilator"],
                     "rtl_sha256": {p: raw["source_sha256"][p] for p in HISTORICAL}})
        report["simulations"][f"{v}_4x{ways}"] = item
    return report


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, default=ROOT / "build/w26_nc/replay")
    ap.add_argument("--jobs", type=int, default=4, help="Verilator build jobs per model")
    ap.add_argument("--parallel", type=int, default=1, help="simultaneous models")
    ap.add_argument("--reuse", action="store_true", help="Relink the current testbench to existing checked models")
    args = ap.parse_args()
    if min(args.jobs, args.parallel) < 1:
        ap.error("jobs and parallel must be positive")
    out = args.out.resolve()
    with concurrent.futures.ThreadPoolExecutor(args.parallel) as pool:
        jobs = [pool.submit(run_one, out, v, w, args.jobs, args.reuse) for v, w in PAIRS]
        for job in jobs:
            job.result()
    report = collect(out)
    path = out / "simulations.json"
    path.write_text(json.dumps(report, indent=2) + "\n")
    print(f"A/B report {path}, open clamp-flight cases {len(report['open'])}")
    return int(bool(report["open"]))


if __name__ == "__main__":
    sys.exit(main())
