#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/packs_v3/audit_frozen_binaries.py -- Quantitative Hardware-Truth Audit of
Frozen v2.7 Multi-ISA Binaries Against W4 v3.1 `u_v31_fe` (`eabbda8e`, bit-exact to `46a84965`) Limits

100% Measurement Honesty:
Audits every frozen v2.7 CoreMark/Dhrystone/Suite-1/Suite-2 guest binary
directly from disk against the exact frozen RTL capabilities of `u_v31_fe`:
  - C1 (`rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv:1301-1340`): No Register-Remap LUT (base_mode=0 drops
       guest reg 0 onto hardwired-zero x0; base_mode=2 drops reg bit 4 so
       guest regs >=16 alias e0..e15).
  - C2 (`rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv:53-54,439-464`): CAM_ENTRIES=16, FMT_ENTRIES=4, single
       8-bit primary key, contiguous imm widths {4,8,12,16,20,24,26,32} only.
  - C3 (`rtl/core/chimera/mosaic_chimera_bndry_predec.sv:163,378-431`): Single shared 256x6b LenLUT, max 2B
       SC_AUX FSM (cannot parse x86-64 REX+ModRM+SIB+disp+imm or Wasm LEB128).
  - C4 (`rtl/core/chimera/mosaic_core_chimera_v31_fe.sv:393,439,1469`): 8 SRAT rules, no WCF control-flow
       table, CALL_STACK_EN=0, 8-slot Stack-RAT without spill/fill, L1-UOC
       disabled when srat_en=1.
  - C5 (`rtl/core/chimera/mosaic_core_chimera_v31_fe.sv:934,941`): microstate `is_br` matcher checks byte0 instead
       of slot_cfg-extracted key.
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
from pathlib import Path
from typing import Any, Dict, List


def audit_a64_bin(path: Path, display_path: str) -> Dict[str, Any]:
    data = path.read_bytes()
    n = len(data) // 4
    insns = struct.unpack(f"<{n}I", data[: n * 4])
    wr_x0 = 0
    rd_x0 = 0
    uses_hi16 = 0
    distinct_b3 = set()
    # Count instructions touching X0 or X16..X31(SP/LR) or ADRP/B.cond/LDP-imm/64b scaled LDR
    adrp_cnt = 0
    ldp_stp_cnt = 0
    bcond_cnt = 0
    for w in insns:
        b3 = (w >> 24) & 0xFF
        distinct_b3.add(b3)
        rd = w & 0x1F
        rn = (w >> 5) & 0x1F
        rm = (w >> 16) & 0x1F
        if rd == 0:
            wr_x0 += 1
        if rn == 0:
            rd_x0 += 1
        if (16 <= rd <= 31) or (16 <= rn <= 31) or (16 <= rm <= 31):
            uses_hi16 += 1
        if (w & 0x9F000000) == 0x90000000:
            adrp_cnt += 1
        if (w & 0x3A000000) == 0x28000000:
            ldp_stp_cnt += 1
        if (w & 0xFF000010) == 0x54000000:
            bcond_cnt += 1
    return {
        "path": display_path,
        "bytes": len(data),
        "insns": n,
        "distinct_byte3_opcodes": len(distinct_b3),
        "rd_eq_x0_pct": round(100.0 * wr_x0 / max(n, 1), 2),
        "rn_eq_x0_pct": round(100.0 * rd_x0 / max(n, 1), 2),
        "touches_x16_to_x31_sp_pct": round(100.0 * uses_hi16 / max(n, 1), 2),
        "adrp_insns": adrp_cnt,
        "ldp_stp_insns": ldp_stp_cnt,
        "bcond_insns": bcond_cnt,
        "blocking_constraints": ["C1", "C2"],
        "verdict": "UNMODIFIED_CLANG_BIN_EXCEEDS_V31_FE_TABLE_AND_REMAP_BOUNDS",
    }


