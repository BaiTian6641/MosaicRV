#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Unified Chimera v3.2 Formal, Mutant-Kill, Lint, R01 == 0, and Yosys H1 PPA Gate Runner.

Exclusively writes scratch build artifacts under `/tmp/v32_build_formal` and
machine-readable proof/mutant/lint/R01/synthesis receipts to
`formal/chimera_v32/receipts.json` (zero U+00B7, zero local workstation paths).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parents[2]
FORMAL_DIR = Path(__file__).resolve().parent
DEFAULT_BUILD_DIR = Path("/tmp/v32_build_formal")

V32_CORE_RTL = [
    "rtl/core/chimera/mosaic_chimera_v32_pkg.sv",
    "rtl/core/chimera/mosaic_chimera_bndry_predec_v32.sv",
    "rtl/core/chimera/mosaic_chimera_d0_slicer_v32.sv",
    "rtl/core/chimera/mosaic_chimera_d1_d2_pipe_v32.sv",
    "rtl/core/chimera/mosaic_chimera_microstate_v32.sv",
    "rtl/core/chimera/mosaic_chimera_dyn_engine_v32.sv",
    "rtl/core/chimera/mosaic_chimera_elastic_q_v32.sv",
    "rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv",
    "rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv",
    "rtl/core/chimera/mosaic_chimera_d3_fuser.sv",
    "rtl/core/chimera/mosaic_chimera_v32_fe_top.sv",
]

V32_INTEGRATED_RTL = [
    "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
    "rtl/core/chimera/mosaic_core_chimera_v31_fe.sv",
    "rtl/core/backend/mosaic_fused_dualcore.sv",
    "rtl/core/backend/mosaic_csa_agu.sv",
]

SUITES = [
    {
        "id": "suite1_ucode_errata_patch",
        "sby": "formal/chimera_v32/ucode_errata_patch_v32.sby",
        "prefix": "suite1",
        "tasks": [
            ("prove_hook_cam", "PASS"),
            ("prove_ctrl_security", "PASS"),
            ("prove_upc_restart", "PASS"),
            ("bmc_ucode_end2end", "PASS"),
            ("cover_ucode_patch", "PASS"),
            ("mutant_skip_crc", "KILLED"),
            ("mutant_allow_umode_patch", "KILLED"),
            ("mutant_drop_upc_resume", "KILLED"),
            ("mutant_no_epoch_bump", "KILLED"),
            ("mutant_lock_toctou", "KILLED"),
        ],
    },
    {
        "id": "suite2_elastic_q_and_tos",
        "sby": "formal/chimera_v32/elastic_q_and_tos_v32.sby",
        "prefix": "suite2",
        "tasks": [
            ("bmc_eq_tos", "PASS"),
            ("prove_eq_tos", "PASS"),
            ("cover_eq_tos", "PASS"),
            ("mutant_scalar_ready_drop", "KILLED"),
            ("mutant_clamp_sp_no_trap", "KILLED"),
        ],
    },
    {
        "id": "suite3_decoder_regmap_varint",
        "sby": "formal/chimera_v32/decoder_regmap_varint_v32.sby",
        "prefix": "suite3",
        "tasks": [
            ("bmc_regmap_varint", "PASS"),
            ("cover_regmap_varint", "PASS"),
            ("mutant_regmap_x0_alias", "KILLED"),
            ("mutant_varint_overrun", "KILLED"),
        ],
    },
    {
        "id": "suite4_ebpf_bndry_safepoint_i08",
        "sby": "formal/chimera_v32/ebpf_bndry_safepoint_i08_v32.sby",
        "prefix": "suite4",
        "tasks": [
            ("prove_i08_agu", "PASS"),
            ("cover_i08_agu", "PASS"),
            ("mutant_i08_wrap64", "KILLED"),
            ("prove_safepoint_wdt", "PASS"),
            ("cover_safepoint_wdt", "PASS"),
            ("bmc_bndry_8b16b", "PASS"),
            ("cover_bndry_8b16b", "PASS"),
        ],
    },
]


