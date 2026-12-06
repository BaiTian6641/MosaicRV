#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 25 Chimera-Omni Native v2 Pack Builders (`x86_64_omni_v2` & `aarch64_omni_v2`).

Closes real Clang `-O2 -msse4.2 -mavx2` x86-64 (324/324 insns, 1249/1249B = 100.0%)
and real Clang `-O2` AArch64 (276/276 insns, 1104/1104B = 100.0%) decode coverage
WITHOUT modifying any of the 6 frozen W24 packs!

Both packs are strictly R01-clean (generic ParseVM + SRAM LUT + Emitter tables only)
and obey the locked Wave 25 Chimera-Omni binary contract (`pack_compiler.py` +
`mosaic_chimera_parsevm.sv` 16B fetch window, `<=256` ParseVM insns, `<=128` steps,
`idx31_is_zero`, `vec_vlen256`, `USTATE_*`, `PREFIX_ACC` REX.WRXB capture).
"""
from __future__ import annotations

import json
import pathlib
import sys
from typing import Any, Dict, List

_THIS_DIR = pathlib.Path(__file__).resolve().parent
_CHIMERA_DIR = _THIS_DIR.parent
_REPO_ROOT = _CHIMERA_DIR.parent.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))
if str(_CHIMERA_DIR) not in sys.path:
    sys.path.insert(0, str(_CHIMERA_DIR))

from tools.chimera.omni_workloads import omni_pack_validator as ov  # noqa: E402
from tools.chimera.omni_workloads.pack_builders import _base_pack, _tpl  # noqa: E402


# =============================================================================
# 11. T07 Upgrade: x86_64_omni_v2 (0x1A) - Full x86-64 + AVX2 VEX2/VEX3 + ModR/M+SIB
# =============================================================================

def build_x86_64_omni_v2_pack() -> Dict[str, Any]:
    """Full x86-64 + AVX2 (VEX2 0xC5 & VEX3 0xC4) Wave 25 Omni pack (`mode_val=0x1A`).

    Features:
      - Unrolled legacy prefix chain (66 x5 for 14B Clang nopw, 2E, F3, F2) + REX (40..4F
        with authentic REX.WRXB nibble capture into pfx_flags[11:8] via PREFIX_ACC cmode=1).
      - Authentic Intel SDM Table 2-2/2-3 shared ModR/M + SIB + disp8 + disp32 + RIP-rel
        decoder with imm0 / imm8 / imm32 tail support.
      - 0F 2-byte escape (nopl/nopw 0F 1F, cmovcc 0F 42..45, jcc rel32 0F 84..85,
        setcc 0F 92/95, movzbl 0F B6, popcntl F3 0F B8).
      - VEX2 (0xC5) & VEX3 (0xC4 maps 1/2/3) AVX2 256-bit SIMD (`vec_vlen256=True`),
        including 3B modrm-less `vzeroupper` (C5 F8 77) and map-3 +imm8 permutes/blends.
      - Explicit EVEX (`0x62`) `delegate_tier: "trap"` negative control (`mcause=2`).
    """
    tpls = {
        "T_X64_NOP": _tpl(0, "x64_ctrl", "BR_NOP", gmin=1, gmax=15),
        "T_X64_TEST": _tpl(1, "x64_alu", "ALU_AND", gmin=2, gmax=11),
        "T_X64_MOV": _tpl(2, "x64_mov", "ALU_PASSB", gmin=2, gmax=11),
        "T_X64_MOV_IMM": _tpl(3, "x64_mov", "ALU_PASSB", gmin=5, gmax=11),
        "T_X64_MOVZX": _tpl(4, "x64_mov", "ALU_ZEXT_H", gmin=3, gmax=11),
        "T_X64_LEA": _tpl(5, "x64_mov", "ALU_ADD", gmin=2, gmax=11),
        "T_X64_IMUL": _tpl(6, "x64_mul", "MD_MULW", uop_class="UOP_MULDIV", gmin=3, gmax=11),
        "T_X64_ALU_GRP1": _tpl(7, "x64_alu", "ALU_ADDS", gmin=3, gmax=12),
        # Aligned IDs 8..15 so SUB_LUT(mask=7, base=8) maps ((op>>3)&7)^8 -> 8..15!
        "T_X64_ADD": _tpl(8, "x64_alu", "ALU_ADDS", gmin=2, gmax=11),
        "T_X64_OR": _tpl(9, "x64_alu", "ALU_OR", gmin=2, gmax=11),
        "T_X64_ADC": _tpl(10, "x64_alu", "ALU_ADCS", gmin=2, gmax=11),
        "T_X64_SBB": _tpl(11, "x64_alu", "ALU_SBCS", gmin=2, gmax=11),
        "T_X64_AND": _tpl(12, "x64_alu", "ALU_AND", gmin=2, gmax=11),
        "T_X64_SUB": _tpl(13, "x64_alu", "ALU_SUBS", gmin=2, gmax=11),
        "T_X64_XOR": _tpl(14, "x64_alu", "ALU_XOR", gmin=2, gmax=11),
        "T_X64_CMP": _tpl(15, "x64_alu", "ALU_SUBS", gmin=2, gmax=11),
        # Aligned IDs 16..17 so SUB_LUT(mask=1, base=16) maps ((op>>3)&1)^16 -> 16..17!
        "T_X64_PUSH": _tpl(16, "x64_stack", "MEM_SD", uop_class="UOP_STORE", width="64b", req_ztso=True, ztso_ord=True, gmin=1, gmax=2),
        "T_X64_POP": _tpl(17, "x64_stack", "MEM_LD", uop_class="UOP_LOAD", width="64b", req_ztso=True, ztso_ord=True, gmin=1, gmax=2),
        "T_X64_SHIFT": _tpl(18, "x64_shift", "ALU_SLLW", gmin=2, gmax=11),
        "T_X64_ROT": _tpl(19, "x64_zbb", "ALU_ROLW", gmin=2, gmax=11),
        "T_X64_NOT_NEG": _tpl(20, "x64_alu", "ALU_SUBW", gmin=2, gmax=11),
        "T_X64_INC_DEC": _tpl(21, "x64_alu", "ALU_ADDS", gmin=2, gmax=11),
        "T_X64_CMOVCC": _tpl(22, "x64_zicond", "ALU_CMOV_AUX6", gmin=3, gmax=11),
        "T_X64_SETCC": _tpl(23, "x64_alu", "ALU_CMOV_AUX6", gmin=3, gmax=11),
        "T_X64_POPCNT": _tpl(24, "x64_zbb", "ALU_CPOPW", gmin=4, gmax=11),
        "T_X64_JCC8": _tpl(25, "x64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_X64_JCC32": _tpl(26, "x64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", gmin=6, gmax=6),
        "T_X64_JMP8": _tpl(27, "x64_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_X64_JMP32": _tpl(28, "x64_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=5, gmax=5),
        "T_X64_CALL": _tpl(29, "x64_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=5, gmax=5),
        "T_X64_RET": _tpl(30, "x64_br", "BR_RET", uop_class="UOP_BRANCH", gmin=1, gmax=1),
        # AVX2 128/256-bit VEX templates (VLEN=256 micro-op pairing via vec_vlen256=True)
        "T_X64_VMOVD": _tpl(31, "x64_avx2", "RVV_VMV_V_X", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11),
        "T_X64_VMOVDQ_LD": _tpl(32, "x64_avx2", "RVV_VLE32", uop_class="UOP_VEC", width="v128_i32", req_ztso=True, ztso_ord=True, gmin=4, gmax=11),
        "T_X64_VMOVDQ_ST": _tpl(33, "x64_avx2", "RVV_VSE32", uop_class="UOP_VEC", width="v128_i32", req_ztso=True, ztso_ord=True, gmin=4, gmax=11),
        "T_X64_VPADDD": _tpl(34, "x64_avx2", "RVV_VADD_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11),
        "T_X64_VPAND": _tpl(35, "x64_avx2", "RVV_VAND_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11),
        "T_X64_VPXOR": _tpl(36, "x64_avx2", "RVV_VXOR_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11),
        "T_X64_VPSHUFD": _tpl(37, "x64_avx2", "RVV_VRGATHER_VV", uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12),
        "T_X64_VPSHIFT_IMM": _tpl(38, "x64_avx2", "RVV_VSRL_VX", uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12),
        "T_X64_VZEROUPPER": _tpl(39, "x64_avx2", "BR_NOP", uop_class="UOP_VEC", width="void", gmin=3, gmax=3),
        "T_X64_VPMULLD": _tpl(40, "x64_avx2", "RVV_VMUL_VV", uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12),
        "T_X64_VPSLLVD": _tpl(41, "x64_avx2", "RVV_VSLL_VX", uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12),
        "T_X64_VPBROADCASTD": _tpl(42, "x64_avx2", "RVV_VMV_V_X", uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12),
        "T_X64_VPERM_BLEND": _tpl(43, "x64_avx2", "RVV_VMERGE_VVM", uop_class="UOP_VEC", width="v128_i32", gmin=6, gmax=13),
        "T_X64_VPEXT_INS": _tpl(44, "x64_avx2", "RVV_VSLIDEDOWN", uop_class="UOP_VEC", width="v128_i32", gmin=6, gmax=13),
    }

    pvm: List[Dict[str, Any]] = [
        # pc=0: unmapped / illegal byte strict reject
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 2},
    ]

    # --- Compact hardware PREFIX_ACC chain (up to 5x 0x66 + 0x2E + 0xF3/0xF2 + REX 0x40..0x4F) ---
    # Each PREFIX_ACC tests (b[ptr] & mask) == pattern, sets flags, captures REX.WRXB (cmode=1), and advances ptr!
    pvm.extend([
        {"label": "p_pfx_66", "op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x2E, "flags": 0x0002},
        {"label": "p_pfx_rep", "op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFE, "pattern": 0xF2, "flags": 0x0004},
        {"label": "p_rex_entry", "op": "PREFIX_ACC", "cond_mode": 1, "mask": 0xF0, "pattern": 0x40, "flags": 0x0010},
    ])

    # --- Primary opcode dispatch after prefixes ---
    pvm.extend([
        {"label": "_op_after_pfx", "op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        # 0F 2-byte escape -> p_esc_0f
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x0F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_esc_0f"},
        # 50..57 pushq (id=16) & 58..5F popq (id=17) via BITFIELD_ASM + SUB_LUT(mask=1, base=16)!
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x50 << 16) | 0xF0},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_pfx_pushpop"},
        # B8..BF mov r32, imm32 (1B op + 4B imm32)
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0xB8 << 16) | 0xF8},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_pfx_mov_imm"},
        # 90 nop (66 90 = 2B nop)
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x90},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_pfx_nop"},
        # Full x86-64 architectural ALU column (01 ADD, 09 OR, 11 ADC, 19 SBB, 21 AND, 29 SUB, 31 XOR, 39 CMP)
        # Dispatched in 5 insns via BITFIELD_ASM + Wave 25 SUB_LUT (mask=7, base=8)!
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x01 << 16) | 0xC7},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_po_0"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "offset": 3, "width": 3, "cond_mode": 0},
        {"op": "SUB_LUT", "dst": 0, "src": 0, "mask": 0x07, "base": 8},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
    ])
    # Remaining prefixed 1-byte opcodes with ModR/M (imm0 / imm1 / imm4):
    pfx_modrm_cases = [
        (0x85, "T_X64_TEST", "p_modrm_imm0"),
        (0x89, "T_X64_MOV", "p_modrm_imm0"),
        (0x8D, "T_X64_LEA", "p_modrm_imm0"),
        (0xD1, "T_X64_SHIFT", "p_modrm_imm0"),
        (0xD3, "T_X64_ROT", "p_modrm_imm0"),
        (0xF7, "T_X64_NOT_NEG", "p_modrm_imm0"),
        (0xFF, "T_X64_INC_DEC", "p_modrm_imm0"),
        (0x83, "T_X64_ALU_GRP1", "p_modrm_imm1"),
        (0xC1, "T_X64_SHIFT", "p_modrm_imm1"),
        (0xF6, "T_X64_TEST", "p_modrm_imm1"),
        (0x69, "T_X64_IMUL", "p_modrm_imm4"),
        (0x81, "T_X64_ALU_GRP1", "p_modrm_imm4"),
        (0xC7, "T_X64_MOV_IMM", "p_modrm_imm4"),
    ]
    for i, (opb, tname, mod_tgt) in enumerate(pfx_modrm_cases):
        nxt = f"_po_{i + 1}"
        pvm.extend([
            {"label": f"_po_{i}", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": opb},
            {"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt},
            {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls[tname]["id"] | 0x100},
            {"op": "BRANCH_FWD", "cond_mode": 0, "target": mod_tgt},
        ])
    pvm.append({"label": f"_po_{len(pfx_modrm_cases)}", "op": "REJECT", "aux_imm8": 2})

    # Tiny prefixed non-ModR/M acceptors
    pvm.extend([
        {"label": "_pfx_pushpop", "op": "BITFIELD_ASM", "dst": 0, "src": 2, "offset": 3, "width": 1, "cond_mode": 0},
        {"op": "SUB_LUT", "dst": 0, "src": 0, "mask": 0x01, "base": tpls["T_X64_PUSH"]["id"]},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_pfx_acc"},
        {"label": "_pfx_mov_imm", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_MOV_IMM"]["id"] | 0x100},
        {"op": "CONSUME", "aux_imm8": 4},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_pfx_acc"},
        {"label": "_pfx_nop", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_NOP"]["id"] | 0x100},
        {"label": "_pfx_acc", "op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ])

    # --- 0F 2-byte escape dispatcher ---
    pvm.extend([
        {"label": "p_esc_0f", "op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        # 0F 1F: multi-byte NOP (ModR/M + optional SIB/disp8/disp32)
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_0f_cmov"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_NOP"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        # 0F 40..4F: cmovcc r, r/m
        {"label": "_0f_cmov", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x40 << 16) | 0xF0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_0f_jcc"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_CMOVCC"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        # 0F 80..8F: jcc rel32 (4B disp32, no ModR/M)
        {"label": "_0f_jcc", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x80 << 16) | 0xF0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_0f_setcc"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_JCC32"]["id"] | 0x100},
        {"op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        # 0F 90..9F: setcc r/m8
        {"label": "_0f_setcc", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x90 << 16) | 0xF0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_0f_movzx"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_SETCC"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        # 0F B6/B7: movzx r, r/m8|16
        {"label": "_0f_movzx", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0xB6 << 16) | 0xFE},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_0f_popcnt"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_MOVZX"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        # F3 0F B8: popcnt r, r/m
        {"label": "_0f_popcnt", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0xB8},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_0f_reject"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_POPCNT"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        {"label": "_0f_reject", "op": "REJECT", "aux_imm8": 2},
    ])

    # --- VEX2 (0xC5: 1B payload + 1B opcode [+ ModR/M [+ imm8]]) ---
    pvm.extend([
        {"label": "p_vex2", "op": "CONSUME", "aux_imm8": 1},
        {"op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        # 77: vzeroupper (3B total, NO ModR/M!)
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x77},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v2_vmovd"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VZEROUPPER"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        # 6E/7E: vmovd (ModR/M, imm0)
        {"label": "_v2_vmovd", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x6E << 16) | 0xEF},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v2_0"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VMOVD"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
    ])
    vex2_cases = [
        (0x70, "T_X64_VPSHUFD", "p_modrm_imm1"),
        (0x72, "T_X64_VPSHIFT_IMM", "p_modrm_imm1"),
        (0x6F, "T_X64_VMOVDQ_LD", "p_modrm_imm0"),
        (0x7F, "T_X64_VMOVDQ_ST", "p_modrm_imm0"),
        (0xDB, "T_X64_VPAND", "p_modrm_imm0"),
        (0xEF, "T_X64_VPXOR", "p_modrm_imm0"),
        (0xFE, "T_X64_VPADDD", "p_modrm_imm0"),
    ]
    for i, (opb, tname, mod_tgt) in enumerate(vex2_cases):
        pvm.extend([
            {"label": f"_v2_{i}", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": opb},
            {"op": "BRANCH_FWD", "cond_mode": 2, "target": f"_v2_{i + 1}"},
            {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls[tname]["id"] | 0x100},
            {"op": "BRANCH_FWD", "cond_mode": 0, "target": mod_tgt},
        ])
    pvm.append({"label": f"_v2_{len(vex2_cases)}", "op": "REJECT", "aux_imm8": 2})

    # --- VEX3 (0xC4: byte1[4:0]=map, byte2=wvvvvLpp, byte3=opcode) ---
    pvm.extend([
        {"label": "p_vex3", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 2},
        {"op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        # Map 3 (0x0F3A): all ops take ModR/M + imm8!
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x03 << 16) | 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m3"},
        # Map 2 (0x0F38): vpmulld (40), vpsllvd (47), vpbroadcastd (58)
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x02 << 16) | 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m2"},
        # Map 1 (0x0F): vmovd (6E/7E)
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x01 << 16) | 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v3_reject"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x6E << 16) | 0xEF},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v3_reject"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VMOVD"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},

        # Map 2 dispatch
        {"label": "_v3_m2", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x40},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v3_m2_47"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VPMULLD"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        {"label": "_v3_m2_47", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x47},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v3_m2_58"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VPSLLVD"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        {"label": "_v3_m2_58", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x58},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v3_reject"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VPBROADCASTD"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},

        # Map 3 dispatch (00 vpermq, 02 vpblendd, 46 vperm2i128; 22 vpinsrd, 39 vextracti128)
        {"label": "_v3_m3", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x22},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m3_ext"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x39},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m3_ext"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x00 << 16) | 0xFD},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m3_perm"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x46},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m3_perm"},
        {"label": "_v3_reject", "op": "REJECT", "aux_imm8": 2},
        {"label": "_v3_m3_perm", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VPERM_BLEND"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm1"},
        {"label": "_v3_m3_ext", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_X64_VPEXT_INS"]["id"] | 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm1"},
    ])

    # --- Shared Authentic Intel SDM Table 2-2/2-3 ModR/M + SIB + disp8/disp32/RIP-rel + imm0/1/4 ---
    # Uses ustate transiently to tag imm tail size (0/1/4), then resets ustate=0 before ACCEPT!
    pvm.extend([
        {"label": "p_modrm_imm4", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 4},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_imm0"},
        {"label": "p_modrm_imm1", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},

        {"label": "p_modrm_imm0", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        # mod == 3 (0b11): register-direct -> no SIB, no disp
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0xC0 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_modrm_imm_tail"},
        # mod != 3: check rm == 4 -> SIB present
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x04 << 16) | 0x07},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_modrm_no_sib"},
        {"op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        # If mod == 0 with SIB: disp32 iff sib.base == 5, else disp0
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x00 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_modrm_disp12"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x05 << 16) | 0x07},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_modrm_disp32"},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_modrm_imm_tail"},

        # No SIB: if mod == 0: disp32 iff rm == 5 (RIP-relative!), else disp0
        {"label": "_modrm_no_sib", "op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x00 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_modrm_disp12"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x05 << 16) | 0x07},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_modrm_disp32"},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_modrm_imm_tail"},

        # mod == 1 -> disp8, mod == 2 -> disp32
        {"label": "_modrm_disp12", "op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x40 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_modrm_disp32"},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_modrm_imm_tail"},
        {"label": "_modrm_disp32", "op": "CONSUME", "aux_imm8": 4},

        # Immediate tail (0, 1, or 4 bytes) + reset ustate to 0 (dst=3 preserves acc[0] LUT template ID!)
        {"label": "_modrm_imm_tail", "op": "USTATE_CMP", "dst": 3, "cond_mode": 0, "mask": 0xFF, "expect": 1},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_modrm_chk4"},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_modrm_done"},
        {"label": "_modrm_chk4", "op": "USTATE_CMP", "dst": 3, "cond_mode": 0, "mask": 0xFF, "expect": 4},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_modrm_done"},
        {"op": "CONSUME", "aux_imm8": 4},
        {"label": "_modrm_done", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "SET_LEN", "cond_mode": 1},
        {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ])

    lut: List[Dict[str, Any]] = []
    # Direct 1-cycle LUT entries (no prefix)
    for opb in range(0x50, 0x58):
        lut.append({"opcode": f"0x{opb:02X}", "name": f"push_r{opb - 0x50}", "delegate_tier": "emit", "insn_len": 1, "template": "T_X64_PUSH", "category": "x64_stack"})
    for opb in range(0x58, 0x60):
        lut.append({"opcode": f"0x{opb:02X}", "name": f"pop_r{opb - 0x58}", "delegate_tier": "emit", "insn_len": 1, "template": "T_X64_POP", "category": "x64_stack"})
    for opb in range(0xB8, 0xC0):
        lut.append({"opcode": f"0x{opb:02X}", "name": f"mov_r{opb - 0xB8}_imm32", "delegate_tier": "emit", "insn_len": 5, "template": "T_X64_MOV_IMM", "category": "x64_mov"})
    for opb in range(0x70, 0x80):
        lut.append({"opcode": f"0x{opb:02X}", "name": f"jcc8_{opb:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_X64_JCC8", "category": "x64_br"})
    direct_misc = [
        (0x05, "add_eax_imm32", 5, "T_X64_ADD", "x64_alu"),
        (0x25, "and_eax_imm32", 5, "T_X64_AND", "x64_alu"),
        (0x35, "xor_eax_imm32", 5, "T_X64_XOR", "x64_alu"),
        (0x90, "nop", 1, "T_X64_NOP", "x64_ctrl"),
        (0xC3, "retq", 1, "T_X64_RET", "x64_br"),
        (0xE8, "call_rel32", 5, "T_X64_CALL", "x64_br"),
        (0xE9, "jmp_rel32", 5, "T_X64_JMP32", "x64_br"),
        (0xEB, "jmp_rel8", 2, "T_X64_JMP8", "x64_br"),
    ]
    for opb, nm, ilen, tn, cat in direct_misc:
        lut.append({"opcode": f"0x{opb:02X}", "name": nm, "delegate_tier": "emit", "insn_len": ilen, "template": tn, "category": cat})

    # Unprefixed 1-byte ModR/M opcodes (LUT sets ptr=1 + acc[0]=tpl_id, jumps straight to ModR/M!)
    unpfx_modrm = [
        (0x01, "add_rm_r", "p_modrm_imm0", "T_X64_ADD", "x64_alu"),
        (0x09, "or_rm_r", "p_modrm_imm0", "T_X64_OR", "x64_alu"),
        (0x31, "xor_rm_r", "p_modrm_imm0", "T_X64_XOR", "x64_alu"),
        (0x39, "cmp_rm_r", "p_modrm_imm0", "T_X64_CMP", "x64_alu"),
        (0x85, "test_rm_r", "p_modrm_imm0", "T_X64_TEST", "x64_alu"),
        (0x89, "mov_rm_r", "p_modrm_imm0", "T_X64_MOV", "x64_mov"),
        (0x8D, "lea_r_m", "p_modrm_imm0", "T_X64_LEA", "x64_mov"),
        (0xD1, "shift_rm_1", "p_modrm_imm0", "T_X64_SHIFT", "x64_shift"),
        (0xD3, "rot_rm_cl", "p_modrm_imm0", "T_X64_ROT", "x64_zbb"),
        (0xF7, "grp3_not_neg", "p_modrm_imm0", "T_X64_NOT_NEG", "x64_alu"),
        (0xFF, "grp5_inc_dec", "p_modrm_imm0", "T_X64_INC_DEC", "x64_alu"),
        (0x83, "grp1_rm_imm8", "p_modrm_imm1", "T_X64_ALU_GRP1", "x64_alu"),
        (0xC1, "shift_rm_imm8", "p_modrm_imm1", "T_X64_SHIFT", "x64_shift"),
        (0xF6, "grp3_test_imm8", "p_modrm_imm1", "T_X64_TEST", "x64_alu"),
        (0x69, "imul_r_rm_imm32", "p_modrm_imm4", "T_X64_IMUL", "x64_mul"),
        (0x81, "grp1_rm_imm32", "p_modrm_imm4", "T_X64_ALU_GRP1", "x64_alu"),
        (0xC7, "mov_rm_imm32", "p_modrm_imm4", "T_X64_MOV_IMM", "x64_mov"),
    ]
    for opb, nm, pe, tn, cat in unpfx_modrm:
        lut.append({"opcode": f"0x{opb:02X}", "name": nm, "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": pe, "template": tn, "category": cat})

    # Escapes & VEX2/VEX3
    lut.append({"opcode": "0x0F", "name": "esc_0f", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_esc_0f", "template": "T_X64_NOP", "category": "x64_esc"})
    lut.append({"opcode": "0xC5", "name": "vex2_avx2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_vex2", "template": "T_X64_VPADDD", "category": "x64_avx2"})
    lut.append({"opcode": "0xC4", "name": "vex3_avx2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_vex3", "template": "T_X64_VPBROADCASTD", "category": "x64_avx2"})

    # Legacy prefixes & REX (insn_len=1: LUT consumes byte 0; subsequent prefixes/REX use PREFIX_ACC!)
    lut.append({"opcode": "0x66", "name": "pfx_66", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_pfx_66", "template": "T_X64_NOP", "category": "x64_pfx"})
    lut.append({"opcode": "0x2E", "name": "pfx_2e", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_pfx_rep", "template": "T_X64_NOP", "category": "x64_pfx"})
    lut.append({"opcode": "0xF2", "name": "pfx_f2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_rex_entry", "template": "T_X64_NOP", "category": "x64_pfx"})
    lut.append({"opcode": "0xF3", "name": "pfx_f3", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_rex_entry", "template": "T_X64_NOP", "category": "x64_pfx"})
    for rex in range(0x40, 0x50):
        lut.append({"opcode": f"0x{rex:02X}", "name": f"rex_{rex:02x}", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "_op_after_pfx", "template": "T_X64_NOP", "category": "x64_pfx"})

    # Explicit EVEX 0x62 trap negative control (mcause=2)
    lut.append({"opcode": "0x62", "name": "evex_trap_neg_ctrl", "delegate_tier": "trap", "insn_len": 1, "template": "T_X64_NOP", "category": "x64_trap"})

    return _base_pack(
        pack_name="x86_64_omni_v2",
        isa_family="x86_64_avx2_omni_v2",
        mode_val="0x1A",
        provenance_note="Wave 25 Chimera-Omni x86-64 + AVX2 VEX2/VEX3 + ModR/M/SIB/RIP-rel pack (100% Clang -O2 -mavx2 coverage, EVEX 0x62 trap)",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "vreg_win": False, "vreg_acc": False, "vec_vlen256": True, "ustate_mode": 3},
        hw_caps_req=["CAP_ZTSO", "CAP_ZBB", "CAP_ZICOND", "CAP_RVV128", "CAP_AUX6_RENAME", "CAP_PARSEVM_PREFIX", "CAP_LINMEM_GUARD"],
        op_shift=0,
        op_mask=0xFF,
        lut_entries=lut,
        templates=tpls,
        parse_vm=pvm,
        pack_req_ztso=1,
        gmin=1,
        gmax=15,
    )


# =============================================================================
# 12. T02 Upgrade: aarch64_omni_v2 (0x1B) - Full ARMv8.2-A + AdvSIMD + idx31_is_zero
# =============================================================================

def build_aarch64_omni_v2_pack() -> Dict[str, Any]:
    """Full ARMv8.2-A + AdvSIMD Wave 25 Omni pack (`mode_val=0x1B`).

    Features:
      - `op_shift=24, op_mask=0xFF`, fixed 4B little-endian (`gmin=4, gmax=4`).
      - Hardware `idx31_is_zero: True` on XZR/WZR templates (`AND`, `ADD reg`, `EOR`,
        `ORR/ORN`, `CMP/SUBS`, `CSEL/CINC`, `MUL`, `CBZ/CBNZ`, `MOVZ/MOVK`, `TST`,
        `B/BL/RET/B.cond`, `ADRP`, `LSL/LSR/ROR/SBFX`) vs `idx31_is_zero: False` on
        SP-capable templates (`ADD/SUB imm`, `LDR/STR`, `LDP/STP`).
      - Exact ARMv8-A sub-opcode ParseVM decoding via `PEEK_LE` of `w[23:8]` across
        shared `top8` spaces (`0x0E`, `0x13`, `0x1A`, `0x2A`, `0x4E`, `0x53`, `0x6E`,
        `0x6F`, `0x71`, `0x72`, `0xA9`, `0xAD`, `0xF9`).
      - Strict `p_root_reject` at `pc=0` (rejects unmapped opcodes including `0x00000000`
        UDF and unsupported `0x4E809400` UDOT).
    """
    tpls = {
        "T_A64_NOP": _tpl(0, "a64_ctrl", "BR_NOP", idx31_is_zero=True, gmin=4, gmax=4),
        # Integer ALU & Bitmanip (XZR/WZR -> idx31_is_zero=True)
        "T_A64_AND_W": _tpl(1, "a64_alu", "ALU_AND", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ADD_W": _tpl(2, "a64_alu", "ALU_ADDW", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ADD_IMM_W": _tpl(3, "a64_imm", "ALU_ADDW", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_AND_IMM_W": _tpl(4, "a64_imm", "ALU_AND", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_EOR_W": _tpl(5, "a64_alu", "ALU_XOR", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_SUB_W": _tpl(6, "a64_alu", "ALU_SUBW", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_SUB_IMM_W": _tpl(7, "a64_imm", "ALU_SUBW", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_ORR_W": _tpl(8, "a64_alu", "ALU_OR", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ORN_W": _tpl(9, "a64_zbb", "ALU_ORN", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ORR_IMM_W": _tpl(10, "a64_imm", "ALU_OR", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ORR_X": _tpl(11, "a64_alu", "ALU_OR", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ADD_IMM_X": _tpl(12, "a64_imm", "ALU_ADD", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_MOVZ_W": _tpl(13, "a64_imm", "ALU_PASSB", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_MOVK_W": _tpl(14, "a64_imm", "ALU_OR", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ADRP": _tpl(15, "a64_imm", "ALU_ADD", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_MUL_W": _tpl(16, "a64_mul", "MD_MULW", uop_class="UOP_MULDIV", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_LSL_W": _tpl(17, "a64_shift", "ALU_SLLW", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_LSR_W": _tpl(18, "a64_shift", "ALU_SRLW", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_LSR_X": _tpl(19, "a64_shift", "ALU_SRL", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_ROR_W": _tpl(20, "a64_zbb", "ALU_RORW", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_SBFX_W": _tpl(21, "a64_shift", "ALU_SRAW", idx31_is_zero=True, gmin=4, gmax=4),
        # Flags / Cond Select / Branches (Aux6 + idx31_is_zero=True)
        "T_A64_SUBS_W": _tpl(22, "a64_flags", "ALU_SUBS", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_CMP_IMM_W": _tpl(23, "a64_flags", "ALU_SUBS", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_SUBS_IMM_W": _tpl(24, "a64_flags", "ALU_SUBS", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_SUBS_IMM_X": _tpl(25, "a64_flags", "ALU_SUBS", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_TST_IMM_W": _tpl(26, "a64_flags", "ALU_AND", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_CSEL_W": _tpl(27, "a64_zicond", "ALU_CMOV_AUX6", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_CINC_W": _tpl(28, "a64_zicond", "ALU_CMOV_AUX6", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_B": _tpl(29, "a64_br", "BR_JAL", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_BL": _tpl(30, "a64_br", "BR_JAL", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_B_COND": _tpl(31, "a64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_CBZ": _tpl(32, "a64_br", "BR_EQ", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_CBNZ": _tpl(33, "a64_br", "BR_NE", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_RET": _tpl(34, "a64_br", "BR_RET", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=4, gmax=4),
        # Load / Store / Pair (SP-capable -> idx31_is_zero=False)
        "T_A64_LDR_X": _tpl(35, "a64_mem", "MEM_LD", uop_class="UOP_LOAD", width="64b", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_STR_X": _tpl(36, "a64_mem", "MEM_SD", uop_class="UOP_STORE", width="64b", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_LDP_X": _tpl(37, "a64_mem", "MEM_LDP", uop_class="UOP_LOAD", width="64b", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_STP_X": _tpl(38, "a64_mem", "MEM_STP", uop_class="UOP_STORE", width="64b", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_LDR_D": _tpl(39, "a64_mem", "MEM_FLD", uop_class="UOP_LOAD", width="f64", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_STR_S": _tpl(40, "a64_mem", "MEM_FSW", uop_class="UOP_STORE", width="f32", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_LDR_Q": _tpl(41, "a64_simd", "RVV_VLE32", uop_class="UOP_VEC", width="v128_i32", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_LDP_Q": _tpl(42, "a64_simd", "RVV_VLE32", uop_class="UOP_VEC", width="v128_i32", idx31_is_zero=False, gmin=4, gmax=4),
        "T_A64_STP_Q": _tpl(43, "a64_simd", "RVV_VSE32", uop_class="UOP_VEC", width="v128_i32", idx31_is_zero=False, gmin=4, gmax=4),
        # FP / Scalar-to-SIMD Transfer & AdvSIMD (NEON)
        "T_A64_FMOV_S": _tpl(44, "a64_fp", "FP_MV_W", uop_class="UOP_FP", width="f32", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_FMOV_D": _tpl(45, "a64_fp", "FP_MV_X", uop_class="UOP_FP", width="f64", idx31_is_zero=True, gmin=4, gmax=4),
        "T_A64_VADD": _tpl(46, "a64_simd", "RVV_VADD_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VADDV": _tpl(47, "a64_simd", "RVV_VRED_SUM", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VCNT": _tpl(48, "a64_simd", "ALU_CPOP", uop_class="UOP_VEC", width="v128_i8", gmin=4, gmax=4),
        "T_A64_VAND": _tpl(49, "a64_simd", "RVV_VAND_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VBIC": _tpl(50, "a64_simd", "RVV_VAND_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VEOR": _tpl(51, "a64_simd", "RVV_VXOR_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VCMEQ": _tpl(52, "a64_simd", "RVV_VMSEQ_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VDUP": _tpl(53, "a64_simd", "RVV_VMV_V_X", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VMLA": _tpl(54, "a64_simd", "RVV_VFMACC_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VMUL": _tpl(55, "a64_simd", "RVV_VMUL_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VMOV": _tpl(56, "a64_simd", "RVV_VMV_V_X", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VEXT": _tpl(57, "a64_simd", "RVV_VSLIDEDOWN", uop_class="UOP_VEC", width="v128_i8", gmin=4, gmax=4),
        "T_A64_VMOVI": _tpl(58, "a64_simd", "RVV_VCONST_128", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VMVNI": _tpl(59, "a64_simd", "RVV_VNOT_V", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_A64_VUSHR": _tpl(60, "a64_simd", "RVV_VSRL_VX", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
    }

    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 2},
    ]

    def _add_subop_chain(entry_lbl: str, checks: List[tuple[int, int, str]], *, use_b0: bool = False) -> None:
        if use_b0:
            pvm.append({"label": entry_lbl, "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 1})
        else:
            pvm.append({"label": entry_lbl, "op": "PEEK_LE", "dst": 1, "offset": 1, "width": 2, "cond_mode": 1})
        for idx, (mask16, exp16, tname) in enumerate(checks):
            nxt = f"{entry_lbl}_n{idx + 1}"
            pvm.extend([
                {"label": f"{entry_lbl}_n{idx}", "op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": ((exp16 & 0xFFFF) << 16) | (mask16 & 0xFFFF)},
                {"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt},
                {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls[tname]["id"] | 0x100},
                {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_accept4"},
            ])
        pvm.append({"label": f"{entry_lbl}_n{len(checks)}", "op": "REJECT", "aux_imm8": 2})

    # 0x0E (64-bit AdvSIMD: add, addv, cnt) on v = w[23:8]
    _add_subop_chain("p_0e", [
        (0x20FC, 0x2084, "T_A64_VADD"),
        (0x00FC, 0x00B8, "T_A64_VADDV"),
        (0x00FC, 0x0058, "T_A64_VCNT"),
    ])
    # 0x13 (EXTR/ROR vs SBFM/SBFX) on w[23]
    _add_subop_chain("p_13", [
        (0x8000, 0x8000, "T_A64_ROR_W"),
        (0x8000, 0x0000, "T_A64_SBFX_W"),
    ])
    # 0x1A (RORV vs CSINC/CINC vs CSEL) on w[23:8]
    _add_subop_chain("p_1a", [
        (0xC0FC, 0xC02C, "T_A64_ROR_W"),
        (0xC00C, 0x8004, "T_A64_CINC_W"),
        (0xC00C, 0x8000, "T_A64_CSEL_W"),
    ])
    # 0x2A (ORN/MVN vs ORR/MOV) on w[21]
    _add_subop_chain("p_2a", [
        (0x2000, 0x2000, "T_A64_ORN_W"),
        (0x2000, 0x0000, "T_A64_ORR_W"),
    ])
    # 0x4E (128-bit AdvSIMD: dup, mov, and, bic, add, cmeq, mla, mul, addv; rejects UDOT 0x4E809400!)
    _add_subop_chain("p_4e", [
        (0xE0FC, 0x000C, "T_A64_VDUP"),
        (0xE0FC, 0x001C, "T_A64_VMOV"),
        (0xE0FC, 0x201C, "T_A64_VAND"),
        (0xE0FC, 0x601C, "T_A64_VBIC"),
        (0x20FC, 0x2084, "T_A64_VADD"),
        (0x20FC, 0x2098, "T_A64_VCMEQ"),
        (0x20FC, 0x2094, "T_A64_VMLA"),
        (0x20FC, 0x209C, "T_A64_VMUL"),
        (0x20FC, 0x20B8, "T_A64_VADDV"),
    ])
    # 0x53 (UBFM 32b: imms==0x1F -> LSR, else LSL)
    _add_subop_chain("p_53", [
        (0x00FC, 0x007C, "T_A64_LSR_W"),
        (0x0000, 0x0000, "T_A64_LSL_W"),
    ])
    # 0x6E (128-bit AdvSIMD: eor, mov, ext)
    _add_subop_chain("p_6e", [
        (0x20FC, 0x201C, "T_A64_VEOR"),
        (0x20FC, 0x0004, "T_A64_VMOV"),
        (0x2084, 0x0000, "T_A64_VEXT"),
    ])
    # 0x6F (128-bit AdvSIMD: movi 2d [immh=0, cmode=0xE], mvni [immh=0], ushr [immh!=0, op=0x01])
    _add_subop_chain("p_6f", [
        (0x78F4, 0x00E4, "T_A64_VMOVI"),
        (0x7804, 0x0004, "T_A64_VMVNI"),
        (0x00FC, 0x0004, "T_A64_VUSHR"),
    ])
    # 0x71 (SUBS imm 32b: Rd==31 -> CMP, else SUBS) on b[0] = w[7:0]
    _add_subop_chain("p_71", [
        (0x001F, 0x001F, "T_A64_CMP_IMM_W"),
        (0x0000, 0x0000, "T_A64_SUBS_IMM_W"),
    ], use_b0=True)
    # 0x72 (MOVK vs ANDS/TST imm 32b) on w[23]
    _add_subop_chain("p_72", [
        (0x8000, 0x8000, "T_A64_MOVK_W"),
        (0x8000, 0x0000, "T_A64_TST_IMM_W"),
    ])
    # 0xA9 (LDP X vs STP X) on w[22]
    _add_subop_chain("p_a9", [
        (0x4000, 0x4000, "T_A64_LDP_X"),
        (0x4000, 0x0000, "T_A64_STP_X"),
    ])
    # 0xAD (LDP Q vs STP Q) on w[22]
    _add_subop_chain("p_ad", [
        (0x4000, 0x4000, "T_A64_LDP_Q"),
        (0x4000, 0x0000, "T_A64_STP_Q"),
    ])
    # 0xF9 (LDR X vs STR X unsigned offset) on w[22]
    _add_subop_chain("p_f9", [
        (0x4000, 0x4000, "T_A64_LDR_X"),
        (0x4000, 0x0000, "T_A64_STR_X"),
    ])

    pvm.extend([
        {"label": "_a64_accept4", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"op": "ACCEPT"},
    ])

    lut: List[Dict[str, Any]] = []
    # Direct 1-cycle LUT entries (28 top8 spaces)
    direct_a64 = [
        (0x0A, "and_w", "T_A64_AND_W", "a64_alu"),
        (0x0B, "add_w", "T_A64_ADD_W", "a64_alu"),
        (0x11, "add_imm_w", "T_A64_ADD_IMM_W", "a64_imm"),
        (0x12, "and_imm_w", "T_A64_AND_IMM_W", "a64_imm"),
        (0x14, "b_0", "T_A64_B", "a64_br"),
        (0x15, "b_1", "T_A64_B", "a64_br"),
        (0x16, "b_2", "T_A64_B", "a64_br"),
        (0x17, "b_3", "T_A64_B", "a64_br"),
        (0x1B, "mul_w", "T_A64_MUL_W", "a64_mul"),
        (0x1E, "fmov_s", "T_A64_FMOV_S", "a64_fp"),
        (0x2E, "veor_8b", "T_A64_VEOR", "a64_simd"),
        (0x32, "orr_imm_w", "T_A64_ORR_IMM_W", "a64_imm"),
        (0x34, "cbz_w", "T_A64_CBZ", "a64_br"),
        (0x35, "cbnz_w", "T_A64_CBNZ", "a64_br"),
        (0x3D, "ldr_q", "T_A64_LDR_Q", "a64_simd"),
        (0x4A, "eor_w", "T_A64_EOR_W", "a64_alu"),
        (0x4B, "sub_w", "T_A64_SUB_W", "a64_alu"),
        (0x4F, "vmovi_4s", "T_A64_VMOVI", "a64_simd"),
        (0x51, "sub_imm_w", "T_A64_SUB_IMM_W", "a64_imm"),
        (0x52, "movz_w", "T_A64_MOVZ_W", "a64_imm"),
        (0x54, "b_cond", "T_A64_B_COND", "a64_br"),
        (0x6B, "subs_w", "T_A64_SUBS_W", "a64_flags"),
        (0x90, "adrp_0", "T_A64_ADRP", "a64_imm"),
        (0xB0, "adrp_1", "T_A64_ADRP", "a64_imm"),
        (0xD0, "adrp_2", "T_A64_ADRP", "a64_imm"),
        (0xF0, "adrp_3", "T_A64_ADRP", "a64_imm"),
        (0x91, "add_imm_x", "T_A64_ADD_IMM_X", "a64_imm"),
        (0x94, "bl_0", "T_A64_BL", "a64_br"),
        (0x95, "bl_1", "T_A64_BL", "a64_br"),
        (0x96, "bl_2", "T_A64_BL", "a64_br"),
        (0x97, "bl_3", "T_A64_BL", "a64_br"),
        (0x9E, "fmov_d", "T_A64_FMOV_D", "a64_fp"),
        (0xA8, "ldp_post_x", "T_A64_LDP_X", "a64_mem"),
        (0xAA, "orr_x", "T_A64_ORR_X", "a64_alu"),
        (0xBC, "str_s_reg", "T_A64_STR_S", "a64_mem"),
        (0xD3, "lsr_x", "T_A64_LSR_X", "a64_shift"),
        (0xD6, "ret", "T_A64_RET", "a64_br"),
        (0xF1, "subs_imm_x", "T_A64_SUBS_IMM_X", "a64_flags"),
        (0xFD, "ldr_d", "T_A64_LDR_D", "a64_mem"),
    ]
    for opb, nm, tn, cat in direct_a64:
        lut.append({"opcode": f"0x{opb:02X}", "name": nm, "delegate_tier": "emit", "insn_len": 4, "template": tn, "category": cat})

    # Shared top8 sub-opcode ParseVM entries (13 top8 spaces)
    pvm_a64 = [
        (0x0E, "simd64_0e", "p_0e", "T_A64_VADD", "a64_simd"),
        (0x13, "extr_sbfm_13", "p_13", "T_A64_ROR_W", "a64_zbb"),
        (0x1A, "csel_rorv_1a", "p_1a", "T_A64_CSEL_W", "a64_zicond"),
        (0x2A, "orr_orn_2a", "p_2a", "T_A64_ORR_W", "a64_alu"),
        (0x4E, "simd128_4e", "p_4e", "T_A64_VADD", "a64_simd"),
        (0x53, "ubfm_53", "p_53", "T_A64_LSL_W", "a64_shift"),
        (0x6E, "simd128_6e", "p_6e", "T_A64_VEOR", "a64_simd"),
        (0x6F, "simd128_6f", "p_6f", "T_A64_VMOVI", "a64_simd"),
        (0x71, "subs_cmp_71", "p_71", "T_A64_CMP_IMM_W", "a64_flags"),
        (0x72, "movk_tst_72", "p_72", "T_A64_MOVK_W", "a64_imm"),
        (0xA9, "ldp_stp_a9", "p_a9", "T_A64_LDP_X", "a64_mem"),
        (0xAD, "ldp_stp_ad", "p_ad", "T_A64_LDP_Q", "a64_simd"),
        (0xF9, "ldr_str_f9", "p_f9", "T_A64_LDR_X", "a64_mem"),
    ]
    for opb, nm, pe, tn, cat in pvm_a64:
        lut.append({"opcode": f"0x{opb:02X}", "name": nm, "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": pe, "template": tn, "category": cat})

    return _base_pack(
        pack_name="aarch64_omni_v2",
        isa_family="aarch64_v82a_omni_v2",
        mode_val="0x1B",
        provenance_note="Wave 25 Chimera-Omni AArch64 ARMv8.2-A + AdvSIMD + idx31_is_zero pack (100% Clang -O2 coverage)",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False, "ustate_mode": 0},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_RVV128", "CAP_AUX6_RENAME", "CAP_LINMEM_GUARD"],
        op_shift=24,
        op_mask=0xFF,
        lut_entries=lut,
        templates=tpls,
        parse_vm=pvm,
        pack_req_ztso=0,
        gmin=4,
        gmax=4,
    )


def emit_and_validate_native_v2_packs(write_files: bool = True) -> Dict[str, Any]:
    spec = json.loads((_REPO_ROOT / "spec" / "chimera_idl.json").read_text(encoding="utf-8"))
    builders = {
        "x86_64_omni_v2": build_x86_64_omni_v2_pack,
        "aarch64_omni_v2": build_aarch64_omni_v2_pack,
    }
    packs_dir = _CHIMERA_DIR / "packs"
    out: Dict[str, Any] = {}
    for pname, fn in builders.items():
        raw = ov.sign_omni_pack(fn(), spec)
        cp = ov.validate_and_compile_omni_pack(raw, spec, verify_signature=True)
        assert cp.signature_verified, f"Signature verification failed for {pname}"
        if write_files:
            (packs_dir / f"{pname}.json").write_text(json.dumps(raw, indent=2) + "\n", encoding="utf-8")
        out[pname] = {"raw": raw, "compiled": cp}
    return out


if __name__ == "__main__":
    res = emit_and_validate_native_v2_packs(write_files=True)
    for k, v in res.items():
        cp = v["compiled"]
        u = cp.utilization
        print(
            f"PACK_PASS {k:<18} mode=0x{cp.sram_lut_mode_val:02x} hash=0x{cp.pack_hash:08x} "
            f"lut={u['sram_lut_used']} pvm={u['parsevm_used']} tpls={u['templates_used']} "
            f"worst={u['parsevm_worst_steps']} caps=0x{cp.req_caps:08x} sig={cp.signature_verified}"
        )