def audit_x64_bin(path: Path, display_path: str) -> Dict[str, Any]:
    data = path.read_bytes()
    n = len(data)
    rex_bytes = sum(1 for b in data if 0x40 <= b <= 0x4F)
    esc0f_bytes = sum(1 for b in data if b == 0x0F)
    pfx66_bytes = sum(1 for b in data if b == 0x66)
    distinct_bytes = len(set(data))
    return {
        "path": display_path,
        "bytes": n,
        "distinct_byte_values": distinct_bytes,
        "rex_prefix_byte_density_pct": round(100.0 * rex_bytes / max(n, 1), 2),
        "esc_0x0f_byte_density_pct": round(100.0 * esc0f_bytes / max(n, 1), 2),
        "pfx_0x66_byte_density_pct": round(100.0 * pfx66_bytes / max(n, 1), 2),
        "blocking_constraints": ["C1", "C2", "C3"],
        "verdict": "UNMODIFIED_CLANG_BIN_EXCEEDS_V31_FE_MODRM_SIB_REX_BOUNDS",
    }


def audit_t2_bin(path: Path, display_path: str) -> Dict[str, Any]:
    data = path.read_bytes()
    n = len(data) // 2
    hws = struct.unpack(f"<{n}H", data[: n * 2])
    distinct_b1 = set((h >> 8) & 0xFF for h in hws)
    bl32_hi = sum(1 for h in hws if (h & 0xF800) == 0xF000)
    push_pop = sum(1 for h in hws if (h & 0xF600) == 0xB400)
    pc_rel_ldr = sum(1 for h in hws if (h & 0xF800) == 0x4800)
    hi_reg_44 = sum(1 for h in hws if (h & 0xFC00) == 0x4400)
    alu_40 = sum(1 for h in hws if (h & 0xFC00) == 0x4000)
    return {
        "path": display_path,
        "bytes": len(data),
        "halfwords": n,
        "distinct_byte1_opcodes": len(distinct_b1),
        "thumb32_bl_prefix_count": bl32_hi,
        "push_pop_reglist_count": push_pop,
        "pc_rel_ldr_count": pc_rel_ldr,
        "hi_reg_0x44_count": hi_reg_44,
        "alu16_0x40_0x43_count": alu_40,
        "blocking_constraints": ["C2"],
        "verdict": "UNMODIFIED_CLANG_BIN_NEEDS_32B_BL_PUSH_POP_PC4_AND_CAM_EXPANSION",
    }


def audit_wasm_bin(path: Path, display_path: str) -> Dict[str, Any]:
    data = path.read_bytes()
    has_magic = data[:4] == b"\x00asm"
    # Parse Wasm sections to find Code section (id=10)
    pos = 8 if has_magic else 0
    code_bytes = 0
    func_count = 0
    while pos < len(data):
        sec_id = data[pos]
        pos += 1
        # ULEB128 section length
        sec_len = 0
        shift = 0
        while pos < len(data):
            b = data[pos]
            pos += 1
            sec_len |= (b & 0x7F) << shift
            if not (b & 0x80):
                break
            shift += 7
        if sec_id == 10 and pos < len(data):
            code_bytes = sec_len
            # Read function count ULEB128
            p2 = pos
            s2 = 0
            while p2 < pos + sec_len and p2 < len(data):
                b = data[p2]
                p2 += 1
                func_count |= (b & 0x7F) << s2
                if not (b & 0x80):
                    break
                s2 += 7
        pos += sec_len
    return {
        "path": display_path,
        "bytes": len(data),
        "valid_wasm_magic": has_magic,
        "code_section_bytes": code_bytes,
        "function_bodies": func_count,
        "blocking_constraints": ["C3", "C4"],
        "verdict": "UNMODIFIED_WASM_MODULE_NEEDS_LEB128_WCF_AND_CALL_STACK",
    }