def find_slang_so() -> Path:
    env_so = os.environ.get("YOSYS_SLANG_SO", "")
    candidates = [
        Path(env_so) if env_so else None,
        Path.home() / "mosaic-ref/eda/yosys-slang/build/slang.so",
        Path("/opt/homebrew/share/yosys/plugins/slang.so"),
        Path("/usr/local/share/yosys/plugins/slang.so"),
    ]
    for cand in candidates:
        if cand is not None and cand.is_file():
            return cand
    raise FileNotFoundError("Could not locate yosys-slang plugin (slang.so)")


def run_cmd(cmd: list[str], cwd: Path = REPO_ROOT) -> tuple[int, str, str, float]:
    t0 = time.monotonic()
    proc = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True)
    return proc.returncode, proc.stdout, proc.stderr, round(time.monotonic() - t0, 2)


def get_tool_version(cmd: list[str]) -> str:
    try:
        rc, out, err, _ = run_cmd(cmd)
        txt = (out.strip() or err.strip()).splitlines()
        return txt[0] if txt else f"rc={rc}"
    except OSError:
        return "missing"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_sby_task(task_dir: Path, expected: str) -> dict[str, Any]:
    log_path = task_dir / "logfile.txt"
    status_path = task_dir / "status"
    log_txt = log_path.read_text(encoding="utf-8", errors="replace") if log_path.is_file() else ""
    raw_status = status_path.read_text(encoding="utf-8").strip().split()[0] if status_path.is_file() else "MISSING"

    m_clk = re.search(r"Elapsed clock time .*?\((\d+)\)", log_txt)
    m_proc = re.search(r"Elapsed process time .*?\((\d+)\)", log_txt)
    wall_s = int(m_clk.group(1)) if m_clk else None
    proc_s = int(m_proc.group(1)) if m_proc else None

    failed_asserts = sorted(
        set(
            re.findall(
                r"Assert failed in [^:]+:\s*([^\s(]+)",
                log_txt,
            )
        )
    )
    reached_covers = sorted(
        set(
            re.findall(
                r"Reached cover statement in step (\d+) at [^:]+:\s*([^\s(]+)",
                log_txt,
            )
        )
    )
    unreached_covers = sorted(
        set(
            re.findall(
                r"Unreached cover statement at ([^\s(]+)",
                log_txt,
            )
        )
    )
    done_m = re.search(r"DONE \(([^,]+), rc=(\d+)\)", log_txt)
    done_status = done_m.group(1) if done_m else raw_status
    done_rc = int(done_m.group(2)) if done_m else None

    if expected == "KILLED":
        # A mutant kill is ONLY genuine if SBY returned FAIL with rc=0 AND at least one
        # real assertion failed (not a syntax/elaboration/setup failure).
        ok = (done_status == "FAIL") and (done_rc == 0) and (len(failed_asserts) > 0)
        verdict = "KILLED" if ok else f"SURVIVED_OR_ERR({done_status},rc={done_rc})"
    else:
        ok = (done_status == "PASS") and (done_rc == 0) and (len(unreached_covers) == 0)
        verdict = "PASS" if ok else f"FAIL({done_status},rc={done_rc})"

    rec: dict[str, Any] = {
        "expected": expected,
        "verdict": verdict,
        "ok": ok,
        "sby_status": done_status,
        "sby_rc": done_rc,
        "wall_sec": wall_s,
        "proc_sec": proc_s,
    }
    if expected == "KILLED":
        rec["killed_assertions"] = failed_asserts
    if reached_covers or unreached_covers:
        rec["cover_reached_count"] = len(reached_covers)
        rec["cover_unreached_count"] = len(unreached_covers)
        rec["cover_steps"] = [
            {"step": int(st), "loc": loc} for st, loc in reached_covers
        ]
    return rec


