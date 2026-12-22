#!/usr/bin/env python3
"""Rebuild the real W2 Pod and shared VPU delivery regressions and both SBY suites."""
import argparse
import hashlib
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = Path("products/w4_chimera_mpu")
TARGETS = (
    ("w2_pod_top", PRODUCT / "rtl/w2_pod_top.sv", "archive/sim_prototypes/tb_w25_5_mcu_family.cpp"),
    ("mosaic_pod_shared_vpu", Path("rtl/core/fpu_vpu/mosaic_pod_shared_vpu.sv"), "archive/sim_prototypes/tb_w26_pod_vpu_delivery.cpp"),
)
SUITES = ("pod_shared_vpu_isolation", "trimode_dcls_safety")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_w2_lockstep")
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--report", type=Path, help="Also save the observed results as JSON here")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    sku = out / "sku"
    subprocess.run(["python3", "-B", PRODUCT / "scripts/gen_product_manifest.py",
                    "--sku", "W4_STD_PROD", "--out", sku], cwd=ROOT, check=True)
    data = {
        "replay": "python3 -B scripts/run_w26_w2_lockstep.py",
        "scope": "W2 Pod of two W1s, shared VLEN=128, D=2, VEC_FP64_MODE=0; Verilator RTL",
        "fault_model": "Five scalar control injections, one flipped follower source VRF bit via its debug port, "
                       "one VPU comparator hook. No physical silicon or FPGA fault injection.",
        "formal_scope": "Shared VPU arbitration and both sides of the response handshake with a symbolic execution "
                        "pipe and independent ready inputs. The controller suite checks the default standalone controller. "
                        "Vector arithmetic, the W2 hierarchy and external response timing are exercised in simulation.",
        "verilator": subprocess.check_output(["verilator", "--version"], text=True).strip(),
        "sby": subprocess.check_output(["sby", "--version"], text=True).strip(),
        "simulations": {}, "formal": {},
    }
    sources = {Path(__file__).resolve(), ROOT / "rtl/core/backend/mosaic_trimode_dcls_ctrl.sv"}
    for top, rtl, tb in TARGETS:
        obj = out / top
        cmd = ["verilator", "--cc", "--exe", "--build", "-j", str(args.jobs), "-Wno-fatal",
               "-Werror-UNOPTFLAT", f"-I{sku}/rtl", "-Irtl/common", "-Irtl/core",
               "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc",
               "-y", PRODUCT / "rtl", "-y", PRODUCT / "cluster", "--top-module", top, "--Mdir", obj]
        if top == "w2_pod_top":
            cmd.extend(["-CFLAGS", "-O1 -std=c++17 -DTARGET_W2_POD"])
        cmd.extend(["rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", rtl, ROOT / tb])
        with (out / f"{top}_build.log").open("w") as log:
            subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
        output = subprocess.check_output([obj / f"V{top}"], cwd=ROOT, stderr=subprocess.STDOUT, text=True)
        data["simulations"][top] = output.strip().splitlines()
        print(output, end="")
        sources.update((ROOT / rtl, ROOT / tb))
    for suite in SUITES:
        sby_file = Path("formal") / f"{suite}.sby"
        sources.update((ROOT / sby_file, ROOT / "formal" / f"{suite}_harness.sv"))
        prefix = out / suite
        with (out / f"{suite}.log").open("w") as log:
            subprocess.run(["sby", "-f", "-j", str(args.jobs), "--prefix", prefix, sby_file],
                           cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
        results = {}
        tasks = (ROOT / sby_file).read_text().split("[tasks]\n", 1)[1].split("\n\n", 1)[0].split()
        for task in tasks:
            directory = out / f"{suite}_{task}"
            status = (directory / "status").read_text().split()[0]
            evidence = [line.split("  ", 1)[-1].strip() for log in sorted((directory / "engine_0").glob("logfile*.txt"))
                        for line in log.read_text().splitlines()
                        if any(label in line for label in ("Reached cover statement", "Assert failed", "Temporal induction successful"))]
            results[task] = {"expected": "FAIL" if task.startswith("mutant_") else "PASS",
                             "observed": status, "evidence": evidence}
        data["formal"][suite] = results
        print(suite, {task: row["observed"] for task, row in results.items()})
    data["reviewed_source_sha256"] = {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest()
                                      for p in sorted(sources)}
    if args.report:
        args.report.write_text(json.dumps(data, indent=2) + "\n")


if __name__ == "__main__":
    main()
