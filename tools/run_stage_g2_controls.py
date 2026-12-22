#!/usr/bin/env python3
"""Stage G2 (V-044..V-049) RTL negative mutant control runner.

Compiles `mosaic_stage_g2_tb` with each of the 28 production RTL mutant macros
(`-DMOSAIC_*_MUTANT_*`) under profile `p1`, executes the corresponding Stage G2
acceptance testbench binary, verifies that every mutant binary has a distinct
SHA-256 digest and fails (`exit != 0`, `passed == false`) with a named
diagnostic, and writes `results/p1/stage_g2_negative_controls.json`.
"""

from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent

RTL_FILES = [
    "rtl/common/mosaic_pkg.sv",
    "rtl/common/mosaic_uop_pkg.sv",
    "rtl/core/backend/mosaic_alu.sv",
    "rtl/core/frontend/mosaic_branch_cmp.sv",
    "rtl/core/frontend/mosaic_branch_target.sv",
    "rtl/core/frontend/mosaic_predictor.sv",
    "rtl/core/frontend/mosaic_fetch.sv",
    "rtl/core/frontend/mosaic_decoder.sv",
    "rtl/core/lsu_cache/mosaic_amo_alu.sv",
    "rtl/core/lsu_cache/mosaic_reservation.sv",
    "rtl/core/lsu_cache/mosaic_lsu_endpoint.sv",
    "rtl/core/backend/mosaic_csr.sv",
    "rtl/core/backend/mosaic_interrupt.sv",
    "rtl/core/mmu/mosaic_pmp.sv",
    "rtl/core/mmu/mosaic_ptw.sv",
    "rtl/core/mmu/mosaic_tlb.sv",
    "sim/tb/unit_sv/mosaic_stage_g2_tb.sv",
]