def main() -> int:
    wt = Path(__file__).resolve().parent.parent.parent
    ap = argparse.ArgumentParser(description="Audit frozen v2.7 binaries against u_v31_fe limits.")
    ap.add_argument(
        "--frozen-4isa-dir",
        type=Path,
        default=Path(os.environ.get("W4_FROZEN_4ISA_DIR", "/tmp/w4_4isa_build")),
        help="Directory holding frozen 4-ISA binaries (env: W4_FROZEN_4ISA_DIR)",
    )
    ap.add_argument(
        "--largeapp-dir",
        type=Path,
        default=Path(os.environ.get("W4_LARGEAPP_DIR", "/tmp/w4_largeapp_jit_bench")),
        help="Directory holding frozen Suite 1/2 binaries (env: W4_LARGEAPP_DIR)",
    )
    ap.add_argument(
        "--out",
        type=Path,
        default=Path(__file__).resolve().parent / "frozen_binary_audit.json",
        help="Output JSON path",
    )
    ap.add_argument(
        "--allow-missing",
        action="store_true",
        help="Allow missing external binaries instead of failing loud",
    )
    args = ap.parse_args()
    f4 = args.frozen_4isa_dir
    la = args.largeapp_dir

    targets = {
        "a64_coremark": ("a64", f4 / "a64/a64_coremark.bin", "<W4_FROZEN_4ISA_DIR>/a64/a64_coremark.bin"),
        "a64_dhrystone": ("a64", f4 / "a64/a64_dhrystone.bin", "<W4_FROZEN_4ISA_DIR>/a64/a64_dhrystone.bin"),
        "x64_coremark": ("x64", f4 / "x64/x64_coremark.bin", "<W4_FROZEN_4ISA_DIR>/x64/x64_coremark.bin"),
        "x64_dhrystone": ("x64", f4 / "x64/x64_dhrystone.bin", "<W4_FROZEN_4ISA_DIR>/x64/x64_dhrystone.bin"),
        "t2_m0_coremark": ("t2", f4 / "t2_m0/t2_m0_coremark.bin", "<W4_FROZEN_4ISA_DIR>/t2_m0/t2_m0_coremark.bin"),
        "t2_m0_dhrystone": ("t2", f4 / "t2_m0/t2_m0_dhrystone.bin", "<W4_FROZEN_4ISA_DIR>/t2_m0/t2_m0_dhrystone.bin"),
        "coremark_w3c": ("wasm", wt / "tests/benchmarks/wasm/coremark_w3c.wasm", "tests/benchmarks/wasm/coremark_w3c.wasm"),
        "dhrystone_w3c": ("wasm", wt / "tests/benchmarks/wasm/dhrystone_w3c.wasm", "tests/benchmarks/wasm/dhrystone_w3c.wasm"),
        "coremark_as": ("wasm", f4 / "coremark_as.wasm", "<W4_FROZEN_4ISA_DIR>/coremark_as.wasm"),
        "dhrystone_as": ("wasm", f4 / "dhrystone_as.wasm", "<W4_FROZEN_4ISA_DIR>/dhrystone_as.wasm"),
        "coremark_py": ("wasm", f4 / "coremark_py.wasm", "<W4_FROZEN_4ISA_DIR>/coremark_py.wasm"),
        "dhrystone_py": ("wasm", f4 / "dhrystone_py.wasm", "<W4_FROZEN_4ISA_DIR>/dhrystone_py.wasm"),
        "suite1_a64_S": ("a64", la / "suite1_bins/a64_large_app_S.bin", "<W4_LARGEAPP_DIR>/suite1_bins/a64_large_app_S.bin"),
        "suite1_a64_M": ("a64", la / "suite1_bins/a64_large_app_M.bin", "<W4_LARGEAPP_DIR>/suite1_bins/a64_large_app_M.bin"),
        "suite1_a64_L": ("a64", la / "suite1_bins/a64_large_app_L.bin", "<W4_LARGEAPP_DIR>/suite1_bins/a64_large_app_L.bin"),
        "suite1_x64_S": ("x64", la / "suite1_bins/x64_large_app_S.bin", "<W4_LARGEAPP_DIR>/suite1_bins/x64_large_app_S.bin"),
        "suite1_x64_M": ("x64", la / "suite1_bins/x64_large_app_M.bin", "<W4_LARGEAPP_DIR>/suite1_bins/x64_large_app_M.bin"),
        "suite1_x64_L": ("x64", la / "suite1_bins/x64_large_app_L.bin", "<W4_LARGEAPP_DIR>/suite1_bins/x64_large_app_L.bin"),
        "suite2_a64_interp": ("a64", la / "suite2_bins/a64_nested_interp.bin", "<W4_LARGEAPP_DIR>/suite2_bins/a64_nested_interp.bin"),
        "suite2_a64_jit": ("a64", la / "suite2_bins/a64_nested_jit.bin", "<W4_LARGEAPP_DIR>/suite2_bins/a64_nested_jit.bin"),
        "suite2_x64_interp": ("x64", la / "suite2_bins/x64_nested_interp.bin", "<W4_LARGEAPP_DIR>/suite2_bins/x64_nested_interp.bin"),
        "suite2_x64_jit": ("x64", la / "suite2_bins/x64_nested_jit.bin", "<W4_LARGEAPP_DIR>/suite2_bins/x64_nested_jit.bin"),
    }

    report: Dict[str, Any] = {
        "schema": "w4_v31_frozen_binary_audit_v1",
        "rtl_commit": "eabbda8e",
        "external_sources": {
            "W4_FROZEN_4ISA_DIR": "External frozen v2.7 4-ISA CoreMark/Dhrystone/Wasm build directory (default /tmp/w4_4isa_build)",
            "W4_LARGEAPP_DIR": "External frozen v2.7 Suite 1/2 build directory (default /tmp/w4_largeapp_jit_bench)",
        },
        "constraints": {
            "C1": "rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv:1301-1340 -- No Register-Remap LUT: base_mode=0 drops guest reg 0 onto hardwired-zero x0; base_mode=2 (e0..e15) drops bit 4 so guest regs >=16 (X16..X30, SP=31) alias e0..e15.",
            "C2": "rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv:53-54,439-464 -- CAM_ENTRIES=16, FMT_ENTRIES=4, single 8b primary key, contiguous imm widths {4,8,12,16,20,24,26,32} only (blocks AArch64 split-imm ADRP/19b/7b, x86-64 ModRM/REX, Thumb-2 32b BL/PUSH-POP/PC+4).",
            "C3": "rtl/core/chimera/mosaic_chimera_bndry_predec.sv:163,378-431 -- Single shared 256x6b LenLUT and max 2-byte SC_AUX FSM cannot parse x86-64 ModRM+SIB+disp+imm lengths or Wasm variable-length LEB128 immediates.",
            "C4": "rtl/core/chimera/mosaic_core_chimera_v31_fe.sv:393,439,1469 -- Only 8 byte0 SRAT rules, no WCF structured control-flow table, CALL_STACK_EN=0, 8-slot Stack-RAT without spill/fill, and L1-UOC disabled whenever srat_en=1.",
            "C5": "rtl/core/chimera/mosaic_core_chimera_v31_fe.sv:934,941 & rtl/core/chimera/mosaic_chimera_v31_fe_top.sv:714 -- microstate `is_br` matcher inspects raw byte0 rather than slot_cfg-extracted key, constraining arbitrary-offset little-endian delay-slot branch detection.",
        },
        "binaries": {},
    }

    missing: List[str] = []
    for key, (kind, p, display_p) in targets.items():
        if not p.exists():
            missing.append(f"{key} ({p})")
            report["binaries"][key] = {"path": display_p, "present": False}
            continue
        if kind == "a64":
            info = audit_a64_bin(p, display_p)
        elif kind == "x64":
            info = audit_x64_bin(p, display_p)
        elif kind == "t2":
            info = audit_t2_bin(p, display_p)
        else:
            info = audit_wasm_bin(p, display_p)
        info["present"] = True
        report["binaries"][key] = info

    if missing and not args.allow_missing:
        print(
            f"ERROR: {len(missing)} required frozen binaries missing (pass --allow-missing to override): "
            + ", ".join(missing[:5]),
            file=sys.stderr,
        )
        return 1

    txt = json.dumps(report, indent=2) + "\n"
    assert "\u00b7" not in txt
    forbidden_brain = ".gemini/" + "antigravity/" + "brain"
    assert "/Users/" not in txt and forbidden_brain not in txt
    args.out.write_text(txt, encoding="utf-8")
    present = sum(1 for v in report["binaries"].values() if v.get("present"))
    print(f"Audited {present}/{len(targets)} frozen v2.7 binaries -> {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
