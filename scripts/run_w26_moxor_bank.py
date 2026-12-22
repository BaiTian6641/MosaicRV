#!/usr/bin/env python3
"""Rebuild the real MoXOR bank, optionally replay the pre-fix RTL and bank proofs."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BANK = Path("rtl/core/lsu_cache/mosaic_l2_bank.sv")
TB = ROOT / "archive/sim_prototypes/tb_w24_moxor_l2_audit.cpp"


def run_bank(out, ways, rtl, jobs, version):
    obj = out / f"{version}_4x{ways}"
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
    if version == "worktree":
        if result.returncode or int(summary[2]) or summary[3] != "PASS":
            raise RuntimeError(f"Bank regression in {obj / 'bank.log'}")
    elif version == "lookup_baseline":
        wrong = "same_set=1 A=1 C_lookup=1 C=1 D=1 denied=0 corrupt=0 AR=0 exact_A=0 exact_C=1 backing_C=1"
        clean = "same_set=0 A=1 C_lookup=1 C=1 D=1 denied=0 corrupt=0 AR=0 exact_A=1 exact_C=0 backing_C=1"
        lookup_failures = [line for line in result.stdout.splitlines() if "[FAIL:" in line and
                           "A-drain:" not in line and "A-clamp:" not in line]
        if (result.returncode != 1 or len(lookup_failures) != 1 or "B1d:" not in lookup_failures[0] or
                wrong not in result.stdout or clean not in result.stdout):
            raise RuntimeError(f"Expected lookup collision missing in {obj / 'bank.log'}")
    elif version == "dirty_baseline":
        failures = [line for line in result.stdout.splitlines() if "[FAIL:" in line]
        stale = [line for line in result.stdout.splitlines() if "pin=0 tagged=1" in line and
                 "denied=0 corrupt=0 AR=1 OLD=1 NEW=0" in line]
        expected = [(channel, response, beat) for response in (2, 3)
                    for channel, beat in (("B", -1), ("R", 0), ("R", 3), ("R", 7))]
        if (result.returncode != 1 or not failures or any("A-drain:" not in row and "A-clamp:" not in row for row in failures) or
                any(not any(f"source={c} resp={r} beat={b} " in row for row in stale) for c, r, b in expected)):
            raise RuntimeError(f"Expected pre-tagged dirty Put counterexamples missing in {obj / 'bank.log'}")
    elif version == "clamp_baseline":
        check_clamp_negative(result, obj / "bank.log")
    else:
        failures = [line for line in result.stdout.splitlines() if "[FAIL:" in line]
        stale = "D=1 denied=0 corrupt=0 ARs=1 OLD=1 NEW=0"
        signatures = [(f"WB {response}: {transfer}", stale) for response in (2, 3)
                      for transfer in ("prior owner's dirty data", "peer reread after replacement")]
        signatures += [("B + new C with empty tail", "concurrent=1 AW=1 exact=0"),
                       ("B + new C with full tail", "concurrent=1 AW=2 exact=0"),
                       ("B5d: matching domain flush",)]
        if result.returncode != 1 or any(not any(all(s in line for s in fields) for line in failures)
                                         for fields in signatures):
            raise RuntimeError(f"Expected pre-fix counterexamples missing in {obj / 'bank.log'}")


def check_clamp_negative(result, log):
    failures = [line for line in result.stdout.splitlines() if "[FAIL:" in line]
    # With the deny input absent, the bank must execute each marked Put as a
    # real transaction. A local rejection that never reached this interface is
    # separately reproduced by the cluster test.
    missing = [op for op in (0, 1) if
               f"clamp-op pin=0 opcode={op} dirty_mask=1 deny_mask=1 first_denied=0 RAS=0 AR=1 AW=1" not in result.stdout]
    if result.returncode != 1 or len(failures) != 12 or any("A-clamp:" not in row for row in failures) or missing:
        raise RuntimeError(f"Expected missing-clamp counterexamples were absent in {log}")


def previous_bank(out, revision, name):
    commit = subprocess.check_output(
        ["git", "rev-parse", "--verify", "--end-of-options", f"{revision}^{{commit}}"],
        cwd=ROOT, text=True).strip()
    rtl = out / name / BANK.name
    rtl.parent.mkdir()
    rtl.write_bytes(subprocess.check_output(["git", "show", f"{commit}:{BANK}"], cwd=ROOT))
    return rtl


def run_wrap(out, ways, width, rtl, jobs, version):
    obj = out / f"wrap_{version}_4x{ways}_{width}"
    obj.mkdir()
    cmd = ["verilator", "--binary", "--timing", "-j", str(jobs), "-Wno-fatal", "-Wno-PINMISSING",
           "--top-module", "tb_w26_l2_axi_wrap", "-Irtl/core", "-Irtl/common", "-y", "rtl/core", "-y", "rtl/common",
           f"-GWIDTH={width}", f"-GWAYS={ways}", "--Mdir", obj, "-o", "sim",
           ROOT / "archive/sim_prototypes/tb_w26_l2_axi_wrap.sv", rtl]
    with (obj / "build.log").open("w") as log:
        subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
    result = subprocess.run([obj / "sim"], cwd=ROOT, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    (obj / "wrap.log").write_text(result.stdout)
    rows = re.findall(r"word=(\d+).*?legal=(\d) denied=(\d) corrupt=(\d).*?pass=(\d)", result.stdout)
    expected = []
    for word in range(8):
        illegal = version == "lookup_baseline" and width == 128 and word % 2 == 1
        expected.append((word, int(not illegal), int(illegal), int(illegal), int(not illegal)))
    if result.returncode or [tuple(map(int, row)) for row in rows] != expected:
        raise RuntimeError(f"Unexpected WRAP result in {obj / 'wrap.log'}")
    print(f"{obj.name}  {re.search(r'WRAP SUMMARY.*', result.stdout).group()}", flush=True)


def run_clamp_negative_proof(out, ways, jobs):
    # Keep the external input and the independent formal observer live. Tie
    # off only the acceptance logic's use of the selected master's deny bit.
    source = (ROOT / BANK).read_text()
    gate = "tl_a_deny_dirty_wb_i[a_grant_mid_c]"
    if source.count(gate) != 1:
        raise RuntimeError("The bank clamp gate changed; update its negative control")
    old = out / "clamp_mutant" / BANK.name
    old.parent.mkdir()
    old.write_text(source.replace(gate, "1'b0"))
    config = out / "l2_clamp_mutant.sby"
    suite = (ROOT / "formal/l2_release_writeback.sby").read_text().replace(str(BANK), str(old))
    tasks = [f"prove_4{w}" for w in ways]
    for task in tasks:
        suite = suite.replace(f"{task}: mode prove", f"{task}: mode bmc\n{task}: expect fail")
    config.write_text(suite)
    subprocess.run(["sby", "--prefix", out / "l2_clamp_mutant", "-j", str(jobs), config, *tasks],
                   cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_moxor_bank")
    parser.add_argument("--data-ways", type=int, choices=(2, 4), help="Defaults to both geometries")
    parser.add_argument("--baseline", metavar="REV", help="Also replay this pre-fix Git revision")
    parser.add_argument("--wrap", action="store_true", help="Check all eight CPU word offsets on AXI64 and AXI128")
    parser.add_argument("--boundary-baseline", metavar="REV",
                        help="Replay the same-set lookup and strict AXI WRAP controls on this pre-boundary revision")
    parser.add_argument("--dirty-baseline", metavar="REV",
                        help="Replay dirty L1 A writeback failures on this pre-marker revision")
    parser.add_argument("--clamp-tie-off", action="store_true",
                        help="Replay the final bank with only the A clamp signal tied low as a negative control")
    parser.add_argument("--clamp-baseline", metavar="REV", help="Also replay a pre-clamp, dirty-marker-aware bank revision")
    parser.add_argument("--formal", action="store_true", help="Run the bank and protocol SBY suites")
    parser.add_argument("--fixed-cover-inputs", action="store_true",
                        help="With --formal, replay six public-input schedules for the legacy depth-24 covers")
    parser.add_argument("--jobs", type=int, default=2)
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.fixed_cover_inputs and not args.formal:
        parser.error("--fixed-cover-inputs requires --formal")
    args.out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="run-", dir=args.out.resolve()))
    print(f"MoXOR bank evidence directory  {out}", flush=True)
    ways = (args.data_ways,) if args.data_ways else (4, 2)
    for w in ways:
        run_bank(out, w, BANK, args.jobs, "worktree")
        if args.clamp_tie_off:
            obj = out / f"worktree_4x{w}"
            result = subprocess.run([obj / "sim", "+w26_tie_off_dirty_deny"], cwd=ROOT, text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            log = obj / "clamp_tie_off.log"
            log.write_text(result.stdout)
            check_clamp_negative(result, log)
    if args.baseline:
        rtl = previous_bank(out, args.baseline, "before_writeback_fix")
        for w in ways:
            run_bank(out, w, rtl, args.jobs, "baseline")
    if args.dirty_baseline:
        rtl = previous_bank(out, args.dirty_baseline, "before_dirty_put_fix")
        for w in ways:
            run_bank(out, w, rtl, args.jobs, "dirty_baseline")
    if args.clamp_baseline:
        rtl = previous_bank(out, args.clamp_baseline, "before_clamp_handoff_fix")
        for w in ways:
            run_bank(out, w, rtl, args.jobs, "clamp_baseline")
    if args.wrap or args.boundary_baseline:
        versions = {"worktree": BANK}
        if args.boundary_baseline:
            rtl = previous_bank(out, args.boundary_baseline, "before_lookup_fix")
            for w in ways:
                run_bank(out, w, rtl, args.jobs, "lookup_baseline")
            versions["lookup_baseline"] = rtl
        for version, rtl in versions.items():
            for w in ways:
                for width in (64, 128):
                    run_wrap(out, w, width, rtl, args.jobs, version)
    if args.formal:
        if args.clamp_tie_off:
            run_clamp_negative_proof(out, ways, args.jobs)
        suites = {
            "l2_release_writeback": ("prove", "cover", "tagged_cover", "clamp_cover", "scrub"),
            "l2_moxor_bank_coherence": ("prove", "bmc", "cover", "cover_buddy"),
            "l2_tlc_coherence": (),
        }
        for name, modes in suites.items():
            tasks = [f"{mode}_4{w}" for mode in modes for w in ways]
            config = ROOT / f"formal/{name}.sby"
            if args.fixed_cover_inputs and name == "l2_moxor_bank_coherence":
                stimulus = Path("formal/l2_moxor_cover_inputs.smtc")
                options = "".join(f"cover_4{w}: smtc {stimulus.name}\n" for w in ways)
                source = config.read_text().replace("[options]\n", "[options]\n" + options, 1)
                config = out / "l2_moxor_bank_cover_replay.sby"
                config.write_text(source + f"\n{stimulus}\n")
            subprocess.run(["sby", "--prefix", out / name, "-j", str(args.jobs),
                            config, *tasks], cwd=ROOT, check=True)
        if args.wrap or args.boundary_baseline:
            # The standard writeback instance is AXI128. Replay its physical
            # port and public WRAP/lookup PDR properties at the cluster width.
            template = (ROOT / "formal/l2_release_writeback.sby").read_text()
            tasks = [f"scrub_4{w}" for w in ways]
            config = out / "l2_release_writeback_axi64.sby"
            config.write_text(template.replace("-set AXI_DATA_W 128", "-set AXI_DATA_W 64"))
            subprocess.run(["sby", "--prefix", out / "l2_release_writeback_axi64", "-j", str(args.jobs),
                            config, *tasks], cwd=ROOT, check=True)
            if args.boundary_baseline:
                previous = versions["lookup_baseline"]
                config = out / "l2_lookup_negative.sby"
                config.write_text(template.replace(str(BANK), str(previous)).replace(
                    "scrub: mode prove", "scrub: mode bmc\nscrub: depth 8\nscrub: expect fail").replace(
                    "scrub: abc pdr", "scrub: smtbmc --nopresat z3"))
                subprocess.run(["sby", "--prefix", out / "l2_lookup_negative", "-j", str(args.jobs),
                                config, *tasks], cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