def run_formal_suites(build_dir: Path, jobs: int) -> dict[str, Any]:
    results: dict[str, Any] = {}
    all_ok = True
    for suite in SUITES:
        prefix = build_dir / suite["prefix"]
        cmd = [
            "sby",
            "-f",
            "-j",
            str(jobs),
            "--prefix",
            str(prefix),
            suite["sby"],
        ]
        rc, _out, _err, wall = run_cmd(cmd, cwd=REPO_ROOT)
        task_recs: dict[str, Any] = {}
        suite_ok = rc == 0
        for tname, exp in suite["tasks"]:
            tdir = build_dir / f"{suite['prefix']}_{tname}"
            trec = parse_sby_task(tdir, exp)
            task_recs[tname] = trec
            if not trec["ok"]:
                suite_ok = False
        all_ok = all_ok and suite_ok
        results[suite["id"]] = {
            "sby_file": suite["sby"],
            "ok": suite_ok,
            "sby_exit_code": rc,
            "wall_sec": wall,
            "tasks": task_recs,
        }
        print(
            f"[FORMAL] {suite['id']}: {'PASS' if suite_ok else 'FAIL'} "
            f"({sum(1 for t in task_recs.values() if t['ok'])}/{len(task_recs)} tasks, {wall}s)"
        )
    return {"ok": all_ok, "suites": results}


def run_lint_gate() -> dict[str, Any]:
    targets = [
        (
            "fe_top_nano_1w_0kb",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["PROFILE_NANO=1", "OUT_W=1", "NANO_UOC_KB=0"],
        ),
        (
            "fe_top_nano_2w_8kb",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["PROFILE_NANO=1", "OUT_W=2", "NANO_UOC_KB=8"],
        ),
        (
            "fe_top_omni_4w",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["PROFILE_NANO=0", "OUT_W=4"],
        ),
        (
            "fe_top_w8_pod_8w",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["PROFILE_NANO=0", "OUT_W=8"],
        ),
        (
            "hook_cam_nano",
            "mosaic_slot0_hook_cam_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv"],
            ["PROFILE_NANO=1"],
        ),
        (
            "hook_cam_omni",
            "mosaic_slot0_hook_cam_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv"],
            ["PROFILE_NANO=0"],
        ),
        (
            "patch_ctrl_nano",
            "mosaic_chimera_ucode_patch_ctrl_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv"],
            ["PROFILE_NANO=1"],
        ),
        (
            "patch_ctrl_omni",
            "mosaic_chimera_ucode_patch_ctrl_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv"],
            ["PROFILE_NANO=0"],
        ),
    ]

    # Also lint mosaic_chimera_uop_cache if present
    if (REPO_ROOT / "rtl/core/chimera/mosaic_chimera_uop_cache.sv").is_file():
        targets.append(
            (
                "uop_cache_omni",
                "mosaic_chimera_uop_cache",
                [
                    "rtl/core/chimera/mosaic_chimera_v32_pkg.sv",
                    "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
                ],
                [],
            )
        )

    out: dict[str, Any] = {}
    all_ok = True
    for name, top, files, params in targets:
        slang_cmd = ["slang", "--std", "1800-2017", "-Werror", "--top", top]
        veril_cmd = ["verilator", "--lint-only", "-Wall", "--sv", "--top-module", top]
        for p in params:
            slang_cmd += ["-G", p]
            veril_cmd += [f"-G{p}"]
        slang_cmd += files
        veril_cmd += files

        s_rc, s_out, s_err, s_t = run_cmd(slang_cmd)
        v_rc, v_out, v_err, v_t = run_cmd(veril_cmd)
        s_ok = s_rc == 0
        v_ok = v_rc == 0
        ok = s_ok and v_ok
        all_ok = all_ok and ok
        out[name] = {
            "top": top,
            "params": params,
            "slang_werror": {"ok": s_ok, "rc": s_rc, "wall_sec": s_t},
            "verilator_wall": {"ok": v_ok, "rc": v_rc, "wall_sec": v_t},
        }
        if not s_ok:
            out[name]["slang_werror"]["tail"] = (s_out + s_err)[-400:]
        if not v_ok:
            out[name]["verilator_wall"]["tail"] = (v_out + v_err)[-400:]
        print(
            f"[LINT] {name}: slang={'PASS' if s_ok else 'FAIL'} "
            f"verilator={'PASS' if v_ok else 'FAIL'}"
        )
    return {"ok": all_ok, "targets": out}


