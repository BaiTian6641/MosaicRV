#!/usr/bin/env python3
"""Map the W4_STD_PROD Chimera frontend from two source revisions under matched controls."""
import argparse
import hashlib
import json
import re
import subprocess
import sys
import tarfile
import tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import common_ics55 as c
from run_chimera_omni_top_pnr import PROFILES, full_fe_sources, synthesize_full_fe


BASE = "625abf23862b54af10906d2c7ace991330e19617"
PRODUCT = Path("products/w4_chimera_mpu")
MANIFEST = PRODUCT / "scripts/gen_product_manifest.py"
WRAPPER = PRODUCT / "nodes/icsprout55/w4_chimera_sram_ics55.sv"
PROFILE = PROFILES["mainline"]
ARCHIVE_INPUTS = ["rtl", "config", "tools/gen_manifest.py", "tools/check_contracts.py", "tools/mosaic", str(MANIFEST),
                  str(WRAPPER), str(PRODUCT / "sku/w4_chimera_mpu_std_prod.json"),
                  "tests/act4/mosaic-p1/sail.json"]
LEAF = re.compile(r"^  (\S+)\s+(\S+)\s+\($")
INCLUDE = re.compile(r'^\s*`include\s+"([^"\n]+)"', re.M)
EXPECTED_ROLES = {"u_sram_256x128": 8, "u_emit_tpl_sram": 4, "u_cam_rule_sram": 2,
                  "u_lut_desc_sram": 2, "u_lut_meta_imm_sram": 2, "u_pvm_prog_sram": 2}


def stdcell_models():
    """Identify genuine mapped masters and sequential primitives from the raw TT Liberty."""
    cells, flops, latches, gates = set(), set(), set(), set()
    cell = None
    with c.HOST_SC_LIB_TT.open() as lib:
        for line in lib:
            stripped = line.lstrip()
            if stripped.startswith("cell ("):
                cell = stripped.partition("(")[2].partition(")")[0].strip(' "')
                cells.add(cell)
            elif stripped.startswith("ff ("):
                flops.add(cell)
            elif stripped.startswith("latch ("):
                latches.add(cell)
            elif stripped.startswith("clock_gating_integrated_cell :"):
                gates.add(cell)
    return cells, flops, latches, gates


def source_hashes(root, sku_rtl):
    """Record the listed RTL and recursively resolve quoted includes, including the generated SKU."""
    dirs = [sku_rtl, root / "rtl/common", root / "rtl/core", root / WRAPPER.parent]
    hashes = {}
    pending = [root / name for name in full_fe_sources(WRAPPER)]
    while pending:
        source = pending.pop()
        if source.parent == sku_rtl:
            key = "generated/" + source.name
        else:
            key = str(source.relative_to(root))
        if key in hashes:
            continue
        hashes[key] = c.sha256_file(source)
        for name in INCLUDE.findall(source.read_text()):
            match = next((d / name for d in [source.parent, *dirs] if (d / name).is_file()), None)
            if match is None:
                raise ValueError(f"Unresolved include {name} in {source}")
            pending.append(match)
    return dict(sorted(hashes.items()))


