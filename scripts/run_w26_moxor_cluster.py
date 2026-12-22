#!/usr/bin/env python3
"""Build the actual two-hart W4 cluster for one MoXOR geometry and run the audit."""
import argparse
import hashlib
import json
import re
import shlex
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PRODUCT = Path("products/w4_chimera_mpu")
CLUSTER = PRODUCT / "cluster/w4_cluster_top.sv"


def commit_id(rev):
    return subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", rev + "^{commit}"],
                                   cwd=ROOT, text=True).strip()


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def snapshot_source_hashes(search_dirs, explicit_files) -> dict:
    """Hash all candidate build inputs BEFORE invoking Verilator (P1-VER-01)."""
    exts = {".sv", ".svh", ".v", ".vh", ".vlt", ".cpp", ".hpp", ".h"}
    snaps = {}
    for d in search_dirs:
        if d.exists():
            for p in sorted(d.rglob("*")):
                if p.is_file() and p.suffix in exts:
                    snaps[p.resolve()] = sha256_file(p)
    for p in explicit_files:
        rp = p.resolve()
        if rp.is_file():
            snaps[rp] = sha256_file(rp)
    return snaps


def verify_build_provenance(pre_hashes: dict, files_to_check) -> dict:
    """Verify post-build hashes match pre-build snapshot; fail cleanly on drift."""
    verified = {}
    for p in sorted({Path(x).resolve() for x in files_to_check}):
        if p not in pre_hashes:
            raise RuntimeError(f"Provenance error: compiled input {p} missing from pre-build hash snapshot")
        post = sha256_file(p)
        if post != pre_hashes[p]:
            raise RuntimeError(
                f"Provenance error: mid-build source drift detected for {p}: "
                f"pre={pre_hashes[p]} post={post}"
            )
        verified[p] = pre_hashes[p]
    return verified