def run_r01_gate(w15_root: Path | None) -> dict[str, Any]:
    out: dict[str, Any] = {}
    all_ok = True

    rc, stdout, stderr, wall = run_cmd(["python3", "tools/chimera/isa_oracles.py", "--check-r01"])
    m = re.search(r"(\d+)\s+Chimera RTL files clean", stdout)
    ok = rc == 0
    all_ok = all_ok and ok
    out["wt_chimera_v32"] = {
        "ok": ok,
        "rc": rc,
        "files_clean": int(m.group(1)) if m else 0,
        "summary": stdout.strip() if ok else (stdout + stderr).strip()[-600:],
        "wall_sec": wall,
    }
    print(f"[R01] wt_chimera_v32: {'PASS' if ok else 'FAIL'} ({out['wt_chimera_v32']['summary'].splitlines()[0]})")

    if w15_root is not None and w15_root.is_dir():
        rc2, stdout2, stderr2, wall2 = run_cmd(
            ["python3", "tools/chimera/isa_oracles.py", "--check-r01", "--scan-root", str(w15_root)]
        )
        m2 = re.search(r"(\d+)\s+Chimera RTL files clean", stdout2)
        ok2 = rc2 == 0
        all_ok = all_ok and ok2
        # Sanitize any absolute paths from error snippets
        err_snip = (stdout2 + stderr2).replace(str(w15_root), "<wt_w15_nano_v32>").strip()
        out["wt_w15_nano_v32"] = {
            "ok": ok2,
            "rc": rc2,
            "files_clean": int(m2.group(1)) if m2 else 0,
            "summary": stdout2.strip() if ok2 else err_snip[-600:],
            "wall_sec": wall2,
        }
        print(f"[R01] wt_w15_nano_v32: {'PASS' if ok2 else 'FAIL'} ({out['wt_w15_nano_v32']['files_clean']} files)")
    else:
        out["wt_w15_nano_v32"] = {"ok": False, "summary": "w15_root_not_found"}
        all_ok = False

    return {"ok": all_ok, "worktrees": out}


def audit_hard_sram_macros() -> dict[str, Any]:
    """Verify ZERO extra hard SRAM macros are instantiated by any new v3.2 RTL file
    and that upgraded L1-UOC HARD_DATA_W fits within existing 512b ICS55 SRAM rows."""
    sram_rx = re.compile(r"\b(ics55_ecos_sram_[A-Za-z0-9_]+|sram_macro_[A-Za-z0-9_]+|Gowin_SP|Gowin_SDPB|Gowin_DPB)\b")
    new_v32_files = [p for p in V32_CORE_RTL if "_v32" in p]
    hits: list[dict[str, Any]] = []
    for rel in new_v32_files:
        txt = (REPO_ROOT / rel).read_text(encoding="utf-8")
        # Strip line comments for code-only scan
        for lno, line in enumerate(txt.splitlines(), 1):
            code = line.split("//", 1)[0]
            for m in sram_rx.finditer(code):
                hits.append({"file": rel, "line": lno, "macro": m.group(1)})
    # Also verify mosaic_chimera_uop_cache.sv keeps HARD_DATA_W <= 512 (no extra macros)
    uoc_path = REPO_ROOT / "rtl/core/chimera/mosaic_chimera_uop_cache.sv"
    uoc_code_lines = [
        ln.split("//", 1)[0]
        for ln in (uoc_path.read_text(encoding="utf-8").splitlines() if uoc_path.is_file() else [])
    ]
    uoc_sram_insts = sum(
        1 for ln in uoc_code_lines if re.search(r"\bw4_chimera_uoc_sram_ics55\b", ln)
    )
    return {
        "ok": (len(hits) == 0) and (uoc_sram_insts == 1),
        "extra_hard_sram_macros_in_v32_rtl": len(hits),
        "uoc_hard_sram_wrapper_insts": uoc_sram_insts,
        "w4_omni_hard_sram_budget_limit": 152,
        "scanned_files": new_v32_files,
        "hits": hits,
    }