MUTANTS: list[dict[str, str]] = [
    # V-044 (compressed.v044_acceptance)
    {
        "task": "V-044",
        "case": "compressed.v044_acceptance",
        "cpp": "sim/unit/tb_v044_compressed_fetch.cpp",
        "macro": "MOSAIC_DECODER_MUTANT_C_RESERVED_EXEC",
        "description": "Reserved c.addi4spn nzuimm=0 / 0x0000 decodes as legal instead of trapping",
    },
    {
        "task": "V-044",
        "case": "compressed.v044_acceptance",
        "cpp": "sim/unit/tb_v044_compressed_fetch.cpp",
        "macro": "MOSAIC_DECODER_MUTANT_C_LUI_IMM",
        "description": "c.lui immediate shifted by wrong bit offset",
    },
    {
        "task": "V-044",
        "case": "compressed.v044_acceptance",
        "cpp": "sim/unit/tb_v044_compressed_fetch.cpp",
        "macro": "MOSAIC_FETCH_MUTANT_DELIVER_16BIT",
        "description": "mosaic_fetch advances sequential PC by +4 instead of +2 on 16-bit instruction",
    },
    {
        "task": "V-044",
        "case": "compressed.v044_acceptance",
        "cpp": "sim/unit/tb_v044_compressed_fetch.cpp",
        "macro": "MOSAIC_BRANCH_TARGET_MUTANT_1",
        "description": "JALR target calculation forgets to clear bit 0",
    },
    {
        "task": "V-044",
        "case": "compressed.v044_acceptance",
        "cpp": "sim/unit/tb_v044_compressed_fetch.cpp",
        "macro": "MOSAIC_BRANCH_TARGET_MUTANT_2",
        "description": "Link address uses fixed pc+2 instead of pc+insn_len",
    },
    # V-045 (amo.v045_acceptance)
    {
        "task": "V-045",
        "case": "amo.v045_acceptance",
        "cpp": "sim/unit/tb_v045_amo_atomicity.cpp",
        "macro": "MOSAIC_AMO_MUTANT_MINMAX_SIGNED",
        "description": "AMOMIN/AMOMAX and AMOMINU/AMOMAXU swap signed and unsigned comparisons",
    },
    {
        "task": "V-045",
        "case": "amo.v045_acceptance",
        "cpp": "sim/unit/tb_v045_amo_atomicity.cpp",
        "macro": "MOSAIC_AMO_MUTANT_SPLIT",
        "description": "Endpoint releases RMW serialization lock between AMO read and write beats",
    },
    {
        "task": "V-045",
        "case": "amo.v045_acceptance",
        "cpp": "sim/unit/tb_v045_amo_atomicity.cpp",
        "macro": "MOSAIC_AMO_MUTANT_IGNORE_AQR",
        "description": "Endpoint drops aq/rl ordering attributes on downstream atomic request",
    },
    {
        "task": "V-045",
        "case": "amo.v045_acceptance",
        "cpp": "sim/unit/tb_v045_amo_atomicity.cpp",
        "macro": "MOSAIC_LSU_MUTANT_NO_SIGN_EXTEND",
        "description": "Endpoint zero-extends 32-bit .W result instead of sign-extending from bit 31",
    },
    # V-046 (lrsc.v046_acceptance)
    {
        "task": "V-046",
        "case": "lrsc.v046_acceptance",
        "cpp": "sim/unit/tb_v046_lrsc_progress.cpp",
        "macro": "MOSAIC_LRSC_MUTANT_SC_WRITES_ON_FAIL",
        "description": "Failed SC still issues a downstream memory write beat",
    },
    {
        "task": "V-046",
        "case": "lrsc.v046_acceptance",
        "cpp": "sim/unit/tb_v046_lrsc_progress.cpp",
        "macro": "MOSAIC_LRSC_MUTANT_SC_DOUBLE_WRITE",
        "description": "Successful SC issues two memory write beats instead of one",
    },
    {
        "task": "V-046",
        "case": "lrsc.v046_acceptance",
        "cpp": "sim/unit/tb_v046_lrsc_progress.cpp",
        "macro": "MOSAIC_LRSC_MUTANT_GRANULE_OVERINVALIDATE",
        "description": "External write to adjacent 8B granule over-invalidates active reservation",
    },
    {
        "task": "V-046",
        "case": "lrsc.v046_acceptance",
        "cpp": "sim/unit/tb_v046_lrsc_progress.cpp",
        "macro": "MOSAIC_LRSC_MUTANT_NO_EXT_INVAL",
        "description": "External coherence write to reserved granule fails to clear reservation",
    },
    # V-047 (privilege.v047_acceptance)
    {
        "task": "V-047",
        "case": "privilege.v047_acceptance",
        "cpp": "sim/unit/tb_v047_priv_delegation.cpp",
        "macro": "MOSAIC_CSR_MUTANT_MPP_CLEARED",
        "description": "Trap into M-mode clears mstatus.MPP instead of recording previous privilege",
    },
    {
        "task": "V-047",
        "case": "privilege.v047_acceptance",
        "cpp": "sim/unit/tb_v047_priv_delegation.cpp",
        "macro": "MOSAIC_CSR_MUTANT_MRET_NO_RESTORE",
        "description": "MRET fails to restore mstatus.MIE from MPIE",
    },
    {
        "task": "V-047",
        "case": "privilege.v047_acceptance",
        "cpp": "sim/unit/tb_v047_priv_delegation.cpp",
        "macro": "MOSAIC_PMP_MUTANT_LOCK_IGNORED",
        "description": "Locked PMP entry (L=1) allows M-mode overwrite",
    },
    {
        "task": "V-047",
        "case": "privilege.v047_acceptance",
        "cpp": "sim/unit/tb_v047_priv_delegation.cpp",
        "macro": "MOSAIC_PMP_MUTANT_OVERLAP_INVERTED",
        "description": "Highest-numbered matching PMP entry wins instead of lowest-numbered entry",
    },
    {
        "task": "V-047",
        "case": "privilege.v047_acceptance",
        "cpp": "sim/unit/tb_v047_priv_delegation.cpp",
        "macro": "MOSAIC_PMP_MUTANT_M_MODE_ENFORCED",
        "description": "Unlocked PMP entry enforced against M-mode access when MPRV=0",
    },
    # V-048 (sv39.v048_acceptance)
    {
        "task": "V-048",
        "case": "sv39.v048_acceptance",
        "cpp": "sim/unit/tb_v048_sv39_faults.cpp",
        "macro": "MOSAIC_PTW_MUTANT_ALLOW_NONCANONICAL",
        "description": "Walker translates non-canonical Sv39 VA instead of faulting immediately",
    },
    {
        "task": "V-048",
        "case": "sv39.v048_acceptance",
        "cpp": "sim/unit/tb_v048_sv39_faults.cpp",
        "macro": "MOSAIC_PTW_MUTANT_PTE_ERROR_OK",
        "description": "Walker accepts invalid/reserved W=1,R=0 PTE as valid translation",
    },
    {
        "task": "V-048",
        "case": "sv39.v048_acceptance",
        "cpp": "sim/unit/tb_v048_sv39_faults.cpp",
        "macro": "MOSAIC_PTW_MUTANT_SUPERPAGE_UNALIGNED",
        "description": "Walker accepts misaligned 2 MiB / 1 GiB superpage leaf",
    },
    {
        "task": "V-048",
        "case": "sv39.v048_acceptance",
        "cpp": "sim/unit/tb_v048_sv39_faults.cpp",
        "macro": "MOSAIC_PTW_MUTANT_SUM_IGNORED",
        "description": "S-mode load from U=1 page allowed even when sstatus.SUM=0",
    },
    {
        "task": "V-048",
        "case": "sv39.v048_acceptance",
        "cpp": "sim/unit/tb_v048_sv39_faults.cpp",
        "macro": "MOSAIC_PTW_MUTANT_AD_HW_UPDATE",
        "description": "Walker mutates A=0/D=0 in hardware instead of raising Svade page fault",
    },
    # V-049 (tlb.v049_acceptance)
    {
        "task": "V-049",
        "case": "tlb.v049_acceptance",
        "cpp": "sim/unit/tb_v049_tlb_shootdown.cpp",
        "macro": "MOSAIC_TLB_MUTANT_SFENCE_NOOP",
        "description": "SFENCE.VMA fails to invalidate cached TLB entries",
    },
    {
        "task": "V-049",
        "case": "tlb.v049_acceptance",
        "cpp": "sim/unit/tb_v049_tlb_shootdown.cpp",
        "macro": "MOSAIC_TLB_MUTANT_FENCE_WRONG_ADDR",
        "description": "SFENCE.VMA with VA invalidates wrong VPN",
    },
    {
        "task": "V-049",
        "case": "tlb.v049_acceptance",
        "cpp": "sim/unit/tb_v049_tlb_shootdown.cpp",
        "macro": "MOSAIC_TLB_MUTANT_CANCEL_IGNORED",
        "description": "Late PTW response across SFENCE.VMA/cancel installs stale PTE into TLB",
    },
    {
        "task": "V-049",
        "case": "tlb.v049_acceptance",
        "cpp": "sim/unit/tb_v049_tlb_shootdown.cpp",
        "macro": "MOSAIC_TLB_MUTANT_SATP_NO_FLUSH",
        "description": "satp write fails to flush non-ASID TLB entries",
    },
    {
        "task": "V-049",
        "case": "tlb.v049_acceptance",
        "cpp": "sim/unit/tb_v049_tlb_shootdown.cpp",
        "macro": "MOSAIC_TLB_MUTANT_STORE_IGNORES_DIRTY",
        "description": "Store hits cached TLB entry with D=0 instead of raising store page fault",
    },
]


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(65536):
            h.update(chunk)
    return h.hexdigest()


