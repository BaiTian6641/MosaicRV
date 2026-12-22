#!/usr/bin/env python3
"""Build Pod RTL and check dirty ownership at the independent and shared memory ports."""
import argparse
import hashlib
import json
import re
import shlex
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROD = Path("products/w4_chimera_mpu")
MODELS = {"w4": "w4", "w8": "w8", "w8-cl": "w8"}
CL_PARAMS = {
    "COH_DIR_LINES": 32, "ICG_EN": 0, "BR_CKPTS": 4, "VEC_COMPACT_PIPE128": 1,
    "GENERATE_UNCONV": 0, "ENABLE_PG16K": 0, "PMM_PMLEN16_EN": 0, "ENABLE_W22_CSRS": 0,
    "ENABLE_AUX6_RENAME": 0, "SYNC_PRED_SRAM": 1, "CORE_TLB_SETS": 4, "CORE_TLB_WAYS": 2,
}
ROW = re.compile(r"PASS \[dirty origin\] (\S+) shared=([01]) cache=([01]) writes=1/1/1/1/1/1/1/1 "
                 r"stalled_target_cycles=(\d+) dma=([01]) mismatch=0 dcls_fault=0")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(argv, log):
    with log.open("w") as output:
        subprocess.run(argv, cwd=ROOT, check=True, stdout=output, stderr=subprocess.STDOUT)


def source_snapshot():
    files = set()
    for base in (ROOT / "rtl", ROOT / PROD / "rtl", ROOT / PROD / "cluster", ROOT / PROD / "verify"):
        files.update(path for path in base.rglob("*") if path.suffix in (".sv", ".svh", ".vlt", ".v", ".vh"))
    files.update(ROOT / "sim/tb" / f"tb_{unit}_pod_elf.cpp" for unit in ("w4", "w8"))
    return {item: digest(item) for item in files}


def check_case(name, out, jobs):
    unit = MODELS[name]
    top = unit + "_pod_top"
    profile = unit.upper() + "_POD_F2"
    folder = out / "final_cl" if name == "w8-cl" else out
    obj, sku = folder / (unit + "obj"), folder / (unit + "sku")
    folder.mkdir(parents=True, exist_ok=True)
    log = lambda label: folder / f"{name}_{label}.log"
    run(["python3", "-B", PROD / "fpga/aws_f2/scripts/gen_f2_pod_manifest.py",
         "--profile", profile, "--out", sku], log("manifest"))
    params = {"VEC_ENABLE": 0, "ENABLE_CHIMERA_VM_FETCH": 0}
    if name == "w8-cl":
        params.update(CL_PARAMS)
    tb = ROOT / "sim/tb" / ("tb_" + unit + "_pod_elf.cpp")
    inputs = source_snapshot()
    argv = ["verilator", "--cc", "--exe", "--build", "-j", str(jobs),
            "-Wno-fatal", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN",
            "--output-split", "18000", "--output-split-cfuncs", "500",
            "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
            f"-I{sku}/rtl", "-Irtl/core", "-Irtl/common", f"-I{PROD}/rtl",
            "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc",
            "-y", PROD / "rtl", "-y", PROD / "cluster", PROD / "verify/mosaic_core_lint.vlt",
            "--top-module", top, "--Mdir", obj, *[f"-G{k}={v}" for k, v in params.items()],
            "-CFLAGS", "-O1 -std=c++17", "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv",
            PROD / "rtl/w4_chimera_mpu_pkg.sv", "rtl/core/backend/mosaic_core.sv", PROD / "rtl" / (top + ".sv"), tb]
    run(argv, log("build"))
    exe = obj / ("V" + top)
    tr = folder / (name + "_transition.json")
    run([exe, "--dirty-origin-only"], log("origin"))
    run([exe, "--transitions-only", "--json-out", tr], log("transitions"))
    expected = {(mode, shared, cache) for mode in ("SPLIT-C0", "SPLIT-C1", "FUSED", "LOCKSTEP")
                for shared in (0, 1) for cache in (0, 1)}
    covered = set()
    rows = []
    for line in log("origin").read_text().splitlines():
        m = ROW.fullmatch(line)
        if not m:
            raise RuntimeError(f"Unrecognized result: {line}")
        mode = m[1]
        shared, cache, stalls, dma = map(int, m.groups()[1:])
        key = (mode, shared, cache)
        if key in covered or stalls < 1 or dma != shared:
            raise RuntimeError(f"Incomplete coverage: {line}")
        covered.add(key)
        rows.append({"mode": mode, "shared_xbar": shared, "cache": cache, "expected_dirty": bool(cache),
                     "target_writes": 8, "unique_target_beats": 8, "stalled_target_cycles": stalls,
                     "dma_control_writes": dma, "mismatch": 0, "dcls_fault": 0})
    if covered != expected:
        raise RuntimeError(f"Missing coverage: {expected - covered}")
    transitions = json.loads(tr.read_text())["tri_mode_transitions"]
    if (len({r["transition"] for r in transitions}) != 6 or sum(r["dirty_wb_l1d_lines_verified"]
            for r in transitions) != 65 or any(not r["passed"] or r["lost_stores"] for r in transitions)):
        raise RuntimeError("Incomplete transition coverage")
    deps = {tb, ROOT / "sim/tb/w4_v31/tb_w4_pod_elf.cpp"}
    gen = {}
    for line in (obj / ("V" + top + "__verFiles.dat")).read_text().splitlines():
        if line.startswith("S "):
            path = (ROOT / shlex.split(line)[-1]).resolve()
            if path.is_relative_to(sku):
                gen[str(path.relative_to(sku))] = digest(path)
            elif path in inputs:
                deps.add(path)
            elif path.is_relative_to(ROOT):
                raise RuntimeError(f"Elaborated source absent from capture: {path}")
    if len(deps) < 80 or ROOT / "rtl/core/backend/mosaic_fused_dualcore.sv" not in deps:
        raise RuntimeError("Missing elaborated RTL dependencies")
    for path in deps:
        if inputs[path] != digest(path):
            raise RuntimeError(f"Input changed during build/test: {path}")
    result = {
        "model": name, "manifest": profile, "top": top, "parameters_overridden": params,
        "verilator": subprocess.check_output(["verilator", "--version"], text=True).strip(),
        "generated_input_sha256": gen, "elaborated_and_test_source_sha256":
            {str(p.relative_to(ROOT)): inputs[p] for p in sorted(deps)},
        "rtl_binary_sha256": digest(exe), "origin_log_sha256": digest(log("origin")),
        "transition_json_sha256": digest(tr), "checked_results": rows, "transitions": transitions,
        "replay": f"python3 -B scripts/run_w26_pod_dirty_origin.py --case {name}",
    }
    target = out / (name + "_receipt.json")
    target.write_text(json.dumps(result, indent=2) + "\n")
    print(f"{name}: 16/16 origin cases, 128 beats, 8 DMA controls, 6/6 transitions, 65/65 dirty-line checks")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", action="append", choices=MODELS)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_pod_dirty_origin")
    parser.add_argument("--jobs", type=int, default=4)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    for case in args.case or MODELS:
        check_case(case, args.out.resolve(), args.jobs)


if __name__ == "__main__":
    main()
