#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Rebuild the proof receipts in a new out-of-tree directory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SUITES = ("native_decode", "fetch_boundary", "wasm_pack", "leb_window", "multi_isa_packs")
# Both conformance failures (`wasm_pack.strict_conformance` and `fetch_boundary.fd_advance`)
# are now CLOSED and converted to normal PASS regressions. Only the two deliberate
# sensitivity mutations remain expected FAILs (proving mutation detection is live).
FAILURES = {
    ("native_decode", "mutation"): ("mutation", "assert(d.alu_op == mosaic_pkg::ALU_ADD && d.imm == imm_i)"),
    ("wasm_pack", "mode_mutation"): ("mutation", "if (mode_key != 1 || avail < meta[5:1]) assert(reject)"),
}
INPUTS = [
    "rtl/core/backend/mosaic_core.sv",
    "rtl/core/frontend/mosaic_fetch.sv",
    "rtl/core/frontend/mosaic_decoder.sv",
    "rtl/common/mosaic_pkg.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_vm_fetch.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_v25_fe.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_top.sv",
] + [
    "spec/chimera_idl.json",
    "tools/chimera/pack_compiler.py",
    "tools/chimera/wasm_benchmarks.py",
    "tools/chimera/emit_wasm_std_chimera_header.py",
    "tools/chimera/multi_isa_packs.py",
] + [
    f"tools/chimera/packs/{name}.json" for name in (
        "wasm_core_v1", "risc64_fixed32_v2", "cisc_varlen_reg_v2",
        "x86_64_modern_v1", "aarch64_v82a_v1")
]


def capture(args, cwd=ROOT, data=None):
    return subprocess.run(args, cwd=cwd, input=data, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, check=True).stdout.strip()


def lean_receipt(out):
    source = (HERE / "ChimeraFrontend.lean").read_text()
    ns, names = [], []
    for line in source.splitlines():
        if line.startswith("namespace "):
            ns.append(line.split()[1])
        elif line.startswith("end ") and ns and line.split()[1] == ns[-1]:
            ns.pop()
        elif line.startswith("theorem "):
            names.append(".".join(ns + [line.split()[1]]))
    audit = "\n".join("#print axioms " + name for name in names)
    log = capture(["lean", "-DwarningAsError=true", "--stdin"], HERE, source + "\n" + audit + "\n")
    (out / "lean.log").write_text(log + "\n")
    foundations = set()
    for name in names:
        matches = re.findall(r"'" + re.escape(name) + r"' (?:depends on axioms: \[([^\]]*)\]|does not depend on any axioms)", log)
        if not matches:
            raise RuntimeError(f"Missing Lean axiom receipt for {name}")
        foundations.update(item.strip() for item in matches[-1].split(",") if item.strip())
    if not names or foundations - {"propext", "Classical.choice", "Quot.sound"}:
        raise RuntimeError(f"Unexpected theorem inventory or foundations: {foundations}")
    return {"theorems": names, "foundations": sorted(foundations)}


def one_suite(name, out, jobs, archive):
    config = HERE / (name + ".sby")
    tasks = capture(["sby", "--dumptasks", str(config)]).splitlines()
    print(f"{name} ({len(tasks)} tasks)", flush=True)
    with (out / (name + ".log")).open("w") as log:
        subprocess.run(["sby", "-j", str(jobs), "--prefix", str(out / name), str(config)],
                       cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
    rows = {}
    for task in tasks:
        folder = out / f"{name}_{task}"
        status = (folder / "status").read_text().split()[0]
        rule = FAILURES.get((name, task))
        if status != ("FAIL" if rule else "PASS"):
            raise ValueError(f"{name}.{task}: unexpected {status}")
        log = (folder / "logfile.txt").read_text()
        row = {"solver": status}
        if rule:
            lines = re.findall(r"Assert failed in .*?: ([\w.]+):(\d+)\.", log)
            matches = sorted(set((file, int(line)) for file, line in lines))
            if not matches or any(rule[1] not in (HERE / file).read_text().splitlines()[line - 1]
                                  for file, line in matches):
                raise ValueError(f"{name}.{task}: wrong failing assertion: {matches}")
            row.update(category=rule[0], assertion=rule[1])
        covers = re.findall(r"Reached cover statement in step (\d+) at .*?: ([\w.]+):(\d+)\.", log)
        if covers:
            row["covers"] = [{"source": f"{file}:{line}", "step": int(step)}
                             for step, file, line in sorted(covers, key=lambda r: int(r[2]))]
        witnesses = sorted((folder / "engine_0").glob("trace*.yw"))
        if (rule or covers) and not witnesses:
            raise ValueError(f"{name}.{task}: missing solver witness")
        for witness in witnesses:
            dest = f"{name}/{task}/{witness.name}"
            info = zipfile.ZipInfo(dest)
            info.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(info, witness.read_bytes())
        row["witnesses"] = len(witnesses)
        rows[task] = row
    return rows


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out-root", type=Path, help="existing parent for a new result directory")
    ap.add_argument("--jobs", type=int, default=3, choices=range(1, 17), metavar="1..16")
    args = ap.parse_args()
    out = Path(tempfile.mkdtemp(prefix="chimera-proof-", dir=args.out_root)).resolve()
    print(f"Proof outputs: {out}", flush=True)
    os.environ["PYTHONDONTWRITEBYTECODE"] = "1"
    local_plugin = Path.home() / "mosaic-ref/eda/yosys-slang/build/slang.so"
    if "YOSYS_SLANG_SO" not in os.environ and local_plugin.is_file():
        os.environ["YOSYS_SLANG_SO"] = str(local_plugin)
    receipts = {}
    receipts["tools"] = {tool: capture(argv, HERE).splitlines()[0] for tool, argv in {
        "sby": ["sby", "--version"], "yosys": ["yosys", "-V"], "z3": ["z3", "--version"],
        "lean": ["lean", "--version"], "clang": ["clang", "--version"], "node": ["node", "--version"]}.items()}
    plugin = os.environ.get("YOSYS_SLANG_SO")
    if plugin and Path(plugin).is_file():
        receipts["tools"]["slang_plugin_sha256"] = hashlib.sha256(Path(plugin).read_bytes()).hexdigest()
    receipts["inputs_sha256"] = {name: hashlib.sha256((ROOT / name).read_bytes()).hexdigest() for name in INPUTS}
    receipts["packs"] = capture([sys.executable, "-B", str(HERE / "check_pack_fixtures.py"), str(ROOT)])
    receipts["independent_vectors"] = capture([sys.executable, "-B", str(HERE / "reference_vectors.py")]).splitlines()
    receipts["lean"] = lean_receipt(out)
    with zipfile.ZipFile(out / "witnesses.zip", "w") as archive:
        receipts["sby"] = {suite: one_suite(suite, out, args.jobs, archive) for suite in SUITES}
    (out / "receipts.json").write_text(json.dumps(receipts, indent=2) + "\n")
    print(f"Completed; receipts.json and witnesses.zip are in {out}", flush=True)


if __name__ == "__main__":
    main()
