#!/usr/bin/env python3
"""Rebuild the real MoXOR bank, optionally replay the pre-fix RTL and bank proofs."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BANK = Path("rtl/core/mosaic_l2_bank.sv")
TB = ROOT / "sim/tb/tb_w24_moxor_l2_audit.cpp"


def run_bank(out, ways, rtl, jobs, negative):
    obj = out / f"{'baseline' if negative else 'worktree'}_4x{ways}"
    obj.mkdir()
    cmd = [
        "verilator", "--cc", "--exe", "--build", "-j", str(jobs), "-Wno-fatal",
        "--x-assign", "0", "--x-initial", "unique", "--prefix", "Vmoxor_bank",
        "--top-module", "mosaic_l2_bank", "-Irtl/core", "-Irtl/common",
        "-y", "rtl/core", "-y", "rtl/common", "-GTAG_WAYS=4", f"-GDATA_WAYS={ways}",
        "-GNUM_SETS=16", "-GMOXOR_COMP_EN=1", "-GECC_EN=1", "--Mdir", obj,
        "-o", "sim", "-CFLAGS", f"-O1 -std=c++17 -DBANK_DATA_WAYS={ways}", rtl, TB,
    ]
    with (obj / "build.log").open("w") as log:
        subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
    result = subprocess.run([obj / "sim"], cwd=ROOT, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    (obj / "bank.log").write_text(result.stdout)
    summary = re.search(r"AUDIT SUMMARY: (\d+) passed, (\d+) failed -> (PASS|FAIL)", result.stdout)
    if not summary:
        raise RuntimeError(f"Missing bank summary in {obj / 'bank.log'}")
    print(f"{obj.name}  {summary.group()}", flush=True)
    if not negative:
        if result.returncode or int(summary[2]) or summary[3] != "PASS":
            raise RuntimeError(f"Bank regression in {obj / 'bank.log'}")
    else:
        signatures = ("WB 2: prior owner's dirty data", "WB 3: prior owner's dirty data",
                      "WB 2: peer reread after replacement", "WB 3: peer reread after replacement",
                      "WB queue: B + new C with full tail", "B5d: matching domain flush")
        if result.returncode != 1 or any(s not in result.stdout for s in signatures):
            raise RuntimeError(f"Expected pre-fix counterexamples missing in {obj / 'bank.log'}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_moxor_bank")
    parser.add_argument("--data-ways", type=int, choices=(2, 4), help="Defaults to both geometries")
    parser.add_argument("--baseline", metavar="REV", help="Also replay this pre-fix Git revision")
    parser.add_argument("--formal", action="store_true", help="Run the bank and protocol SBY suites")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    args.out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="run-", dir=args.out.resolve()))
    print(f"MoXOR bank evidence directory  {out}", flush=True)
    ways = (args.data_ways,) if args.data_ways else (4, 2)
    for w in ways:
        run_bank(out, w, BANK, args.jobs, negative=False)
    if args.baseline:
        commit = subprocess.check_output(
            ["git", "rev-parse", "--verify", "--end-of-options", f"{args.baseline}^{{commit}}"],
            cwd=ROOT, text=True).strip()
        rtl = out / BANK.name
        rtl.write_bytes(subprocess.check_output(["git", "show", f"{commit}:{BANK}"], cwd=ROOT))
        for w in ways:
            run_bank(out, w, rtl, args.jobs, negative=True)
    if args.formal:
        suites = {
            "l2_release_writeback": ("prove", "cover", "scrub"),
            "l2_moxor_bank_coherence": ("prove", "bmc", "cover", "cover_buddy"),
            "l2_tlc_coherence": (),
        }
        for name, modes in suites.items():
            tasks = [f"{mode}_4{w}" for mode in modes for w in ways]
            subprocess.run(["sby", "--prefix", out / name, "-j", str(args.jobs),
                            f"formal/{name}.sby", *tasks], cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
