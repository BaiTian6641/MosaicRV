#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Standards-aligned Chimera v2.5 dynamic frontend packs, hardware header emitters,
LLVM/clang MC cross-checkers, and independent architectural semantic oracles for:
  1. Modern x86-64 (`x86_64_modern_v1.json`, mode_key=0x0A, Ztso=1):
     - Targets AMD Zen 3+ (Family 19h) and Intel 12th-Gen Alder Lake-N N100 /
       Core Ultra Meteor Lake 105UL & 125H (SSE4.1/4.2, AVX, AVX2, FMA3, BMI1,
       BMI2, LZCNT, POPCNT, MOVBE, CLMUL, SHA, VAES, AVX-VNNI; no AVX-512).
     - Preserves existing `cisc_varlen_reg_v2.json` 100% untouched.
  2. ARMv8.2-A A64 (`aarch64_v82a_v1.json`, mode_key=0x0B, Ztso=0):
     - Targets ARMv8.2-A / Cortex-A76 (base A64 + ARMv8.1-A LSE atomics + AdvSIMD/FP).
     - Preserves existing `risc64_fixed32_v2.json` 100% untouched.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from pack_compiler import (  # noqa: E402
    MASK32,
    MASK64,
    CompiledPackV2,
    compile_pack_v2,
    parse_int,
    serialize_pack_v2_hw_cpp_header,
)

X86_PACK_PATH = SCRIPT_DIR / "packs" / "x86_64_modern_v1.json"
A64_PACK_PATH = SCRIPT_DIR / "packs" / "aarch64_v82a_v1.json"
IDL_SPEC_PATH = REPO_ROOT / "spec" / "chimera_idl.json"
DEFAULT_HW_OUT_DIR = REPO_ROOT / "build" / "w24_chimera_conformance"


def _load_idl() -> Dict[str, Any]:
    return json.loads(IDL_SPEC_PATH.read_text(encoding="utf-8"))


# =============================================================================
# 1. Container Register & Vector ABI Mappings (Injective, R01-Clean)
# =============================================================================

def x86_gpr_to_rv(reg4: int) -> int:
    """Injective 16-GPR x86-64 mapping: RAX(0)..R15(15) -> RV64 x16..x31 (`0x10 | reg4`).
    Leaves x0=zero and x6..x7 dedicated scratch for 3-uop CMOVcc (`aux[2]=1`)."""
    return 0x10 | (reg4 & 0xF)


def x86_ymm_to_rvv(vreg4: int) -> int:
    """Injective 1:1 VEX/AVX2 256-bit YMM0..YMM15 (and SSE XMM0..XMM15) -> RVV v0..v15
    under VLEN=256 (LMUL=1, SEW=32, vl=8 for 256b / vl=4 for 128b)."""
    return vreg4 & 0xF


def a64_gpr_to_rv(reg5: int, *, allow_sp: bool = False) -> int:
    """Context-sensitive ARMv8.2-A A64 5-bit register mapping:
      - reg5 == 31: SP -> x31 when allow_sp=True; XZR/WZR -> x0 (hardwired zero) when False!
      - reg5 == 0 (X0/W0): -> x28
      - reg5 in 1..27 (X1..X27 / W1..W27): -> x1..x27 (identity)
      - x29, x30 stay dedicated microarchitectural scratch for 3-uop CSEL (`aux[2]=0`)."""
    r = reg5 & 0x1F
    if r == 31:
        return 31 if allow_sp else 0
    if r == 0:
        return 28
    return r


def _make_tpl(
    tid: int,
    cat: str,
    ucls: str,
    rop: str,
    *,
    width: str = "64b",
    push: int = 1,
    wr_aux6: bool = False,
    rd_aux6: bool = False,
    aux: int = 0,
    use_imm: bool = False,
    zext32: bool = False,
    msb_index_invert: bool = False,
    cmov2_aux6: bool = False,
    pc_rel_start: bool = False,
    pc_rel_end: bool = False,
    req_ztso: bool = False,
    op_kind: str = "native_uop",
    is_sys_intercept: bool = False,
    min_len: int = 1,
    max_len: int = 15,
) -> Dict[str, Any]:
    op: Dict[str, Any] = {"kind": op_kind, "uop_class": ucls, "rva23_op": rop, "width": width}
    if aux:
        op["aux"] = aux
    if use_imm:
        op["use_imm"] = True
    d: Dict[str, Any] = {
        "id": tid,
        "category": cat,
        "foldable": False,
        "atomic_macro": True,
        "pop_arity": 0,
        "push_arity": push,
        "guest_len_min": min_len,
        "guest_len_max": max_len,
        "wr_aux6": wr_aux6,
        "rd_aux6": rd_aux6,
        "linmem_guard": False,
        "req_ztso": req_ztso,
        "ops": [op],
    }
    if zext32:
        d["zext32"] = True
    if msb_index_invert:
        d["msb_index_invert"] = True
    if cmov2_aux6:
        d["cmov2_aux6"] = True
    if pc_rel_start:
        d["pc_rel_start"] = True
    if pc_rel_end:
        d["pc_rel_end"] = True
    if is_sys_intercept:
        d["is_sys_intercept"] = True
        d["req_caps"] = ["CAP_SYS_INTERCEPT"]
    return d


# =============================================================================
# 2. Modern x86-64 Pack Builder (`x86_64_modern_v1.json`, mode_val=0x0A)
# =============================================================================