def synth_and_count(root, work, filtered, models):
    work.mkdir(parents=True, exist_ok=True)
    sku = work / "sku"
    subprocess.run([sys.executable, "-B", str(root / MANIFEST), "--sku", "W4_STD_PROD",
                    "--out", str(sku)], cwd=root, check=True)
    inputs = source_hashes(root, sku / "rtl")
    netlist, log = synthesize_full_fe(profile_key="mainline", source_root=root,
                                      sku_rtl=sku / "rtl", sram_wrapper_sv=root / WRAPPER,
                                      work_dir=work, ylib=filtered)
    if source_hashes(root, sku / "rtl") != inputs:
        raise ValueError(f"The frontend inputs changed while synthesizing {work}")
    info = c.parse_yosys_log_signoff(log, PROFILE["forbidden_memory_map_arrays"])
    macros = c.parse_netlist_macros(netlist)
    counts = Counter()
    gates = []
    lib_cells, lib_flops, lib_latches, lib_gates = models
    with netlist.open() as source:
        for line in source:
            match = LEAF.match(line)
            if match:
                master, inst = match.groups()
                counts[master] += 1
                if master in lib_gates:
                    gates.append(inst.lstrip("\\"))
    expected = PROFILE["expected_macros"]
    unknown = sorted(set(counts) - lib_cells - set(expected))
    latches = sorted(set(counts) & lib_latches)
    stat = log.read_text().split("Printing statistics.")[-1]
    cell_count = re.search(r"^\s*(\d+)\s+[\d.Ee+-]+\s+cells\s*$", stat, re.M)
    if cell_count is None or int(cell_count[1]) != sum(counts.values()):
        raise ValueError("Yosys stat and the mapped netlist disagree on the number of leaf cells")
    if (Counter(macros.values()) != expected or info["yosys_stat_macro_counts"] != expected
            or any(counts[t] != n for t, n in expected.items())):
        raise ValueError(f"SRAM inventory disagrees across top profile, final netlist and Yosys stat: {macros}")
    roles = Counter(instance.rsplit(".", 1)[-1] for instance in macros)
    if roles != EXPECTED_ROLES:
        raise ValueError(f"SRAM role inventory mismatch: {roles}")
    if (counts["CKGTX2_9TSVT"] != 2 or len(gates) != 2 or not all(any(gate.endswith(end + ".i_icg") for gate in gates)
                                   for end in ["u_icg_warm_root", "u_icg_cold"])):
        raise ValueError(f"Clock gates differ from the expected warm and cold instances: {gates}")
    if unknown or latches or info["forbidden_memory_map_hits"] or info["forbidden_postmap_cells"]:
        raise ValueError(f"Standalone mapping checks failed: {unknown=}, {latches=}, {info=}")
    macro_area = 0.0
    for master, count in expected.items():
        lib = c.sram_host_paths(master)["lib_tt"].read_text()
        macro_area += count * float(re.search(r"^\s*area\s*:\s*([\d.]+)\s*;", lib, re.M)[1])
    chip = info["synth_chip_area_um2"]
    identity = json.loads((sku / "sku_identity.json").read_text())
    return {"sku_config_sha256": identity["cfg_sha256"], "source_sha256": inputs,
            "mapped_netlist_sha256": c.sha256_file(netlist),
            "total_cells": sum(counts.values()), "stdcells": sum(counts.values()) - len(macros),
            "flip_flops": sum(n for t, n in counts.items() if t in lib_flops),
            "hard_sram_by_master": dict(Counter(macros.values())), "hard_sram_by_role": dict(roles),
            "hard_sram_instances": dict(sorted(macros.items())), "hard_icg_instances": sorted(gates),
            "other_leaf_types": unknown, "ordinary_latch_types": latches,
            "forbidden_memory_fallbacks": info["forbidden_memory_map_hits"],
            "other_arrays_lowered_by_memory_map": info["mapped_arrays"],
            "forbidden_postmap_cells": info["forbidden_postmap_cells"],
            "total_liberty_area_um2": chip, "sram_liberty_area_um2": round(macro_area, 5),
            "stdcell_area_um2": round(chip - macro_area, 5)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default=BASE)
    parser.add_argument("--out", type=Path, default=c.REPO_ROOT / "build/w26_full_fe_map")
    args = parser.parse_args()
    out = args.out.resolve()
    if out.is_relative_to(c.REPO_ROOT) and not out.is_relative_to(c.REPO_ROOT / "build"):
        parser.error("Workspace outputs must be under build/ to protect the archived PnR results")
    out.mkdir(parents=True, exist_ok=True)
    commit = subprocess.check_output(["git", "rev-parse", "--verify", f"{args.baseline}^{{commit}}"],
                                     cwd=c.REPO_ROOT, text=True).strip()
    filtered = c.ensure_yosys_filtered_lib(out / "cache")
    models = stdcell_models()
    with tempfile.TemporaryDirectory(prefix="baseline-", dir=out) as temp:
        base_root = Path(temp)
        with tempfile.TemporaryFile() as archive:
            subprocess.run(["git", "archive", commit, "--", *ARCHIVE_INPUTS], cwd=c.REPO_ROOT,
                           stdout=archive, check=True)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as tree:
                tree.extractall(base_root, filter="data")
        with ThreadPoolExecutor(max_workers=2) as workers:
            before = workers.submit(synth_and_count, base_root, out / "before", filtered, models)
            after = workers.submit(synth_and_count, c.REPO_ROOT, out / "after", filtered, models)
            results = {"before": before.result(), "after": after.result()}
    if results["before"]["sku_config_sha256"] != results["after"]["sku_config_sha256"]:
        raise ValueError("Generated W4_STD_PROD configuration hash differs between revisions")
    if results["before"]["hard_sram_instances"] != results["after"]["hard_sram_instances"]:
        raise ValueError("SRAM master or bank/role instance changed between revisions")
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=c.REPO_ROOT, text=True).strip()
    changed = []
    for path, digest in results["after"]["source_sha256"].items():
        if not path.startswith("generated/"):
            blob = subprocess.run(["git", "show", f"{head}:{path}"], cwd=c.REPO_ROOT, capture_output=True)
            if blob.returncode or hashlib.sha256(blob.stdout).hexdigest() != digest:
                changed.append(path)
    metrics = {"baseline_commit": commit, "top": PROFILE["top"], "sku": "W4_STD_PROD",
               "candidate_at_capture": {"head": head, "input_files_differing_from_head": changed},
               "params": PROFILE["params"], "defines": PROFILE["defines"], "abc_d_ps": PROFILE["abc_d_ps"],
               "abc_script": (out / "after/abc_top.script").read_text().strip(),
               "yosys": subprocess.check_output(["yosys", "-V"], text=True).strip(),
               "slang_plugin_sha256": c.sha256_file(Path(c.SLANG_SO)),
               "std_tt_sha256": c.sha256_file(c.HOST_SC_LIB_TT), "filtered_tt_sha256": c.sha256_file(filtered),
               "sram_views_sha256": {m: {view: c.sha256_file(c.sram_host_paths(m)[view])
                                         for view in ["lib_tt", "lef"]} for m in PROFILE["expected_macros"]},
               "variants": results,
               "stages_run": ["elaboration", "synthesis", "technology mapping", "mapped-netlist census"]}
    (out / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(out / "metrics.json")


if __name__ == "__main__":
    main()
