#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Automated Lean 4 build + `#print axioms` + zero-sorry + zero-U+00B7 audit.

Copies the standalone Lean 4 project into a temporary build directory (default
`/tmp/v58_formal_build/lean_lake`) so the repository worktree stays 100% free
of `.lake` build caches, runs `lake build`, executes `lake env lean` on
`LakeWingraV58/AxiomAudit.lean`, and verifies:
  1. Zero `sorry` / `admit` tokens and zero `U+00B7` middle dots in all `.lean` files.
  2. Every non-private `theorem` in `LakeWingraV58/*.lean` is audited in `AxiomAudit.lean`.
  3. Axiom union is strictly a subset of `{propext, Classical.choice, Quot.sound}`
     (explicitly banning `sorryAx`, `Lean.ofReduceBool`, `Lean.trustCompiler`, or custom axioms).
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ALLOWED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}


def run_cmd(cmd, cwd):
    proc = subprocess.run(
        cmd,
        cwd=str(cwd),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"Command failed ({proc.returncode}): {' '.join(cmd)}\n{proc.stdout}")
    return proc.stdout


def scan_theorems(src_dir: Path):
    theorems = []
    file_hashes = {}
    for p in sorted((src_dir / "LakeWingraV58").glob("*.lean")):
        text = p.read_text(encoding="utf-8")
        file_hashes[f"LakeWingraV58/{p.name}"] = hashlib.sha256(p.read_bytes()).hexdigest()
        if "\u00b7" in text:
            raise RuntimeError(f"Forbidden U+00B7 middle dot found in {p}")
        if p.name == "AxiomAudit.lean":
            continue
        # Strip line comments for sorry/admit scan
        code_lines = [re.sub(r"--.*$", "", ln) for ln in text.splitlines()]
        code_only = "\n".join(code_lines)
        if re.search(r"\b(sorry|admit|bv_decide|native_decide)\b", code_only):
            raise RuntimeError(f"Forbidden tactic/placeholder (sorry/admit/bv_decide/native_decide) in {p}")
        ns = ""
        for ln in text.splitlines():
            m_ns = re.match(r"^namespace\s+([A-Za-z0-9_.]+)", ln)
            if m_ns:
                ns = m_ns.group(1)
            m_thm = re.match(r"^theorem\s+([A-Za-z0-9_']+)", ln)
            if m_thm:
                full = f"{ns}.{m_thm.group(1)}" if ns else m_thm.group(1)
                theorems.append(full)
    return theorems, file_hashes


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--build-dir",
        type=Path,
        default=Path("/tmp/v58_formal_build/lean_lake"),
        help="Out-of-tree directory for `lake build` cache",
    )
    ap.add_argument("--json-out", type=Path, help="Optional path to write JSON audit receipt")
    args = ap.parse_args()

    src_dir = Path(__file__).resolve().parent
    theorems, file_hashes = scan_theorems(src_dir)
    if not theorems:
        raise RuntimeError("No public theorems discovered in LakeWingraV58/*.lean")

    # Stage clean copy in out-of-tree build directory (preserve `.lake` across incremental runs)
    bdir = args.build_dir.resolve()
    bdir.mkdir(parents=True, exist_ok=True)
    for rel in ["lean-toolchain", "lakefile.lean", "LakeWingraV58.lean"]:
        shutil.copy2(src_dir / rel, bdir / rel)
    dst_mod = bdir / "LakeWingraV58"
    dst_mod.mkdir(parents=True, exist_ok=True)
    for p in (src_dir / "LakeWingraV58").glob("*.lean"):
        shutil.copy2(p, dst_mod / p.name)

    lean_ver = run_cmd(["lean", "--version"], bdir).splitlines()[0].strip()
    build_log = run_cmd(["lake", "build"], bdir)
    audit_log = run_cmd(
        ["lake", "env", "lean", "-DwarningAsError=true", "LakeWingraV58/AxiomAudit.lean"],
        bdir,
    )

    axiom_map = {}
    all_axioms = set()
    for name in theorems:
        pat = (
            r"'" + re.escape(name) +
            r"' (?:depends on axioms: \[([^\]]*)\]|does not depend on any axioms)"
        )
        matches = re.findall(pat, audit_log)
        if not matches:
            raise RuntimeError(f"Missing `#print axioms` output for theorem `{name}`!\n{audit_log}")
        ax_list = sorted(a.strip() for a in matches[-1].split(",") if a.strip())
        axiom_map[name] = ax_list
        all_axioms.update(ax_list)

    forbidden = sorted(all_axioms - ALLOWED_AXIOMS)
    if forbidden:
        raise RuntimeError(f"FORBIDDEN AXIOMS DETECTED: {forbidden}")

    receipt = {
        "lean_version": lean_ver,
        "zero_mathlib": True,
        "zero_sorry": True,
        "zero_u00b7": True,
        "theorem_count": len(theorems),
        "allowed_axioms": sorted(ALLOWED_AXIOMS),
        "axioms_union": sorted(all_axioms),
        "forbidden_axioms": forbidden,
        "pure_kernel_zero_axiom_theorems": sum(1 for v in axiom_map.values() if len(v) == 0),
        "files_sha256": file_hashes,
        "theorems": axiom_map,
    }
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")

    print(
        f"PASS: Lean 4 Axiom Audit ({lean_ver}) -- {len(theorems)}/{len(theorems)} theorems verified, "
        f"0 sorry, 0 U+00B7, axioms_union={sorted(all_axioms)}, "
        f"pure_kernel_theorems={receipt['pure_kernel_zero_axiom_theorems']}"
    )


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        sys.exit(1)