def build_x86_64_modern_v1_dict() -> Dict[str, Any]:
    tpls: Dict[str, Any] = {
        "T_X86_NOP":       _make_tpl(0, "x86_ctrl", "UOP_ALU", "ALU_ADD", push=0, aux=1, use_imm=True),
        "T_X86_SYSCALL":   _make_tpl(1, "x86_sys", "UOP_SYSTEM", "SYS_INTERCEPT", push=0, is_sys_intercept=True, min_len=2, max_len=2),
        "T_X86_SW_ASSIST": _make_tpl(2, "x86_sw_assist", "UOP_SYSTEM", "SYS_INTERCEPT", push=0, aux=1, is_sys_intercept=True),
        "T_X86_MOV_IMM32": _make_tpl(3, "x86_mov", "UOP_ALU", "ALU_ADD", width="32b", use_imm=True, zext32=True),
        "T_X86_MOVABS64":  _make_tpl(4, "x86_mov", "UOP_ALU", "ALU_ADD", width="64b", use_imm=True),
        # Canonical 8086/x86-64 ALU [5:3] table (idx=0..7: ADD, OR, ADC, SBB, AND, SUB, XOR, CMP), base=6:
        "T_X86_ADD32": _make_tpl(6,  "x86_alu32", "UOP_ALU", "ALU_ADDS", width="32b", wr_aux6=True, zext32=True),
        "T_X86_ADD64": _make_tpl(7,  "x86_alu64", "UOP_ALU", "ALU_ADDS", width="64b", wr_aux6=True),
        "T_X86_OR32":  _make_tpl(8,  "x86_alu32", "UOP_ALU", "ALU_OR",   width="32b", wr_aux6=True, zext32=True),
        "T_X86_OR64":  _make_tpl(9,  "x86_alu64", "UOP_ALU", "ALU_OR",   width="64b", wr_aux6=True),
        "T_X86_ADC32": _make_tpl(10, "x86_alu32", "UOP_ALU", "ALU_ADCS", width="32b", wr_aux6=True, rd_aux6=True, zext32=True),
        "T_X86_ADC64": _make_tpl(11, "x86_alu64", "UOP_ALU", "ALU_ADCS", width="64b", wr_aux6=True, rd_aux6=True),
        "T_X86_SBB32": _make_tpl(12, "x86_alu32", "UOP_ALU", "ALU_SBCS", width="32b", wr_aux6=True, rd_aux6=True, zext32=True),
        "T_X86_SBB64": _make_tpl(13, "x86_alu64", "UOP_ALU", "ALU_SBCS", width="64b", wr_aux6=True, rd_aux6=True),
        "T_X86_AND32": _make_tpl(14, "x86_alu32", "UOP_ALU", "ALU_AND",  width="32b", wr_aux6=True, zext32=True),
        "T_X86_AND64": _make_tpl(15, "x86_alu64", "UOP_ALU", "ALU_AND",  width="64b", wr_aux6=True),
        "T_X86_SUB32": _make_tpl(16, "x86_alu32", "UOP_ALU", "ALU_SUBS", width="32b", wr_aux6=True, zext32=True),
        "T_X86_SUB64": _make_tpl(17, "x86_alu64", "UOP_ALU", "ALU_SUBS", width="64b", wr_aux6=True),
        "T_X86_XOR32": _make_tpl(18, "x86_alu32", "UOP_ALU", "ALU_XOR",  width="32b", wr_aux6=True, zext32=True),
        "T_X86_XOR64": _make_tpl(19, "x86_alu64", "UOP_ALU", "ALU_XOR",  width="64b", wr_aux6=True),
        "T_X86_CMP32": _make_tpl(20, "x86_alu32", "UOP_ALU", "ALU_SUBS", width="32b", push=0, wr_aux6=True),
        "T_X86_CMP64": _make_tpl(21, "x86_alu64", "UOP_ALU", "ALU_SUBS", width="64b", push=0, wr_aux6=True),
        # Immediate Group 1 (`83 /0..7`), base=22:
        "T_X86_ADDI32": _make_tpl(22, "x86_alu32", "UOP_ALU", "ALU_ADDS", width="32b", use_imm=True, wr_aux6=True, zext32=True),
        "T_X86_ADDI64": _make_tpl(23, "x86_alu64", "UOP_ALU", "ALU_ADDS", width="64b", use_imm=True, wr_aux6=True),
        "T_X86_ORI32":  _make_tpl(24, "x86_alu32", "UOP_ALU", "ALU_OR",   width="32b", use_imm=True, wr_aux6=True, zext32=True),
        "T_X86_ORI64":  _make_tpl(25, "x86_alu64", "UOP_ALU", "ALU_OR",   width="64b", use_imm=True, wr_aux6=True),
        "T_X86_ADCI32": _make_tpl(26, "x86_alu32", "UOP_ALU", "ALU_ADCS", width="32b", use_imm=True, wr_aux6=True, rd_aux6=True, zext32=True),
        "T_X86_ADCI64": _make_tpl(27, "x86_alu64", "UOP_ALU", "ALU_ADCS", width="64b", use_imm=True, wr_aux6=True, rd_aux6=True),
        "T_X86_SBBI32": _make_tpl(28, "x86_alu32", "UOP_ALU", "ALU_SBCS", width="32b", use_imm=True, wr_aux6=True, rd_aux6=True, zext32=True),
        "T_X86_SBBI64": _make_tpl(29, "x86_alu64", "UOP_ALU", "ALU_SBCS", width="64b", use_imm=True, wr_aux6=True, rd_aux6=True),
        "T_X86_ANDI32": _make_tpl(30, "x86_alu32", "UOP_ALU", "ALU_AND",  width="32b", use_imm=True, wr_aux6=True, zext32=True),
        "T_X86_ANDI64": _make_tpl(31, "x86_alu64", "UOP_ALU", "ALU_AND",  width="64b", use_imm=True, wr_aux6=True),
        "T_X86_SUBI32": _make_tpl(32, "x86_alu32", "UOP_ALU", "ALU_SUBS", width="32b", use_imm=True, wr_aux6=True, zext32=True),
        "T_X86_SUBI64": _make_tpl(33, "x86_alu64", "UOP_ALU", "ALU_SUBS", width="64b", use_imm=True, wr_aux6=True),
        "T_X86_XORI32": _make_tpl(34, "x86_alu32", "UOP_ALU", "ALU_XOR",  width="32b", use_imm=True, wr_aux6=True, zext32=True),
        "T_X86_XORI64": _make_tpl(35, "x86_alu64", "UOP_ALU", "ALU_XOR",  width="64b", use_imm=True, wr_aux6=True),
        "T_X86_CMPI32": _make_tpl(36, "x86_alu32", "UOP_ALU", "ALU_SUBS", width="32b", push=0, use_imm=True, wr_aux6=True),
        "T_X86_CMPI64": _make_tpl(37, "x86_alu64", "UOP_ALU", "ALU_SUBS", width="64b", push=0, use_imm=True, wr_aux6=True),
        # Shifts (`C1 /4,/5,/7` => ModRM[4:3]=0,1,3), base=38:
        "T_X86_SHLI32": _make_tpl(38, "x86_shift", "UOP_ALU", "ALU_SLLW", width="32b", use_imm=True, zext32=True),
        "T_X86_SHLI64": _make_tpl(39, "x86_shift", "UOP_ALU", "ALU_SLL",  width="64b", use_imm=True),
        "T_X86_SHRI32": _make_tpl(40, "x86_shift", "UOP_ALU", "ALU_SRLW", width="32b", use_imm=True, zext32=True),
        "T_X86_SHRI64": _make_tpl(41, "x86_shift", "UOP_ALU", "ALU_SRL",  width="64b", use_imm=True),
        "T_X86_ROR_PAD32": _make_tpl(42, "x86_shift", "UOP_ALU", "ALU_RORW", width="32b", use_imm=True, zext32=True),
        "T_X86_ROR_PAD64": _make_tpl(43, "x86_shift", "UOP_ALU", "ALU_ROR",  width="64b", use_imm=True),
        "T_X86_SARI32": _make_tpl(44, "x86_shift", "UOP_ALU", "ALU_SRAW", width="32b", use_imm=True, zext32=True),
        "T_X86_SARI64": _make_tpl(45, "x86_shift", "UOP_ALU", "ALU_SRA",  width="64b", use_imm=True),
        # TEST, MOV, IMUL, Bitmanip, CMOV, Memory, Atomics, Branches, VEX:
        "T_X86_TEST32":   _make_tpl(46, "x86_alu32", "UOP_ALU", "ALU_AND", width="32b", push=0, wr_aux6=True),
        "T_X86_TEST64":   _make_tpl(47, "x86_alu64", "UOP_ALU", "ALU_AND", width="64b", push=0, wr_aux6=True),
        "T_X86_MOV32":    _make_tpl(48, "x86_mov", "UOP_ALU", "ALU_ADD", width="32b", zext32=True),
        "T_X86_MOV64":    _make_tpl(49, "x86_mov", "UOP_ALU", "ALU_ADD", width="64b"),
        "T_X86_IMUL32":   _make_tpl(50, "x86_mul", "UOP_MULDIV", "MD_MULW", width="32b", zext32=True),
        "T_X86_IMUL64":   _make_tpl(51, "x86_mul", "UOP_MULDIV", "MD_MUL", width="64b"),
        "T_X86_BSR32":    _make_tpl(52, "x86_bitmanip", "UOP_ALU", "ALU_CLZW", width="32b", msb_index_invert=True),
        "T_X86_BSR64":    _make_tpl(53, "x86_bitmanip", "UOP_ALU", "ALU_CLZ", width="64b", msb_index_invert=True),
        "T_X86_LZCNT32":  _make_tpl(54, "x86_bitmanip", "UOP_ALU", "ALU_CLZW", width="32b"),
        "T_X86_LZCNT64":  _make_tpl(55, "x86_bitmanip", "UOP_ALU", "ALU_CLZ", width="64b"),
        "T_X86_TZCNT32":  _make_tpl(56, "x86_bitmanip", "UOP_ALU", "ALU_CTZW", width="32b"),
        "T_X86_TZCNT64":  _make_tpl(57, "x86_bitmanip", "UOP_ALU", "ALU_CTZ", width="64b"),
        "T_X86_POPCNT64": _make_tpl(58, "x86_bitmanip", "UOP_ALU", "ALU_CPOP", width="64b"),
        "T_X86_MOVZX8":   _make_tpl(59, "x86_ext", "UOP_ALU", "ALU_AND", width="64b", use_imm=True),
        "T_X86_LEA64":    _make_tpl(60, "x86_lea", "UOP_ALU", "ALU_ADD", width="64b", use_imm=True),
        "T_X86_CMOVE64":  _make_tpl(62, "x86_cmov", "UOP_ALU", "ALU_CMOV_AUX6", width="64b", rd_aux6=True, aux=4, cmov2_aux6=True),
        "T_X86_CMOVNE64": _make_tpl(63, "x86_cmov", "UOP_ALU", "ALU_CMOV_AUX6", width="64b", rd_aux6=True, aux=5, cmov2_aux6=True),
        "T_X86_LD32":     _make_tpl(64, "x86_mem", "UOP_LOAD", "MEM_LWU", width="32b", req_ztso=True, op_kind="linmem_load"),
        "T_X86_LD64":     _make_tpl(65, "x86_mem", "UOP_LOAD", "MEM_LD", width="64b", req_ztso=True, op_kind="linmem_load"),
        "T_X86_ST32":     _make_tpl(66, "x86_mem", "UOP_STORE", "MEM_SW", width="32b", push=0, req_ztso=True, op_kind="linmem_store"),
        "T_X86_ST64":     _make_tpl(67, "x86_mem", "UOP_STORE", "MEM_SD", width="64b", push=0, req_ztso=True, op_kind="linmem_store"),
        "T_X86_LOCK_XADD64": _make_tpl(68, "x86_atomic", "UOP_LOAD", "AMO_ADD", width="64b", req_ztso=True, op_kind="linmem_atomic"),
        "T_X86_LOCK_XCHG64": _make_tpl(69, "x86_atomic", "UOP_LOAD", "AMO_SWAP", width="64b", req_ztso=True, op_kind="linmem_atomic"),
        "T_X86_JMP": _make_tpl(70, "x86_br", "UOP_BRANCH", "BR_EQ", push=0, aux=0, pc_rel_end=True),
        "T_X86_JE":  _make_tpl(71, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=0, pc_rel_end=True),
        "T_X86_JNE": _make_tpl(72, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=1, pc_rel_end=True),
        "T_X86_JB":  _make_tpl(73, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=2, pc_rel_end=True),
        "T_X86_JAE": _make_tpl(74, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=3, pc_rel_end=True),
        "T_X86_JL":  _make_tpl(75, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=4, pc_rel_end=True),
        "T_X86_JGE": _make_tpl(76, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=5, pc_rel_end=True),
        "T_X86_JLE": _make_tpl(77, "x86_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=6, pc_rel_end=True),
        "T_X86_VLD":         _make_tpl(78, "x86_simd", "UOP_VEC", "RVV_VLE32", width="v128_i32", aux=2),
        "T_X86_VST":         _make_tpl(79, "x86_simd", "UOP_VEC", "RVV_VSE32", width="v128_i32", aux=2),
        "T_X86_VPSUBD":      _make_tpl(80, "x86_simd", "UOP_VEC", "RVV_VSUB_VV", width="v128_i32"),
        "T_X86_VPADDD":      _make_tpl(81, "x86_simd", "UOP_VEC", "RVV_VADD_VV", width="v128_i32"),
        "T_X86_VPAND":       _make_tpl(82, "x86_simd", "UOP_VEC", "RVV_VAND_VV", width="v128_i32"),
        "T_X86_VPOR":        _make_tpl(83, "x86_simd", "UOP_VEC", "RVV_VOR_VV", width="v128_i32"),
        "T_X86_VPXOR":       _make_tpl(84, "x86_simd", "UOP_VEC", "RVV_VXOR_VV", width="v128_i32"),
        "T_X86_VPMULLD":     _make_tpl(85, "x86_simd", "UOP_VEC", "RVV_VMUL_VV", width="v128_i32"),
        "T_X86_VADDPS":      _make_tpl(86, "x86_simd", "UOP_VEC", "RVV_VFADD_VV", width="v128_f32"),
        "T_X86_VMULPS":      _make_tpl(87, "x86_simd", "UOP_VEC", "RVV_VFMUL_VV", width="v128_f32"),
        "T_X86_VFMADD231PS": _make_tpl(88, "x86_simd", "UOP_VEC", "RVV_VFMACC_VV", width="v128_f32"),
    }

    F3_SOLO_BRK = 0x00050100
    pvm: List[Dict[str, Any]] = []

    def accept_direct(tname: str, *, lbl: Optional[str] = None) -> None:
        tid = int(tpls[tname]["id"])
        ins: Dict[str, Any] = {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f"0x{F3_SOLO_BRK | tid:08x}"}
        if lbl:
            ins["label"] = lbl
        pvm.append(ins)
        pvm.append({"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"})

    pvm.extend([
        {"label": "root", "op": "TEST_MASK", "cond_mode": 2, "imm32": "0x000A00FF"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_reject"},
        {"op": "PREFIX_ACC", "dst": 3, "mask": "0xFF", "pattern": "0xF0", "flags": "0x0010", "cond_mode": 2, "max_prefixes": 4},
        {"op": "PREFIX_ACC", "dst": 3, "mask": "0xFF", "pattern": "0x66", "flags": "0x0001", "cond_mode": 2, "max_prefixes": 4},
        {"op": "PREFIX_ACC", "dst": 3, "mask": "0xFF", "pattern": "0xF3", "flags": "0x0008", "cond_mode": 2, "max_prefixes": 4},
        {"op": "PREFIX_ACC", "dst": 3, "mask": "0xFF", "pattern": "0x2E", "flags": "0x0002", "cond_mode": 2, "max_prefixes": 4},
        {"op": "PREFIX_ACC", "dst": 3, "mask": "0xF0", "pattern": "0x40", "flags": "0x0084", "cond_mode": 3, "max_prefixes": 4},
        {"op": "PREFIX_ACC", "dst": 3, "cond_mode": 4},
        {"op": "SEC_DISPATCH", "dst": 1, "mask": "0xFF", "pattern": "0x0F", "cond_mode": 2, "target": "p_esc_0f"},
        {"op": "PEEK_LE", "dst": 1, "nbytes": 1},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_prim"},
        {"label": "p_lut_1b", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 1, "cond_mode": 5},
        {"label": "p_prim", "op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x90"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_nop"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x62"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_reject"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x00B800F8"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_mov_imm"},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 7, "lo": 0, "shift": 16, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_modrm_pre"},

        {"label": "p_esc_0f", "op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 7, "lo": 0, "shift": 16, "or_acc": True},
        {"op": "VEC_HINT", "dst": 0, "cond_mode": 2, "hint": 1},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 0, "lo": 0, "shift": 24, "or_acc": True},

        # Shared ModR/M (+ optional SIB) pre-decoder (`dst=0` for `VEC_HINT` so `fields[1]` stays 0!)
        {"label": "p_modrm_pre", "op": "PEEK_LE", "dst": 2, "nbytes": 1},
        {"op": "VEC_HINT", "dst": 0, "cond_mode": 2, "hint": "0x10"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 4, "lo": 4, "shift": 4},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 4, "lo": 4, "shift": 12, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 5, "lo": 3, "shift": 0, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 10, "lo": 10, "shift": 3, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 8, "lo": 8, "shift": 11, "or_acc": True},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x00C000C0"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mrm_ns"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x00040007"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_mrm_ns"},
        {"op": "PEEK_LE", "dst": 0, "nbytes": 1},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 2, "lo": 0, "shift": 8, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_ok"},
        {"label": "_mrm_ns", "op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 2, "lo": 0, "shift": 8, "or_acc": True},
        {"label": "_mrm_ok", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x01000000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_0f_post"},

        # Primary post-ModR/M: acc[0] = {rs2=reg_rv[21:16], rs1=rm_rv[13:8], rd=rm_rv[5:0]}
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 13, "lo": 8, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 13, "lo": 8, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 16, "or_acc": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 16, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x89"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_89"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x8B"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_8b_8d"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x8D"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_8b_8d"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x83"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_83"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xC1"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_c1"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x87"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_xchg"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x85"},  # TEST r/m, r
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mr_test"},
        # Canonical 8086 `[5:3]` ALU table (`01,09,11,19,21,29,31,39`): `opc & 0xC7 == 0x01`!
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x000100C7"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_reject"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x39"},  # CMP clears rd!
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_mr_nocmp"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 23, "lo": 8, "shift": 8, "to_field": True},
        {"label": "_mr_nocmp", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 11, "shift": 0, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 6:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},

        {"label": "_mr_test", "op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 23, "lo": 8, "shift": 8, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 11, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 46:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},

        {"label": "_mr_mov", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 11, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 48:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
    ])

    accept_direct("T_X86_NOP", lbl="p_nop")

    # B8..BF: MOV r32, imm32 / MOVABS r64, imm64
    pvm.extend([
        {"label": "p_mov_imm", "op": "VEC_HINT", "dst": 0, "cond_mode": 2, "hint": "0x10"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 2, "lo": 0, "shift": 0, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 8, "lo": 8, "shift": 3, "or_acc": True, "to_field": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x0800"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_movabs"},
        {"op": "PEEK_LE", "dst": 1, "nbytes": 4, "cond_mode": 8},
    ])
    accept_direct("T_X86_MOV_IMM32")
    pvm.append({"label": "_movabs", "op": "PEEK_LE", "dst": 1, "nbytes": 8, "cond_mode": 8})
    accept_direct("T_X86_MOVABS64")

    # 89 /r, 8B /r, 8D /r
    pvm.extend([
        {"label": "p_89", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x00C000C0"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_st_mem"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 5, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 21, "lo": 16, "shift": 16},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 0, "or_acc": True, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mr_mov"},
        {"label": "_st_mem", "op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 21, "lo": 8, "shift": 8, "to_field": True},
        {"op": "VEC_HINT", "dst": 1, "cond_mode": 2, "hint": 66},  # ST32=66, ST64=67
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_mem_disp"},

        {"label": "p_8b_8d", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x00C000C0"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m8b_rr"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 21, "lo": 16, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 8, "shift": 8},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 0, "or_acc": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 16, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x8D"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_lea"},
        {"op": "VEC_HINT", "dst": 1, "cond_mode": 2, "hint": 64},  # LD32=64, LD64=65
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_mem_disp"},
        {"label": "_lea", "op": "VEC_HINT", "dst": 1, "cond_mode": 2, "hint": 60},  # LEA64=60
        {"label": "p_mem_disp", "op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x004000C0"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_md8"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x008000C0"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_md32"},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mfin"},
        {"label": "_md8", "op": "PEEK_LE", "dst": 2, "nbytes": 1, "cond_mode": 2},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mfin"},
        {"label": "_md32", "op": "PEEK_LE", "dst": 2, "nbytes": 4, "cond_mode": 2},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"label": "_mfin", "op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 60},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mf0"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 11, "lo": 11, "shift": 0, "or_acc": True},
        {"label": "_mf0", "op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_m8b_rr", "op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 21, "lo": 16, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 8, "shift": 16},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 0, "or_acc": True, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mr_mov"},

        # 83 /0..7 (table-indexed!) & C1 /4,5,7 (table-indexed!) & 87 XCHG
        {"label": "p_83", "op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 0, "shift": 0, "to_field": True},
        {"op": "PEEK_LE", "dst": 1, "nbytes": 1, "cond_mode": 10},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x00380038"},  # /7 CMP clears rd!
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_g83_nc"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 8, "shift": 8, "to_field": True},
        {"label": "_g83_nc", "op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 5, "lo": 3, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 11, "lo": 11, "shift": 0, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 22:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},

        {"label": "p_c1", "op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 0, "shift": 0, "to_field": True},
        {"op": "PEEK_LE", "dst": 1, "nbytes": 1, "cond_mode": 8},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 4, "lo": 3, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 11, "lo": 11, "shift": 0, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 38:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},

        {"label": "p_xchg", "op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 21, "lo": 16, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 21, "lo": 8, "shift": 8},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 0, "or_acc": True, "to_field": True},
    ])
    accept_direct("T_X86_LOCK_XCHG64")

    # 0x0F post-ModR/M
    pvm.extend([
        {"label": "p_0f_post", "op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 13, "lo": 8, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 5, "lo": 0, "shift": 16, "or_acc": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 16, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 11, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xBD"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_bd"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xBC"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_bc"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xB8"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_b8"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xB6"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_b6"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x004400FE"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_cmov"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xAF"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_af"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xC1"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_c1"},
        {"op": "REJECT"},
        {"label": "_0f_bd", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 3, "lo": 3, "shift": 1, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 52:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_0f_bc", "op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 56:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_0f_cmov", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 0, "lo": 0, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 62:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_0f_af", "op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 50:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
    ])
    accept_direct("T_X86_POPCNT64", lbl="_0f_b8")
    pvm.append({"label": "_0f_b6", "op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": "0xFF"})
    accept_direct("T_X86_MOVZX8")
    accept_direct("T_X86_LOCK_XADD64", lbl="_0f_c1")

    # VEX 2-byte (`C5`) & 3-byte (`C4`) AVX/AVX2/FMA3 (`YMM0..15 -> v0..15`)
    pvm.extend([
        {"label": "p_vex2", "op": "PEEK_LE", "dst": 3, "nbytes": 1},
        {"op": "PEEK_LE", "dst": 2, "nbytes": 2},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 3, "hi": 7, "lo": 7, "shift": 15, "or_acc": True},
        {"op": "VEC_HINT", "dst": 1, "cond_mode": 2, "hint": 1},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 0, "lo": 0, "shift": 13, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_vex_c"},

        {"label": "p_vex3", "op": "PEEK_LE", "dst": 1, "nbytes": 1},
        {"op": "PEEK_LE", "dst": 3, "nbytes": 1},
        {"op": "PEEK_LE", "dst": 2, "nbytes": 2},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x0001001F"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx3_m_ok"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x0002001F"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_reject"},
        {"label": "_vx3_m_ok", "op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 7, "lo": 5, "shift": 13, "or_acc": True},
        {"op": "VEC_HINT", "dst": 1, "cond_mode": 2, "hint": 1},

        {"label": "p_vex_c", "op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 13, "lo": 11, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x8000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx_nr"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 3, "or_acc": True},
        {"label": "_vx_nr", "op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 10, "lo": 8, "shift": 8, "or_acc": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x2000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx_nb"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 11, "or_acc": True},
        {"label": "_vx_nb", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": "0x006F00EF"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx_ls"},
        # For VEX ALU (`vvvv` op `rm`), place `vvvv` in `rs2` (`bits[21:16]`, RVV `vs2`)
        # and `rm` remains in `rs1` (`bits[13:8]`, RVV `vs1`) so `RVV_VSUB_VV` (`vs2 - vs1`) == `vvvv - rm`!
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x08"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v0"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 16, "or_acc": True},
        {"label": "_v0", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x10"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v1"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 17, "or_acc": True},
        {"label": "_v1", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x20"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v2"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 18, "or_acc": True},
        {"label": "_v2", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x40"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3"},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 19, "or_acc": True},
        {"label": "_v3", "op": "SET_FIELD", "dst": 0, "src": 0, "cond_mode": 0},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 7, "lo": 0, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x00FA00FB"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx_addsub"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x00DB00EF"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx_andor"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": "0x005800FE"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vx_fp"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0x40"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vpmulld"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xEF"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vpxor"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": "0xB8"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vfmadd"},
        {"op": "REJECT"},
        {"label": "_vx_addsub", "op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 2, "lo": 2, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 80:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_vx_andor", "op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 4, "lo": 4, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 82:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_vx_fp", "op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 0, "lo": 0, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 86:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
        {"label": "_vx_ls", "op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 12, "or_acc": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 4, "lo": 4, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 1, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 78:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_X86_NOP"},
    ])
    for lbl, tn in [
        ("_vpmulld", "T_X86_VPMULLD"), ("_vpxor", "T_X86_VPXOR"), ("_vfmadd", "T_X86_VFMADD231PS"),
    ]:
        accept_direct(tn, lbl=lbl)
    pvm.append({"label": "p_reject", "op": "REJECT"})

    lut_entries: List[Dict[str, Any]] = [
        {"opcode": "0x90", "name": "x86_nop", "delegate_tier": "emit", "insn_len": 1, "template": "T_X86_NOP", "category": "x86_ctrl"},
    ]
    for opc, nm, tp, cat in [
        (0x01, "x86_add32", "T_X86_ADD32", "x86_alu32"),
        (0x09, "x86_or32",  "T_X86_OR32",  "x86_alu32"),
        (0x11, "x86_adc32", "T_X86_ADC32", "x86_alu32"),
        (0x19, "x86_sbb32", "T_X86_SBB32", "x86_alu32"),
        (0x21, "x86_and32", "T_X86_AND32", "x86_alu32"),
        (0x29, "x86_sub32", "T_X86_SUB32", "x86_alu32"),
        (0x31, "x86_xor32", "T_X86_XOR32", "x86_alu32"),
        (0x39, "x86_cmp32", "T_X86_CMP32", "x86_alu32"),
        (0x85, "x86_test32", "T_X86_TEST32", "x86_alu32"),
        (0x89, "x86_mov_mr", "T_X86_MOV32", "x86_mov"),
        (0x8B, "x86_mov_rm", "T_X86_MOV32", "x86_mov"),
        (0x8D, "x86_lea",    "T_X86_LEA64", "x86_lea"),
        (0x83, "x86_grp1_imm8", "T_X86_ADDI32", "x86_alu32"),
        (0xC1, "x86_shift_imm8", "T_X86_SHLI32", "x86_shift"),
    ]:
        lut_entries.append({"opcode": f"0x{opc:02X}", "name": nm, "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_lut_1b", "template": tp, "category": cat})
    lut_entries.extend([
        {"opcode": "0xC5", "name": "x86_vex2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_vex2", "template": "T_X86_VPADDD", "category": "x86_simd"},
        {"opcode": "0xC4", "name": "x86_vex3", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_vex3", "template": "T_X86_VPMULLD", "category": "x86_simd"},
        {"opcode": "0x62", "name": "x86_evex_unimpl", "delegate_tier": "trap", "insn_len": 1, "category": "x86_unimpl"},
    ])

    # Tier-2 1-cycle hardware CAM rules for SYSCALL, multi-byte NOP, partial-reg SW_ASSIST, and all JMP/Jcc rel8/rel32!
    cam_rules: List[Dict[str, Any]] = [
        {"name": "X86_SYSCALL_0F05", "priority": 0, "mask": "0xFFFF", "pattern": "0x050F", "mode_val": "0x0A", "mode_mask": "0xFF", "insn_len": 2, "template": "T_X86_SYSCALL", "fields": []},
        {"name": "X86_NOP3_0F1F00", "priority": 1, "mask": "0xFFFFFF", "pattern": "0x001F0F", "mode_val": "0x0A", "mode_mask": "0xFF", "insn_len": 3, "template": "T_X86_NOP", "fields": []},
        {"name": "X86_MOV_R8_IMM8_SW", "priority": 2, "mask": "0xF8", "pattern": "0xB0", "mode_val": "0x0A", "mode_mask": "0xFF", "insn_len": 2, "template": "T_X86_SW_ASSIST", "fields": []},
        {"name": "X86_JMP_REL32_E9", "priority": 3, "mask": "0xFF", "pattern": "0xE9", "mode_val": "0x0A", "mode_mask": "0xFF", "insn_len": 5, "template": "T_X86_JMP", "fields": [{"slot": 1, "offset": 8, "width": 32, "sign_ext": True}]},
        {"name": "X86_JE_REL32_0F84", "priority": 4, "mask": "0xFFFF", "pattern": "0x840F", "mode_val": "0x0A", "mode_mask": "0xFF", "insn_len": 6, "template": "T_X86_JE", "fields": [{"slot": 1, "offset": 16, "width": 32, "sign_ext": True}]},
        {"name": "X86_JNE_REL32_0F85", "priority": 5, "mask": "0xFFFF", "pattern": "0x850F", "mode_val": "0x0A", "mode_mask": "0xFF", "insn_len": 6, "template": "T_X86_JNE", "fields": [{"slot": 1, "offset": 16, "width": 32, "sign_ext": True}]},
    ]
    for idx_b, (opc, nm, tp) in enumerate([
        (0xEB, "X86_JMP_REL8", "T_X86_JMP"), (0x74, "X86_JE_REL8", "T_X86_JE"),
        (0x75, "X86_JNE_REL8", "T_X86_JNE"), (0x72, "X86_JB_REL8", "T_X86_JB"),
        (0x73, "X86_JAE_REL8", "T_X86_JAE"), (0x7C, "X86_JL_REL8", "T_X86_JL"),
        (0x7D, "X86_JGE_REL8", "T_X86_JGE"), (0x7E, "X86_JLE_REL8", "T_X86_JLE"),
    ]):
        cam_rules.append({
            "name": nm, "priority": 6 + idx_b,
            "mask": "0xFF", "pattern": f"0x{opc:02X}",
            "mode_val": "0x0A", "mode_mask": "0xFF",
            "insn_len": 2, "template": tp,
            "fields": [{"slot": 1, "offset": 8, "width": 8, "sign_ext": True}],
        })

    raw: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": "x86_64_modern_v1",
        "isa_family": "x86_64_sysv_modern_zen3_alder_meteor_v1",
        "version": "1.0.0",
        "manifest_magic": "0x43484d34",
        "target_core": "MosaicRV W4-Chimera-MPU / W4-SMT Chimera v2.5 VM-Passthrough",
        "r01_compliance": "zero_hardcoded_external_isa_generic_dynamic_pack_only",
        "pack_req_ztso": 1,
        "spec_provenance": {
            "isa": "x86-64 (Intel 64 / AMD64)",
            "frozen_specs": [
                "Intel 64 and IA-32 Architectures SDM Order Number 325462-084US (June 2024)",
                "AMD64 Architecture Programmer's Manual Vols. 1-5 Rev. 3.42 (March 2024)",
            ],
            "cpu_targets": [
                "AMD Zen 3+ (Family 19h)",
                "Intel 12th-Gen Alder Lake-N N100 (Gracemont)",
                "Intel Core Ultra Meteor Lake 105UL & 125H (Redwood Cove / Crestmont)",
            ],
            "avx512_policy": "ABSENT_BY_TARGET_SPEC (EVEX 0x62 traps precise illegal insn mcause=2)",
            "vlen_tier_contract": {
                "VLEN_256_PRIMARY": "Injective 1:1 YMM0..YMM15 -> RVV v0..v15 (LMUL=1, SEW=32, vl=8 for 256b VEX.L=1; vl=4 for 128b VEX.L=0/SSE); requires CORE_VLEN=256 build/55nm macro closure",
                "VLEN_128_STD_PROD": "1:1 XMM0..XMM15 -> v0..v15 (LMUL=1, vl=4) native on W4_STD_PROD; 256b YMM uses LMUL=2 even pairs v0..v14 or 2x128b split",
                "VLEN_512_FORMAL_RTL": "RTL/formal vector parameterization tier only (never AVX-512)",
            },
            "feature_matrix": {
                "BASE_64_REX_ALU_MEM_BR": "HW_DIRECT",
                "ZEXT32_EAX_UPPER_CLEAR": "HW_DIRECT",
                "PARTIAL_REG_8_16_MERGE": "SW_ASSIST (cause=22)",
                "BMI1_BSR_BSF_TZCNT": "HW_DIRECT (BSR32=31^clz32, BSR64=63^clz64)",
                "LZCNT_POPCNT": "HW_DIRECT",
                "LOCK_XADD_XCHG_ZTSO": "HW_DIRECT (Zacas/Zaamo + Ztso)",
                "LOCK_CMPXCHG_FLAGS": "SW_ASSIST (exact RAX + ZF)",
                "SSE4_1_SSE4_2_128B": "HW_DIRECT (core int/fp) + SPEC_TRAP (PCMPESTRI/CRC32)",
                "AVX_AVX2_FMA3_256B": "HW_DIRECT (VLEN=256 LMUL=1 1:1 YMM0..15; VLEN=128 LMUL=2/split)",
                "AVX_VNNI_SHA_VAES_GFNI": "SPEC_TRAP (mcause=2 -> S-mode emulation)",
                "EVEX_AVX512": "UNIMPLEMENTED (mcause=2)",
            },
        },
        "hw_caps_req": [
            "CAP_ZTSO", "CAP_ZACAS", "CAP_ZALASR", "CAP_ZBB", "CAP_ZICOND",
            "CAP_RVV128", "CAP_LINMEM_GUARD", "CAP_SRAM_LUT_256",
            "CAP_AUX6_RENAME", "CAP_SYS_INTERCEPT", "CAP_PARSEVM_PREFIX", "CAP_VM_FETCH_16B",
        ],
        "budgets": {"ParseStepBudget": 96, "ShortExpansionMax": 4, "OverflowCamEntries": 32},
        "stack_rat": {"enabled": False, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": False},
        "linmem_guard": {"enabled": False, "addr_bits": 48, "guard_width_bits": 66, "page_bytes": 4096},
        "prefix_spec": {
            "max_prefixes": 4,
            "escape_bytes": ["0x0F"],
            "flag_bits": {"op_size": 0, "seg_cs": 1, "ext_reg": 2, "rep_f3": 3, "lock_atomic": 4, "sec_table": 5, "vec_128": 6, "w64": 7},
        },
        "macro_boundary": {"min_bytes": 1, "max_bytes": 15, "atomic_rollback": True, "sys_intercept_cause": 22, "aux6_rename": True, "pmlen16": False},
        "sram_lut": {"op_shift": 0, "op_mask": "0xFF", "mode_val": "0x0A", "mode_mask": "0xFF", "entries": lut_entries},
        "cam_rules": cam_rules,
        "parsevm_program": pvm,
        "emitter_templates": tpls,
    }
    idl = _load_idl()
    cp = compile_pack_v2(raw, idl, verify_signature=False)
    raw["signature"] = {
        "algorithm": "sha256+crc32",
        "pack_hash": f"0x{cp.pack_hash:08x}",
        "crc32": f"0x{cp.crc32:08x}",
        "sha256": cp.sha256_hex,
    }
    compile_pack_v2(raw, idl, verify_signature=True)
    return raw


# =============================================================================
# 3. ARMv8.2-A A64 Pack Builder (`aarch64_v82a_v1.json`, mode_val=0x0B)
# =============================================================================

def build_aarch64_v82a_v1_dict() -> Dict[str, Any]:
    tpls: Dict[str, Any] = {
        "T_A64_NOP":     _make_tpl(0, "a64_ctrl", "UOP_ALU", "ALU_ADD", push=0, aux=1, use_imm=True, min_len=4, max_len=4),
        "T_A64_SVC":     _make_tpl(1, "a64_sys", "UOP_SYSTEM", "SYS_INTERCEPT", push=0, is_sys_intercept=True, min_len=4, max_len=4),
        "T_A64_ADDI_X":  _make_tpl(2, "a64_alu_imm", "UOP_ALU", "ALU_ADD", width="64b", use_imm=True, min_len=4, max_len=4),
        "T_A64_ADDI_W":  _make_tpl(3, "a64_alu_imm", "UOP_ALU", "ALU_ADDW", width="32b", use_imm=True, zext32=True, min_len=4, max_len=4),
        "T_A64_SUBI_X":  _make_tpl(4, "a64_alu_imm", "UOP_ALU", "ALU_SUB", width="64b", use_imm=True, min_len=4, max_len=4),
        "T_A64_SUBI_W":  _make_tpl(5, "a64_alu_imm", "UOP_ALU", "ALU_SUBW", width="32b", use_imm=True, zext32=True, min_len=4, max_len=4),
        "T_A64_ADDSI_X": _make_tpl(6, "a64_flags", "UOP_ALU", "ALU_ADDS", width="64b", use_imm=True, wr_aux6=True, min_len=4, max_len=4),
        "T_A64_ADDSI_W": _make_tpl(7, "a64_flags", "UOP_ALU", "ALU_ADDS", width="32b", use_imm=True, wr_aux6=True, zext32=True, min_len=4, max_len=4),
        "T_A64_SUBSI_X": _make_tpl(8, "a64_flags", "UOP_ALU", "ALU_SUBS", width="64b", use_imm=True, wr_aux6=True, min_len=4, max_len=4),
        "T_A64_SUBSI_W": _make_tpl(9, "a64_flags", "UOP_ALU", "ALU_SUBS", width="32b", use_imm=True, wr_aux6=True, zext32=True, min_len=4, max_len=4),
        "T_A64_ADD_X":   _make_tpl(10, "a64_alu_reg", "UOP_ALU", "ALU_ADD", width="64b", min_len=4, max_len=4),
        "T_A64_ADD_W":   _make_tpl(11, "a64_alu_reg", "UOP_ALU", "ALU_ADDW", width="32b", zext32=True, min_len=4, max_len=4),
        "T_A64_SUB_X":   _make_tpl(12, "a64_alu_reg", "UOP_ALU", "ALU_SUB", width="64b", min_len=4, max_len=4),
        "T_A64_SUB_W":   _make_tpl(13, "a64_alu_reg", "UOP_ALU", "ALU_SUBW", width="32b", zext32=True, min_len=4, max_len=4),
        "T_A64_ADDS_X":  _make_tpl(14, "a64_flags", "UOP_ALU", "ALU_ADDS", width="64b", wr_aux6=True, min_len=4, max_len=4),
        "T_A64_ADDS_W":  _make_tpl(15, "a64_flags", "UOP_ALU", "ALU_ADDS", width="32b", wr_aux6=True, zext32=True, min_len=4, max_len=4),
        "T_A64_SUBS_X":  _make_tpl(16, "a64_flags", "UOP_ALU", "ALU_SUBS", width="64b", wr_aux6=True, min_len=4, max_len=4),
        "T_A64_SUBS_W":  _make_tpl(17, "a64_flags", "UOP_ALU", "ALU_SUBS", width="32b", wr_aux6=True, zext32=True, min_len=4, max_len=4),
        "T_A64_AND_X":   _make_tpl(18, "a64_logic", "UOP_ALU", "ALU_AND", width="64b", min_len=4, max_len=4),
        "T_A64_AND_W":   _make_tpl(19, "a64_logic", "UOP_ALU", "ALU_AND", width="32b", zext32=True, min_len=4, max_len=4),
        "T_A64_ORR_X":   _make_tpl(20, "a64_logic", "UOP_ALU", "ALU_OR", width="64b", min_len=4, max_len=4),
        "T_A64_ORR_W":   _make_tpl(21, "a64_logic", "UOP_ALU", "ALU_OR", width="32b", zext32=True, min_len=4, max_len=4),
        "T_A64_EOR_X":   _make_tpl(22, "a64_logic", "UOP_ALU", "ALU_XOR", width="64b", min_len=4, max_len=4),
        "T_A64_EOR_W":   _make_tpl(23, "a64_logic", "UOP_ALU", "ALU_XOR", width="32b", zext32=True, min_len=4, max_len=4),
        "T_A64_ANDS_X":  _make_tpl(24, "a64_flags", "UOP_ALU", "ALU_AND", width="64b", wr_aux6=True, min_len=4, max_len=4),
        "T_A64_MOVZ_X":  _make_tpl(25, "a64_mov", "UOP_ALU", "ALU_ADD", width="64b", use_imm=True, min_len=4, max_len=4),
        "T_A64_MOVZ_W":  _make_tpl(26, "a64_mov", "UOP_ALU", "ALU_ADD", width="32b", use_imm=True, zext32=True, min_len=4, max_len=4),
        "T_A64_LSLV_X":  _make_tpl(27, "a64_shift", "UOP_ALU", "ALU_SLL", width="64b", min_len=4, max_len=4),
        "T_A64_LSRV_X":  _make_tpl(28, "a64_shift", "UOP_ALU", "ALU_SRL", width="64b", min_len=4, max_len=4),
        "T_A64_ASRV_X":  _make_tpl(29, "a64_shift", "UOP_ALU", "ALU_SRA", width="64b", min_len=4, max_len=4),
        "T_A64_CLZ_X":   _make_tpl(30, "a64_bit", "UOP_ALU", "ALU_CLZ", width="64b", min_len=4, max_len=4),
        "T_A64_CLZ_W":   _make_tpl(31, "a64_bit", "UOP_ALU", "ALU_CLZW", width="32b", min_len=4, max_len=4),
        "T_A64_MUL_X":   _make_tpl(32, "a64_mul", "UOP_MULDIV", "MD_MUL", width="64b", min_len=4, max_len=4),
        "T_A64_MUL_W":   _make_tpl(33, "a64_mul", "UOP_MULDIV", "MD_MULW", width="32b", zext32=True, min_len=4, max_len=4),
        "T_A64_CSEL_EQ": _make_tpl(34, "a64_csel", "UOP_ALU", "ALU_CMOV_AUX6", width="64b", rd_aux6=True, aux=0, cmov2_aux6=True, min_len=4, max_len=4),
        "T_A64_CSEL_NE": _make_tpl(35, "a64_csel", "UOP_ALU", "ALU_CMOV_AUX6", width="64b", rd_aux6=True, aux=1, cmov2_aux6=True, min_len=4, max_len=4),
        "T_A64_B":    _make_tpl(36, "a64_br", "UOP_BRANCH", "BR_EQ", push=0, aux=0, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_EQ": _make_tpl(37, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=0, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_NE": _make_tpl(38, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=1, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_HS": _make_tpl(39, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=3, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_LO": _make_tpl(40, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=2, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_LT": _make_tpl(41, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=4, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_GE": _make_tpl(42, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=5, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_B_LE": _make_tpl(43, "a64_br", "UOP_BRANCH", "BR_AUX6_CC", push=0, rd_aux6=True, aux=6, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_CBZ":  _make_tpl(44, "a64_br", "UOP_BRANCH", "BR_EQ", push=0, aux=0, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_CBNZ": _make_tpl(45, "a64_br", "UOP_BRANCH", "BR_NE", push=0, aux=1, pc_rel_start=True, min_len=4, max_len=4),
        "T_A64_LDR_X":     _make_tpl(46, "a64_mem", "UOP_LOAD", "MEM_LD", width="64b", op_kind="linmem_load", min_len=4, max_len=4),
        "T_A64_STR_X":     _make_tpl(47, "a64_mem", "UOP_STORE", "MEM_SD", width="64b", push=0, op_kind="linmem_store", min_len=4, max_len=4),
        "T_A64_LDR_W":     _make_tpl(48, "a64_mem", "UOP_LOAD", "MEM_LWU", width="32b", op_kind="linmem_load", min_len=4, max_len=4),
        "T_A64_STR_W":     _make_tpl(49, "a64_mem", "UOP_STORE", "MEM_SW", width="32b", push=0, op_kind="linmem_store", min_len=4, max_len=4),
        "T_A64_LDAR_X":    _make_tpl(50, "a64_atomic", "UOP_LOAD", "MEM_LD_AQ", width="64b", op_kind="linmem_load", min_len=4, max_len=4),
        "T_A64_STLR_X":    _make_tpl(51, "a64_atomic", "UOP_STORE", "MEM_SD_RL", width="64b", push=0, op_kind="linmem_store", min_len=4, max_len=4),
        "T_A64_CAS_X":     _make_tpl(52, "a64_atomic", "UOP_LOAD", "AMO_CAS", width="64b", op_kind="linmem_atomic", min_len=4, max_len=4),
        "T_A64_SW_ASSIST": _make_tpl(54, "a64_sw_assist", "UOP_SYSTEM", "SYS_INTERCEPT", push=0, aux=1, is_sys_intercept=True, min_len=4, max_len=4),
        "T_A64_LDR_Q":     _make_tpl(55, "a64_simd", "UOP_VEC", "RVV_VLE32", width="v128_i32", aux=2, min_len=4, max_len=4),
        "T_A64_STR_Q":     _make_tpl(56, "a64_simd", "UOP_VEC", "RVV_VSE32", width="v128_i32", aux=2, min_len=4, max_len=4),
        "T_A64_VADD_4S":   _make_tpl(57, "a64_simd", "UOP_VEC", "RVV_VADD_VV", width="v128_i32", min_len=4, max_len=4),
        "T_A64_VFADD_4S":  _make_tpl(59, "a64_simd", "UOP_VEC", "RVV_VFADD_VV", width="v128_f32", min_len=4, max_len=4),
        "T_A64_VFMUL_4S":  _make_tpl(60, "a64_simd", "UOP_VEC", "RVV_VFMUL_VV", width="v128_f32", min_len=4, max_len=4),
    }

    F3_SOLO_BRK = 0x00050100
    pvm: List[Dict[str, Any]] = []

    def accept_a64(tname: str, *, lbl: Optional[str] = None) -> None:
        tid = int(tpls[tname]["id"])
        ins: Dict[str, Any] = {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f"0x{F3_SOLO_BRK | tid:08x}"}
        if lbl:
            ins["label"] = lbl
        pvm.append(ins)
        pvm.append({"op": "ACCEPT", "cond_mode": 0, "template": tname})

    def map_a64_field(hi: int, lo: int, shift: int, *, allow_sp: bool, first_slot: bool, to_field: bool, tag: str) -> None:
        if first_slot:
            pvm.append({"op": "VEC_HINT", "dst": 0, "cond_mode": 2, "hint": 0})
        pvm.append({"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": hi, "lo": lo, "shift": 0})
        if not allow_sp:
            pvm.append({"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 31})
            pvm.append({"op": "BRANCH_FWD", "cond_mode": 1, "target": f"_xzr_{tag}"})
        pvm.extend([
            {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0},
            {"op": "BRANCH_FWD", "cond_mode": 2, "target": f"_w_{tag}"},
            {"op": "VEC_HINT", "dst": 2, "cond_mode": 2, "hint": 28},
            {
                "label": f"_w_{tag}",
                "op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 5, "lo": 0,
                "shift": shift, "or_acc": True, "to_field": to_field,
            },
        ])
        if not allow_sp:
            if to_field:
                pvm.append({"label": f"_xzr_{tag}", "op": "SET_FIELD", "dst": 0, "src": 0, "cond_mode": 0})
            else:
                pvm.append({"label": f"_xzr_{tag}", "op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0})

    pvm.extend([
        {"label": "root", "op": "PEEK_LE", "dst": 1, "nbytes": 4},
        {"label": "p_reject", "op": "REJECT"},
    ])

    # 1. ADD/SUB/ADDS/SUBS (imm)
    pvm.extend([
        {"label": "p_addsub_imm", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": "0x00800000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_reject"},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 5, "lo": 0, "shift": 24},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 21, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": "0x00400000"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_asi_ns"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 21, "lo": 10, "shift": 12},
        {"label": "_asi_ns", "op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
    ])
    map_a64_field(9, 5, 8, allow_sp=True, first_slot=True, to_field=False, tag="asi_rn")
    pvm.extend([
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": "0x20000000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_asi_s"},
    ])
    map_a64_field(4, 0, 0, allow_sp=True, first_slot=False, to_field=True, tag="asi_rd_sp")
    pvm.append({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_lut_tpl_fin"})
    pvm.append({"label": "_asi_s", "op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0})
    map_a64_field(4, 0, 0, allow_sp=False, first_slot=False, to_field=True, tag="asi_rd_xzr")
    pvm.append({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_lut_tpl_fin"})

    # 2. 3-Register Shifted ALU + MUL/CLZ/Shifts/CSEL
    pvm.extend([
        {"label": "p_alu_rrr", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 15, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_reject"},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 5, "lo": 0, "shift": 24},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_rrr_u"},

        {"label": "p_dp_misc", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 5, "lo": 0, "shift": 24},
        {"op": "VEC_HINT", "dst": 2, "cond_mode": 2, "hint": 1},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 0, "lo": 0, "shift": 31, "or_acc": True},

        {"label": "p_rrr_u", "op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0},
    ])
    map_a64_field(4, 0, 0, allow_sp=False, first_slot=True, to_field=False, tag="r3_d")
    map_a64_field(9, 5, 8, allow_sp=False, first_slot=False, to_field=False, tag="r3_n")
    map_a64_field(20, 16, 16, allow_sp=False, first_slot=False, to_field=True, tag="r3_m")
    pvm.extend([
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": "0x80000000"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_lut_tpl_fin"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 31, "lo": 24, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": "0x9A"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_lut_tpl_fin"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 23, "lo": 21, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 4},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_csel"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 11, "lo": 10, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 27:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_A64_LSLV_X"},
        {"label": "_csel", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 12, "lo": 12, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 34:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_A64_CSEL_EQ"},
    ])

    # 3. MOVZ + Branches
    pvm.extend([
        {"label": "p_movz", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 5, "lo": 0, "shift": 24},
    ])
    map_a64_field(4, 0, 0, allow_sp=False, first_slot=True, to_field=True, tag="mvz")
    pvm.extend([
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 22, "lo": 21, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 1},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mvz16"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 20, "lo": 5, "shift": 0},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_lut_tpl_fin"},
        {"label": "_mvz16", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 20, "lo": 5, "shift": 16},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_lut_tpl_fin"},

        {"label": "p_b_uncond", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "SET_FIELD", "dst": 0, "cond_mode": 1, "imm32": 0},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 25, "lo": 0, "shift": 2, "sign_ext": True, "to_field": True},
    ])
    accept_a64("T_A64_B")

    pvm.extend([
        {"label": "p_b_cond", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "SET_FIELD", "dst": 0, "cond_mode": 1, "imm32": 0},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 3, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": "0x0000000C"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_bc_03"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 11},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_bc_lt"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 10},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_bc_ge"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 13},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_bc_le"},
        {"op": "REJECT"},
        {"label": "_bc_03", "op": "SET_FIELD", "dst": 3, "src": 3, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 37:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_A64_B_EQ"},
    ])
    accept_a64("T_A64_B_LT", lbl="_bc_lt")
    accept_a64("T_A64_B_GE", lbl="_bc_ge")
    accept_a64("T_A64_B_LE", lbl="_bc_le")

    pvm.extend([
        {"label": "p_cbz", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 5, "lo": 0, "shift": 24},
    ])
    map_a64_field(4, 0, 8, allow_sp=False, first_slot=True, to_field=True, tag="cbz")
    pvm.extend([
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_lut_tpl_fin"},
    ])

    # 4. Shared Base(Rn=SP) + Target(Rt=XZR) unpacker for `p_ls_uimm` & `p_atomics_c8`
    pvm.extend([
        {"label": "p_ls_uimm", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 5, "lo": 0, "shift": 24},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_mem_base_rt"},
        {"label": "p_atomics_c8", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "VEC_HINT", "dst": 3, "cond_mode": 2, "hint": 1},
        {"label": "p_mem_base_rt", "op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0},
    ])
    map_a64_field(9, 5, 8, allow_sp=True, first_slot=True, to_field=False, tag="mbr_rn")
    map_a64_field(4, 0, 0, allow_sp=False, first_slot=False, to_field=False, tag="mbr_rt")
    pvm.extend([
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 1},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_c8_post"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": "0x40000000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ls_off8"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 21, "lo": 10, "shift": 2},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_ls_dir"},
        {"label": "_ls_off8", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 21, "lo": 10, "shift": 3},
        {"label": "_ls_dir", "op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": "0x00400000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ls_is_ldr"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 5, "lo": 0, "shift": 16},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 8, "shift": 8},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 21, "lo": 16, "shift": 16, "or_acc": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 29, "lo": 24, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK + 1:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_A64_STR_X"},
        {"label": "_ls_is_ldr", "op": "SET_FIELD", "dst": 0, "src": 0, "cond_mode": 0},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_lut_tpl_fin"},

        {"label": "_c8_post", "op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": 0},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 23, "lo": 21, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_at_sw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 4},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_at_stlr"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 5},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_at_cas"},
        {"op": "SET_FIELD", "dst": 0, "src": 0, "cond_mode": 0},
    ])
    accept_a64("T_A64_LDAR_X")
    pvm.extend([
        {"label": "_at_stlr", "op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 5, "lo": 0, "shift": 16},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 8, "shift": 8},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 21, "lo": 16, "shift": 16, "or_acc": True, "to_field": True},
    ])
    accept_a64("T_A64_STLR_X")
    accept_a64("T_A64_SW_ASSIST", lbl="_at_sw")
    pvm.extend([
        {"label": "_at_cas", "op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 5, "lo": 0, "shift": 16},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 13, "lo": 8, "shift": 8},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 21, "lo": 16, "shift": 16, "or_acc": True},
    ])
    map_a64_field(20, 16, 0, allow_sp=False, first_slot=False, to_field=True, tag="cas_rs")
    accept_a64("T_A64_CAS_X")

    # 5. AdvSIMD (NOP D503201F & SVC D4000001 handled in 1 cycle by Tier-2 CAM!)
    pvm.extend([
        {"label": "p_simd_ls_3d", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 3, "lo": 0, "shift": 0},
    ])
    map_a64_field(9, 5, 8, allow_sp=True, first_slot=False, to_field=True, tag="simd_rn")
    pvm.extend([
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": "0x00400000"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ldr_q"},
    ])
    accept_a64("T_A64_STR_Q")
    accept_a64("T_A64_LDR_Q", lbl="_ldr_q")

    pvm.extend([
        {"label": "p_simd_4e", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 3, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 19, "lo": 16, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 8, "lo": 5, "shift": 16, "or_acc": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 1, "hi": 15, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": "0x21"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vadd4s"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": "0x35"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vfadd4s"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": "0x37"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_vfmul4s"},
        {"op": "REJECT"},
    ])
    accept_a64("T_A64_VADD_4S", lbl="_vadd4s")
    accept_a64("T_A64_VFADD_4S", lbl="_vfadd4s")
    accept_a64("T_A64_VFMUL_4S", lbl="_vfmul4s")

    pvm.extend([
        {"label": "p_lut_tpl_fin", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 29, "lo": 24, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f"0x{F3_SOLO_BRK:08x}"},
        {"op": "ACCEPT", "cond_mode": 0, "template": "T_A64_NOP"},
    ])

    lut_entries: List[Dict[str, Any]] = [
        {"opcode": "0x91", "name": "a64_addi_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_ADDI_X",  "category": "a64_alu_imm"},
        {"opcode": "0x11", "name": "a64_addi_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_ADDI_W",  "category": "a64_alu_imm"},
        {"opcode": "0xD1", "name": "a64_subi_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_SUBI_X",  "category": "a64_alu_imm"},
        {"opcode": "0x51", "name": "a64_subi_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_SUBI_W",  "category": "a64_alu_imm"},
        {"opcode": "0xB1", "name": "a64_addsi_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_ADDSI_X", "category": "a64_flags"},
        {"opcode": "0x31", "name": "a64_addsi_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_ADDSI_W", "category": "a64_flags"},
        {"opcode": "0xF1", "name": "a64_subsi_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_SUBSI_X", "category": "a64_flags"},
        {"opcode": "0x71", "name": "a64_subsi_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_addsub_imm", "template": "T_A64_SUBSI_W", "category": "a64_flags"},
        {"opcode": "0x8B", "name": "a64_add_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ADD_X",  "category": "a64_alu_reg"},
        {"opcode": "0x0B", "name": "a64_add_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ADD_W",  "category": "a64_alu_reg"},
        {"opcode": "0xCB", "name": "a64_sub_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_SUB_X",  "category": "a64_alu_reg"},
        {"opcode": "0x4B", "name": "a64_sub_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_SUB_W",  "category": "a64_alu_reg"},
        {"opcode": "0xAB", "name": "a64_adds_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ADDS_X", "category": "a64_flags"},
        {"opcode": "0x2B", "name": "a64_adds_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ADDS_W", "category": "a64_flags"},
        {"opcode": "0xEB", "name": "a64_subs_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_SUBS_X", "category": "a64_flags"},
        {"opcode": "0x6B", "name": "a64_subs_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_SUBS_W", "category": "a64_flags"},
        {"opcode": "0x8A", "name": "a64_and_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_AND_X",  "category": "a64_logic"},
        {"opcode": "0x0A", "name": "a64_and_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_AND_W",  "category": "a64_logic"},
        {"opcode": "0xAA", "name": "a64_orr_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ORR_X",  "category": "a64_logic"},
        {"opcode": "0x2A", "name": "a64_orr_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ORR_W",  "category": "a64_logic"},
        {"opcode": "0xCA", "name": "a64_eor_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_EOR_X",  "category": "a64_logic"},
        {"opcode": "0x4A", "name": "a64_eor_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_EOR_W",  "category": "a64_logic"},
        {"opcode": "0xEA", "name": "a64_ands_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_alu_rrr", "template": "T_A64_ANDS_X", "category": "a64_flags"},
        {"opcode": "0xD2", "name": "a64_movz_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_movz", "template": "T_A64_MOVZ_X", "category": "a64_mov"},
        {"opcode": "0x52", "name": "a64_movz_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_movz", "template": "T_A64_MOVZ_W", "category": "a64_mov"},
        {"opcode": "0x9A", "name": "a64_csel_sh_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_dp_misc", "template": "T_A64_CSEL_EQ", "category": "a64_csel"},
        {"opcode": "0xDA", "name": "a64_clz_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_dp_misc", "template": "T_A64_CLZ_X",  "category": "a64_bit"},
        {"opcode": "0x5A", "name": "a64_clz_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_dp_misc", "template": "T_A64_CLZ_W",  "category": "a64_bit"},
        {"opcode": "0x9B", "name": "a64_mul_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_dp_misc", "template": "T_A64_MUL_X",  "category": "a64_mul"},
        {"opcode": "0x1B", "name": "a64_mul_w",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_dp_misc", "template": "T_A64_MUL_W",  "category": "a64_mul"},
        {"opcode": "0x14", "name": "a64_b_fwd",    "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_b_uncond", "template": "T_A64_B", "category": "a64_br"},
        {"opcode": "0x15", "name": "a64_b_fwd_hi", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_b_uncond", "template": "T_A64_B", "category": "a64_br"},
        {"opcode": "0x16", "name": "a64_b_bwd_hi", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_b_uncond", "template": "T_A64_B", "category": "a64_br"},
        {"opcode": "0x17", "name": "a64_b_bwd",    "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_b_uncond", "template": "T_A64_B", "category": "a64_br"},
        {"opcode": "0x54", "name": "a64_b_cond", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_b_cond",   "template": "T_A64_B_EQ", "category": "a64_br"},
        {"opcode": "0xB4", "name": "a64_cbz_x",  "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_cbz",      "template": "T_A64_CBZ", "category": "a64_br"},
        {"opcode": "0xB5", "name": "a64_cbnz_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_cbz",      "template": "T_A64_CBNZ", "category": "a64_br"},
        {"opcode": "0xF9", "name": "a64_ldr_str_x", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_ls_uimm", "template": "T_A64_LDR_X", "category": "a64_mem"},
        {"opcode": "0xB9", "name": "a64_ldr_str_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_ls_uimm", "template": "T_A64_LDR_W", "category": "a64_mem"},
        {"opcode": "0xC8", "name": "a64_atomics_c8", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_atomics_c8", "template": "T_A64_CAS_X", "category": "a64_atomic"},
        {"opcode": "0x3D", "name": "a64_simd_ls_q", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_simd_ls_3d", "template": "T_A64_LDR_Q", "category": "a64_simd"},
        {"opcode": "0x4E", "name": "a64_simd_4s",   "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_simd_4e",   "template": "T_A64_VADD_4S", "category": "a64_simd"},
    ]
    cam_rules = [
        {"name": "A64_EXACT_NOP_D503201F", "priority": 0, "mask": "0xFFFFFFFF", "pattern": "0xD503201F", "mode_val": "0x0B", "mode_mask": "0xFF", "insn_len": 4, "template": "T_A64_NOP", "fields": []},
        {"name": "A64_SVC_EL0_D4", "priority": 1, "mask": "0xFFE0001F", "pattern": "0xD4000001", "mode_val": "0x0B", "mode_mask": "0xFF", "insn_len": 4, "template": "T_A64_SVC", "fields": []},
    ]

    raw: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": "aarch64_v82a_v1",
        "isa_family": "aarch64_armv8_2a_cortex_a76_v1",
        "version": "1.0.0",
        "manifest_magic": "0x43484d34",
        "target_core": "MosaicRV W4-Chimera-MPU / W4-SMT Chimera v2.5 VM-Passthrough",
        "r01_compliance": "zero_hardcoded_external_isa_generic_dynamic_pack_only",
        "pack_req_ztso": 0,
        "spec_provenance": {
            "isa": "ARMv8.2-A A64",
            "frozen_specs": [
                "Arm Architecture Reference Manual for A-profile architecture ARM DDI 0487K.a (ARMv8.2-A A64)",
            ],
            "cpu_targets": ["Arm Cortex-A76 (ARMv8.2-A + LSE + AdvSIMD/FP + DotProd)"],
            "sp_vs_xzr_disambiguation": "Encoding 31 maps to x31 (SP) on ADD/SUB(imm) Rd/Rn, ADDS/SUBS(imm) Rn, and LDR/STR/LDAR/STLR/CAS base Rn; maps to x0 (XZR/WZR) on shifted-reg ALU, ADDS/SUBS/CMP/CMN Rd, CSEL, CBZ/CBNZ, and LDR/STR/CAS data operands",
            "aux6_carry_mapping": "mosaic_cluster SUBS sets aux6[5]=borrow (a<b); B.HS/B.CS maps to !borrow (aux=3) and B.LO/B.CC maps to borrow (aux=2)",
            "feature_matrix": {
                "NOP_D503201F": "HW_DIRECT (never SYS_INTERCEPT)",
                "ADD_SUB_REG_IMM_64X_32W_ZEXT": "HW_DIRECT (fixes 8B020020 & 91000420)",
                "SP_VS_XZR_ENCODING_31": "HW_DIRECT",
                "NZCV_AUX6_BCOND_CSEL_CBZ": "HW_DIRECT",
                "B_UNCOND_IMM26": "HW_DIRECT (opcodes 0x14..0x17, full signed 26-bit word offset: [-128 MiB, +128 MiB - 4])",
                "BL_IMM26": "UNMAPPED_TRAP (opcodes 0x94..0x97 fail-closed mcause=2 in aarch64_v82a_v1; supported in aarch64_omni_v2)",
                "LDR_STR_64X_32W_ZEXT": "HW_DIRECT",
                "LDAR_STLR_LDAXR_CAS_LSE": "HW_DIRECT (Zalasr + Zacas)",
                "STLXR_EXCLUSIVE_STATUS": "SW_ASSIST (cause=22 exclusive monitor)",
                "SVC_EL0_SYSCALL": "HW_DIRECT -> EXC_VIRTUAL_INSN (cause=22)",
                "ADVSIMD_128B_Q_4S": "HW_DIRECT (RVV 128b V0..V15 -> v0..v15)",
                "DOTPROD_CRYPTO_FP16": "SPEC_TRAP (mcause=2)",
            },
        },
        "hw_caps_req": [
            "CAP_ZACAS", "CAP_ZALASR", "CAP_ZBB", "CAP_ZICOND",
            "CAP_RVV128", "CAP_LINMEM_GUARD", "CAP_SRAM_LUT_256",
            "CAP_AUX6_RENAME", "CAP_PMLEN16", "CAP_SYS_INTERCEPT", "CAP_PARSEVM_PREFIX", "CAP_VM_FETCH_16B",
        ],
        "budgets": {"ParseStepBudget": 96, "ShortExpansionMax": 4, "OverflowCamEntries": 32},
        "stack_rat": {"enabled": False, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": False},
        "linmem_guard": {"enabled": False, "addr_bits": 48, "guard_width_bits": 66, "page_bytes": 16384},
        "macro_boundary": {"min_bytes": 4, "max_bytes": 4, "atomic_rollback": True, "sys_intercept_cause": 22, "aux6_rename": True, "pmlen16": True},
        "sram_lut": {"op_shift": 24, "op_mask": "0xFF", "mode_val": "0x0B", "mode_mask": "0xFF", "entries": lut_entries},
        "cam_rules": cam_rules,
        "parsevm_program": pvm,
        "emitter_templates": tpls,
    }
    idl = _load_idl()
    cp = compile_pack_v2(raw, idl, verify_signature=False)
    raw["signature"] = {
        "algorithm": "sha256+crc32",
        "pack_hash": f"0x{cp.pack_hash:08x}",
        "crc32": f"0x{cp.crc32:08x}",
        "sha256": cp.sha256_hex,
    }
    compile_pack_v2(raw, idl, verify_signature=True)
    return raw


# =============================================================================
# 4. Cycle-Exact RTL ParseVM + Template Reference Decoder & Clang MC Checker
# =============================================================================

def _extract_bits(val: int, off: int, wid: int, signed: bool) -> int:
    mask = (1 << wid) - 1
    raw = (val >> off) & mask
    if signed and wid > 0 and ((raw >> (wid - 1)) & 1):
        raw |= (~0 << wid) & MASK64
    return raw & MASK64


def simulate_hw_decode(raw: Dict[str, Any], cp: CompiledPackV2, insn_bytes: bytes, mode_key: int) -> Dict[str, Any]:
    """Executes the exact compiled hardware LUT -> CAM -> ParseVM tables from `raw`/`cp`."""
    valid_bytes = min(len(insn_bytes), 16)
    win = int.from_bytes(insn_bytes[:valid_bytes].ljust(16, b"\x00"), "little")
    id_to_tname = {int(v["id"]): k for k, v in raw["emitter_templates"].items()}
    parse_labels = {str(ins["label"]): i for i, ins in enumerate(raw["parsevm_program"]) if "label" in ins}

    op_shift = cp.sram_lut_op_shift
    op_mask = cp.sram_lut_op_mask
    lut_mode_ok = (mode_key & cp.sram_lut_mode_mask) == cp.sram_lut_mode_val
    if lut_mode_ok and (valid_bytes <= (op_shift >> 3)):
        return {"status": "need_more", "fault": 2}

    lut_by_opc = {parse_int(e["opcode"]): e for e in raw["sram_lut"]["entries"] if e.get("delegate_tier") not in ("cam", "trap")}
    trap_opcs = {parse_int(e["opcode"]) for e in raw["sram_lut"]["entries"] if e.get("delegate_tier") == "trap"}
    pc = 0
    ptr = 0
    fields = [0, 0, 0, 0]
    acc = [0, 0, 0, 0]
    f3_wr = False

    if lut_mode_ok:
        opc = ((win & MASK64) >> op_shift) & op_mask
        if opc in trap_opcs:
            return {"status": "reject", "fault": 1}
        if opc in lut_by_opc:
            ent = lut_by_opc[opc]
            ilen = parse_int(ent["insn_len"])
            if valid_bytes < ilen:
                return {"status": "need_more", "fault": 2}
            tname = str(ent["template"])
            tid = int(raw["emitter_templates"][tname]["id"])
            if ent.get("delegate_tier", "emit") == "emit":
                return {"status": "accept", "insn_len": ilen, "tpl_id": tid, "tpl_name": tname, "f0": 0, "f1": 0, "f3": (tid | 0x100)}
            pc = parse_labels[str(ent["parse_entry"])]
            ptr = ilen
            acc[0] = tid & 0x3F
            fields[3] = tid | 0x100
        else:
            for c in cp.cam_entries:
                if (mode_key & c.mode_mask) == c.mode_val and ((win & MASK64) & c.mask) == c.pattern:
                    if valid_bytes < c.insn_len:
                        return {"status": "need_more", "fault": 2}
                    f_cam = [0, 0, 0, c.tpl_id | 0x100]
                    for f_idx in range(4):
                        dw = (c.descs >> (f_idx * 16)) & 0xFFFF
                        f_wid = ((dw >> 6) & 0x1F) | (((dw >> 14) & 1) << 5)
                        if f_wid != 0:
                            f_off = (dw & 0x3F) | (((dw >> 15) & 1) << 6)
                            f_sgn = bool((dw >> 11) & 1)
                            sl = (dw >> 12) & 3
                            f_cam[sl] = _extract_bits(win, f_off, f_wid, f_sgn)
                    return {
                        "status": "accept", "insn_len": c.insn_len, "tpl_id": c.tpl_id,
                        "tpl_name": c.tpl_name, "f0": f_cam[0], "f1": f_cam[1], "f3": f_cam[3],
                    }

    pfx_flags = 0
    pfx_cnt = 0
    pred = False
    vm_len = 0
    for _step in range(128):
        if pc >= len(cp.parse_prog):
            return {"status": "reject", "fault": 3}
        w = cp.parse_prog[pc]
        op = w & 0xF
        dst = (w >> 4) & 0x3
        src = (w >> 6) & 0x3
        off = (w >> 8) & 0x3F
        wid = (w >> 14) & 0x3F
        cm = (w >> 20) & 0xF
        aux8 = (w >> 24) & 0xFF
        imm32 = (w >> 32) & MASK32
        sext32 = (imm32 | (~0 << 32)) & MASK64 if (imm32 & 0x80000000) else imm32
        next_pc = pc + 1

        if op == 4:  # TEST_MASK
            m = cm & 3
            if m == 0:
                r = ((acc[src] & MASK32) & imm32) != 0
            elif m == 1:
                r = ((acc[src] & 0xFFFF) & (imm32 & 0xFFFF)) == ((imm32 >> 16) & 0xFFFF)
            elif m == 2:
                r = (mode_key & (imm32 & 0xFF)) == ((imm32 >> 16) & 0xFF)
            else:
                r = (acc[src] & MASK32) == imm32
            pred = (not r) if (cm & 4) else r
        elif op == 5:  # BRANCH_FWD
            m = cm & 3
            take = (m == 0) or (m == 1 and pred) or (m == 2 and not pred)
            if take:
                next_pc = aux8 if (cm & 8) else (pc + aux8)
        elif op == 6:  # SET_FIELD
            if cm & 4:
                val = (acc[src] + sext32) & MASK64
            elif cm & 1:
                val = sext32 if (cm & 2) else imm32
            else:
                val = acc[src]
            fields[dst] = val
            if dst == 3:
                f3_wr = True
        elif op == 7:  # SET_LEN
            cand = ptr if (cm & 1) else (aux8 & 0x1F)
            if cand == 0 or cand > valid_bytes:
                return {"status": "need_more", "fault": 2}
            vm_len = cand
        elif op == 8:  # ACCEPT
            cand = vm_len if vm_len != 0 else ptr
            if cand == 0 or cand > valid_bytes:
                return {"status": "need_more", "fault": 2}
            raw_tid = (acc[src] & 0x3F) if (cm & 1) else (aux8 & 0x3F)
            f3_out = fields[3] if f3_wr else pfx_flags
            eff_tid = (f3_out & 0xFF) if (f3_out & 0x100) else raw_tid
            return {
                "status": "accept",
                "insn_len": cand,
                "tpl_id": eff_tid,
                "tpl_name": id_to_tname.get(eff_tid, f"UNKNOWN_{eff_tid}"),
                "f0": fields[0],
                "f1": fields[1],
                "f3": f3_out,
            }
        elif op == 9:  # REJECT
            return {"status": "reject", "fault": 1}
        elif op == 12:  # PEEK_LE
            sb = (off & 0xF) if (cm & 1) else (ptr + (off & 0xF))
            nb = 1 if (wid & 0xF) == 0 else min(wid & 0xF, 8)
            if sb + nb > valid_bytes:
                return {"status": "need_more", "fault": 2}
            val = ((win >> (sb * 8)) & MASK64) if nb == 8 else _extract_bits(win, sb * 8, nb * 8, bool(cm & 2))
            acc[dst] = val
            if cm & 8:
                fields[dst] = val
                if dst == 3:
                    f3_wr = True
            if not (cm & 4):
                ptr = sb + nb
        elif op == 13:  # PREFIX_ACC / VEC_HINT
            if (cm >> 2) == 3:
                vh = (acc[src] & 0xFF) if (cm & 1) else aux8
                pfx_flags |= 0x0040
                if cm & 2:
                    acc[dst] = vh
                    fields[dst] = vh
            elif cm & 4:
                acc[dst] = pfx_flags
            else:
                if ptr >= valid_bytes:
                    return {"status": "need_more", "fault": 2}
                b = (win >> (ptr * 8)) & 0xFF
                if (b & (imm32 & 0xFF)) == ((imm32 >> 8) & 0xFF):
                    if pfx_cnt >= 4 and (cm & 2):
                        return {"status": "reject", "fault": 1}
                    nf = pfx_flags | ((imm32 >> 16) & 0xFFFF)
                    if cm & 1:
                        nf = (nf & ~0x0F00) | ((b & 0xF) << 8)
                    pfx_flags = nf
                    ptr += 1
                    pfx_cnt = min(pfx_cnt + 1, 4)
                    pred = True
                else:
                    pred = False
        elif op == 14:  # SEC_DISPATCH
            if ptr >= valid_bytes:
                return {"status": "need_more", "fault": 2}
            b = (win >> (ptr * 8)) & 0xFF
            if (b & (imm32 & 0xFF)) == ((imm32 >> 8) & 0xFF):
                if ptr + 2 > valid_bytes:
                    return {"status": "need_more", "fault": 2}
                pfx_flags |= 0x0020
                ptr += 2 if (cm & 2) else 1
                pred = True
                acc[dst] = (win >> ((ptr - 1) * 8 if (cm & 2) else (ptr * 8))) & 0xFF
                if aux8 != 0:
                    next_pc = aux8 if (cm & 8) else (pc + aux8)
            else:
                pred = False
        elif op == 15:  # BITFIELD_ASM
            ext = _extract_bits(acc[src], off, wid if wid else 64, bool(cm & 2))
            sh = (ext << (aux8 & 0x3F)) & MASK64
            res = ((acc[dst] | sh) & MASK64) if (cm & 4) else sh
            acc[dst] = res
            if cm & 8:
                fields[dst] = res
                if dst == 3:
                    f3_wr = True
        else:
            return {"status": "reject", "fault": 3}
        pc = next_pc
    return {"status": "reject", "fault": 4}


def assemble_with_clang(target: str, march_flag: str, asm_lines: List[str]) -> List[Tuple[bytes, str]]:
    labeled = [".text"]
    for idx, ln in enumerate(asm_lines):
        labeled.append(f".globl _mc_i{idx}")
        labeled.append(f"_mc_i{idx}:")
        labeled.append(f"  {ln}")
    asm_src = "\n".join(labeled) + "\n"
    with tempfile.NamedTemporaryFile(suffix=".s", mode="w", encoding="utf-8") as fs, \
            tempfile.NamedTemporaryFile(suffix=".o") as fo:
        fs.write(asm_src)
        fs.flush()
        subprocess.run(["/usr/bin/clang", "-target", target, march_flag, "-c", fs.name, "-o", fo.name], check=True)
        out = subprocess.check_output(["/usr/bin/objdump", "-d", fo.name], text=True)

    buckets: Dict[int, Tuple[bytearray, List[str]]] = {}
    cur_idx: Optional[int] = None
    for line in out.splitlines():
        hm = re.match(r"^[0-9a-fA-F]+\s+<(?:_mc_i(\d+)|ltmp0)>:\s*$", line)
        if hm:
            cur_idx = int(hm.group(1)) if hm.group(1) is not None else 0
            buckets[cur_idx] = (bytearray(), [])
            continue
        if cur_idx is None:
            continue
        m = re.match(r"^\s*[0-9a-fA-F]+:\s+((?:[0-9a-fA-F]{2}\s+)+|[0-9a-fA-F]{8}\s+)\s*(.*)$", line)
        if not m:
            continue
        raw_hex = m.group(1).strip()
        dis = m.group(2).strip()
        if " " not in raw_hex and len(raw_hex) == 8:
            b = int(raw_hex, 16).to_bytes(4, "little")
        else:
            b = bytes(int(tok, 16) for tok in raw_hex.split())
        buckets[cur_idx][0].extend(b)
        if dis:
            buckets[cur_idx][1].append(dis)
    return [(bytes(buckets[i][0]), " ".join(buckets[i][1])) for i in range(len(asm_lines))]


def run_self_test(*, write_packs: bool = True, emit_headers_dir: Optional[Path] = None) -> Dict[str, Any]:
    idl = _load_idl()
    x86_raw = build_x86_64_modern_v1_dict()
    a64_raw = build_aarch64_v82a_v1_dict()
    cp_x86 = compile_pack_v2(x86_raw, idl, verify_signature=True)
    cp_a64 = compile_pack_v2(a64_raw, idl, verify_signature=True)

    if write_packs:
        X86_PACK_PATH.write_text(json.dumps(x86_raw, indent=2) + "\n", encoding="utf-8")
        A64_PACK_PATH.write_text(json.dumps(a64_raw, indent=2) + "\n", encoding="utf-8")

    out_dir = emit_headers_dir or DEFAULT_HW_OUT_DIR
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "x86_64_modern_v1_hw.h").write_text(
        serialize_pack_v2_hw_cpp_header(x86_raw, cp_x86, linmem_guard_hw=False), encoding="utf-8"
    )
    (out_dir / "aarch64_v82a_v1_hw.h").write_text(
        serialize_pack_v2_hw_cpp_header(a64_raw, cp_a64, linmem_guard_hw=False), encoding="utf-8"
    )

    x86_cases = [
        ("nop", "T_X86_NOP", 1, None),
        ("bsrl %ecx, %eax", "T_X86_BSR32", 3, (x86_gpr_to_rv(0), x86_gpr_to_rv(1), x86_gpr_to_rv(0))),
        ("bsrq %rcx, %rax", "T_X86_BSR64", 4, (x86_gpr_to_rv(0), x86_gpr_to_rv(1), x86_gpr_to_rv(0))),
        ("lzcntl %ecx, %eax", "T_X86_LZCNT32", 4, (x86_gpr_to_rv(0), x86_gpr_to_rv(1), x86_gpr_to_rv(0))),
        ("tzcntl %ecx, %eax", "T_X86_TZCNT32", 4, (x86_gpr_to_rv(0), x86_gpr_to_rv(1), x86_gpr_to_rv(0))),
        ("addl %ecx, %eax", "T_X86_ADD32", 2, (x86_gpr_to_rv(0), x86_gpr_to_rv(0), x86_gpr_to_rv(1))),
        ("addq %r9, %r8", "T_X86_ADD64", 3, (x86_gpr_to_rv(8), x86_gpr_to_rv(8), x86_gpr_to_rv(9))),
        ("subq %rdx, %rax", "T_X86_SUB64", 3, (x86_gpr_to_rv(0), x86_gpr_to_rv(0), x86_gpr_to_rv(2))),
        ("cmpq %rcx, %rax", "T_X86_CMP64", 3, (0, x86_gpr_to_rv(0), x86_gpr_to_rv(1))),
        ("cmoveq %rcx, %rax", "T_X86_CMOVE64", 4, (x86_gpr_to_rv(0), x86_gpr_to_rv(1), x86_gpr_to_rv(0))),
        ("lock xaddq %rcx, (%rdi)", "T_X86_LOCK_XADD64", 5, (x86_gpr_to_rv(1), x86_gpr_to_rv(7), x86_gpr_to_rv(1))),
        ("syscall", "T_X86_SYSCALL", 2, None),
        ("vpaddd %ymm2, %ymm1, %ymm0", "T_X86_VPADDD", 4, (0, 2, 1)),
        ("vpsubd %ymm10, %ymm9, %ymm8", "T_X86_VPSUBD", 5, (8, 10, 9)),
        ("vpmulld %ymm3, %ymm2, %ymm1", "T_X86_VPMULLD", 5, (1, 3, 2)),
        ("vfmadd231ps %ymm5, %ymm4, %ymm3", "T_X86_VFMADD231PS", 5, (3, 5, 4)),
    ]
    mc_x86 = assemble_with_clang("x86_64-apple-darwin", "-march=haswell", [c[0] for c in x86_cases])
    assert len(mc_x86) == len(x86_cases)
    assert mc_x86[1][0] == bytes.fromhex("0fbdc1")
    for (asm_s, exp_tpl, exp_len, exp_regs), (b_mc, _dis) in zip(x86_cases, mc_x86):
        dec = simulate_hw_decode(x86_raw, cp_x86, b_mc, 0x0A)
        assert dec["status"] == "accept", f"x86 '{asm_s}' ({b_mc.hex()}) failed decode: {dec}"
        assert dec["tpl_name"] == exp_tpl and dec["insn_len"] == exp_len, (
            f"x86 '{asm_s}' ({b_mc.hex()}): got {dec['tpl_name']} len={dec['insn_len']}, expected {exp_tpl} len={exp_len}"
        )
        if exp_regs is not None:
            f0 = dec["f0"]
            got_regs = (f0 & 0x3F, (f0 >> 8) & 0x3F, (f0 >> 16) & 0x3F)
            assert got_regs == exp_regs, f"x86 '{asm_s}' reg slots {got_regs} != {exp_regs}"

    assert simulate_hw_decode(x86_raw, cp_x86, bytes.fromhex("62f17d48fec2"), 0x0A)["status"] == "reject"
    assert simulate_hw_decode(x86_raw, cp_x86, bytes.fromhex("c4e279dcc1"), 0x0A)["status"] == "reject"
    assert simulate_hw_decode(x86_raw, cp_x86, bytes.fromhex("b02a"), 0x0A)["tpl_name"] == "T_X86_SW_ASSIST"
    j_dec = simulate_hw_decode(x86_raw, cp_x86, bytes.fromhex("74fe"), 0x0A)
    assert j_dec["tpl_name"] == "T_X86_JE" and j_dec["f1"] == ((-2) & MASK64)

    a64_cases = [
        ("nop", "T_A64_NOP", (0, 0, 0)),
        ("add x0, x1, x2", "T_A64_ADD_X", (28, 1, 2)),
        ("add x0, x1, #1", "T_A64_ADDI_X", (28, 1, 0)),
        ("add w0, w1, w2", "T_A64_ADD_W", (28, 1, 2)),
        ("add sp, sp, #16", "T_A64_ADDI_X", (31, 31, 0)),
        ("add x3, xzr, x1", "T_A64_ADD_X", (3, 0, 1)),
        ("cmp sp, #0", "T_A64_SUBSI_X", (0, 31, 0)),
        ("subs xzr, x1, x2", "T_A64_SUBS_X", (0, 1, 2)),
        ("csel x0, x1, x2, eq", "T_A64_CSEL_EQ", (28, 1, 2)),
        ("ldr x0, [sp, #8]", "T_A64_LDR_X", (28, 31, 0)),
        ("str xzr, [sp, #8]", "T_A64_STR_X", (0, 31, 0)),
        ("ldr w4, [x5, #4]", "T_A64_LDR_W", (4, 5, 0)),
        ("ldar x6, [x7]", "T_A64_LDAR_X", (6, 7, 0)),
        ("stlr x6, [x7]", "T_A64_STLR_X", (0, 7, 6)),
        ("cas x1, x2, [x3]", "T_A64_CAS_X", (1, 3, 2)),
        ("svc #0", "T_A64_SVC", None),
        ("add.4s v0, v1, v2", "T_A64_VADD_4S", (0, 2, 1)),
    ]
    mc_a64 = assemble_with_clang("arm64-apple-darwin", "-march=armv8.2-a", [c[0] for c in a64_cases])
    assert mc_a64[0][0] == (0xD503201F).to_bytes(4, "little")
    assert mc_a64[1][0] == (0x8B020020).to_bytes(4, "little")
    assert mc_a64[2][0] == (0x91000420).to_bytes(4, "little")
    for (asm_s, exp_tpl, exp_regs), (b_mc, _dis) in zip(a64_cases, mc_a64):
        dec = simulate_hw_decode(a64_raw, cp_a64, b_mc, 0x0B)
        assert dec["status"] == "accept", f"A64 '{asm_s}' ({b_mc.hex()}) failed decode: {dec}"
        assert dec["tpl_name"] == exp_tpl and dec["insn_len"] == 4, (
            f"A64 '{asm_s}' ({b_mc.hex()}): got {dec['tpl_name']} len={dec['insn_len']}, expected {exp_tpl}"
        )
        if exp_regs is not None:
            f0 = dec["f0"]
            got_regs = (f0 & 0x3F, (f0 >> 8) & 0x3F, (f0 >> 16) & 0x3F)
            assert got_regs == exp_regs, f"A64 '{asm_s}' reg slots {got_regs} != {exp_regs}"

    # W27 P1-A64-01: Full B imm26 [-128 MiB, +128 MiB - 4] quadrant boundaries (0x14..0x17)
    # including Astra 16 MiB stride 5-block back-edge 0x16FFFFFE (-64 MiB - 8), plus unmapped BL reject.
    a64_br_cases = [
        (0x14000001, 4),                  # 0x14 min nonzero forward (+4 B)
        (0x14FFFFFF, 0x03FFFFFC),         # 0x14 max (+64 MiB - 4)
        (0x15000000, 0x04000000),         # 0x15 min (+64 MiB)
        (0x15FFFFFF, 0x07FFFFFC),         # 0x15 max (+128 MiB - 4)
        (0x16000000, -0x08000000),        # 0x16 min (-128 MiB)
        (0x16FFFFFE, -0x04000008),        # 0x16 16 MiB stride 5-block back-edge (-64 MiB - 8)
        (0x16FFFFFF, -0x04000004),        # 0x16 max (-64 MiB - 4)
        (0x17000000, -0x04000000),        # 0x17 min (-64 MiB)
        (0x17FFFFFF, -4),                 # 0x17 max (-4 B)
    ]
    for insn_word, exp_off in a64_br_cases:
        dec = simulate_hw_decode(a64_raw, cp_a64, insn_word.to_bytes(4, "little"), 0x0B)
        assert dec["status"] == "accept" and dec["tpl_name"] == "T_A64_B" and dec["insn_len"] == 4, (
            f"A64 B 0x{insn_word:08x} failed decode: {dec}"
        )
        assert dec["f1"] == (exp_off & MASK64), (
            f"A64 B 0x{insn_word:08x} offset 0x{dec['f1']:016x} != 0x{exp_off & MASK64:016x}"
        )
    for bl_word in (0x94000001, 0x95000000, 0x96FFFFFE, 0x97FFFFFF):
        assert simulate_hw_decode(a64_raw, cp_a64, bl_word.to_bytes(4, "little"), 0x0B)["status"] == "reject", (
            f"A64 unmapped BL 0x{bl_word:08x} should fail-closed reject"
        )

    return {
        "x86_64_modern_v1": {
            "pack_hash": f"0x{cp_x86.pack_hash:08x}",
            "crc32": f"0x{cp_x86.crc32:08x}",
            "sha256": cp_x86.sha256_hex,
            "utilization": cp_x86.utilization,
            "clang_mc_verified": len(x86_cases),
        },
        "aarch64_v82a_v1": {
            "pack_hash": f"0x{cp_a64.pack_hash:08x}",
            "crc32": f"0x{cp_a64.crc32:08x}",
            "sha256": cp_a64.sha256_hex,
            "utilization": cp_a64.utilization,
            "clang_mc_verified": len(a64_cases),
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Build & verify modern x86-64 and ARMv8.2-A A64 Chimera v2.5 packs.")
    ap.add_argument("--emit-dir", type=Path, default=DEFAULT_HW_OUT_DIR)
    ap.add_argument("--no-write-packs", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    summary = run_self_test(write_packs=not args.no_write_packs, emit_headers_dir=args.emit_dir)
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
