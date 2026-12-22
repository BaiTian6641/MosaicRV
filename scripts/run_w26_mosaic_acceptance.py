#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Rebuild a Wave 26 Pod replay in build/. Never patch the working RTL."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PROD = Path("products/w4_chimera_mpu")
REPORTS = Path("results/reports")
BASE = "3e0bca70ce32b0a793698f3be195ac6dd7618c43"
HISTORICAL = ("w8_pre", "w4_pre", "w8_rebase", "w8_rebase_flat")
BENCHES = ("ilp4", "coremark", "dhrystone", "fp_vec", "general_stress")
MODES = ("fused", "split", "fused_off", "fused_no_l0")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def baseline(path):
    return subprocess.check_output(["git", "show", f"{BASE}:{path}"])


def prepare(out, model):
    # The monitor patch deliberately targets disposable copies, including the
    # additional Omni harnesses used for the measurements in the report.
    tb = Path("sim/tb")
    omni = tb / "tb_w25_chimera_omni_real_workloads.cpp"
    files = {
        "profiler.cpp": tb / "tb_w25_5_perf_profiler.cpp",
        "contrast.cpp": omni,
        "hard_omni.cpp": omni,
        "run_macro.sh": PROD / "pnr/icsprout55_w4_prod/run_prod_tile_l0_16macro_sim.sh",
    }
    for name, source in files.items():
        shutil.copyfile(source, out / name)
    patch = (REPORTS / "w26_mosaic_probes.patch").read_bytes()
    if model in HISTORICAL:
        for name in ("mosaic_load_queue.sv", "mosaic_core.sv"):
            (out / name).write_bytes(baseline(f"rtl/core/{name}"))
    else:
        # Retain the historical Omni / macro probes and the original A/B
        # patch unchanged. The fixed RTL has different internal probe names.
        marker = b"--- a/contrast.cpp\n"
        extra = patch[patch.index(marker):]
        patch = (REPORTS / "w26_w8_recovery_probes.patch").read_bytes() + extra
        shutil.copyfile(tb / "w26_lq_watch.hpp", out / "w26_lq_watch.hpp")
    subprocess.run(["git", "apply", f"--directory={out}"], input=patch, check=True)
    if model.startswith("w8_rebase"):
        subprocess.run(["git", "apply", "-p3", f"--directory={out}",
                        REPORTS / "w26_mosaic_lq_candidate.patch"], check=True)


def build(out, model, jobs):
    w4 = model.startswith("w4")
    top = "w4_pod_top" if w4 else "w8_pod_top"
    sku, obj = out / "sku", out / "obj"
    if w4:
        gen = ["python3", "-B", PROD / "scripts/gen_product_manifest.py",
               "--sku", "W4_STD_PROD", "--out", sku]
    else:
        gen = ["python3", "-B", PROD / "fpga/aws_f2/scripts/gen_f2_pod_manifest.py",
               "--profile", "W8_POD_F2", "--rob", "128", "--prf", "192", "--iq", "16",
               "--lq", "32", "--sq", "24", "--l1-sets", "128", "--mshrs", "8",
               "--vec-enable", "1", "--br-ckpts", "8", "--tlb-sets", "16",
               "--tlb-ways", "4", "--enable-pg16k", "1", "--out", sku]
    subprocess.run(gen, check=True)
    flags = "-O1 -std=c++17" + ("" if w4 else " -DPROF_TARGET_W8_POD")
    cmd = [
        "verilator", "--cc", "--exe", "--build", "-j", str(jobs),
        "--output-split", "18000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0", "-Wno-fatal", "-Wno-DECLFILENAME",
        "-Wno-VARHIDDEN", f"-I{sku}/rtl", "-Irtl/core", "-Irtl/common", f"-I{PROD}/rtl",
        "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc", "-y", PROD / "rtl",
        "-y", PROD / "cluster", PROD / "verify/mosaic_core_lint.vlt", "--top-module",
        top, "--Mdir", obj, "-GENABLE_TMA_PMU=1", "-GVEC_ENABLE=1",
        "-GENABLE_CHIMERA_VM_FETCH=0", f"-GPOD_STEER_MODE={int(not model.endswith('_flat'))}",
        "-CFLAGS", flags, "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
        PROD / "rtl/w4_chimera_mpu_pkg.sv",
    ]
    core_dir = out if model in HISTORICAL else Path("rtl/core")
    if model in HISTORICAL:
        cmd.append(core_dir / "mosaic_load_queue.sv")
    cmd += [core_dir / "mosaic_core.sv", PROD / f"rtl/{top}.sv", (out / "profiler.cpp").resolve()]
    sources = {p.resolve(): sha(p) for d in [Path("rtl"), PROD / "rtl", PROD / "cluster", out]
               for p in d.rglob("*.sv*") if p.is_file()}
    with (out / "compile.log").open("w") as log:
        subprocess.run(cmd, check=True, stdout=log, stderr=subprocess.STDOUT)
    used = {}
    for line in (obj / f"V{top}__verFiles.dat").read_text().splitlines():
        if not line.startswith("S "):
            continue
        src = Path(shlex.split(line)[-1]).resolve()
        if src.suffix not in (".sv", ".svh") or src.name == "verilated_std.sv":
            continue
        if sources[src] != sha(src):
            raise RuntimeError(f"Input changed during build: {src}")
        used[str(src.relative_to(ROOT))] = sources[src]
    for name in ("mosaic_load_queue.sv", "mosaic_core.sv"):
        inputs = [p for p in used if Path(p).name == name]
        if inputs != [str(core_dir / name)]:
            raise RuntimeError(f"Unexpected {name} implementation: {inputs}")
    if model not in HISTORICAL:
        for name in ("mosaic_lq_ring.svh", "mosaic_pod_exec.svh"):
            if str(core_dir / name) not in used:
                raise RuntimeError(f"Missing production RTL: {name}")
    binary = obj / f"V{top}"
    record = {"model": model, "binary_sha256": sha(binary), "sources": used,
              "head": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
              "harness_sha256": sha(out / "profiler.cpp"),
              "commands": [shlex.join(map(str, c)) for c in [gen, cmd]]}
    if model in HISTORICAL:
        record["baseline_core_and_lq"] = BASE
    else:
        record["watch_sha256"] = sha(out / "w26_lq_watch.hpp")
    (out / "build.json").write_text(json.dumps(record, indent=2) + "\n")
    return binary