def old_clamp_route(commit, out):
    # Keep the dirty-origin path, bank and read-only audit ports in both builds.
    # Restore the sequential response routing and its VALID/READY blocks verbatim.
    start = "  always_ff @(posedge clk_i) begin : ff_dmem_route"
    end = "  always_comb begin : comb_dmem_rsp_mux"
    current = (ROOT / CLUSTER).read_text()
    previous = subprocess.check_output(["git", "show", f"{commit}:{CLUSTER}"], cwd=ROOT, text=True)
    for source in (current, previous):
        if source.count(start) != 1 or source.count(end) != 1 or source.index(start) >= source.index(end):
            raise ValueError("Cannot identify the DMEM routing blocks for the clamp comparison")
    old_route = previous[previous.index(start):previous.index(end)]
    if "dmem_clamp_custody_c" in old_route or "if (dmem_bus_blocked_c[c])" not in old_route:
        raise ValueError("Selected revision lacks the historical local clamp response")
    path = out / CLUSTER.name
    path.write_text(current[:current.index(start)] + old_route + current[current.index(end):])
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-ways", type=int, choices=(2, 4), required=True)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_moxor_cluster")
    parser.add_argument("--jobs", type=int, default=2)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--writeback-only", action="store_true", help="Only C5/C6, using the owner bridge inputs")
    mode.add_argument("--natural-writeback-only", action="store_true", help="Only C7, using actual cached CPU stores")
    mode.add_argument("--second-dirty-only", action="store_true", help="Only C8, two real harts and two dirty lines")
    baseline = parser.add_mutually_exclusive_group()
    baseline.add_argument("--bank-from", metavar="COMMIT", help="Use a historical bank with the current cluster")
    baseline.add_argument("--nc-from", metavar="COMMIT", help="Use the historical core, cluster, directory and bank for NC/IO A/B")
    baseline.add_argument("--clamp-route-from", metavar="COMMIT",
                          help="Use the historical local clamp response with the current dirty-writeback marker (C8)")
    parser.add_argument("--report", type=Path, help="Write a JSON receipt, including failed assertions")
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error("--jobs must be at least 1")
    if args.clamp_route_from and not args.second_dirty_only:
        parser.error("--clamp-route-from requires --second-dirty-only")
    out = args.out.resolve()
    bank = ROOT / "rtl/core/lsu_cache/mosaic_l2_bank.sv"
    directory = ROOT / "rtl/core/lsu_cache/mosaic_l2_coh_dir.sv"
    legacy_port = False
    bank_ref = None
    route_ref = None
    nc_ref = None
    if args.nc_from:
        nc_ref = commit_id(args.nc_from)
        out = out / ("nc_" + nc_ref[:12])
    if args.bank_from:
        bank_ref = commit_id(args.bank_from)
        out = out / ("bank_" + bank_ref[:12])
    if args.clamp_route_from:
        route_ref = commit_id(args.clamp_route_from)
        out = out / ("clamp_route_" + route_ref[:12])
    out = out / f"4x{args.data_ways}"
    sku = out / "sku"
    obj = out / "obj"
    out.mkdir(parents=True, exist_ok=True)
    cluster = old_clamp_route(route_ref, out) if route_ref else ROOT / CLUSTER
    core = ROOT / "rtl/core/backend/mosaic_core.sv"
    if nc_ref:
        for src in (cluster, core, bank, directory):
            (out / src.name).write_bytes(subprocess.check_output(
                ["git", "show", f"{nc_ref}:{src.relative_to(ROOT)}"], cwd=ROOT))
        cluster, core = out / cluster.name, out / core.name
        bank, directory = out / bank.name, out / directory.name
    if bank_ref:
        bank = out / "mosaic_l2_bank.sv"
        bank.write_bytes(subprocess.check_output(["git", "show", bank_ref + ":rtl/core/lsu_cache/mosaic_l2_bank.sv"],
                                                 cwd=ROOT))
        native = directory.read_text()
        adapted = native
        # Old bank-only reproductions predate the optional quarantine ports.
        if "bypass_poison_o" not in bank.read_text():
            adapted = adapted.replace("        .bypass_line_i          (bypass_line_i),\n", "")
            adapted = adapted.replace("        .bypass_poison_o        (b_bypass_poison_c[bk]),",
                                      "        // No direct quarantine port on historical banks.")
            adapted = adapted.replace("    mosaic_l2_bank #(", "    assign b_bypass_poison_c[bk] = '0;\n    mosaic_l2_bank #(")
        for pin in ("tl_a_dirty_wb_i", "tl_a_deny_dirty_wb_i"):
            if pin not in bank.read_text():
                adapted, count = re.subn(rf"^ *\.{pin} +\({pin}\),\n", "", adapted, flags=re.MULTILINE)
                if count != 1:
                    raise RuntimeError(f"Cannot adapt the directory for missing historical bank pin {pin}")
                legacy_port |= pin == "tl_a_dirty_wb_i"
        if adapted != native:
            directory = out / directory.name
            directory.write_text(adapted)
    subprocess.run(["python3", "-B", PRODUCT / "scripts/gen_product_manifest.py",
                    "--sku", "W4_STD_PROD", "--out", sku], cwd=ROOT, check=True)
    tool_root = Path(subprocess.check_output(["verilator", "--getenv", "VERILATOR_ROOT"], text=True).strip()).resolve()
    explicit_sources = [
        ROOT / PRODUCT / "cluster/w4_cluster_top.sv",
        ROOT / PRODUCT / "bus/w4_chimera_mpu_tilelink_bridge.sv",
        ROOT / PRODUCT / "rtl/w4_chimera_mpu_top.sv",
        ROOT / "rtl/core/backend/mosaic_core.sv",
        ROOT / "rtl/core/lsu_cache/mosaic_l1_cache_path.sv",
        ROOT / "archive/sim_prototypes/tb_w24_moxor_l2_audit.cpp",
        ROOT / PRODUCT / "verify/mosaic_core_lint.vlt",
        bank, directory, cluster, core, Path(__file__),
    ]
    pre_build_hashes = snapshot_source_hashes(
        [sku, ROOT / "rtl/common", ROOT / "rtl/core", ROOT / "rtl/soc",
         ROOT / PRODUCT / "rtl", ROOT / PRODUCT / "bus", tool_root / "include"],
        explicit_sources,
    )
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
        "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", bank, directory,
        PRODUCT / "rtl/w4_chimera_mpu_pkg.sv", "rtl/core/lsu_cache/mosaic_ztso_snoop.sv",
        core, PRODUCT / "rtl/w4_chimera_mpu_top.sv",
        PRODUCT / "rtl/w4_pod_top.sv", PRODUCT / "bus/w4_chimera_mpu_tilelink_bridge.sv",
        cluster, ROOT / "archive/sim_prototypes/tb_w24_moxor_l2_audit.cpp",
    ]
    subprocess.run(cmd, cwd=ROOT, check=True)
    verfiles = (obj / "Vw4_cluster_top__verFiles.dat").read_text()
    compiled = {(ROOT / shlex.split(row)[-1]).resolve() for row in verfiles.splitlines() if row.startswith("S ")}
    for selected in (bank, directory, cluster, core):
        matches = {p for p in compiled if p.name == selected.name}
        if matches != {selected.resolve()}:
            raise RuntimeError(f"Unexpected elaborated source for {selected.name}: {matches}")
    compiled_rtl = {p for p in compiled if p.suffix in (".sv", ".svh", ".v", ".vh", ".vlt")}
    verified_hashes = verify_build_provenance(pre_build_hashes, compiled_rtl | set(explicit_sources))
    options = ["--writeback-only"] if args.writeback_only else []
    if args.natural_writeback_only:
        options = ["--natural-writeback-only"]
    if args.second_dirty_only:
        options = ["--second-dirty-only"]
    simulation = subprocess.run([obj / "sim", *options],
                                cwd=ROOT, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(simulation.stdout, end="")
    summary = re.search(r"AUDIT SUMMARY: (\d+) passed, (\d+) failed", simulation.stdout)
    observed = re.findall(r"^C([56]) ways=4:(\d+) B=(\d+) delay=(\d+) sentinel=(\d+)",
                          simulation.stdout, re.MULTILINE)
    expected = {(p, str(args.data_ways), b, d, s) for p in ("5", "6") for b in ("0", "2", "3")
                for d in ("0", "9") for s in ("0", "1")}
    if args.natural_writeback_only or args.second_dirty_only:
        expected.clear()
    natural = re.findall(r"^NATURAL ways=4:(\d+) B=(\d+) delay=(\d+) sentinel=(\d+) good_before_error=(\d+)",
                         simulation.stdout, re.MULTILINE)
    natural_cases = {(str(args.data_ways), b, d, sen, "0") for b in ("0", "2", "3")
                     for d in ("0", "9") for sen in ("0", "1")}
    natural_cases.update((str(args.data_ways), b, "9", "0", n) for b in ("2", "3") for n in ("3", "7"))
    if args.writeback_only or args.second_dirty_only:
        natural_cases.clear()
    second = []
    for row in simulation.stdout.splitlines():
        if row.startswith("C8 "):
            fields = dict(field.split("=", 1) for field in row.split()[1:])
            ways = fields.pop("ways")
            if ways != f"4:{args.data_ways}":
                raise RuntimeError(f"Unexpected C8 geometry {ways}")
            second.append({key: int(value, 0) for key, value in fields.items()})
    expected_second = {(b, s, bank) for b in (0, 2, 3) for s in (0, 1) for bank in (0, 1)}
    if args.writeback_only or args.natural_writeback_only:
        expected_second.clear()
    if (not summary or len(observed) != len(expected) or set(observed) != expected or
            len(natural) != len(natural_cases) or set(natural) != natural_cases or
            len(second) != len(expected_second) or {(r["B"], r["sentinel"], r["Y_bank"]) for r in second}
            != expected_second):
        raise RuntimeError("Cluster run did not complete the selected geometry and writeback matrix")
    if route_ref:
        clamped = [r for r in second if r["B"] and r["sentinel"]]
        failures = [row for row in simulation.stdout.splitlines() if "[FAIL:" in row]
        stale = all(r["owner_verified"] and r["X_fault"] and r["clamp_cycle"] >= r["X_B_error_cycle"] > 0 and
                    r["Y_OLD"] >= 2 and r["Y_backing_OLD"] and
                    not any(r[k] for k in ("Y_put", "Y_AW", "Y_W", "Y_B", "Y_NEW", "Y_fault", "Y_bad"))
                    for r in clamped)
        if (simulation.returncode != 1 or len(clamped) != 4 or len(failures) != 4 or
                int(summary[2]) != 4 or not stale or
                any("C8: clamped Y reaches its bank" not in row for row in failures)):
            raise RuntimeError("The historical route did not reproduce exactly the four stale-line outcomes")
    if args.report:
        transcript = simulation.stdout.splitlines()
        sources = [PRODUCT / "cluster/w4_cluster_top.sv", PRODUCT / "bus/w4_chimera_mpu_tilelink_bridge.sv",
                   PRODUCT / "rtl/w4_chimera_mpu_top.sv", Path("rtl/core/backend/mosaic_core.sv"),
                   Path("rtl/core/lsu_cache/mosaic_l1_cache_path.sv"), Path("archive/sim_prototypes/tb_w24_moxor_l2_audit.cpp")]
        hashes = {str(p): verified_hashes[(ROOT / p).resolve()] for p in sources}
        hashes["rtl/core/lsu_cache/mosaic_l2_coh_dir.sv"] = verified_hashes[directory.resolve()]
        hashes["rtl/core/lsu_cache/mosaic_l2_bank.sv"] = verified_hashes[bank.resolve()]
        hashes[str(CLUSTER)] = verified_hashes[cluster.resolve()]
        hashes["rtl/core/backend/mosaic_core.sv"] = verified_hashes[core.resolve()]
        # Capture exactly the repository RTL and generated SKU that Verilator consumed.
        for path in sorted(compiled):
            if path.suffix not in (".sv", ".svh", ".v", ".vh", ".vlt"):
                continue
            if path.is_relative_to(sku):
                key = "generated_sku/" + str(path.relative_to(sku))
            elif path in (bank.resolve(), directory.resolve(), cluster.resolve(), core.resolve()):
                continue
            elif path.is_relative_to(ROOT):
                key = str(path.relative_to(ROOT))
            elif path.is_relative_to(tool_root):
                key = "verilator/" + str(path.relative_to(tool_root))
            else:
                key = str(path)
            hashes[key] = verified_hashes[path.resolve()]
        report = {
            "sku": "W4_STD_PROD", "cores": 2, "banks": 2, "sets_per_bank": 16, "tag_ways": 4,
            "data_ways": args.data_ways, "axi_bits": 64, "pod_mode": False,
            "historical_bank_override": bank_ref, "historical_directory_omits_new_origin_pin": legacy_port,
            "checkout_commit": commit_id("HEAD"), "historical_clamp_route_only": route_ref,
            "runner_sha256": verified_hashes[Path(__file__).resolve()],
            "pre_build_hash_verified": True,
            "second_dirty_only": args.second_dirty_only, "second_dirty_cases": second,
            "writeback_only": args.writeback_only, "natural_writeback_only": args.natural_writeback_only,
            "source_sha256": hashes, "verilator": subprocess.check_output(["verilator", "--version"], text=True).strip(),
            "binary_sha256": hashlib.sha256((obj / "sim").read_bytes()).hexdigest(),
            "passed": int(summary[1]), "failed": int(summary[2]),
            "exit_code": simulation.returncode,
            "observations": [s.strip() for s in transcript if re.match(r"\s*(C[2567] |NATURAL |\[C4 TELEMETRY|\[FAIL)", s)],
        }
        if nc_ref:
            report["historical_nc_rtl"] = nc_ref
        args.report.write_text(json.dumps(report, indent=2) + "\n")
    if route_ref:
        print("Historical local response confirmed: hart 1 verified all eight OLD words in each clamped case.")
    raise SystemExit(0 if route_ref else simulation.returncode)


if __name__ == "__main__":
    main()