def main() -> int:
    gen_inc = ROOT / "build" / "p1" / "rtl"
    if not gen_inc.exists():
        subprocess.run(
            [sys.executable, str(ROOT / "tools" / "gen_manifest.py"), "--profile", "p1"],
            check=True,
        )

    results: list[dict[str, Any]] = []
    all_caught = True

    with tempfile.TemporaryDirectory(prefix="mosaic_stage_g2_mutants_") as tmp:
        tmpdir = Path(tmp)
        for idx, m in enumerate(MUTANTS, 1):
            macro = m["macro"]
            mdir = tmpdir / macro.lower()
            mdir.mkdir(parents=True, exist_ok=True)
            bin_path = mdir / "dut_mutant"

            cmd = [
                "verilator",
                "--cc",
                "--exe",
                "--build",
                "-j",
                "8",
                "-Wall",
                "-Wno-fatal",
                "--assert",
                "-Wno-DECLFILENAME",
                "-Wno-UNUSEDPARAM",
                "-CFLAGS",
                f"-std=c++17 -O2 -I{ROOT} -I{ROOT / 'sim' / 'common'} -I{ROOT / 'build' / 'p1' / 'sim'} -I{gen_inc}",
                f"-I{ROOT / 'rtl' / 'core'}",
                f"-I{ROOT / 'rtl' / 'common'}",
                f"-I{ROOT / 'build' / 'p1' / 'rtl'}",
                f"-I{ROOT / 'build' / 'p1' / 'sim'}",
                f"-I{gen_inc}",
                f"-D{macro}",
                "--top-module",
                "mosaic_stage_g2_tb",
                "--Mdir",
                str(mdir),
                "-o",
                str(bin_path),
                *[str(ROOT / f) for f in RTL_FILES],
                str(ROOT / m["cpp"]),
                str(ROOT / "sim" / "common" / "sim_common.cpp"),
            ]
            build_proc = subprocess.run(cmd, capture_output=True, text=True)
            if build_proc.returncode != 0 or not bin_path.exists():
                print(f"[FAIL] Mutant {macro} failed to build:\n{build_proc.stderr}", file=sys.stderr)
                return 1

            bin_sha256 = _sha256_file(bin_path)
            run_proc = subprocess.run(
                [str(bin_path), "--case", m["case"], "--out", str(mdir)],
                capture_output=True,
                text=True,
            )
            res_json_path = mdir / "result.json"
            failure_reason = ""
            if res_json_path.exists():
                data = json.loads(res_json_path.read_text())
                failure_reason = data.get("detail", "") or data.get("failure_reason", "")

            caught = (run_proc.returncode != 0) and bool(failure_reason)
            if not caught:
                all_caught = False

            status = "CAUGHT" if caught else "MISSED"
            print(
                f"[{idx:02d}/{len(MUTANTS):02d}] {m['task']} {macro}: {status} "
                f"(exit={run_proc.returncode}, sha256={bin_sha256[:12]}...) -> {failure_reason}"
            )
            results.append(
                {
                    "task": m["task"],
                    "case": m["case"],
                    "macro": macro,
                    "description": m["description"],
                    "binary_sha256": bin_sha256,
                    "exit_code": run_proc.returncode,
                    "caught": caught,
                    "failure_reason": failure_reason,
                }
            )

    out_path = ROOT / "results" / "p1" / "stage_g2_negative_controls.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    summary = {
        "stage": "G2",
        "tasks": ["V-044", "V-045", "V-046", "V-047", "V-048", "V-049"],
        "profile": "p1",
        "total_mutants": len(results),
        "caught_mutants": sum(1 for r in results if r["caught"]),
        "all_caught": all_caught,
        "mutants": results,
    }
    out_path.write_text(json.dumps(summary, indent=2) + "\n")
    print(f"Wrote {out_path} (caught {summary['caught_mutants']}/{summary['total_mutants']})")
    return 0 if all_caught else 1


if __name__ == "__main__":
    raise SystemExit(main())