def check_recovery(out, args):
    """Run the same three discriminators on production, pre-fix or rebase."""
    legacy = args.model in HISTORICAL
    obj = out / "obj"
    tb = Path("sim/tb")
    vr = Path(subprocess.check_output(["verilator", "--getenv", "VERILATOR_ROOT"],
                                     text=True).strip()) / "include"
    top = "Vw8_pod_top"
    outcomes = {}

    def run(name, cmd, *, negative=(), required=()):
        with (out / f"{name}.log").open("w") as log:
            rc = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT).returncode
        body = (out / f"{name}.log").read_text()
        good = (rc != 0 if negative else rc == 0) and all(
            item in body for item in (*negative, *required))
        outcomes[name] = {"returncode": rc, "negative": bool(negative), "matched": good}
        (out / "checks.json").write_text(json.dumps(outcomes, indent=2) + "\n")
        if not good:
            raise RuntimeError(f"Unexpected {name} outcome in {out}: {body[-1200:]}")
        print(name, "EXPECTED FAIL" if negative else "PASS", flush=True)

    def link(name, source):
        run(f"link_{name}", [
            "c++", "-O1", "-std=c++17", "-pthread", "-DPROF_TARGET_W8_POD",
            f"-I{obj}", f"-I{vr}", f"-I{vr}/vltstd", f"-I{tb}", source,
            obj / f"{top}__ALL.a", *sorted(obj.glob("verilated*.o")), "-o", out / name])

    lq = (out if legacy else Path("rtl/core")) / "mosaic_load_queue.sv"
    run("unit_build", [
        "verilator", "--binary", "--timing", "--assert", "-j", str(args.j),
        "-Wno-fatal", "-Wno-PINMISSING", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
        f"-I{out}/sku/rtl", "-Irtl/core", "-Irtl/common", "--Mdir", out / "unit",
        "--top-module", "tb_w26_lq_recovery", "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv", lq, tb / "tb_w26_lq_recovery.sv"])
    run("unit_recovery", [out / "unit/Vtb_w26_lq_recovery"],
        negative=("tail=22", "interior recovery") if legacy else (),
        required=("INTERIOR live=801f0000",) if legacy else
                 ("tail=0 count=6", "PASS prefix and concurrent killed fault"))
    link("witness", tb / "tb_w26_pod_recovery.cpp")
    run("hole_fused", [out / "witness", "hole", "fused"],
        negative=("LQ mismatch", "pc=80000270", "count=1/0", "tohost=0/0") if legacy else (),
        required=("interior=1", "00780001") if legacy else ("interior=1", "tohost=1/0", "count=0/0"))
    run("hole_dual", [out / "witness", "hole", "dual"],
        required=("RING hart=1", "tohost=1/1", "count=0/0"))

    # Supply the same simulation time callback as the profiler archive.
    wrapper = out / "transitions.cpp"
    wrapper.write_text('#include "tb_w8_pod_elf.cpp"\ndouble sc_time_stamp() { return 0.0; }\n')
    link("transitions", wrapper)
    run("shared", [out / "transitions", "--transitions-only",
                   "--json-out", out / "transitions.json"],
        required=("H1 readback sum=0x60000001c", "PASS [6/6"))
    records = json.loads((out / "transitions.json").read_text())["tri_mode_transitions"]
    if len(records) != 6 or not all(t["passed"] and t["lost_stores"] == 0 for t in records):
        raise RuntimeError("shared-memory transition failure")
    for bench, short in [("ilp4", "ilp4"), ("coremark", "cm"), ("dhrystone", "dhry")]:
        if bench in args.benches:
            for mode in (["dual"] if legacy else ["dual", "fused"]):
                run(f"{short}_{mode}", [out / "witness", short, mode, out / "fused_ilp4_18"],
                    required=("hart=0 finished=", "hart=1 finished=" if mode == "dual"
                              else "exit_after_tohost="))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", choices=["w4", "w8", "w8_flat", *HISTORICAL],
                        default="w8")
    parser.add_argument("--modes", choices=MODES, nargs="+", default=["fused"])
    parser.add_argument("--benches", choices=BENCHES, nargs="+", default=["ilp4"])
    parser.add_argument("--latencies", type=int, nargs="+", default=[18])
    parser.add_argument("--full-timeout", action="store_true", help="Use 1,500,000 cycles")
    parser.add_argument("--prepare-only", action="store_true")
    parser.add_argument("--check-recovery", action="store_true",
                        help="Check unit, whole-Pod, dual-hart and transition regressions")
    parser.add_argument("-j", type=int, default=4)
    args = parser.parse_args()
    if min(args.latencies) < 1 or args.j < 1:
        parser.error("positive latencies and job count required")
    if args.check_recovery and (args.model not in ("w8", "w8_pre", "w8_rebase")
                                or "ilp4" not in args.benches or 18 not in args.latencies
                                or "fused" not in args.modes or args.prepare_only):
        parser.error("--check-recovery needs w8, w8_pre or w8_rebase with fused ilp4 at 18")
    os.chdir(ROOT)
    Path("build").mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="w26_review_", dir=ROOT / "build")).relative_to(ROOT)
    print(f"Replay files in {out}", flush=True)
    prepare(out, args.model)
    if args.prepare_only:
        return 0
    binary = build(out, args.model, args.j)
    failures = 0
    for latency in dict.fromkeys(args.latencies):
        for mode in dict.fromkeys(args.modes):
            env = dict(os.environ, MOSAIC_REVIEW_MODE=mode)
            env.pop("MOSAIC_REVIEW_FULL_TIMEOUT", None)
            if args.full_timeout:
                env["MOSAIC_REVIEW_FULL_TIMEOUT"] = "1"
            for bench in dict.fromkeys(args.benches):
                folder = out / f"{mode}_{bench}_{latency}"
                folder.mkdir()
                metrics = folder / "metrics.json"
                cmd = [binary, "--label", args.model, "--bench", bench, "--dmem-latency",
                       str(latency), "--work-dir", folder, "--json-out", metrics]
                with (folder / "stdout.log").open("w") as log:
                    result = subprocess.run(cmd, env=env, stdout=log, stderr=subprocess.STDOUT)
                runs = json.loads(metrics.read_text())["runs"] if metrics.exists() else []
                ok = (result.returncode == 0 and len(runs) == 1 and bench in runs[0]["bench"]
                      and runs[0]["config"] == mode and runs[0]["timed_cycles"] > 0)
                (folder / "exit_code").write_text(f"{result.returncode}\n")
                message = runs[0]["timed_cycles"] if ok else "FAIL"
                if args.check_recovery and (args.model, mode, bench, latency) == (
                        "w8_pre", "fused", "ilp4", 18):
                    body = (folder / "stdout.log").read_text()
                    ok = result.returncode == 1 and not runs and all(token in body for token in (
                        "PRE edge=40082", "PRE edge=40090", "pc=800051a6 commits=52174",
                        "RING first=40082"))
                    message = "EXPECTED FAIL" if ok else "UNEXPECTED pre-fix outcome"
                print(folder, message, flush=True)
                failures += int(not ok)
    if args.check_recovery:
        check_recovery(out, args)
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
