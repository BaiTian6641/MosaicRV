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
BENCHES = ("ilp4", "coremark", "dhrystone", "fp_vec", "general_stress")
MODES = ("fused", "split", "fused_off", "fused_no_l0")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def prepare(out, candidate):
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
    subprocess.run(["git", "apply", f"--directory={out}",
                    REPORTS / "w26_mosaic_probes.patch"], check=True)
    if candidate:
        rtl = Path("rtl/core/mosaic_load_queue.sv")
        shutil.copyfile(rtl, out / rtl.name)
        subprocess.run(["git", "apply", "-p3", f"--directory={out}",
                        REPORTS / "w26_mosaic_lq_candidate.patch"], check=True)


def build(out, model, jobs):
    w4 = model == "w4"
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
        "-CFLAGS", flags, "rtl/core/mosaic_pkg.sv", "rtl/core/mosaic_uop_pkg.sv",
        PROD / "rtl/w4_chimera_mpu_pkg.sv",
    ]
    if model.startswith("w8_rebase"):
        cmd.append(out / "mosaic_load_queue.sv")
    cmd += ["rtl/core/mosaic_core.sv", PROD / f"rtl/{top}.sv", (out / "profiler.cpp").resolve()]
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
    lq = [p for p in used if Path(p).name == "mosaic_load_queue.sv"]
    wanted = (out if model.startswith("w8_rebase") else Path("rtl/core")) / "mosaic_load_queue.sv"
    if lq != [str(wanted)]:
        raise RuntimeError(f"Unexpected LQ implementation: {lq}")
    binary = obj / f"V{top}"
    record = {"model": model, "binary_sha256": sha(binary), "sources": used,
              "head": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
              "harness_sha256": sha(out / "profiler.cpp"),
              "commands": [shlex.join(map(str, c)) for c in [gen, cmd]]}
    (out / "build.json").write_text(json.dumps(record, indent=2) + "\n")
    return binary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", choices=["w4", "w8", "w8_flat", "w8_rebase", "w8_rebase_flat"],
                        default="w8")
    parser.add_argument("--modes", choices=MODES, nargs="+", default=["fused"])
    parser.add_argument("--benches", choices=BENCHES, nargs="+", default=["ilp4"])
    parser.add_argument("--latencies", type=int, nargs="+", default=[18])
    parser.add_argument("--full-timeout", action="store_true", help="Use 1,500,000 cycles")
    parser.add_argument("--prepare-only", action="store_true")
    parser.add_argument("-j", type=int, default=4)
    args = parser.parse_args()
    if min(args.latencies) < 1 or args.j < 1:
        parser.error("positive latencies and job count required")
    os.chdir(ROOT)
    Path("build").mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="w26_review_", dir=ROOT / "build")).relative_to(ROOT)
    print(f"Replay files in {out}", flush=True)
    prepare(out, args.model.startswith("w8_rebase"))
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
                print(folder, runs[0]["timed_cycles"] if ok else "FAIL", flush=True)
                failures += int(not ok)
    return int(failures > 0)


if __name__ == "__main__":
    raise SystemExit(main())