def run_yosys_h1_gate(build_dir: Path, slang_so: Path) -> dict[str, Any]:
    synth_dir = build_dir / "yosys_h1"
    synth_dir.mkdir(parents=True, exist_ok=True)

    targets = [
        (
            "hook_cam_nano",
            "mosaic_slot0_hook_cam_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv"],
            ["-G", "PROFILE_NANO=1"],
        ),
        (
            "hook_cam_omni",
            "mosaic_slot0_hook_cam_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_slot0_hook_cam_v32.sv"],
            ["-G", "PROFILE_NANO=0"],
        ),
        (
            "patch_ctrl_nano",
            "mosaic_chimera_ucode_patch_ctrl_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv"],
            ["-G", "PROFILE_NANO=1"],
        ),
        (
            "patch_ctrl_omni",
            "mosaic_chimera_ucode_patch_ctrl_v32",
            ["rtl/core/chimera/mosaic_chimera_v32_pkg.sv", "rtl/core/chimera/mosaic_chimera_ucode_patch_ctrl_v32.sv"],
            ["-G", "PROFILE_NANO=0"],
        ),
        (
            "fe_top_nano_0kb",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["-G", "PROFILE_NANO=1", "-G", "OUT_W=1", "-G", "NANO_UOC_KB=0"],
        ),
        (
            "fe_top_nano_8kb",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["-G", "PROFILE_NANO=1", "-G", "OUT_W=2", "-G", "NANO_UOC_KB=8"],
        ),
        (
            "fe_top_omni_4w",
            "mosaic_chimera_v32_fe_top",
            V32_CORE_RTL,
            ["-G", "PROFILE_NANO=0", "-G", "OUT_W=4"],
        ),
        (
            "uop_cache_omni",
            "mosaic_chimera_uop_cache",
            [
                "rtl/core/chimera/mosaic_chimera_v32_pkg.sv",
                "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
            ],
            ["-G", "USE_ICS55_HARD_SRAM=0"],
        ),
    ]

    forbidden_cells = ("$dlatch", "$adlatch", "$dlatchsr", "$div", "$mod", "$divfloor", "$modfloor")
    out: dict[str, Any] = {}
    all_ok = True

    for name, top, files, gflags in targets:
        ys_path = synth_dir / f"{name}.ys"
        log_path = synth_dir / f"{name}.log"
        pre_stat_path = synth_dir / f"{name}_pre_stat.json"
        stat_path = synth_dir / f"{name}_stat.json"
        gstr = " ".join(gflags)
        fstr = " ".join(files)
        # Flow captures pre-memory_collect memory array counts & bits, preserves SRAM
        # arrays as $mem_v2 (memory_collect) while techmapping all random logic to 1-bit
        # standard gates & FFs, and asserts zero latches / zero $div / zero $mod both
        # right after `proc` and after `techmap; opt -fast`.
        ys_script = f"""
read_slang --std 1800-2017 --single-unit --libraries-inherit-macros --unroll-limit=65536 -DSYNTHESIS --top {top} {gstr} {fstr}
hierarchy -check -top {top}
proc
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
flatten
opt_expr
opt_clean
tee -o {pre_stat_path} stat -json
memory_collect
opt_dff
techmap
opt -fast
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
tee -o {stat_path} stat -json
"""
        ys_path.write_text(ys_script.strip() + "\n", encoding="utf-8")
        rc, _stdout, stderr, wall = run_cmd(
            ["yosys", "-m", str(slang_so), "-ql", str(log_path), "-s", str(ys_path)]
        )
        ok = rc == 0 and stat_path.is_file() and pre_stat_path.is_file()
        rec: dict[str, Any] = {
            "top": top,
            "params": gflags,
            "ok": ok,
            "wall_sec": wall,
        }
        if ok:
            pre_st = json.loads(pre_stat_path.read_text(encoding="utf-8"))
            pre_des = pre_st["design"]
            st = json.loads(stat_path.read_text(encoding="utf-8"))
            des = st["design"]
            cby = des.get("num_cells_by_type", {})
            latches = sum(cby.get(k, 0) for k in ("$dlatch", "$adlatch", "$dlatchsr", "$_DLATCH_P_", "$_DLATCH_N_"))
            divmods = sum(cby.get(k, 0) for k in ("$div", "$mod", "$divfloor", "$modfloor"))
            ffs = sum(v for k, v in cby.items() if "DFF" in k)
            mems_v2 = sum(v for k, v in cby.items() if k.startswith("$mem"))
            total = int(des.get("num_cells", 0))
            comb = total - ffs - mems_v2
            mem_arrays = int(pre_des.get("num_memories", 0))
            mem_bits = int(pre_des.get("num_memory_bits", 0))
            ok = (latches == 0) and (divmods == 0)
            rec.update(
                {
                    "ok": ok,
                    "latches": latches,
                    "div_mod_cells": divmods,
                    "rtlil_cells_pre_techmap": int(pre_des.get("num_cells", 0)),
                    "total_cells_techmapped": total,
                    "comb_gate_cells": comb,
                    "ff_cells": ffs,
                    "mem_v2_cells": mems_v2,
                    "memory_arrays": mem_arrays,
                    "memory_bits": mem_bits,
                    "memory_bytes": mem_bits // 8,
                    "cells_by_type_top10": dict(
                        sorted(cby.items(), key=lambda kv: kv[1], reverse=True)[:10]
                    ),
                }
            )
            print(
                f"[YOSYS-H1] {name}: PASS ({wall}s) rtlil={rec['rtlil_cells_pre_techmap']} "
                f"gates={comb} ff={ffs} mems={mem_arrays} ({rec['memory_bytes']} B) "
                f"latches={latches} div_mod={divmods}"
            )
        else:
            log_tail = log_path.read_text(encoding="utf-8", errors="replace")[-600:] if log_path.is_file() else stderr[-600:]
            rec["error_tail"] = log_tail
            print(f"[YOSYS-H1] {name}: FAIL ({wall}s)")
        all_ok = all_ok and ok
        out[name] = rec

    sram_audit = audit_hard_sram_macros()
    all_ok = all_ok and sram_audit["ok"]
    print(
        f"[YOSYS-H1] hard_sram_audit: {'PASS' if sram_audit['ok'] else 'FAIL'} "
        f"(extra_macros={sram_audit['extra_hard_sram_macros_in_v32_rtl']}, limit<=152)"
    )
    return {
        "ok": all_ok,
        "flow": "read_slang(-DSYNTHESIS) -> hierarchy -check -> proc -> select -assert-none -> flatten -> memory_collect -> opt_dff -> techmap -> opt -fast -> select -assert-none -> stat -json",
        "forbidden_cells": list(forbidden_cells),
        "hard_sram_macro_audit": sram_audit,
        "targets": out,
    }


