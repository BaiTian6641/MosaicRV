#!/usr/bin/env python3
"""Build and run Verilator benchmark profiling via tb_perf_benchmarks.cpp
and cross-check signatures against Spike golden references (ZERO QEMU).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "tools"))

from mosaic import build_identity  # noqa: E402
import run_unit  # noqa: E402

REG_ENTRY_PATH = REPO_ROOT / "tests" / "benchmarks" / "perf_registry_entry.json"
GOLDEN_PATH = REPO_ROOT / "tests" / "benchmarks" / "golden_spike.json"
CASE_ID = "core.perf_benchmarks_smoke"


def ensure_manifest(profile: str) -> None:
    subprocess.run(
        [sys.executable, str(REPO_ROOT / "tools" / "gen_manifest.py"), "--profile", profile],
        cwd=str(REPO_ROOT),
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def build_tb(profile: str, entry: dict, build_jobs: int, extra_cflags: list[str] | None = None) -> pathlib.Path:
    ensure_manifest(profile)
    build_dir = REPO_ROOT / "build" / "perf_bench" / profile
    build_dir.mkdir(parents=True, exist_ok=True)
    binary = build_dir / "tb_perf_benchmarks"

    rtl = entry["rtl"]
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    sources = [
        str(REPO_ROOT / p)
        for p in (packages + rest + entry["sv"] + entry["cpp"] + run_unit.SHARED_CPP)
    ]

    cflags = ["-O2", "-std=c++17", "-Wall"]
    cflags += ["-I%s" % run_unit.SIM_COMMON]
    cflags += ["-I%s" % (REPO_ROOT / "build" / profile / "sim")]
    if extra_cflags:
        cflags += extra_cflags

    flags = [
        "--cc", "--exe", "--build",
        "--build-jobs", str(build_jobs),
        "--threads", "1",
        "-O2",
        "--x-assign", "unique",
        "--x-initial", "unique",
    ]
    cmd = (
        ["verilator"]
        + flags
        + [
            "--top-module", entry["top"],
            "-Mdir", str(build_dir / "obj_dir"),
            "-I%s" % (REPO_ROOT / "build" / profile / "sim"),
            "-I%s" % (REPO_ROOT / "rtl" / "core"),
            "-I%s" % (REPO_ROOT / "rtl" / "common"),
            "-I%s" % (REPO_ROOT / "build" / profile / "rtl"),
            "-CFLAGS", " ".join(cflags),
            "-o", str(binary),
        ]
        + sources
    )

    stamp_path = build_dir / "build_command.txt"
    id_path = build_dir / "build_identity.json"
    stamp = " ".join(cmd)
    desc = build_identity.design_description(str(REPO_ROOT), profile)
    cur_id = {
        "profile": profile,
        "design_build_id": build_identity.description_id(desc),
        "source_sha256": build_identity.case_source_hashes(str(REPO_ROOT), entry, run_unit.SHARED_CPP),
        "build_command": stamp,
    }
    if id_path.is_file() and stamp_path.is_file() and binary.is_file():
        try:
            old_id = json.loads(id_path.read_text(encoding="utf-8"))
            if (
                stamp_path.read_text(encoding="utf-8").strip() == stamp
                and old_id.get("design_build_id") == cur_id["design_build_id"]
                and old_id.get("source_sha256") == cur_id["source_sha256"]
                and build_identity.sha256_file(str(binary)) == old_id.get("binary_sha256")
            ):
                return binary
        except (ValueError, KeyError):
            pass

    shutil.rmtree(build_dir / "obj_dir", ignore_errors=True)
    if binary.exists():
        binary.unlink()
    stamp_path.write_text(stamp, encoding="utf-8")

    proc = subprocess.run(cmd, cwd=str(REPO_ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if proc.returncode != 0 or not binary.is_file():
        raise RuntimeError(f"Verilator build failed for {profile}:\n{proc.stdout}")

    cur_id["binary_sha256"] = build_identity.sha256_file(str(binary))
    id_path.write_text(json.dumps(cur_id, indent=2) + "\n", encoding="utf-8")
    return binary


def parse_perf_json(stdout: str) -> dict:
    begin = "--- PERF_JSON_BEGIN ---"
    end = "--- PERF_JSON_END ---"
    if begin not in stdout or end not in stdout:
        raise RuntimeError(f"Missing PERF_JSON delimiters in stdout:\n{stdout}")
    body = stdout.split(begin, 1)[1].split(end, 1)[0].strip()
    return json.loads(body)


def mode_flags(mode: str) -> list[str]:
    table = {
        "B0": ["--b1", "0", "--b2", "0", "--b3", "0", "--b4", "0"],
        "B1": ["--b1", "1", "--b2", "0", "--b3", "0", "--b4", "0"],
        "B2": ["--b1", "1", "--b2", "1", "--b3", "0", "--b4", "0"],
        "B3": ["--b1", "1", "--b2", "1", "--b3", "1", "--b4", "0"],
        "B4": ["--b1", "1", "--b2", "1", "--b3", "1", "--b4", "1"],
    }
    if mode not in table:
        raise ValueError(f"Unknown mode {mode!r}; expected one of {sorted(table)}")
    return table[mode]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default="p0", choices=["p0", "p1", "p2", "p3"])
    parser.add_argument("--elf", action="append", default=[], help="ELF path(s) to profile")
    parser.add_argument(
        "--suite",
        default="auto",
        choices=["auto", "smoke", "all"],
        help="Benchmark suite when --elf is omitted",
    )
    parser.add_argument("--cache", type=int, choices=[0, 1], default=None)
    parser.add_argument("--fe-opt", type=int, choices=[0, 1], default=0)
    parser.add_argument("--fe-bpu", type=int, choices=[0, 1], default=None)
    parser.add_argument("--fe-fbuf", type=int, choices=[0, 1], default=None)
    parser.add_argument("--mode", default="B0", help="Preset B0..B4 or comma-separated list")
    parser.add_argument("--imem-lat", type=int, default=1)
    parser.add_argument("--dmem-lat", type=int, default=8)
    parser.add_argument("--max-cycles", type=int, default=10000000)
    parser.add_argument("--build-jobs", type=int, default=min(8, os.cpu_count() or 1))
    parser.add_argument("--json-out", default="")
    parser.add_argument("--cross-check-spike", action="store_true")
    parser.add_argument("--define", action="append", default=[], help="Extra -D for C++ build")
    args = parser.parse_args()

    entry = json.loads(REG_ENTRY_PATH.read_text(encoding="utf-8"))[CASE_ID]
    golden = json.loads(GOLDEN_PATH.read_text(encoding="utf-8")) if GOLDEN_PATH.is_file() else {}
    gold_by_elf = {
        v["elf"]: v for v in golden.get("benchmarks", {}).values() if "elf" in v
    }

    extra_cflags = [f"-D{d}" for d in args.define]
    binary = build_tb(args.profile, entry, args.build_jobs, extra_cflags=extra_cflags)

    jobs: list[tuple[str, int]] = []
    if args.elf:
        c = args.cache if args.cache is not None else (1 if args.profile == "p3" else 0)
        for e in args.elf:
            jobs.append((e, c))
    elif args.profile in ("p0", "p1"):
        c = args.cache if args.cache is not None else 0
        if args.suite == "all":
            elfs = [
                "tests/benchmarks/elf/dhrystone_rv64im.elf",
                "tests/benchmarks/elf/coremark_perf_rv64im.elf",
                "tests/benchmarks/elf/coremark_val_rv64im.elf",
                "tests/benchmarks/elf/coremark_perf2_rv64im.elf",
            ]
        else:
            elfs = [
                "tests/benchmarks/elf/dhrystone_rv64im.elf",
                "tests/benchmarks/elf/coremark_perf_rv64im.elf",
            ]
        jobs = [(e, c) for e in elfs]
    else:
        if args.cache is not None:
            c = args.cache
            elfs = (
                [
                    "tests/benchmarks/elf/dhrystone_rv64im.elf",
                    "tests/benchmarks/elf/coremark_perf_rv64im.elf",
                    "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf",
                    "tests/benchmarks/elf/dhrystone_rv64gc.elf",
                    "tests/benchmarks/elf/coremark_perf_rv64gc.elf",
                ]
                if args.suite == "all"
                else [
                    "tests/benchmarks/elf/dhrystone_rv64gc.elf",
                    "tests/benchmarks/elf/coremark_perf_rv64gc.elf",
                    "tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf",
                ]
            )
            jobs = [(e, c) for e in elfs]
        else:
            fe_fbuf_active = (args.fe_fbuf == 1) if args.fe_fbuf is not None else (args.fe_opt == 1)
            rvc_cache = 1 if (args.profile == "p3" and fe_fbuf_active) else (1 if args.profile == "p2" and fe_fbuf_active else 0)
            if args.suite == "all":
                jobs = [
                    ("tests/benchmarks/elf/dhrystone_rv64im.elf", 1),
                    ("tests/benchmarks/elf/coremark_perf_rv64im.elf", 1),
                    ("tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf", 1),
                    ("tests/benchmarks/elf/dhrystone_rv64gc.elf", rvc_cache),
                    ("tests/benchmarks/elf/coremark_perf_rv64gc.elf", rvc_cache),
                ]
            else:
                jobs = [
                    ("tests/benchmarks/elf/dhrystone_rv64gc.elf", rvc_cache),
                    ("tests/benchmarks/elf/coremark_perf_rv64gc.elf", rvc_cache),
                    ("tests/benchmarks/elf/fp_vec_bench_rv64gcv.elf", 1),
                ]

    modes = [m.strip() for m in args.mode.split(",") if m.strip()]
    results = []
    for mode in modes:
        mflags = mode_flags(mode)
        for elf, cache in jobs:
            cmd = [
                str(binary),
                "--case", CASE_ID,
                "--elf", elf,
                "--cache", str(cache),
                "--fe-opt", str(args.fe_opt),
                "--imem-lat", str(args.imem_lat),
                "--dmem-lat", str(args.dmem_lat),
                "--max-cycles", str(args.max_cycles),
            ] + mflags
            if args.fe_bpu is not None:
                cmd += ["--fe-bpu", str(args.fe_bpu)]
            if args.fe_fbuf is not None:
                cmd += ["--fe-fbuf", str(args.fe_fbuf)]
            proc = subprocess.run(
                cmd,
                cwd=str(REPO_ROOT),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
            )
            if proc.returncode != 0:
                print(proc.stdout, file=sys.stderr)
                raise RuntimeError(f"Benchmark run failed: mode={mode} elf={elf} rc={proc.returncode}")
            data = parse_perf_json(proc.stdout)
            data["mode"] = mode

            if args.cross_check_spike:
                g = gold_by_elf.get(elf)
                if not g:
                    raise RuntimeError(f"No Spike golden record for {elf} in {GOLDEN_PATH}")
                if data["signature"] != g["signature_words"]:
                    raise RuntimeError(
                        f"Signature mismatch vs Spike for {elf} ({mode}): "
                        f"DUT={data['signature']} vs Spike={g['signature_words']}"
                    )
                data["spike_match"] = True

            c = data["counters"]
            fe = data.get("fe_telemetry", {})
            print(
                f"[{args.profile}/{mode}] {pathlib.Path(elf).name:26s} "
                f"cyc={c['timed_cycles']:7d} ins={c['timed_instret']:7d} "
                f"IPC={c['ipc']:.4f} CM/MHz={c['coremark_per_mhz']:.4f} "
                f"DMIPS/MHz={c['dmips_per_mhz']:.4f} "
                f"br_acc={fe.get('br_acc_pct', 0.0):5.1f}% MPKI={fe.get('mpki', 0.0):5.2f} "
                f"fbuf_hit={fe.get('fbuf_hit_rate', 0.0):5.1f}% dual={fe.get('dual_push', 0):6d} "
                f"spike_ok={data.get('spike_match', 'n/a')}"
            )
            results.append(data)

    if args.json_out:
        out_path = pathlib.Path(args.json_out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps({"profile": args.profile, "runs": results}, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
