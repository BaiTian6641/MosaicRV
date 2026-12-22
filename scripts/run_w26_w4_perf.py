#!/usr/bin/env python3
"""Run the five native workloads on a single W4 slice using the product geometry."""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = Path("products/w4_chimera_mpu")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=ROOT, help="Checkout to elaborate and benchmark")
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_w4_perf")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    root, out = args.source.resolve(), args.out.resolve()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    out.mkdir(parents=True, exist_ok=True)
    sku, obj = out / "sku", out / "obj"
    subprocess.run(["python3", "-B", PRODUCT / "scripts/gen_product_manifest.py",
                    "--sku", "W4_STD_PROD", "--out", sku], cwd=root, check=True)
    uarch = json.loads((root / PRODUCT / "sku/w4_chimera_mpu_std_prod.json").read_text())["microarchitecture"]
    # A donor-capable core in SPLIT halves its effective issue/retire width.
    # Elaborate the standalone four-wide pipeline inside the profiler wrapper.
    generics = {"BASE_WIDTH": uarch["decode_width"], "TRUE_DONOR_POD_EN": 0,
                "ENABLE_TMA_PMU": 1, "VEC_ENABLE": uarch["vec_enable"],
                "BR_CKPTS": uarch["br_ckpts"], "PMM_PMLEN16_EN": uarch["pmm_pmlen16_en"],
                "ENABLE_PG16K": uarch["enable_pg16k"], "ENABLE_W22_CSRS": uarch["enable_w22_csrs"],
                "ENABLE_AUX6_RENAME": uarch["enable_aux6_rename"],
                "ENABLE_CHIMERA_VM_FETCH": uarch["enable_chimera_vm_fetch"]}
    subprocess.run([
        "verilator", "--cc", "--exe", "--build", "-j", str(args.jobs), "--output-split", "18000",
        "--output-split-cfuncs", "500", "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0",
        "-Wno-fatal", "-Wno-DECLFILENAME", "-Wno-VARHIDDEN", f"-I{sku / 'rtl'}",
        "-Irtl/common", "-Irtl/core", f"-I{PRODUCT / 'rtl'}", "-y", "rtl/core",
        "-y", "rtl/common", "-y", "rtl/soc", "-y", PRODUCT / "rtl", "-y", PRODUCT / "cluster",
        PRODUCT / "verify/mosaic_core_lint.vlt", "--top-module", "w4_pod_top", "--Mdir", obj,
        *(f"-G{key}={int(val)}" for key, val in generics.items()), "-CFLAGS", "-std=c++17 -O1",
        "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", PRODUCT / "rtl/w4_chimera_mpu_pkg.sv",
        "rtl/core/backend/mosaic_core.sv", PRODUCT / "rtl/w4_pod_top.sv", root / "archive/sim_prototypes/tb_w25_5_perf_profiler.cpp",
    ], cwd=root, check=True)
    verfiles = (obj / "Vw4_pod_top__verFiles.dat").read_text()
    inputs = [Path(name) for name in re.findall(r'^S .*"([^"]+\.svh?)"$', verfiles, re.MULTILINE)]
    if not any(path.name == "mosaic_core.sv" for path in inputs):
        raise RuntimeError("Missing core in elaborated HDL input list")
    for path in inputs:
        actual = (root / path).resolve()
        if (actual.name != "verilated_std.sv" and not actual.is_relative_to(root)
                and not actual.is_relative_to(sku)):
            raise RuntimeError(f"Elaboration used HDL outside the selected checkout and SKU: {actual}")
    metrics = out / "metrics.json"
    # The archived C++ profiler invokes its compiler via a shell. Keep its
    # scratch path internal, even when the caller's output path has shell characters.
    with tempfile.TemporaryDirectory(prefix="mosaic_w26_w4_", dir="/tmp") as scratch:
        subprocess.run([obj / "Vw4_pod_top", "--monolithic", "--label", "W4_STD_PROD_single_slice",
                        "--dmem-latency", "18", "--work-dir", scratch, "--json-out", metrics], cwd=root, check=True)
        for name in ("ilp4_matvec_rva23.elf", "ilp4_matvec_rva23.spike.sig"):
            shutil.copyfile(Path(scratch) / name, out / name)
    rows = json.loads(metrics.read_text())["runs"]
    if (len(rows) != 5 or any(r["eff_width"] != 4 or r["dmem_latency"] != 18 or
                              r["is_fused"] or r["donor_en"] or r["pod_l0_en"] for r in rows)):
        raise RuntimeError("Expected all five workloads on one four-wide slice at the specified latency")
    golden = json.loads((root / "tests/benchmarks/golden_spike.json").read_text())
    spike, cases = golden["spike_bin"], golden["benchmarks"]
    for row in rows:
        name = row["bench"]
        if name == "ilp4_matvec_rva23":
            continue  # Generated and checked against Spike by the profiler.
        case = cases[name]
        elf, signature = root / case["elf"], out / (name + ".spike.sig")
        if hashlib.sha256(elf.read_bytes()).hexdigest() != case["elf_sha256"]:
            raise RuntimeError(f"Benchmark ELF differs from its recorded identity: {name}")
        subprocess.run([spike, "--isa=" + case["spike_isa"], "--pc=0x80000000", "-m0x80000000:0x200000",
                        "+signature=" + str(signature), "+signature-granularity=8", elf], cwd=root, check=True)
        if [int(s, 16) for s in signature.read_text().split()] != [int(s, 16) for s in case["signature_words"]]:
            raise RuntimeError(f"Spike signature mismatch: {name}")


if __name__ == "__main__":
    main()