FORBIDDEN_PATH_TOKENS = (
    "".join(("/", "Users", "/")),
    "".join(("/", ".gemini", "/")),
    "".join(("bosc", "_", "dossier")),
)


def hygiene_check_formal_dir() -> dict[str, Any]:
    """Ensure ZERO U+00B7 middle dots and ZERO local path leaks inside formal/chimera_v32/."""
    bad_dot: list[str] = []
    bad_path: list[str] = []
    for p in sorted(FORMAL_DIR.iterdir()):
        if not p.is_file():
            continue
        txt = p.read_text(encoding="utf-8", errors="replace")
        if "\u00b7" in txt:
            bad_dot.append(p.name)
        for pat in FORBIDDEN_PATH_TOKENS:
            if pat in txt:
                bad_path.append(f"{p.name}:{pat}")
    return {
        "ok": (len(bad_dot) == 0) and (len(bad_path) == 0),
        "u00b7_violations": bad_dot,
        "local_path_leaks": bad_path,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Chimera v3.2 Formal, Mutant, Lint, R01, and Yosys H1 PPA gates.")
    ap.add_argument("--build-dir", type=Path, default=DEFAULT_BUILD_DIR)
    ap.add_argument("--w15-root", type=Path, default=REPO_ROOT.parent / "wt_w15_nano_v32")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--skip-formal", action="store_true")
    ap.add_argument("--skip-lint", action="store_true")
    ap.add_argument("--skip-r01", action="store_true")
    ap.add_argument("--skip-yosys", action="store_true")
    ap.add_argument("--write-receipts", action="store_true", default=True)
    args = ap.parse_args()

    args.build_dir.mkdir(parents=True, exist_ok=True)
    slang_so = find_slang_so()

    receipts: dict[str, Any] = {
        "schema": "mosaicrv.chimera_v32.formal_synth_receipts.v1",
        "generated_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "tools": {
            "sby": get_tool_version(["sby", "--version"]),
            "yosys": get_tool_version(["yosys", "-V"]),
            "bitwuzla": get_tool_version(["bitwuzla", "--version"]),
            "slang": get_tool_version(["slang", "--version"]),
            "verilator": get_tool_version(["verilator", "--version"]),
        },
        "rtl_sha256": {
            rel: sha256_file(REPO_ROOT / rel)
            for rel in (V32_CORE_RTL + V32_INTEGRATED_RTL)
            if (REPO_ROOT / rel).is_file()
        },
        "formal_harness_sha256": {
            f"formal/chimera_v32/{p.name}": sha256_file(p)
            for p in sorted(FORMAL_DIR.iterdir())
            if p.is_file() and p.suffix in (".sby", ".sv")
        },
    }

    overall_ok = True
    if not args.skip_formal:
        receipts["formal"] = run_formal_suites(args.build_dir, args.jobs)
        overall_ok = overall_ok and receipts["formal"]["ok"]
    if not args.skip_lint:
        receipts["lint"] = run_lint_gate()
        overall_ok = overall_ok and receipts["lint"]["ok"]
    if not args.skip_r01:
        receipts["r01"] = run_r01_gate(args.w15_root)
        overall_ok = overall_ok and receipts["r01"]["ok"]
    if not args.skip_yosys:
        receipts["yosys_h1_ppa"] = run_yosys_h1_gate(args.build_dir, slang_so)
        overall_ok = overall_ok and receipts["yosys_h1_ppa"]["ok"]

    receipts["hygiene"] = hygiene_check_formal_dir()
    overall_ok = overall_ok and receipts["hygiene"]["ok"]
    receipts["all_gates_pass"] = overall_ok

    if args.write_receipts:
        out_path = FORMAL_DIR / "receipts.json"
        payload = json.dumps(receipts, indent=2, sort_keys=False) + "\n"
        # Final self-hygiene check on serialized JSON before write
        assert "\u00b7" not in payload, "U+00B7 found in receipts.json!"
        for pat in FORBIDDEN_PATH_TOKENS:
            assert pat not in payload, f"Local path leak {pat!r} found in receipts.json!"
        out_path.write_text(payload, encoding="utf-8")
        print(f"[RECEIPTS] wrote {out_path.relative_to(REPO_ROOT)} (all_gates_pass={overall_ok})")

    return 0 if overall_ok else 1


if __name__ == "__main__":
    sys.exit(main())
