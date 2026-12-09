#!/usr/bin/env python3
"""Build the actual two-hart W4 cluster for one MoXOR geometry and run the audit."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = Path("products/w4_chimera_mpu")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-ways", type=int, choices=(2, 4), required=True)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_moxor_cluster")
    parser.add_argument("--jobs", type=int, default=2)
    parser.add_argument("--writeback-only", action="store_true")
    parser.add_argument("--bank-from", metavar="COMMIT",
                        help="Use a historical bank with the current cluster and scoreboard as a negative control")
    parser.add_argument("--report", type=Path, help="Write a JSON receipt, including failed assertions")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    out = args.out.resolve()
    bank = ROOT / "rtl/core/mosaic_l2_bank.sv"
    bank_ref = None
    if args.bank_from:
        bank_ref = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                            args.bank_from + "^{commit}"], cwd=ROOT, text=True).strip()
        out = out / ("bank_" + bank_ref[:12])
    out = out / f"4x{args.data_ways}"
    sku = out / "sku"
    obj = out / "obj"
    out.mkdir(parents=True, exist_ok=True)
    if bank_ref:
        bank = out / "mosaic_l2_bank.sv"
        bank.write_bytes(subprocess.check_output(["git", "show", bank_ref + ":rtl/core/mosaic_l2_bank.sv"],
                                                 cwd=ROOT))
    subprocess.run(["python3", "-B", PRODUCT / "scripts/gen_product_manifest.py",
                    "--sku", "W4_STD_PROD", "--out", sku], cwd=ROOT, check=True)
    cmd = [
        "verilator", "--cc", "--exe", "--build", "-j", str(args.jobs),
        "--output-split", "15000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0", "--x-assign", "0",
        "--x-initial", "unique", "-Wno-fatal", "-Wno-DECLFILENAME",
        "-Wno-UNOPTFLAT", "-Wno-VARHIDDEN", "-DW4_ENFORCE_SKU_GEOM",
        "-DW4_DEFAULT_SKU_STD_PROD", "-DMOSAIC_CLUSTER_SOC_MMIO",
        "-DMOSAIC_L2_CLUSTER_AUDIT_PORTS", f"-I{sku / 'rtl'}",
        "-Irtl/common", "-Irtl/core", "-Irtl/soc",
        f"-I{PRODUCT / 'rtl'}", f"-I{PRODUCT / 'bus'}",
        "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc",
        PRODUCT / "verify/mosaic_core_lint.vlt", "-GNUM_CORES=2", "-GNUM_BANKS=2",
        "-GL2_WAYS=4", f"-GL2_DATA_WAYS={args.data_ways}", "-GL2_SETS=16",
        "-GENABLE_XOR_COMP=1", "-GENABLE_XVER_RAS=1", "-GPOD_MODE_EN=0",
        "--top-module", "w4_cluster_top", "--Mdir", obj, "-o", "sim",
        "-CFLAGS", f"-std=c++17 -DAUDIT_MODE_CLUSTER -DCLUSTER_SETS=16 -DCLUSTER_DATA_WAYS={args.data_ways}",
        "rtl/core/mosaic_pkg.sv", "rtl/core/mosaic_uop_pkg.sv", bank,
        PRODUCT / "rtl/w4_chimera_mpu_pkg.sv", "rtl/core/mosaic_ztso_snoop.sv",
        "rtl/core/mosaic_core.sv", PRODUCT / "rtl/w4_chimera_mpu_top.sv",
        PRODUCT / "rtl/w4_pod_top.sv", PRODUCT / "bus/w4_chimera_mpu_tilelink_bridge.sv",
        PRODUCT / "cluster/w4_cluster_top.sv", ROOT / "sim/tb/tb_w24_moxor_l2_audit.cpp",
    ]
    subprocess.run(cmd, cwd=ROOT, check=True)
    verfiles = (obj / "Vw4_cluster_top__verFiles.dat").read_text()
    compiled_banks = {Path(p).resolve() for p in re.findall(r'^S .*"([^"]*mosaic_l2_bank\.sv)"$',
                                                              verfiles, flags=re.MULTILINE)}
    if compiled_banks != {bank.resolve()}:
        raise RuntimeError(f"Unexpected bank sources in Verilator input list: {compiled_banks}")
    simulation = subprocess.run([obj / "sim", *(["--writeback-only"] if args.writeback_only else [])],
                                cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(simulation.stdout, end="")
    summary = re.search(r"AUDIT SUMMARY: (\d+) passed, (\d+) failed", simulation.stdout)
    observed = re.findall(r"^C([56]) ways=4:(\d+) B=(\d+) delay=(\d+) sentinel=(\d+)",
                          simulation.stdout, re.MULTILINE)
    expected = {(p, str(args.data_ways), b, d, s) for p in ("5", "6") for b in ("0", "2", "3")
                for d in ("0", "9") for s in ("0", "1")}
    if not summary or len(observed) != len(expected) or set(observed) != expected:
        raise RuntimeError("Cluster run did not complete the selected geometry and writeback matrix")
    if args.report:
        transcript = simulation.stdout.splitlines()
        sources = [PRODUCT / "cluster/w4_cluster_top.sv", PRODUCT / "bus/w4_chimera_mpu_tilelink_bridge.sv",
                   Path("rtl/core/mosaic_l2_coh_dir.sv"), Path("sim/tb/tb_w24_moxor_l2_audit.cpp")]
        hashes = {str(p): hashlib.sha256((ROOT / p).read_bytes()).hexdigest() for p in sources}
        hashes["rtl/core/mosaic_l2_bank.sv"] = hashlib.sha256(bank.read_bytes()).hexdigest()
        report = {
            "sku": "W4_STD_PROD", "cores": 2, "banks": 2, "sets_per_bank": 16, "tag_ways": 4,
            "data_ways": args.data_ways, "axi_bits": 64, "pod_mode": False,
            "historical_bank_override": bank_ref, "writeback_only": args.writeback_only,
            "source_sha256": hashes, "verilator": subprocess.check_output(["verilator", "--version"], text=True).strip(),
            "binary_sha256": hashlib.sha256((obj / "sim").read_bytes()).hexdigest(),
            "passed": int(summary[1]), "failed": int(summary[2]),
            "exit_code": simulation.returncode,
            "observations": [s.strip() for s in transcript if re.match(r"\s*(C[256] |\[C4 TELEMETRY|\[FAIL)", s)],
        }
        args.report.write_text(json.dumps(report, indent=2) + "\n")
    raise SystemExit(simulation.returncode)


if __name__ == "__main__":
    main()
