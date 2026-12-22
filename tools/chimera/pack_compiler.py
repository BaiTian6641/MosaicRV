#!/usr/bin/env python3
"""Project Chimera v0.4 & v2 Pack Compiler, Static Verifier, Disassembler, and Bundle Generator.

Consumes spec/chimera_idl.json and pack JSON files (v0.4 packs/chimera/*.json &
Chimera v2 tools/chimera/packs/*.json):
  - Schema v1 (v0.4, 100% backward compatible):
      * Validates capabilities, opcodes, operands, fields, FP/Vec subops, and hardware resource limits
      * Detects overlapping / equal-priority / shadowed CAM rules
      * Performs ParseVM CFG & ParseStepBudget static verification
      * Performs MicroVM abstract-state CFG, ShortExpansionMax, & Delta Log verification
      * Generates deterministic C++17 constexpr header sim/unit/chimera_compiled_packs.h
  - Schema v2 (Chimera v2, auto-detected via "schema_version": 2):
      * Tier 1: 256-entry 1RW SRAM Primary-Opcode LUT ({op_shift, op_mask, entries}) w/ conflict checks
      * Tier 2: Overflow Masked-CAM (multi-byte prefixes) w/ overlap & shadowing checks
      * Tier 3: 256-entry ParseVM w/ bounded LEB128 varint ops & static CFG / MAX_STEPS I16 watchdog check
      * Native RVA23 uop_t Emitter + Stack-RAT + Zero-Cycle Linear-Memory Bounds Guard verification
      * pack_req_ztso + hw_caps_req (CAP_ZTSO, CAP_ZACAS, CAP_ZFA, CAP_ZBB, CAP_ZICOND, CAP_RVV128,
        CAP_STACK_RAT, CAP_LINMEM_GUARD) validation
      * Deterministic binary / JSON / SV-hex bundle emission + SHA-256 / CRC32 manifest & utilization report
  - Supports --disasm, --report, --self-test, --emit-header, --emit-bin, --emit-json, --emit-sv-hex, --verify
"""

from __future__ import annotations

import argparse
import copy
import dataclasses
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import zlib
from typing import Any, Dict, List, Optional, Set, Tuple, Union


SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "..", ".."))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import isa_oracles  # noqa: E402


DEFAULT_SPEC_PATH = os.path.join(REPO_ROOT, "spec", "chimera_idl.json")
DEFAULT_PACK_A_PATH = os.path.join(REPO_ROOT, "packs", "chimera", "fixed32_isa.json")
DEFAULT_PACK_B_PATH = os.path.join(REPO_ROOT, "packs", "chimera", "varlen_cisc_isa.json")
DEFAULT_HEADER_PATH = os.path.join(REPO_ROOT, "sim", "unit", "chimera_compiled_packs.h")

MASK64 = 0xFFFF_FFFF_FFFF_FFFF
MASK32 = 0xFFFF_FFFF

SIZE_NAME_TO_CODE = {
    "8b": 0,
    "16b": 1,
    "32b": 2,
    "64b": 3,
}

PVM_COND_MODE_NAME_TO_CODE = {
    "ALWAYS": 0,
    "IF_PRED": 1,
    "IF_NOT_PRED": 2,
}

MICRO_OPERAND_ALIASES = {
    "GUEST": "REG_GUEST_SLOT",
    "VEC": "REG_GUEST_SLOT",
    "REG_GUEST_SLOT": "REG_GUEST_SLOT",
    "TEMP": "REG_TEMP_SSA",
    "REG_TEMP_SSA": "REG_TEMP_SSA",
    "FIELD": "REG_PARSED_FIELD",
    "REG_PARSED_FIELD": "REG_PARSED_FIELD",
    "IMM": "REG_IMM",
    "REG_IMM": "REG_IMM",
    "AUX6": "REG_AUX6",
    "REG_AUX6": "REG_AUX6",
    "NEXT_PC": "REG_NEXT_PC",
    "REG_NEXT_PC": "REG_NEXT_PC",
    "FP": "REG_FP_SLOT",
    "REG_FP_SLOT": "REG_FP_SLOT",
    "FP_AUX5": "REG_FP_AUX5",
    "REG_FP_AUX5": "REG_FP_AUX5",
}

FP_RM_ALIASES = {
    "RNE": 0,
    "RTZ": 1,
    "RDN": 2,
    "RUP": 3,
    "RMM": 4,
    "DYN": 7,
    "DYNAMIC": 7,
}

# ---------------------------------------------------------------------------
# Chimera v2 Constants, Capability Bits, ParseVM v2, and Native Emitter Maps
# ---------------------------------------------------------------------------

DEFAULT_WASM_PACK_PATH = os.path.join(SCRIPT_DIR, "packs", "wasm_core_v1.json")
DEFAULT_CISC_V2_PACK_PATH = os.path.join(SCRIPT_DIR, "packs", "cisc_varlen_reg_v2.json")
DEFAULT_RISC64_V2_PACK_PATH = os.path.join(SCRIPT_DIR, "packs", "risc64_fixed32_v2.json")

CHIMERA_V2_MANIFEST_MAGIC = 0x43484D34  # "CHM4"
V2_SRAM_LUT_ENTRIES = 256
V2_CAM_ENTRIES = 32
V2_PARSEVM_PROG_ENTRIES = 256
V2_PARSEVM_MAX_STEPS = 128
V2_EMITTER_TEMPLATE_ENTRIES = 256
V2_EMITTER_PROG_ENTRIES = 1024
V2_EMITTER_SHORT_EXP_MAX = 16
V2_STACK_RAT_MAX_DEPTH = 16
V2_STACK_RAT_MAX_LOCALS = 16
V2_TEMP_SSA_MAX = 8

V2_EXTRA_HW_CAPS_BITS: Dict[str, int] = {
    "CAP_ZTSO": 8,
    "CAP_ZACAS": 9,
    "CAP_ZFA": 10,
    "CAP_ZBB": 11,
    "CAP_ZICOND": 12,
    "CAP_RVV128": 13,
    "CAP_STACK_RAT": 14,
    "CAP_LINMEM_GUARD": 15,
    "CAP_ZABHA": 16,
    "CAP_ZALASR": 17,
    "CAP_SRAM_LUT_256": 18,
    "CAP_PARSEVM_LEB128": 19,
    "CAP_AUX6_RENAME": 20,
    "CAP_PMLEN16": 21,
    "CAP_SYS_INTERCEPT": 22,
    "CAP_PARSEVM_PREFIX": 23,
    "CAP_VM_FETCH_16B": 24,
}

V2_EXTRA_PARSEVM_OPCODES: Dict[str, int] = {
    "DECODE_ULEB128": 10,
    "DECODE_SLEB128": 11,
    "PEEK_LE": 12,
    "PREFIX_ACC": 13,
    "VEC_HINT": 13,
    "SEC_DISPATCH": 14,
    "BITFIELD_ASM": 15,
}

OMNI_EXTRA_PARSEVM_OPCODES: Dict[str, int] = {
    "USTATE_SET": 13,
    "USTATE_CMP": 13,
    "USTATE_SHIFT": 13,
    "SUB_LUT": 13,
}

OMNI_CONFIG_BOOL_KEYS: Tuple[str, ...] = (
    "endian_be",
    "pkt_buf_mode",
    "pkt_fast",
    "be_extract",
    "vreg_win",
    "vreg_acc",
    "vec_vlen256",
)

V2_LUT_DELEGATE_CODES: Dict[str, int] = {
    "emit": 0,
    "cam": 1,
    "parsevm": 2,
    "trap": 3,
}

V2_EMIT_OP_KINDS: Dict[str, int] = {
    "stack_push": 0,
    "stack_pop": 1,
    "local_get": 2,
    "local_set": 3,
    "local_tee": 4,
    "fold_binop": 5,
    "fold_unop": 6,
    "fold_ternop": 7,
    "linmem_load": 8,
    "linmem_store": 9,
    "linmem_atomic": 10,
    "native_uop": 11,
}

OMNI_EXTRA_EMIT_OP_KINDS: Dict[str, int] = {
    "tag_guard_eq": 12,
    "shape_ic_guard": 13,
    "loop_bitmask": 14,
    "loop_tile_mac": 15,
    "fold_csum": 16,
}

V2_UOP_CLASSES: Dict[str, int] = {
    "UOP_ALU": 0,
    "UOP_BRANCH": 1,
    "UOP_MULDIV": 2,
    "UOP_LOAD": 3,
    "UOP_STORE": 4,
    "UOP_SYSTEM": 5,
    "UOP_FP": 6,
    "UOP_VEC": 7,
}

V2_WIDTH_FMT_CODES: Dict[str, int] = {
    "8b": 0,
    "16b": 1,
    "32b": 2,
    "64b": 3,
    "f32": 4,
    "f64": 5,
    "v128": 6,
    "v128_i8": 7,
    "v128_i16": 8,
    "v128_i32": 9,
    "v128_i64": 10,
    "v128_f32": 11,
    "v128_f64": 12,
    "128b": 13,
    "void": 15,
}

# Native MosaicRV RVA23 + Zbb + Zicond + Zfa + Zacas/Zabha/Zalasr + RVV 1.0 uop target mnemonics
V2_RVA23_OP_CODES: Dict[str, int] = {
    # Integer ALU / Zba / Zbb / Zbs / Zicond (0..47)
    "ALU_ADD": 0,
    "ALU_SUB": 1,
    "ALU_SLL": 2,
    "ALU_SLT": 3,
    "ALU_SLTU": 4,
    "ALU_XOR": 5,
    "ALU_SRL": 6,
    "ALU_SRA": 7,
    "ALU_OR": 8,
    "ALU_AND": 9,
    "ALU_ADDW": 10,
    "ALU_SUBW": 11,
    "ALU_SLLW": 12,
    "ALU_SRLW": 13,
    "ALU_SRAW": 14,
    "ALU_PASSB": 15,
    "ALU_CZERO_EQZ": 16,
    "ALU_CZERO_NEZ": 17,
    "ALU_SH1ADD": 18,
    "ALU_SH2ADD": 19,
    "ALU_SH3ADD": 20,
    "ALU_ADD_UW": 21,
    "ALU_CLZ": 22,
    "ALU_CTZ": 23,
    "ALU_CPOP": 24,
    "ALU_CLZW": 25,
    "ALU_CTZW": 26,
    "ALU_CPOPW": 27,
    "ALU_ROL": 28,
    "ALU_ROR": 29,
    "ALU_ROLW": 30,
    "ALU_RORW": 31,
    "ALU_SEXT_B": 32,
    "ALU_SEXT_H": 33,
    "ALU_ZEXT_H": 34,
    "ALU_ZERO": 35,
    "ALU_SEQZ": 36,
    "ALU_SNEZ": 37,
    "ALU_SEQ": 38,
    "ALU_SNE": 39,
    "ALU_SGT": 40,
    "ALU_SGTU": 41,
    "ALU_SLE": 42,
    "ALU_SLEU": 43,
    "ALU_SGE": 44,
    "ALU_SGEU": 45,
    "ALU_ZEXT_W": 46,
    "ALU_SEXT_W": 47,
    # MulDiv (48..57)
    "MD_MUL": 48,
    "MD_MULW": 49,
    "MD_DIV": 50,
    "MD_DIVU": 51,
    "MD_DIVW": 52,
    "MD_DIVUW": 53,
    "MD_REM": 54,
    "MD_REMU": 55,
    "MD_REMW": 56,
    "MD_REMUW": 57,
    # Control / Branch / System (58..71)
    "BR_EQ": 58,
    "BR_NE": 59,
    "BR_JAL": 60,
    "BR_JALR": 61,
    "BR_RET": 62,
    "BR_TABLE": 63,
    "BR_TRAP": 64,
    "BR_NOP": 65,
    "BR_ASSIST": 66,
    "SYS_FENCE": 67,
    "SYS_MEM_SIZE": 68,
    "SYS_MEM_GROW": 69,
    "SYS_MEM_COPY": 70,
    "SYS_MEM_FILL": 71,
    # Linear-Memory Load / Store / Zalasr / Zacas / Zabha (72..103)
    "MEM_LB": 72,
    "MEM_LBU": 73,
    "MEM_LH": 74,
    "MEM_LHU": 75,
    "MEM_LW": 76,
    "MEM_LWU": 77,
    "MEM_LD": 78,
    "MEM_FLW": 79,
    "MEM_FLD": 80,
    "MEM_SB": 81,
    "MEM_SH": 82,
    "MEM_SW": 83,
    "MEM_SD": 84,
    "MEM_FSW": 85,
    "MEM_FSD": 86,
    "MEM_LB_AQ": 87,
    "MEM_LH_AQ": 88,
    "MEM_LW_AQ": 89,
    "MEM_LD_AQ": 90,
    "MEM_SB_RL": 91,
    "MEM_SH_RL": 92,
    "MEM_SW_RL": 93,
    "MEM_SD_RL": 94,
    "AMO_ADD": 95,
    "AMO_SUB": 96,
    "AMO_SWAP": 97,
    "AMO_XOR": 98,
    "AMO_AND": 99,
    "AMO_OR": 100,
    "AMO_CAS": 101,
    "SYS_ATOMIC_WAIT": 102,
    "SYS_ATOMIC_NOTIFY": 103,
    # IEEE-754 FP & Zfa (104..131)
    "FP_ADD": 104,
    "FP_SUB": 105,
    "FP_MUL": 106,
    "FP_DIV": 107,
    "FP_SQRT": 108,
    "FP_SGNJ": 109,
    "FP_SGNJN": 110,
    "FP_SGNJX": 111,
    "FP_MINM": 112,
    "FP_MAXM": 113,
    "FP_CMP_EQ": 114,
    "FP_CMP_NE": 115,
    "FP_CMP_LT": 116,
    "FP_CMP_LE": 117,
    "FP_CMP_GT": 118,
    "FP_CMP_GE": 119,
    "FP_ROUND_RUP": 120,
    "FP_ROUND_RDN": 121,
    "FP_ROUND_RTZ": 122,
    "FP_ROUND_RNE": 123,
    "FP_CVT_FI": 124,
    "FP_CVT_FI_SAT": 125,
    "FP_CVT_IF": 126,
    "FP_CVT_FS": 127,
    "FP_CVT_SF": 128,
    "FP_MV_X": 129,
    "FP_MV_W": 130,
    "FP_CVTMOD": 131,
    # RVV 1.0 VLEN=128 SIMD (132..163)
    "RVV_VLE8": 132,
    "RVV_VLE16": 133,
    "RVV_VLE32": 134,
    "RVV_VLE64": 135,
    "RVV_VSE8": 136,
    "RVV_VSE16": 137,
    "RVV_VSE32": 138,
    "RVV_VSE64": 139,
    "RVV_VADD_VV": 140,
    "RVV_VSUB_VV": 141,
    "RVV_VMUL_VV": 142,
    "RVV_VAND_VV": 143,
    "RVV_VOR_VV": 144,
    "RVV_VXOR_VV": 145,
    "RVV_VNOT_V": 146,
    "RVV_VSLL_VX": 147,
    "RVV_VSRL_VX": 148,
    "RVV_VSRA_VX": 149,
    "RVV_VMV_V_X": 150,
    "RVV_VFMV_V_F": 151,
    "RVV_VMERGE_VVM": 152,
    "RVV_VRGATHER_VV": 153,
    "RVV_VFADD_VV": 154,
    "RVV_VFSUB_VV": 155,
    "RVV_VFMUL_VV": 156,
    "RVV_VFDIV_VV": 157,
    "RVV_VFSQRT_V": 158,
    "RVV_VFMIN_VV": 159,
    "RVV_VFMAX_VV": 160,
    "RVV_VFMACC_VV": 161,
    "RVV_VMSEQ_VV": 162,
    "RVV_VMSLT_VV": 163,
    "RVV_VWMUL_VV": 164,
    "RVV_VRED_SUM": 165,
    "RVV_VFCVT_F_X": 166,
    "RVV_VFCVT_X_F": 167,
    "RVV_VSETIVLI": 168,
    "RVV_VSLIDEDOWN": 169,
    "RVV_VCONST_128": 170,
    # Chimera v2.5 Generic System Intercept, Pair Memory & Aux6 Condition-Flag Ops (171..187)
    "SYS_INTERCEPT": 171,
    "MEM_LDP": 172,
    "MEM_STP": 173,
    "ALU_ADDS": 174,
    "ALU_SUBS": 175,
    "ALU_CMOV_AUX6": 176,
    "BR_AUX6_CC": 177,
    "ALU_ANDN": 178,
    "ALU_ORN": 179,
    "ALU_XNOR": 180,
    "ALU_REV8": 181,
    "ALU_BEXT": 182,
    "ALU_ADCS": 183,
    "ALU_SBCS": 184,
    "MEM_LR_D": 185,
    "MEM_SC_D": 186,
    "AMO_CASP": 187,
}

V2_OP_IMPLIED_CAPS: Dict[str, str] = {
    "ALU_CZERO_EQZ": "CAP_ZICOND",
    "ALU_CZERO_NEZ": "CAP_ZICOND",
    "ALU_CLZ": "CAP_ZBB",
    "ALU_CTZ": "CAP_ZBB",
    "ALU_CPOP": "CAP_ZBB",
    "ALU_CLZW": "CAP_ZBB",
    "ALU_CTZW": "CAP_ZBB",
    "ALU_CPOPW": "CAP_ZBB",
    "ALU_ROL": "CAP_ZBB",
    "ALU_ROR": "CAP_ZBB",
    "ALU_ROLW": "CAP_ZBB",
    "ALU_RORW": "CAP_ZBB",
    "ALU_SEXT_B": "CAP_ZBB",
    "ALU_SEXT_H": "CAP_ZBB",
    "ALU_ZEXT_H": "CAP_ZBB",
    "ALU_ANDN": "CAP_ZBB",
    "ALU_ORN": "CAP_ZBB",
    "ALU_XNOR": "CAP_ZBB",
    "ALU_REV8": "CAP_ZBB",
    "FP_MINM": "CAP_ZFA",
    "FP_MAXM": "CAP_ZFA",
    "FP_ROUND_RUP": "CAP_ZFA",
    "FP_ROUND_RDN": "CAP_ZFA",
    "FP_ROUND_RTZ": "CAP_ZFA",
    "FP_ROUND_RNE": "CAP_ZFA",
    "FP_CVTMOD": "CAP_ZFA",
    "AMO_CAS": "CAP_ZACAS",
    "AMO_CASP": "CAP_ZACAS",
    "SYS_INTERCEPT": "CAP_SYS_INTERCEPT",
    "ALU_ADDS": "CAP_AUX6_RENAME",
    "ALU_SUBS": "CAP_AUX6_RENAME",
    "ALU_ADCS": "CAP_AUX6_RENAME",
    "ALU_SBCS": "CAP_AUX6_RENAME",
    "ALU_CMOV_AUX6": "CAP_AUX6_RENAME",
    "BR_AUX6_CC": "CAP_AUX6_RENAME",
}


class PackCompileError(Exception):
    """Raised on any invalid pack rule, overlap conflict, undefined symbol, or budget failure."""


def parse_int(val: Any) -> int:
    if isinstance(val, bool):
        raise PackCompileError(f"Expected integer, got bool {val}")
    if isinstance(val, int):
        return val
    if isinstance(val, str):
        try:
            return int(val, 0)
        except ValueError as exc:
            raise PackCompileError(f"Invalid integer literal {val!r}") from exc
    raise PackCompileError(f"Expected int or hex string, got {val!r}")


def pack_cam_desc(offset: int, width: int, sign_ext: bool, slot_target: int) -> int:
    if not (0 <= offset <= 127):
        raise PackCompileError(f"CAM descriptor offset {offset} out of 0..127")
    if not (1 <= width <= 63):
        raise PackCompileError(f"CAM descriptor width {width} out of 1..63")
    if not (0 <= slot_target <= 3):
        raise PackCompileError(f"CAM descriptor slot {slot_target} out of 0..3")
    if offset + width > 128:
        raise PackCompileError(f"CAM descriptor offset+width ({offset}+{width}) exceeds 128b window")
    off_lo = offset & 0x3F
    off_hi = (offset >> 6) & 0x1
    wid_lo = width & 0x1F
    wid_hi = (width >> 5) & 0x1
    sext_b = 1 if sign_ext else 0
    return (
        off_lo
        | (wid_lo << 6)
        | (sext_b << 11)
        | ((slot_target & 0x3) << 12)
        | (wid_hi << 14)
        | (off_hi << 15)
    )


def pack_cam_ctrl(
    valid: bool,
    mode_val: int,
    mode_mask: int,
    insn_len: int,
    tpl_id: int,
    imm_valid: bool,
    imm_slot: int,
) -> int:
    return (
        (1 if valid else 0)
        | ((mode_val & 0xFF) << 1)
        | ((mode_mask & 0xFF) << 9)
        | ((insn_len & 0x1F) << 17)
        | ((tpl_id & 0x3F) << 22)
        | ((1 if imm_valid else 0) << 28)
        | ((imm_slot & 0x3) << 29)
    )


def pack_pvm_insn(
    op: int,
    dst: int,
    src: int,
    offset: int,
    width: int,
    cond_mode: int,
    aux_imm8: int,
    imm32: int,
) -> int:
    return (
        (op & 0xF)
        | ((dst & 0x3) << 4)
        | ((src & 0x3) << 6)
        | ((offset & 0x3F) << 8)
        | ((width & 0x3F) << 14)
        | ((cond_mode & 0xF) << 20)
        | ((aux_imm8 & 0xFF) << 24)
        | ((imm32 & MASK32) << 32)
    )


def pack_uop(
    op: int,
    dst_type: int,
    dst_idx: int,
    s1_type: int,
    s1_idx: int,
    s2_type: int,
    s2_idx: int,
    op_size: int,
    update_aux: bool,
    imm32: int,
) -> int:
    return (
        (op & 0x1F)
        | ((dst_type & 0x7) << 5)
        | ((dst_idx & 0x1F) << 8)
        | ((s1_type & 0x7) << 13)
        | ((s1_idx & 0x1F) << 16)
        | ((s2_type & 0x7) << 21)
        | ((s2_idx & 0x1F) << 24)
        | ((op_size & 0x3) << 29)
        | ((1 if update_aux else 0) << 31)
        | ((imm32 & MASK32) << 32)
    )


def pack_tpl_desc(
    valid: bool,
    start_pc: int,
    mpp_valid: bool = False,
    mpp_is_store: bool = False,
    mpp_size: int = 3,
    mpp_base_is_fld: bool = False,
    mpp_base_sel: int = 0,
    mpp_disp_is_fld: bool = False,
    mpp_disp_fld_sel: int = 0,
    mpp_disp_imm: int = 0,
) -> int:
    return (
        (1 if valid else 0)
        | ((start_pc & 0xFF) << 1)
        | ((1 if mpp_valid else 0) << 9)
        | ((1 if mpp_is_store else 0) << 10)
        | ((mpp_size & 0x3) << 11)
        | ((1 if mpp_base_is_fld else 0) << 13)
        | ((mpp_base_sel & 0x1F) << 14)
        | ((1 if mpp_disp_is_fld else 0) << 19)
        | ((mpp_disp_fld_sel & 0x3) << 20)
        | ((mpp_disp_imm & MASK32) << 32)
    )


def pack_aux_permute_lut(lut: Dict[str, Any]) -> int:
    for k in ("pos0_af", "pos1_pf", "pos2_sf", "pos3_zf", "pos4_of", "pos5_cf"):
        v = parse_int(lut.get(k, 0))
        if not (0 <= v <= 31):
            raise PackCompileError(f"aux_permute_lut {k}={v} out of 0..31")
    p0 = parse_int(lut["pos0_af"])
    p1 = parse_int(lut["pos1_pf"])
    p2 = parse_int(lut["pos2_sf"])
    p3 = parse_int(lut["pos3_zf"])
    p4 = parse_int(lut["pos4_of"])
    p5 = parse_int(lut["pos5_cf"])
    hi = 1 if lut.get("hi_half", False) else 0
    return p0 | (p1 << 5) | (p2 << 10) | (p3 << 15) | (p4 << 20) | (p5 << 25) | (hi << 30)


@dataclasses.dataclass
class CompiledCamEntry:
    index: int
    name: str
    priority: int
    mask: int
    pattern: int
    ctrl: int
    descs: int
    imm_val: int
    mode_val: int
    mode_mask: int
    insn_len: int
    tpl_id: int
    tpl_name: str


@dataclasses.dataclass
class CompiledTemplate:
    tpl_id: int
    name: str
    start_pc: int
    desc_word: int
    max_steps: int
    max_guest_writes: int
    max_fp_writes: int
    max_vec_writes: int
    max_stores: int
    max_vstores: int


@dataclasses.dataclass
class CompiledPack:
    pack_name: str
    isa_family: str
    version: str
    magic: int
    req_caps: int
    pack_hash: int
    sha256_hex: str
    parse_step_budget: int
    short_expansion_max: int
    parse_worst_steps: int
    micro_worst_steps: int
    cam_entries: List[CompiledCamEntry]
    parse_prog: List[int]
    parse_asm: List[str]
    templates: List[CompiledTemplate]
    micro_prog: List[int]
    micro_asm: List[str]


def load_spec(spec_path: str) -> dict:
    with open(spec_path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def _branch_cond_map(spec: dict) -> Dict[str, int]:
    out: Dict[str, int] = {}
    for code_str, desc in spec["microvm"]["branch_cond_codes"].items():
        code = int(code_str)
        mnemonic = desc.split()[0]
        out[mnemonic] = code
        out[code_str] = code
    return out


def _check_cam_overlaps(rules: List[Dict[str, Any]]) -> None:
    """Reject equal-priority overlaps and completely shadowed CAM rules."""
    n = len(rules)
    for i in range(n):
        a = rules[i]
        for j in range(i + 1, n):
            b = rules[j]
            m_both = a["mask"] & b["mask"]
            bit_overlap = (a["pattern"] & m_both) == (b["pattern"] & m_both)
            mm_both = a["mode_mask"] & b["mode_mask"]
            mode_overlap = (a["mode_val"] & mm_both) == (b["mode_val"] & mm_both)
            if not (bit_overlap and mode_overlap):
                continue

            if a["priority"] == b["priority"]:
                raise PackCompileError(
                    f"Ambiguous overlapping CAM rules '{a['name']}' and '{b['name']}' "
                    f"with equal priority {a['priority']}"
                )

            # Higher priority = smaller priority number (placed earlier in CAM)
            hi, lo = (a, b) if a["priority"] < b["priority"] else (b, a)
            # Check if hi completely shadows lo (every input matching lo also matches hi)
            hi_covers_bits = (hi["mask"] & lo["mask"]) == hi["mask"]
            hi_covers_mode = (hi["mode_mask"] & lo["mode_mask"]) == hi["mode_mask"]
            if hi_covers_bits and hi_covers_mode and hi["insn_len"] <= lo["insn_len"]:
                raise PackCompileError(
                    f"CAM rule '{hi['name']}' (priority={hi['priority']}) completely shadows "
                    f"lower-priority rule '{lo['name']}' (priority={lo['priority']})"
                )


def _verify_parsevm_cfg(
    prog_meta: List[Dict[str, Any]],
    parse_step_budget: int,
    max_hw_steps: int,
    op_Accept: int,
    op_Reject: int,
    op_Branch: int,
) -> int:
    """Verify ParseVM CFG is acyclic/bounded, well-formed, and within ParseStepBudget."""
    n = len(prog_meta)
    if n == 0:
        raise PackCompileError("ParseVM program cannot be empty")

    adj: Dict[int, List[int]] = {}
    for pc, insn in enumerate(prog_meta):
        op = insn["op_code"]
        if op in (op_Accept, op_Reject):
            adj[pc] = []
        elif op == op_Branch:
            cmode = insn["cond_mode"]
            tgt = insn["target_pc"]
            if not (0 <= tgt < n):
                raise PackCompileError(f"ParseVM pc={pc} BRANCH_FWD target {tgt} out of 0..{n-1}")
            c_type = cmode & 0x3
            if c_type == 0:
                adj[pc] = [tgt]
            elif c_type in (1, 2):
                if pc + 1 >= n:
                    raise PackCompileError(f"ParseVM pc={pc} conditional branch can fall off end")
                adj[pc] = [tgt, pc + 1]
            else:
                raise PackCompileError(f"ParseVM pc={pc} invalid BRANCH_FWD cond_mode {cmode}")
        else:
            if pc + 1 >= n:
                raise PackCompileError(f"ParseVM pc={pc} ({insn['op_name']}) falls off end of program")
            adj[pc] = [pc + 1]

    # DFS 3-color cycle detection + longest path (in dynamic steps) from pc=0
    color: Dict[int, int] = {}  # 0=unvisited, 1=visiting, 2=done
    longest: Dict[int, int] = {}

    def dfs(u: int) -> int:
        st = color.get(u, 0)
        if st == 1:
            raise PackCompileError(f"ParseVM CFG cycle detected involving pc={u}")
        if st == 2:
            return longest[u]
        color[u] = 1
        succs = adj[u]
        if not succs:
            res = 1
        else:
            res = 1 + max(dfs(v) for v in succs)
        color[u] = 2
        longest[u] = res
        return res

    worst_steps = dfs(0)
    if worst_steps > parse_step_budget:
        raise PackCompileError(
            f"ParseVM worst-case steps ({worst_steps}) exceeds ParseStepBudget ({parse_step_budget})"
        )
    if worst_steps > max_hw_steps:
        raise PackCompileError(
            f"ParseVM worst-case steps ({worst_steps}) exceeds hardware PARSEVM_MAX_STEPS ({max_hw_steps})"
        )
    return worst_steps


def _verify_microvm_template_cfg(
    tpl_name: str,
    start_pc: int,
    uops_meta: List[Dict[str, Any]],
    short_exp_max: int,
    hw_max_steps: int,
    max_delta_writes: int,
    max_delta_fp_writes: int,
    max_delta_vec_writes: int,
    max_delta_stores: int,
    max_delta_vstores: int,
    consts: dict,
) -> Tuple[int, int, int, int, int, int]:
    """Abstract-state CFG verification for one MicroVM template.

    Tracks known constant TEMP registers (e.g. return/op/mode tags) so shared
    subroutines (READ_REG / WRITE_REG) resolve without false cycles while real
    cycles, step-budget violations, missing terminators, and int/FP/Vec/store
    Delta Log overflows are strictly rejected.
    """
    n = len(uops_meta)
    op_exp_done = consts["UOP_EXPANSION_DONE"]
    op_trap = consts["UOP_TRAP"]
    op_assist = consts["UOP_ASSIST"]
    op_br = consts["UOP_BRANCH_COND"]
    op_zext = consts["UOP_ZERO_EXT"]
    op_add = consts["UOP_ADD"]
    op_sub = consts["UOP_SUB"]
    op_and = consts["UOP_AND"]
    op_or = consts["UOP_OR"]
    op_xor = consts["UOP_XOR"]
    op_store = consts["UOP_STORE"]
    op_load = consts["UOP_LOAD"]
    op_fp_op = consts["UOP_FP_OP"]
    op_fload = consts["UOP_FLOAD"]
    op_fstore = consts["UOP_FSTORE"]
    op_vset_cfg = consts["UOP_VSET_CFG"]
    op_vint_op = consts["UOP_VINT_OP"]
    op_vfp_op = consts["UOP_VFP_OP"]
    op_vreduce = consts["UOP_VREDUCE"]
    op_vload = consts["UOP_VLOAD"]
    op_vstore = consts["UOP_VSTORE"]
    fp_int_dst_subops = consts["FP_INT_DST_SUBOPS"]
    vred_max_int_subop = consts["VRED_MAX_INT_SUBOP"]
    vred_max_fp_subop = consts["VRED_MAX_FP_SUBOP"]
    reg_guest = consts["REG_GUEST_SLOT"]
    reg_temp = consts["REG_TEMP_SSA"]
    reg_field = consts["REG_PARSED_FIELD"]
    reg_imm = consts["REG_IMM"]
    reg_next_pc = consts["REG_NEXT_PC"]
    reg_fp = consts["REG_FP_SLOT"]

    memo: Dict[Tuple[int, Tuple[Optional[int], ...]], Tuple[int, int, int, int, int, int]] = {}
    visiting: Set[Tuple[int, Tuple[Optional[int], ...]]] = set()

    def eval_op_val(
        otype: int,
        oidx: int,
        imm32: int,
        temps: Tuple[Optional[int], ...],
    ) -> Optional[int]:
        if otype == reg_temp:
            return temps[oidx & 0xF]
        if otype == reg_imm:
            if oidx == 1:
                return isa_oracles.sext(imm32, 32) & MASK64
            if oidx == 2:
                return (imm32 & MASK32) << 32
            return imm32 & MASK32
        return None

    def mask_for_sz(sz: int) -> int:
        return (0xFF, 0xFFFF, 0xFFFFFFFF, MASK64)[sz]

    def dfs(
        upc: int,
        temps: Tuple[Optional[int], ...],
        depth: int,
    ) -> Tuple[int, int, int, int, int, int]:
        if not (0 <= upc < n):
            raise PackCompileError(f"Template '{tpl_name}': microPC {upc} out of bounds 0..{n-1}")
        if depth > short_exp_max or depth > hw_max_steps:
            raise PackCompileError(
                f"Template '{tpl_name}' exceeded ShortExpansionMax/MICROVM_MAX_STEPS "
                f"({depth} > min({short_exp_max}, {hw_max_steps})) at upc={upc}"
            )
        state = (upc, temps)
        if state in visiting:
            raise PackCompileError(f"Template '{tpl_name}': infinite cycle detected at upc={upc}")
        if state in memo:
            return memo[state]

        visiting.add(state)
        u = uops_meta[upc]
        op = u["op_code"]
        dst_t = u["dst_type"]
        dst_i = u["dst_idx"]
        s1_t = u["s1_type"]
        s1_i = u["s1_idx"]
        s2_t = u["s2_type"]
        s2_i = u["s2_idx"]
        sz = u["op_size"]
        imm32 = u["imm32"]

        if op in (op_exp_done, op_trap, op_assist):
            visiting.remove(state)
            res = (1, 0, 0, 0, 0, 0)
            memo[state] = res
            return res

        t_list = list(temps)
        v1 = eval_op_val(s1_t, s1_i, imm32, temps)
        v2 = eval_op_val(s2_t, s2_i, imm32, temps)
        sm = mask_for_sz(sz)

        writes_here = 0
        fp_writes_here = 0
        vec_writes_here = 0
        stores_here = 0
        vstores_here = 0

        if op in (op_store, op_fstore):
            stores_here = 1
        elif op == op_vstore:
            vstores_here = 1
        elif op == op_fload:
            if dst_t != reg_temp:
                fp_writes_here = 1
        elif op == op_vload:
            vec_writes_here = 1
        elif op == op_fp_op:
            subop = imm32 & 0xFF
            indirect_fields = bool((imm32 >> 23) & 1)
            if subop in fp_int_dst_subops:
                if (dst_t == reg_guest) or (indirect_fields and dst_t == reg_field):
                    writes_here = 1
            else:
                if (dst_t == reg_fp) or (dst_t == reg_field):
                    fp_writes_here = 1
        elif op == op_vset_cfg:
            if (dst_t == reg_guest) and ((imm32 >> 22) & 1):
                writes_here = 1
        elif op in (op_vint_op, op_vfp_op):
            vec_writes_here = 1
        elif op == op_vreduce:
            subop = imm32 & 0xFF
            if subop <= vred_max_fp_subop:
                if dst_t == reg_temp:
                    pass
                elif (imm32 >> 18) & 1:
                    writes_here = 1
                else:
                    vec_writes_here = 1
        elif op not in (op_br, consts["UOP_CMP"], consts["UOP_NOP"]):
            if dst_t == reg_guest:
                writes_here = 1
            elif dst_t == reg_fp:
                fp_writes_here = 1

        if dst_t == reg_temp and op not in (op_br, op_store, op_fstore, op_vstore, consts["UOP_CMP"], consts["UOP_NOP"]):
            ti = dst_i & 0xF
            if op == op_zext and v1 is not None:
                t_list[ti] = v1 & sm
            elif op == op_add and v1 is not None and v2 is not None:
                t_list[ti] = ((v1 & sm) + (v2 & sm)) & sm
            elif op == op_sub and v1 is not None and v2 is not None:
                t_list[ti] = ((v1 & sm) - (v2 & sm)) & sm
            elif op == op_and and v1 is not None and v2 is not None:
                t_list[ti] = (v1 & v2) & sm
            elif op == op_or and v1 is not None and v2 is not None:
                t_list[ti] = (v1 | v2) & sm
            elif op == op_xor and v1 is not None and v2 is not None:
                t_list[ti] = (v1 ^ v2) & sm
            else:
                t_list[ti] = None
        next_temps = tuple(t_list)

        if op == op_br and dst_t != reg_next_pc:
            cond = dst_i & 0xF
            tgt = imm32 & 0xFF
            if cond == 0:
                succs = [tgt]
            elif cond == 15 and v1 is not None:
                succs = [tgt] if v1 != 0 else [upc + 1]
            else:
                succs = [tgt, upc + 1]
        else:
            succs = [upc + 1]

        best_steps = 0
        best_writes = 0
        best_fp_writes = 0
        best_vec_writes = 0
        best_stores = 0
        best_vstores = 0
        for nxt in succs:
            s_sub, w_sub, fw_sub, vw_sub, st_sub, vst_sub = dfs(nxt, next_temps, depth + 1)
            best_steps = max(best_steps, 1 + s_sub)
            best_writes = max(best_writes, writes_here + w_sub)
            best_fp_writes = max(best_fp_writes, fp_writes_here + fw_sub)
            best_vec_writes = max(best_vec_writes, vec_writes_here + vw_sub)
            best_stores = max(best_stores, stores_here + st_sub)
            best_vstores = max(best_vstores, vstores_here + vst_sub)

        visiting.remove(state)
        if best_steps > short_exp_max or best_steps > hw_max_steps:
            raise PackCompileError(
                f"Template '{tpl_name}' path steps ({best_steps}) exceeds "
                f"ShortExpansionMax/MICROVM_MAX_STEPS ({min(short_exp_max, hw_max_steps)})"
            )
        if best_writes > max_delta_writes:
            raise PackCompileError(
                f"Template '{tpl_name}' slot writes ({best_writes}) exceeds "
                f"DELTA_LOG_MAX_WRITES ({max_delta_writes})"
            )
        if best_fp_writes > max_delta_fp_writes:
            raise PackCompileError(
                f"Template '{tpl_name}' FP slot writes ({best_fp_writes}) exceeds "
                f"DELTA_LOG_MAX_FP_WRITES ({max_delta_fp_writes})"
            )
        if best_vec_writes > max_delta_vec_writes:
            raise PackCompileError(
                f"Template '{tpl_name}' Vec slot writes ({best_vec_writes}) exceeds "
                f"DELTA_LOG_MAX_VEC_WRITES ({max_delta_vec_writes})"
            )
        if best_stores > max_delta_stores:
            raise PackCompileError(
                f"Template '{tpl_name}' store ops ({best_stores}) exceeds "
                f"DELTA_LOG_MAX_STORES ({max_delta_stores})"
            )
        if best_vstores > max_delta_vstores:
            raise PackCompileError(
                f"Template '{tpl_name}' vstore ops ({best_vstores}) exceeds "
                f"DELTA_LOG_MAX_VSTORES ({max_delta_vstores})"
            )
        res = (best_steps, best_writes, best_fp_writes, best_vec_writes, best_stores, best_vstores)
        memo[state] = res
        return res

    init_temps: Tuple[Optional[int], ...] = (0,) * 16
    return dfs(start_pc, init_temps, 1)


def compile_pack_v1(pack_data: dict, spec: dict) -> CompiledPack:
    consts = spec["constants"]
    pvm_spec = spec["parsevm"]
    mvm_spec = spec["microvm"]

    pack_name = str(pack_data.get("pack_name", "")).strip()
    if not pack_name:
        raise PackCompileError("Missing pack_name")
    isa_family = str(pack_data.get("isa_family", "custom"))
    version = str(pack_data.get("version", "0.3.0"))

    # 1. Capabilities check
    cap_name_to_bit = {name: int(bit) for bit, name in consts["HW_CAPS_BITS"].items()}
    req_caps = 0
    for cap in pack_data.get("required_caps", []):
        if cap not in cap_name_to_bit:
            raise PackCompileError(f"Pack '{pack_name}': undefined capability '{cap}'")
        req_caps |= 1 << cap_name_to_bit[cap]

    # 2. Budgets check
    budgets = pack_data.get("budgets", {})
    parse_step_budget = parse_int(budgets.get("ParseStepBudget", consts["PARSEVM_MAX_STEPS"]))
    short_exp_max = parse_int(budgets.get("ShortExpansionMax", consts["MICROVM_MAX_STEPS"]))
    if parse_step_budget <= 0 or parse_step_budget > consts["PARSEVM_MAX_STEPS"]:
        raise PackCompileError(
            f"Pack '{pack_name}': ParseStepBudget {parse_step_budget} out of 1..{consts['PARSEVM_MAX_STEPS']}"
        )
    if short_exp_max <= 0 or short_exp_max > consts["MICROVM_MAX_STEPS"]:
        raise PackCompileError(
            f"Pack '{pack_name}': ShortExpansionMax {short_exp_max} out of 1..{consts['MICROVM_MAX_STEPS']}"
        )

    # 3. MicroVM program & label assembly
    mvm_opcodes = mvm_spec["opcodes"]
    op_mux = mvm_spec["operand_mux"]
    br_conds = _branch_cond_map(spec)

    raw_micro = pack_data.get("microvm_program", [])
    if len(raw_micro) > consts["MICROVM_PROG_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': microvm_program length {len(raw_micro)} exceeds "
            f"MICROVM_PROG_ENTRIES ({consts['MICROVM_PROG_ENTRIES']})"
        )

    micro_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw_micro):
        if "label" in insn:
            lbl = insn["label"]
            if lbl in micro_labels:
                raise PackCompileError(f"Pack '{pack_name}': duplicate microvm label '{lbl}'")
            micro_labels[lbl] = idx

    fp_subops = mvm_spec.get("fp_subops", {})
    vint_subops = mvm_spec.get("vint_subops", {})
    vfp_subops = mvm_spec.get("vfp_subops", {})
    vreduce_subops = mvm_spec.get("vreduce_subops", {})

    def parse_fp_rm(raw_rm: Any) -> int:
        if isinstance(raw_rm, str):
            key = raw_rm.upper()
            if key not in FP_RM_ALIASES:
                raise PackCompileError(f"Pack '{pack_name}': invalid fp_rm '{raw_rm}'")
            return FP_RM_ALIASES[key]
        val = parse_int(raw_rm)
        if val not in (0, 1, 2, 3, 4, 7):
            raise PackCompileError(f"Pack '{pack_name}': fp_rm {val} not in {{0..4, 7}}")
        return val

    def parse_operand(spec_val: Any, role: str) -> Tuple[int, int]:
        if spec_val is None:
            return 0, 0
        if not (isinstance(spec_val, (list, tuple)) and len(spec_val) == 2):
            raise PackCompileError(f"Pack '{pack_name}': invalid {role} operand {spec_val!r}")
        tname, oidx = spec_val[0], parse_int(spec_val[1])
        canon = MICRO_OPERAND_ALIASES.get(str(tname))
        if canon is None or canon not in op_mux:
            raise PackCompileError(f"Pack '{pack_name}': undefined operand mux '{tname}'")
        tcode = op_mux[canon]
        if canon == "REG_GUEST_SLOT" and not (0 <= oidx < max(consts["GUEST_SLOTS"], consts.get("GUEST_VEC_SLOTS", 32))):
            raise PackCompileError(f"GUEST/VEC slot {oidx} out of range")
        if canon == "REG_FP_SLOT" and not (0 <= oidx < consts.get("GUEST_FP_SLOTS", 32)):
            raise PackCompileError(f"FP slot {oidx} out of range")
        if canon == "REG_FP_AUX5" and not (0 <= oidx <= 1):
            raise PackCompileError(f"FP_AUX5 idx {oidx} out of 0..1")
        if canon == "REG_TEMP_SSA" and not (0 <= oidx < consts["TEMP_SSA_REGS"]):
            raise PackCompileError(f"TEMP SSA reg {oidx} out of range")
        if canon == "REG_PARSED_FIELD" and not (0 <= oidx < consts["PARSEVM_NUM_FIELDS"]):
            raise PackCompileError(f"PARSED_FIELD {oidx} out of range")
        if not (0 <= oidx <= 31):
            raise PackCompileError(f"Operand index {oidx} out of 5-bit range")
        return tcode, oidx

    micro_prog: List[int] = []
    micro_asm: List[str] = []
    uops_meta: List[Dict[str, Any]] = []
    for idx, insn in enumerate(raw_micro):
        op_name = insn.get("op")
        if op_name not in mvm_opcodes:
            raise PackCompileError(f"Pack '{pack_name}' upc={idx}: undefined microvm opcode '{op_name}'")
        op_code = mvm_opcodes[op_name]
        dst_t, dst_i = parse_operand(insn.get("dst"), "dst")
        s1_t, s1_i = parse_operand(insn.get("s1"), "s1")
        s2_t, s2_i = parse_operand(insn.get("s2"), "s2")

        sz_raw = insn.get("size", "64b")
        if isinstance(sz_raw, str):
            if sz_raw not in SIZE_NAME_TO_CODE:
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: invalid op_size '{sz_raw}'")
            op_size = SIZE_NAME_TO_CODE[sz_raw]
        else:
            op_size = parse_int(sz_raw)
            if not (0 <= op_size <= 3):
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: op_size {op_size} out of 0..3")

        upd_aux = bool(insn.get("update_aux", False))
        if "aux_permute_lut" in insn:
            imm32 = pack_aux_permute_lut(insn["aux_permute_lut"])
        elif "imm32" in insn:
            imm32 = parse_int(insn["imm32"]) & MASK32
        elif op_name == "UOP_FP_OP" and "fp_subop" in insn:
            sub_raw = insn["fp_subop"]
            sub_val = fp_subops[sub_raw] if isinstance(sub_raw, str) and sub_raw in fp_subops else parse_int(sub_raw)
            if isinstance(sub_raw, str) and sub_raw not in fp_subops:
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: unknown fp_subop '{sub_raw}'")
            fmt_raw = insn.get("fp_fmt", "f64")
            if isinstance(fmt_raw, str):
                fmt_val = 1 if fmt_raw.lower() in ("f32", "s", "single") else 0
            else:
                fmt_val = parse_int(fmt_raw) & 1
            rm_val = parse_fp_rm(insn.get("fp_rm", 7))
            s3_val = parse_int(insn.get("fp_s3", insn.get("s3_idx", 0))) & 0xFF
            is_u = 1 if insn.get("is_unsigned", False) else 0
            s3_t = 1 if insn.get("s3_is_temp", False) else 0
            sup_a5 = 1 if insn.get("suppress_aux5", False) else 0
            ind_fp = 1 if insn.get("indirect_fp_fields", False) else 0
            imm32 = (
                (sub_val & 0xFF)
                | (fmt_val << 8)
                | ((rm_val & 0x7) << 9)
                | (s3_val << 12)
                | (is_u << 20)
                | (s3_t << 21)
                | (sup_a5 << 22)
                | (ind_fp << 23)
            ) & MASK32
        elif op_name == "UOP_VSET_CFG" and "vl" in insn:
            vl_val = parse_int(insn["vl"]) & 0x1F
            mask_all = 1 if insn.get("mask_all", "vmask" not in insn) else 0
            vmask_val = parse_int(insn.get("vmask", 0xFFFF)) & 0xFFFF
            dst_wr_g = 1 if insn.get("dst_wr_guest", False) else 0
            imm32 = (vl_val | (vmask_val << 5) | (mask_all << 21) | (dst_wr_g << 22)) & MASK32
        elif op_name in ("UOP_VINT_OP", "UOP_VFP_OP", "UOP_VREDUCE") and ("vec_subop" in insn or "vsubop" in insn):
            vsub_raw = insn.get("vec_subop", insn.get("vsubop"))
            table = {"UOP_VINT_OP": vint_subops, "UOP_VFP_OP": vfp_subops, "UOP_VREDUCE": vreduce_subops}[op_name]
            if isinstance(vsub_raw, str):
                if vsub_raw not in table:
                    raise PackCompileError(f"Pack '{pack_name}' upc={idx}: unknown vec_subop '{vsub_raw}'")
                vsub_val = table[vsub_raw]
            else:
                vsub_val = parse_int(vsub_raw)
            is_u = 1 if insn.get("is_unsigned", False) else 0
            rm_val = parse_fp_rm(insn.get("fp_rm", 7))
            s3_val = parse_int(insn.get("s3_idx", 0)) & 0x1F
            seed_first = 1 if insn.get("seed_first_active", False) else 0
            dst_sg = 1 if insn.get("dst_is_scalar_guest", False) else 0
            splat_ind = 1 if insn.get("splat_scalar_indirect", False) else 0
            s3_fld = 1 if insn.get("s3_is_field", False) else 0
            full_128 = 1 if insn.get("full_128b", False) else 0
            imm32 = (
                (vsub_val & 0xFF)
                | (is_u << 8)
                | ((rm_val & 0x7) << 9)
                | (s3_val << 12)
                | (seed_first << 17)
                | (dst_sg << 18)
                | (splat_ind << 19)
                | (s3_fld << 21)
                | (full_128 << 24)
            ) & MASK32
        else:
            imm32 = 0

        if op_name == "UOP_BRANCH_COND":
            cond_raw = insn.get("cond", "AL")
            if str(cond_raw) not in br_conds:
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: undefined branch cond '{cond_raw}'")
            dst_i = br_conds[str(cond_raw)]
            if "target" in insn:
                tgt_lbl = insn["target"]
                if tgt_lbl not in micro_labels:
                    raise PackCompileError(f"Pack '{pack_name}' upc={idx}: undefined target label '{tgt_lbl}'")
                imm32 = micro_labels[tgt_lbl]

        word = pack_uop(op_code, dst_t, dst_i, s1_t, s1_i, s2_t, s2_i, op_size, upd_aux, imm32)
        micro_prog.append(word)
        lbl_str = f"{insn['label']}: " if "label" in insn else ""
        micro_asm.append(f"[{idx:3d}] {lbl_str}{op_name} dst=({dst_t},{dst_i}) s1=({s1_t},{s1_i}) s2=({s2_t},{s2_i}) sz={op_size} aux={int(upd_aux)} imm=0x{imm32:08x}")
        uops_meta.append({
            "op_code": op_code,
            "op_name": op_name,
            "dst_type": dst_t,
            "dst_idx": dst_i,
            "s1_type": s1_t,
            "s1_idx": s1_i,
            "s2_type": s2_t,
            "s2_idx": s2_i,
            "op_size": op_size,
            "imm32": imm32,
        })

    # 4. Templates validation & MicroVM abstract-state CFG verification
    raw_templates = pack_data.get("templates", {})
    if len(raw_templates) > consts["MICROVM_TEMPLATE_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': template count {len(raw_templates)} exceeds {consts['MICROVM_TEMPLATE_ENTRIES']}"
        )

    fp_int_dst_names = ("FCMP_EQ", "FCMP_LT", "FCMP_LE", "FCVT_F2I", "FMV_F2I", "FCLASS")
    mvm_consts = {
        "UOP_NOP": mvm_opcodes["UOP_NOP"],
        "UOP_ADD": mvm_opcodes["UOP_ADD"],
        "UOP_SUB": mvm_opcodes["UOP_SUB"],
        "UOP_AND": mvm_opcodes["UOP_AND"],
        "UOP_OR": mvm_opcodes["UOP_OR"],
        "UOP_XOR": mvm_opcodes["UOP_XOR"],
        "UOP_CMP": mvm_opcodes["UOP_CMP"],
        "UOP_LOAD": mvm_opcodes["UOP_LOAD"],
        "UOP_STORE": mvm_opcodes["UOP_STORE"],
        "UOP_BRANCH_COND": mvm_opcodes["UOP_BRANCH_COND"],
        "UOP_TRAP": mvm_opcodes["UOP_TRAP"],
        "UOP_ASSIST": mvm_opcodes["UOP_ASSIST"],
        "UOP_EXPANSION_DONE": mvm_opcodes["UOP_EXPANSION_DONE"],
        "UOP_ZERO_EXT": mvm_opcodes["UOP_ZERO_EXT"],
        "UOP_FP_OP": mvm_opcodes["UOP_FP_OP"],
        "UOP_FLOAD": mvm_opcodes["UOP_FLOAD"],
        "UOP_FSTORE": mvm_opcodes["UOP_FSTORE"],
        "UOP_VSET_CFG": mvm_opcodes["UOP_VSET_CFG"],
        "UOP_VINT_OP": mvm_opcodes["UOP_VINT_OP"],
        "UOP_VFP_OP": mvm_opcodes["UOP_VFP_OP"],
        "UOP_VREDUCE": mvm_opcodes["UOP_VREDUCE"],
        "UOP_VLOAD": mvm_opcodes["UOP_VLOAD"],
        "UOP_VSTORE": mvm_opcodes["UOP_VSTORE"],
        "FP_INT_DST_SUBOPS": {fp_subops[n] for n in fp_int_dst_names if n in fp_subops},
        "VRED_MAX_INT_SUBOP": vreduce_subops.get("VREDMIN_INT", 2),
        "VRED_MAX_FP_SUBOP": vreduce_subops.get("VREDMIN_FP", 5),
        "REG_GUEST_SLOT": op_mux["REG_GUEST_SLOT"],
        "REG_TEMP_SSA": op_mux["REG_TEMP_SSA"],
        "REG_PARSED_FIELD": op_mux["REG_PARSED_FIELD"],
        "REG_IMM": op_mux["REG_IMM"],
        "REG_NEXT_PC": op_mux["REG_NEXT_PC"],
        "REG_FP_SLOT": op_mux["REG_FP_SLOT"],
    }

    tpl_by_name: Dict[str, CompiledTemplate] = {}
    used_tpl_ids: Set[int] = set()
    compiled_templates: List[CompiledTemplate] = []
    micro_worst_steps = 0

    for tname, tdef in raw_templates.items():
        tid = parse_int(tdef["id"])
        if not (0 <= tid < consts["MICROVM_TEMPLATE_ENTRIES"]):
            raise PackCompileError(f"Template '{tname}' id={tid} out of 0..63")
        if tid in used_tpl_ids:
            raise PackCompileError(f"Duplicate template id {tid} on '{tname}'")
        used_tpl_ids.add(tid)

        elbl = tdef["entry_label"]
        if elbl not in micro_labels:
            raise PackCompileError(f"Template '{tname}' entry_label '{elbl}' not found in microvm_program")
        start_pc = micro_labels[elbl]

        mpp = tdef.get("mpp_hint", {})
        mpp_valid = bool(mpp.get("valid", False))
        mpp_is_store = bool(mpp.get("is_store", False))
        mpp_sz_raw = mpp.get("size", "64b")
        mpp_size = SIZE_NAME_TO_CODE[mpp_sz_raw] if isinstance(mpp_sz_raw, str) else parse_int(mpp_sz_raw)
        mpp_base_is_fld = bool(mpp.get("base_is_field", False))
        mpp_base_sel = parse_int(mpp.get("base_sel", 0))
        mpp_disp_is_fld = bool(mpp.get("disp_is_field", False))
        mpp_disp_fld_sel = parse_int(mpp.get("disp_field_sel", 0))
        mpp_disp_imm = parse_int(mpp.get("disp_imm", 0))

        desc_word = pack_tpl_desc(
            True,
            start_pc,
            mpp_valid,
            mpp_is_store,
            mpp_size,
            mpp_base_is_fld,
            mpp_base_sel,
            mpp_disp_is_fld,
            mpp_disp_fld_sel,
            mpp_disp_imm,
        )
        max_steps, max_wr, max_fp_wr, max_vec_wr, max_st, max_vst = _verify_microvm_template_cfg(
            tname,
            start_pc,
            uops_meta,
            short_exp_max,
            consts["MICROVM_MAX_STEPS"],
            consts["DELTA_LOG_MAX_WRITES"],
            consts.get("DELTA_LOG_MAX_FP_WRITES", 2),
            consts.get("DELTA_LOG_MAX_VEC_WRITES", 2),
            consts["DELTA_LOG_MAX_STORES"],
            consts.get("DELTA_LOG_MAX_VSTORES", 1),
            mvm_consts,
        )
        micro_worst_steps = max(micro_worst_steps, max_steps)
        ct = CompiledTemplate(tid, tname, start_pc, desc_word, max_steps, max_wr, max_fp_wr, max_vec_wr, max_st, max_vst)
        tpl_by_name[tname] = ct
        compiled_templates.append(ct)

    compiled_templates.sort(key=lambda t: t.tpl_id)

    # 5. ParseVM assembly & CFG verification
    pvm_opcodes = pvm_spec["opcodes"]
    raw_parse = pack_data.get("parsevm_program", [])
    if len(raw_parse) > consts["PARSEVM_PROG_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': parsevm_program length {len(raw_parse)} exceeds "
            f"PARSEVM_PROG_ENTRIES ({consts['PARSEVM_PROG_ENTRIES']})"
        )

    parse_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw_parse):
        if "label" in insn:
            lbl = insn["label"]
            if lbl in parse_labels:
                raise PackCompileError(f"Pack '{pack_name}': duplicate parsevm label '{lbl}'")
            parse_labels[lbl] = idx

    parse_prog: List[int] = []
    parse_asm: List[str] = []
    parse_meta: List[Dict[str, Any]] = []
    for idx, insn in enumerate(raw_parse):
        op_name = insn.get("op")
        if op_name not in pvm_opcodes:
            raise PackCompileError(f"Pack '{pack_name}' parse pc={idx}: undefined parsevm opcode '{op_name}'")
        op_code = pvm_opcodes[op_name]
        dst = parse_int(insn.get("dst", 0))
        src = parse_int(insn.get("src", 0))
        offset = parse_int(insn.get("offset", 0))
        width = parse_int(insn.get("width", 0))
        cm_raw = insn.get("cond_mode", 0)
        cmode = PVM_COND_MODE_NAME_TO_CODE[cm_raw] if isinstance(cm_raw, str) else parse_int(cm_raw)
        aux8 = parse_int(insn.get("aux_imm8", 0))
        imm32 = parse_int(insn.get("imm32", 0)) & MASK32

        if not (0 <= dst <= 3) or not (0 <= src <= 3):
            raise PackCompileError(f"ParseVM pc={idx}: dst/src out of 0..3")
        if not (0 <= offset <= 63) or not (0 <= width <= 63):
            raise PackCompileError(f"ParseVM pc={idx}: offset/width out of 0..63")

        target_pc = -1
        if op_name == "BRANCH_FWD":
            if "target" in insn:
                tlbl = insn["target"]
                if tlbl not in parse_labels:
                    raise PackCompileError(f"ParseVM pc={idx}: undefined target '{tlbl}'")
                target_pc = parse_labels[tlbl]
                # Use absolute branch mode (bit 3) so all labels resolve directly in 0..63
                cmode |= 8
                aux8 = target_pc
            else:
                if cmode & 8:
                    target_pc = aux8 & 0x3F
                else:
                    target_pc = idx + (aux8 & 0x3F)
        elif op_name == "ACCEPT":
            if "template" in insn:
                tname = insn["template"]
                if tname not in tpl_by_name:
                    raise PackCompileError(f"ParseVM pc={idx}: undefined template '{tname}'")
                aux8 = tpl_by_name[tname].tpl_id

        word = pack_pvm_insn(op_code, dst, src, offset, width, cmode, aux8, imm32)
        parse_prog.append(word)
        lbl_str = f"{insn['label']}: " if "label" in insn else ""
        parse_asm.append(f"[{idx:2d}] {lbl_str}{op_name} dst={dst} src={src} off={offset} wid={width} cm=0x{cmode:x} aux8={aux8} imm=0x{imm32:08x}")
        parse_meta.append({
            "op_code": op_code,
            "op_name": op_name,
            "cond_mode": cmode,
            "target_pc": target_pc,
        })

    parse_worst_steps = _verify_parsevm_cfg(
        parse_meta,
        parse_step_budget,
        consts["PARSEVM_MAX_STEPS"],
        pvm_opcodes["ACCEPT"],
        pvm_opcodes["REJECT"],
        pvm_opcodes["BRANCH_FWD"],
    )

    # 6. CAM rules validation & overlap/priority check
    raw_cam = pack_data.get("cam_rules", [])
    if len(raw_cam) > consts["PARSEVM_CAM_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': cam_rules count {len(raw_cam)} exceeds {consts['PARSEVM_CAM_ENTRIES']}"
        )

    parsed_cam_rules: List[Dict[str, Any]] = []
    for idx, rule in enumerate(raw_cam):
        rname = str(rule.get("name", f"cam_{idx}"))
        prio = parse_int(rule.get("priority", idx))
        mask = parse_int(rule["mask"]) & MASK64
        pattern = parse_int(rule["pattern"]) & MASK64
        if (pattern & ~mask) != 0:
            raise PackCompileError(f"CAM rule '{rname}' has pattern bits outside mask")
        mode_val = parse_int(rule.get("mode_val", 0)) & 0xFF
        mode_mask = parse_int(rule.get("mode_mask", 0xFF)) & 0xFF
        if (mode_val & ~mode_mask) != 0:
            raise PackCompileError(f"CAM rule '{rname}' has mode_val bits outside mode_mask")
        insn_len = parse_int(rule["insn_len"])
        if not (1 <= insn_len <= consts["MAX_INSN_BYTES"]):
            raise PackCompileError(f"CAM rule '{rname}' insn_len {insn_len} out of 1..16")
        tname = rule["template"]
        if tname not in tpl_by_name:
            raise PackCompileError(f"CAM rule '{rname}' references undefined template '{tname}'")
        tpl_id = tpl_by_name[tname].tpl_id

        imm_spec = rule.get("imm")
        imm_valid = imm_spec is not None
        imm_slot = parse_int(imm_spec.get("slot", 3)) if imm_valid else 3
        imm_val = (parse_int(imm_spec.get("val", 0)) & MASK64) if imm_valid else 0
        if not (0 <= imm_slot <= 3):
            raise PackCompileError(f"CAM rule '{rname}' imm slot {imm_slot} out of 0..3")

        fields = rule.get("fields", [])
        if len(fields) > 4:
            raise PackCompileError(f"CAM rule '{rname}' defines > 4 field descriptors")
        descs_word = 0
        used_slots: Set[int] = set()
        for f_idx, fspec in enumerate(fields):
            slot = parse_int(fspec["slot"])
            if slot in used_slots:
                raise PackCompileError(f"CAM rule '{rname}' assigns field slot {slot} twice")
            used_slots.add(slot)
            d_word = pack_cam_desc(
                parse_int(fspec["offset"]),
                parse_int(fspec["width"]),
                bool(fspec.get("sign_ext", False)),
                slot,
            )
            descs_word |= d_word << (f_idx * 16)

        ctrl_word = pack_cam_ctrl(True, mode_val, mode_mask, insn_len, tpl_id, imm_valid, imm_slot)
        parsed_cam_rules.append({
            "orig_idx": idx,
            "name": rname,
            "priority": prio,
            "mask": mask,
            "pattern": pattern,
            "mode_val": mode_val,
            "mode_mask": mode_mask,
            "insn_len": insn_len,
            "tpl_id": tpl_id,
            "tpl_name": tname,
            "ctrl": ctrl_word,
            "descs": descs_word,
            "imm_val": imm_val,
        })

    _check_cam_overlaps(parsed_cam_rules)
    parsed_cam_rules.sort(key=lambda r: (r["priority"], r["orig_idx"]))

    cam_entries: List[CompiledCamEntry] = []
    for hw_idx, r in enumerate(parsed_cam_rules):
        cam_entries.append(
            CompiledCamEntry(
                index=hw_idx,
                name=r["name"],
                priority=r["priority"],
                mask=r["mask"],
                pattern=r["pattern"],
                ctrl=r["ctrl"],
                descs=r["descs"],
                imm_val=r["imm_val"],
                mode_val=r["mode_val"],
                mode_mask=r["mode_mask"],
                insn_len=r["insn_len"],
                tpl_id=r["tpl_id"],
                tpl_name=r["tpl_name"],
            )
        )

    # 7. Compute deterministic SHA-256 & non-zero 32-bit pack_hash over compiled image
    hasher = hashlib.sha256()
    hasher.update(pack_name.encode("utf-8") + b"\0" + isa_family.encode("utf-8") + b"\0")
    hasher.update(req_caps.to_bytes(4, "little"))
    hasher.update(parse_step_budget.to_bytes(4, "little"))
    for c in cam_entries:
        for w in (c.mask, c.pattern, c.ctrl, c.descs, c.imm_val):
            hasher.update(w.to_bytes(8, "little"))
    for pw in parse_prog:
        hasher.update(pw.to_bytes(8, "little"))
    for t in compiled_templates:
        hasher.update(t.tpl_id.to_bytes(2, "little") + t.desc_word.to_bytes(8, "little"))
    for mw in micro_prog:
        hasher.update(mw.to_bytes(8, "little"))
    digest = hasher.digest()
    pack_hash = int.from_bytes(digest[:4], "little")
    if pack_hash == 0:
        pack_hash = 1

    return CompiledPack(
        pack_name=pack_name,
        isa_family=isa_family,
        version=version,
        magic=parse_int(consts["MANIFEST_MAGIC"]),
        req_caps=req_caps,
        pack_hash=pack_hash,
        sha256_hex=digest.hex(),
        parse_step_budget=parse_step_budget,
        short_expansion_max=short_exp_max,
        parse_worst_steps=parse_worst_steps,
        micro_worst_steps=micro_worst_steps,
        cam_entries=cam_entries,
        parse_prog=parse_prog,
        parse_asm=parse_asm,
        templates=compiled_templates,
        micro_prog=micro_prog,
        micro_asm=micro_asm,
    )


def format_disasm(cp: CompiledPack) -> str:
    lines: List[str] = []
    lines.append(f"=== Chimera Pack Disassembly: {cp.pack_name} ({cp.isa_family} v{cp.version}) ===")
    lines.append(
        f"  pack_hash=0x{cp.pack_hash:08x} sha256={cp.sha256_hex} magic=0x{cp.magic:08x} req_caps=0x{cp.req_caps:08x}"
    )
    lines.append(
        f"  resources: cam_used={len(cp.cam_entries)}/32 parse_used={len(cp.parse_prog)}/64 "
        f"templates={len(cp.templates)}/64 micro_used={len(cp.micro_prog)}/256"
    )
    lines.append(
        f"  budgets  : ParseVM worst={cp.parse_worst_steps} <= ParseStepBudget={cp.parse_step_budget}; "
        f"MicroVM worst={cp.micro_worst_steps} <= ShortExpansionMax={cp.short_expansion_max}"
    )
    lines.append("  [CAM Rules (index order = priority)]")
    for c in cp.cam_entries:
        lines.append(
            f"    CAM[{c.index:2d}] {c.name:<12} prio={c.priority:2d} mode=(0x{c.mode_val:02x}&0x{c.mode_mask:02x}) "
            f"len={c.insn_len} tpl={c.tpl_id:2d}({c.tpl_name}) mask=0x{c.mask:016x} pat=0x{c.pattern:016x} "
            f"descs=0x{c.descs:016x} imm=0x{c.imm_val:x}"
        )
    lines.append("  [ParseVM Program]")
    for s in cp.parse_asm:
        lines.append(f"    {s}")
    lines.append("  [Template Descriptor Table]")
    for t in cp.templates:
        lines.append(
            f"    TPL[{t.tpl_id:2d}] {t.name:<16} start_pc={t.start_pc:3d} desc=0x{t.desc_word:016x} "
            f"worst_steps={t.max_steps:2d} wr<={t.max_guest_writes} fp<={t.max_fp_writes} "
            f"vec<={t.max_vec_writes} st<={t.max_stores} vst<={t.max_vstores}"
        )
    lines.append("  [MicroVM Program]")
    for s in cp.micro_asm:
        lines.append(f"    {s}")
    return "\n".join(lines)


# ===========================================================================
# Chimera v2 Schema v2 Compiler, Static Verifier & Bundle Serializers
# ===========================================================================


def pack_v2_lut_entry(
    valid: bool,
    delegate_code: int,
    insn_len: int,
    target_id: int,
    stack_pop: int,
    stack_push: int,
    flags: int,
    mode_val: int,
    aux32: int = 0,
) -> int:
    return (
        (1 if valid else 0)
        | ((delegate_code & 0x3) << 1)
        | ((insn_len & 0x1F) << 3)
        | ((target_id & 0xFF) << 8)
        | ((stack_pop & 0x7) << 16)
        | ((stack_push & 0x3) << 19)
        | ((flags & 0x7) << 21)
        | ((mode_val & 0xFF) << 24)
        | ((aux32 & MASK32) << 32)
    )


def pack_v2_cam_ctrl(
    valid: bool,
    mode_val: int,
    mode_mask: int,
    insn_len: int,
    target_id: int,
    delegate_parsevm: bool,
    imm_valid: bool,
    imm_slot: int,
) -> int:
    return (
        (1 if valid else 0)
        | ((mode_val & 0xFF) << 1)
        | ((mode_mask & 0xFF) << 9)
        | ((insn_len & 0x1F) << 17)
        | ((target_id & 0xFF) << 22)
        | ((1 if delegate_parsevm else 0) << 30)
        | ((1 if imm_valid else 0) << 31)
        | ((imm_slot & 0x3) << 32)
    )


def pack_v2_emit_op(
    op_kind: int,
    uop_class: int,
    rva23_op: int,
    width_fmt: int,
    stack_pop: int,
    stack_push: int,
    flags5: int,
    aux3: int,
    imm32: int,
) -> int:
    return (
        (op_kind & 0xF)
        | ((uop_class & 0x7) << 4)
        | ((rva23_op & 0xFF) << 7)
        | ((width_fmt & 0xF) << 15)
        | ((stack_pop & 0x7) << 19)
        | ((stack_push & 0x3) << 22)
        | ((flags5 & 0x1F) << 24)
        | ((aux3 & 0x7) << 29)
        | ((imm32 & MASK32) << 32)
    )


def _pack_omni_emit_op(
    op_kind: int,
    uop_class: int,
    rva23_op: int,
    width_fmt: int,
    stack_pop: int,
    stack_push: int,
    flags5: int,
    aux3: int,
    imm32: int,
) -> int:
    return (
        (op_kind & 0x1F)
        | ((uop_class & 0x7) << 5)
        | ((rva23_op & 0xFF) << 8)
        | ((width_fmt & 0xF) << 16)
        | ((stack_pop & 0x7) << 20)
        | ((stack_push & 0x3) << 23)
        | ((flags5 & 0x1F) << 25)
        | ((aux3 & 0x3) << 30)
        | ((imm32 & MASK32) << 32)
    )


def pack_v2_tpl_desc(
    valid: bool,
    start_pc: int,
    uop_count: int,
    pop_arity: int,
    push_arity: int,
    foldable: bool,
    linmem_guard: bool,
    req_ztso: bool,
    req_caps_mask: int,
    idx31_is_zero: bool = False,
) -> int:
    return (
        (1 if valid else 0)
        | ((start_pc & 0x3FF) << 1)
        | ((uop_count & 0x1F) << 11)
        | ((pop_arity & 0x7) << 16)
        | ((push_arity & 0x3) << 19)
        | ((1 if foldable else 0) << 21)
        | ((1 if linmem_guard else 0) << 22)
        | ((1 if req_ztso else 0) << 23)
        | ((1 if idx31_is_zero else 0) << 24)
        | ((req_caps_mask & MASK32) << 32)
    )


@dataclasses.dataclass
class CompiledLutEntryV2:
    opcode: int
    name: str
    delegate_tier: str
    insn_len: int
    target_id: int
    target_name: str
    mode_val: int
    stack_pop: int
    stack_push: int
    category: str
    word: int


@dataclasses.dataclass
class CompiledEmitterTemplateV2:
    tpl_id: int
    name: str
    start_pc: int
    uop_count: int
    pop_arity: int
    push_arity: int
    foldable: bool
    linmem_guard: bool
    req_ztso: bool
    req_caps: int
    desc_word: int
    category: str


@dataclasses.dataclass
class CompiledPackV2:
    schema_version: int
    pack_name: str
    isa_family: str
    version: str
    magic: int
    req_caps: int
    req_cap_names: List[str]
    pack_req_ztso: int
    pack_hash: int
    crc32: int
    sha256_hex: str
    sram_lut_op_shift: int
    sram_lut_op_mask: int
    sram_lut_mode_val: int
    sram_lut_mode_mask: int
    sram_lut_words: List[int]
    sram_lut_entries: List[CompiledLutEntryV2]
    cam_entries: List[CompiledCamEntry]
    parse_prog: List[int]
    parse_asm: List[str]
    parse_entry_points: Dict[str, int]
    parse_step_budget: int
    parse_worst_steps: int
    templates: List[CompiledEmitterTemplateV2]
    emitter_prog: List[int]
    emitter_asm: List[str]
    short_expansion_max: int
    emitter_worst_uops: int
    stack_rat_cfg: Dict[str, Any]
    linmem_guard_cfg: Dict[str, Any]
    utilization: Dict[str, Any]
    signature_verified: Optional[bool]
    prefix_spec_cfg: Dict[str, Any] = dataclasses.field(default_factory=dict)
    macro_boundary_cfg: Dict[str, Any] = dataclasses.field(default_factory=dict)
    bitfield_profiles_cfg: Dict[str, Any] = dataclasses.field(default_factory=dict)
    leb_entries: List[Dict[str, Any]] = dataclasses.field(default_factory=list)
    omni_cfg: Dict[str, Any] = dataclasses.field(default_factory=dict)


def _verify_parsevm_cfg_v2(
    prog_meta: List[Dict[str, Any]],
    entry_pcs: List[int],
    parse_step_budget: int,
    max_hw_steps: int,
    op_accept: int,
    op_reject: int,
    op_branch: int,
    op_sec_dispatch: int = 14,
) -> int:
    """Verify Chimera v2 ParseVM CFG from all entry points (acyclic, bounded LEB128/prefix/dispatch, I16 MAX_STEPS)."""
    n = len(prog_meta)
    if n == 0:
        raise PackCompileError("Chimera v2 ParseVM program cannot be empty")

    adj: Dict[int, List[int]] = {}
    for pc, insn in enumerate(prog_meta):
        op = insn["op_code"]
        if op in (op_accept, op_reject):
            adj[pc] = []
        elif op == op_branch:
            cmode = insn["cond_mode"]
            tgt = insn["target_pc"]
            if not (0 <= tgt < n):
                raise PackCompileError(f"ParseVM v2 pc={pc} BRANCH_FWD target {tgt} out of 0..{n-1}")
            c_type = cmode & 0x3
            if c_type == 0:
                adj[pc] = [tgt]
            elif c_type in (1, 2):
                if pc + 1 >= n:
                    raise PackCompileError(f"ParseVM v2 pc={pc} conditional branch can fall off end")
                adj[pc] = [tgt, pc + 1]
            else:
                raise PackCompileError(f"ParseVM v2 pc={pc} invalid BRANCH_FWD cond_mode {cmode}")
        elif op == op_sec_dispatch and insn["target_pc"] >= 0:
            tgt = insn["target_pc"]
            if not (0 <= tgt < n):
                raise PackCompileError(f"ParseVM v2 pc={pc} SEC_DISPATCH target {tgt} out of 0..{n-1}")
            if pc + 1 >= n:
                raise PackCompileError(f"ParseVM v2 pc={pc} SEC_DISPATCH fallthrough can fall off end")
            adj[pc] = [tgt, pc + 1]
        else:
            if pc + 1 >= n:
                raise PackCompileError(f"ParseVM v2 pc={pc} ({insn['op_name']}) falls off end of program")
            adj[pc] = [pc + 1]

    color: Dict[int, int] = {}
    longest: Dict[int, int] = {}

    def dfs(u: int) -> int:
        st = color.get(u, 0)
        if st == 1:
            raise PackCompileError(f"ParseVM v2 CFG cycle detected involving pc={u}")
        if st == 2:
            return longest[u]
        color[u] = 1
        step_cost = prog_meta[u]["step_cost"]
        succs = adj[u]
        if not succs:
            res = step_cost
        else:
            res = step_cost + max(dfs(v) for v in succs)
        color[u] = 2
        longest[u] = res
        return res

    roots = sorted(set(entry_pcs)) if entry_pcs else [0]
    worst_steps = 0
    for root in roots:
        if not (0 <= root < n):
            raise PackCompileError(f"ParseVM v2 entry point pc={root} out of 0..{n-1}")
        worst_steps = max(worst_steps, dfs(root))

    if worst_steps > parse_step_budget:
        raise PackCompileError(
            f"ParseVM v2 worst-case steps ({worst_steps}) exceeds ParseStepBudget ({parse_step_budget})"
        )
    if worst_steps > max_hw_steps:
        raise PackCompileError(
            f"ParseVM v2 worst-case steps ({worst_steps}) exceeds hardware I16 PARSEVM_MAX_STEPS ({max_hw_steps})"
        )
    return worst_steps


def compile_pack_v2(
    pack_data: dict,
    spec: dict,
    verify_signature: bool = False,
) -> CompiledPackV2:
    consts = spec["constants"]
    pvm_spec = spec["parsevm"]

    pack_name = str(pack_data.get("pack_name", "")).strip()
    if not pack_name:
        raise PackCompileError("Missing pack_name in Chimera v2 pack")
    isa_family = str(pack_data.get("isa_family", "chimera_v2_custom"))
    version = str(pack_data.get("version", "2.0.0"))
    magic = parse_int(pack_data.get("manifest_magic", CHIMERA_V2_MANIFEST_MAGIC)) & MASK32

    # 1. Capabilities & hardware feature checks
    cap_name_to_bit: Dict[str, int] = {name: int(bit) for bit, name in consts["HW_CAPS_BITS"].items()}
    cap_name_to_bit.update(V2_EXTRA_HW_CAPS_BITS)

    raw_caps = list(pack_data.get("hw_caps_req", [])) + list(pack_data.get("required_caps", []))
    req_cap_names: List[str] = []
    req_cap_set: Set[str] = set()
    req_caps = 0
    for cap in raw_caps:
        cap_s = str(cap)
        if cap_s not in cap_name_to_bit:
            raise PackCompileError(f"Pack '{pack_name}': undefined v2 hardware capability '{cap_s}'")
        if cap_s not in req_cap_set:
            req_cap_set.add(cap_s)
            req_cap_names.append(cap_s)
        req_caps |= 1 << cap_name_to_bit[cap_s]

    pack_req_ztso = 1 if bool(pack_data.get("pack_req_ztso", 0)) else 0
    if pack_req_ztso and "CAP_ZTSO" not in req_cap_set:
        raise PackCompileError(
            f"Pack '{pack_name}': pack_req_ztso=1 requires 'CAP_ZTSO' in hw_caps_req"
        )

    stack_rat_cfg = copy.deepcopy(pack_data.get("stack_rat", {}))
    stack_rat_en = bool(stack_rat_cfg.get("enabled", True))
    stack_rat_depth = parse_int(stack_rat_cfg.get("depth", V2_STACK_RAT_MAX_DEPTH))
    stack_rat_locals = parse_int(stack_rat_cfg.get("local_slots", V2_STACK_RAT_MAX_LOCALS))
    stack_rat_temps = parse_int(stack_rat_cfg.get("temp_ssa_regs", V2_TEMP_SSA_MAX))
    if stack_rat_en:
        if "CAP_STACK_RAT" not in req_cap_set:
            raise PackCompileError(
                f"Pack '{pack_name}': stack_rat.enabled=true requires 'CAP_STACK_RAT' in hw_caps_req"
            )
        if not (1 <= stack_rat_depth <= V2_STACK_RAT_MAX_DEPTH):
            raise PackCompileError(
                f"Pack '{pack_name}': stack_rat.depth {stack_rat_depth} out of 1..{V2_STACK_RAT_MAX_DEPTH}"
            )
        if not (1 <= stack_rat_locals <= V2_STACK_RAT_MAX_LOCALS):
            raise PackCompileError(
                f"Pack '{pack_name}': stack_rat.local_slots {stack_rat_locals} out of 1..{V2_STACK_RAT_MAX_LOCALS}"
            )
        if not (1 <= stack_rat_temps <= V2_TEMP_SSA_MAX):
            raise PackCompileError(
                f"Pack '{pack_name}': stack_rat.temp_ssa_regs {stack_rat_temps} out of 1..{V2_TEMP_SSA_MAX}"
            )
    stack_rat_cfg = {
        "enabled": stack_rat_en,
        "depth": stack_rat_depth,
        "local_slots": stack_rat_locals,
        "temp_ssa_regs": stack_rat_temps,
        "folding": bool(stack_rat_cfg.get("folding", True)),
    }

    linmem_cfg = copy.deepcopy(pack_data.get("linmem_guard", {}))
    linmem_en = bool(linmem_cfg.get("enabled", True))
    if linmem_en and "CAP_LINMEM_GUARD" not in req_cap_set:
        raise PackCompileError(
            f"Pack '{pack_name}': linmem_guard.enabled=true requires 'CAP_LINMEM_GUARD' in hw_caps_req"
        )
    linmem_cfg = {
        "enabled": linmem_en,
        "addr_bits": parse_int(linmem_cfg.get("addr_bits", 32)),
        "guard_width_bits": parse_int(linmem_cfg.get("guard_width_bits", 65)),
        "page_bytes": parse_int(linmem_cfg.get("page_bytes", 65536)),
    }

    # 1b. Optional Chimera-Omni omni_config + v2.5 prefix_spec, macro_boundary, and bitfield_profiles metadata
    has_omni_cfg = "omni_config" in pack_data
    omni_cfg: Dict[str, Any] = {}
    if has_omni_cfg:
        raw_oc = pack_data["omni_config"]
        if not isinstance(raw_oc, dict):
            raise PackCompileError(f"Pack '{pack_name}': omni_config must be an object")
        allowed_oc_keys = set(OMNI_CONFIG_BOOL_KEYS) | {"ustate_mode", "cstack_auto"}
        unknown_oc_keys = sorted(set(raw_oc.keys()) - allowed_oc_keys)
        if unknown_oc_keys:
            raise PackCompileError(
                f"Pack '{pack_name}': unknown omni_config key(s): {', '.join(unknown_oc_keys)}"
            )
        for bk in OMNI_CONFIG_BOOL_KEYS:
            bv = raw_oc.get(bk, False)
            if not isinstance(bv, bool):
                raise PackCompileError(
                    f"Pack '{pack_name}': omni_config.{bk} must be bool (got {bv!r})"
                )
            omni_cfg[bk] = bv
        if "cstack_auto" in raw_oc:
            bv = raw_oc["cstack_auto"]
            if not isinstance(bv, bool):
                raise PackCompileError(
                    f"Pack '{pack_name}': omni_config.cstack_auto must be bool (got {bv!r})"
                )
            omni_cfg["cstack_auto"] = bv
        ustate_mode = parse_int(raw_oc.get("ustate_mode", 0))
        if not (0 <= ustate_mode <= 3):
            raise PackCompileError(
                f"Pack '{pack_name}': omni_config.ustate_mode={ustate_mode} must be in 0..3"
            )
        omni_cfg["ustate_mode"] = ustate_mode

    max_macro_guest_bytes = 16 if has_omni_cfg else 15

    has_v25_meta = any(k in pack_data for k in ("prefix_spec", "macro_boundary", "bitfield_profiles"))
    prefix_spec_cfg: Dict[str, Any] = {}
    if "prefix_spec" in pack_data:
        raw_ps = pack_data["prefix_spec"]
        if not isinstance(raw_ps, dict):
            raise PackCompileError(f"Pack '{pack_name}': prefix_spec must be an object")
        max_pfx = parse_int(raw_ps.get("max_prefixes", 4))
        if not (1 <= max_pfx <= 4):
            raise PackCompileError(f"Pack '{pack_name}': prefix_spec.max_prefixes={max_pfx} must be in 1..4")
        if "CAP_PARSEVM_PREFIX" not in req_cap_set:
            raise PackCompileError(f"Pack '{pack_name}': prefix_spec requires 'CAP_PARSEVM_PREFIX' in hw_caps_req")
        esc_bytes = [parse_int(b) & 0xFF for b in raw_ps.get("escape_bytes", [])]
        prefix_spec_cfg = {
            "max_prefixes": max_pfx,
            "escape_bytes": esc_bytes,
            "flag_bits": copy.deepcopy(raw_ps.get("flag_bits", {})),
        }

    macro_boundary_cfg: Dict[str, Any] = {}
    if "macro_boundary" in pack_data:
        raw_mb = pack_data["macro_boundary"]
        if not isinstance(raw_mb, dict):
            raise PackCompileError(f"Pack '{pack_name}': macro_boundary must be an object")
        min_b = parse_int(raw_mb.get("min_bytes", 1))
        max_b = parse_int(raw_mb.get("max_bytes", 15))
        if not (1 <= min_b <= max_b <= max_macro_guest_bytes):
            raise PackCompileError(
                f"Pack '{pack_name}': macro_boundary min_bytes={min_b}/max_bytes={max_b} out of 1..{max_macro_guest_bytes}"
            )
        sys_cause = parse_int(raw_mb.get("sys_intercept_cause", 22))
        if sys_cause != 22:
            raise PackCompileError(
                f"Pack '{pack_name}': macro_boundary.sys_intercept_cause must be 22 (got {sys_cause})"
            )
        mb_aux6 = bool(raw_mb.get("aux6_rename", False))
        mb_pmlen16 = bool(raw_mb.get("pmlen16", False))
        if mb_aux6 and "CAP_AUX6_RENAME" not in req_cap_set:
            raise PackCompileError(
                f"Pack '{pack_name}': macro_boundary.aux6_rename=true requires 'CAP_AUX6_RENAME'"
            )
        if mb_pmlen16 and "CAP_PMLEN16" not in req_cap_set:
            raise PackCompileError(
                f"Pack '{pack_name}': macro_boundary.pmlen16=true requires 'CAP_PMLEN16'"
            )
        macro_boundary_cfg = {
            "min_bytes": min_b,
            "max_bytes": max_b,
            "atomic_rollback": bool(raw_mb.get("atomic_rollback", True)),
            "sys_intercept_cause": sys_cause,
            "aux6_rename": mb_aux6,
            "pmlen16": mb_pmlen16,
        }

    bitfield_profiles_cfg: Dict[str, Any] = {}
    if "bitfield_profiles" in pack_data:
        raw_bp = pack_data["bitfield_profiles"]
        if not isinstance(raw_bp, dict):
            raise PackCompileError(f"Pack '{pack_name}': bitfield_profiles must be an object")
        for pname, pfields in raw_bp.items():
            if not isinstance(pfields, dict):
                raise PackCompileError(f"Pack '{pack_name}': bitfield_profiles['{pname}'] must be an object")
            norm_pf: Dict[str, Dict[str, Any]] = {}
            for fname, fdef in pfields.items():
                hi_b = parse_int(fdef["hi"])
                lo_b = parse_int(fdef["lo"])
                if not (0 <= lo_b <= hi_b < 128):
                    raise PackCompileError(
                        f"Pack '{pack_name}': bitfield '{pname}.{fname}' [{hi_b}:{lo_b}] out of 0..127"
                    )
                norm_pf[str(fname)] = {"hi": hi_b, "lo": lo_b, "sign_ext": bool(fdef.get("sign_ext", False))}
            bitfield_profiles_cfg[str(pname)] = norm_pf

    # 2. Budgets check
    budgets = pack_data.get("budgets", {})
    parse_step_budget = parse_int(budgets.get("ParseStepBudget", V2_PARSEVM_MAX_STEPS))
    short_exp_max = parse_int(budgets.get("ShortExpansionMax", V2_EMITTER_SHORT_EXP_MAX))
    max_cam_entries = parse_int(budgets.get("OverflowCamEntries", V2_CAM_ENTRIES))
    max_parse_entries = parse_int(budgets.get("ParseProgEntries", V2_PARSEVM_PROG_ENTRIES))
    max_tpl_entries = parse_int(budgets.get("EmitterTemplateEntries", V2_EMITTER_TEMPLATE_ENTRIES))
    if not (1 <= parse_step_budget <= V2_PARSEVM_MAX_STEPS):
        raise PackCompileError(
            f"Pack '{pack_name}': ParseStepBudget {parse_step_budget} out of 1..{V2_PARSEVM_MAX_STEPS}"
        )
    if not (1 <= short_exp_max <= V2_EMITTER_SHORT_EXP_MAX):
        raise PackCompileError(
            f"Pack '{pack_name}': ShortExpansionMax {short_exp_max} out of 1..{V2_EMITTER_SHORT_EXP_MAX}"
        )
    if not (1 <= max_cam_entries <= V2_CAM_ENTRIES):
        raise PackCompileError(
            f"Pack '{pack_name}': OverflowCamEntries {max_cam_entries} out of 1..{V2_CAM_ENTRIES}"
        )
    if not (1 <= max_parse_entries <= 2048):
        raise PackCompileError(
            f"Pack '{pack_name}': ParseProgEntries {max_parse_entries} out of 1..2048"
        )
    if not (1 <= max_tpl_entries <= 512):
        raise PackCompileError(
            f"Pack '{pack_name}': EmitterTemplateEntries {max_tpl_entries} out of 1..512"
        )

    # 3. Chimera v2 Native RVA23 uop_t Emitter Templates compilation & verification
    raw_templates = pack_data.get("emitter_templates", {})
    if not isinstance(raw_templates, dict) or not raw_templates:
        raise PackCompileError(f"Pack '{pack_name}': missing or empty emitter_templates")
    if len(raw_templates) > max_tpl_entries:
        raise PackCompileError(
            f"Pack '{pack_name}': emitter_templates count {len(raw_templates)} exceeds {max_tpl_entries}"
        )

    emitter_prog: List[int] = []
    emitter_asm: List[str] = []
    compiled_templates: List[CompiledEmitterTemplateV2] = []
    tpl_by_name: Dict[str, CompiledEmitterTemplateV2] = {}
    used_tpl_ids: Set[int] = set()
    emitter_worst_uops = 0

    for tname, tdef in raw_templates.items():
        tid = parse_int(tdef["id"])
        if not (0 <= tid < max_tpl_entries):
            raise PackCompileError(
                f"Emitter template '{tname}' id={tid} out of 0..{max_tpl_entries - 1}"
            )
        if tid in used_tpl_ids:
            raise PackCompileError(f"Duplicate emitter template id {tid} on '{tname}'")
        used_tpl_ids.add(tid)

        ops = tdef.get("ops", [])
        if not isinstance(ops, list) or len(ops) == 0:
            raise PackCompileError(f"Emitter template '{tname}' must define at least 1 emitter op")
        if len(ops) > short_exp_max:
            raise PackCompileError(
                f"Emitter template '{tname}' emits {len(ops)} uops > ShortExpansionMax ({short_exp_max})"
            )

        tpl_req_caps_mask = 0
        for cap in tdef.get("req_caps", []):
            cap_s = str(cap)
            if cap_s not in cap_name_to_bit:
                raise PackCompileError(f"Emitter template '{tname}': undefined capability '{cap_s}'")
            if cap_s not in req_cap_set:
                raise PackCompileError(
                    f"Emitter template '{tname}' requires '{cap_s}' which is not declared in pack hw_caps_req"
                )
            tpl_req_caps_mask |= 1 << cap_name_to_bit[cap_s]

        start_pc = len(emitter_prog)
        if start_pc + len(ops) > V2_EMITTER_PROG_ENTRIES:
            raise PackCompileError(
                f"Pack '{pack_name}': emitter program exceeds {V2_EMITTER_PROG_ENTRIES} words at template '{tname}'"
            )

        foldable = bool(tdef.get("foldable", False))
        atomic_macro = bool(tdef.get("atomic_macro", True))
        category = str(tdef.get("category", "general"))
        tpl_linmem_guard = False
        tpl_req_ztso = bool(tdef.get("req_ztso", False))
        if tpl_req_ztso and not pack_req_ztso:
            raise PackCompileError(
                f"Emitter template '{tname}' sets req_ztso=true but pack_req_ztso=0"
            )
        if bool(tdef.get("is_sys_intercept", False)):
            if "CAP_SYS_INTERCEPT" not in req_cap_set:
                raise PackCompileError(
                    f"Emitter template '{tname}' sets is_sys_intercept=true without 'CAP_SYS_INTERCEPT'"
                )
            tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_SYS_INTERCEPT"]
        if bool(tdef.get("pmlen16", False)):
            if "CAP_PMLEN16" not in req_cap_set:
                raise PackCompileError(
                    f"Emitter template '{tname}' sets pmlen16=true without 'CAP_PMLEN16'"
                )
            tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_PMLEN16"]
        if "guest_len_min" in tdef or "guest_len_max" in tdef:
            max_tpl_guest_bytes = 64 if has_omni_cfg else max_macro_guest_bytes
            gl_min = parse_int(tdef.get("guest_len_min", 1))
            gl_max = parse_int(tdef.get("guest_len_max", max_tpl_guest_bytes))
            if not (1 <= gl_min <= gl_max <= max_tpl_guest_bytes):
                raise PackCompileError(
                    f"Emitter template '{tname}' guest_len_min={gl_min}/guest_len_max={gl_max} out of 1..{max_tpl_guest_bytes}"
                )
        tpl_idx31_is_zero = bool(tdef.get("idx31_is_zero", False))

        pop_arity = parse_int(tdef.get("pop_arity", 0))
        push_arity = parse_int(tdef.get("push_arity", 0))
        if not (0 <= pop_arity <= 7) or not (0 <= push_arity <= 3):
            raise PackCompileError(
                f"Emitter template '{tname}' pop_arity={pop_arity}/push_arity={push_arity} out of bounds"
            )
        if stack_rat_en and (push_arity > stack_rat_depth):
            raise PackCompileError(
                f"Emitter template '{tname}' push_arity {push_arity} exceeds stack_rat.depth {stack_rat_depth}"
            )

        for idx_op, op_spec in enumerate(ops):
            kind = str(op_spec.get("kind", ""))
            is_omni_emit_kind = kind in OMNI_EXTRA_EMIT_OP_KINDS
            if kind in V2_EMIT_OP_KINDS:
                kind_code = V2_EMIT_OP_KINDS[kind]
            elif is_omni_emit_kind:
                kind_code = OMNI_EXTRA_EMIT_OP_KINDS[kind]
            else:
                raise PackCompileError(f"Template '{tname}' op[{idx_op}]: unknown emitter kind '{kind}'")

            uclass_name = str(op_spec.get("uop_class", "UOP_ALU"))
            if uclass_name not in V2_UOP_CLASSES:
                raise PackCompileError(
                    f"Template '{tname}' op[{idx_op}]: unknown uop_class '{uclass_name}'"
                )
            uclass_code = V2_UOP_CLASSES[uclass_name]

            rva23_name = str(op_spec.get("rva23_op", "ALU_ADD"))
            if rva23_name not in V2_RVA23_OP_CODES:
                raise PackCompileError(
                    f"Template '{tname}' op[{idx_op}]: unknown native RVA23 target op '{rva23_name}'"
                )
            rva23_code = V2_RVA23_OP_CODES[rva23_name]

            # Check implied extension capabilities against pack hw_caps_req
            implied_cap = V2_OP_IMPLIED_CAPS.get(rva23_name)
            if implied_cap is not None and implied_cap not in req_cap_set:
                raise PackCompileError(
                    f"Template '{tname}' op[{idx_op}] uses '{rva23_name}' requiring '{implied_cap}' "
                    f"not present in pack hw_caps_req"
                )
            if uclass_name == "UOP_VEC" or rva23_name.startswith("RVV_"):
                if "CAP_RVV128" not in req_cap_set:
                    raise PackCompileError(
                        f"Template '{tname}' op[{idx_op}] uses RVV op '{rva23_name}' requiring 'CAP_RVV128'"
                    )
                tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_RVV128"]
            if implied_cap is not None:
                tpl_req_caps_mask |= 1 << cap_name_to_bit[implied_cap]

            wfmt_name = str(op_spec.get("width", "64b"))
            if wfmt_name not in V2_WIDTH_FMT_CODES:
                raise PackCompileError(
                    f"Template '{tname}' op[{idx_op}]: invalid width/fmt '{wfmt_name}'"
                )
            wfmt_code = V2_WIDTH_FMT_CODES[wfmt_name]

            spop = parse_int(op_spec.get("stack_pop", 0))
            spush = parse_int(op_spec.get("stack_push", 0))
            if not (0 <= spop <= 7) or not (0 <= spush <= 3):
                raise PackCompileError(
                    f"Template '{tname}' op[{idx_op}]: stack_pop={spop}/stack_push={spush} out of bounds"
                )

            if kind in ("local_get", "local_set", "local_tee") and "local_idx" in op_spec:
                lidx = parse_int(op_spec["local_idx"])
                if not (0 <= lidx < stack_rat_locals):
                    raise PackCompileError(
                        f"Template '{tname}' op[{idx_op}]: local_idx {lidx} out of 0..{stack_rat_locals - 1}"
                    )

            bounds_guard = bool(op_spec.get("bounds_guard", False))
            if kind in ("linmem_load", "linmem_store", "linmem_atomic"):
                if linmem_en and not bounds_guard:
                    raise PackCompileError(
                        f"Template '{tname}' op[{idx_op}] ({kind}) MUST set bounds_guard=true "
                        f"under CAP_LINMEM_GUARD sandbox policy!"
                    )
                tpl_linmem_guard = tpl_linmem_guard or bounds_guard
                if "CAP_LINMEM_GUARD" in req_cap_set:
                    tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_LINMEM_GUARD"]

            ztso_ord = bool(op_spec.get("ztso_ord", False))
            if ztso_ord:
                if not pack_req_ztso:
                    raise PackCompileError(
                        f"Template '{tname}' op[{idx_op}] sets ztso_ord=true but pack_req_ztso=0"
                    )
                tpl_req_ztso = True
                tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_ZTSO"]

            macro_first = 1 if (atomic_macro and idx_op == 0) else 0
            macro_last = 1 if (atomic_macro and idx_op == len(ops) - 1) else 0
            flags5 = (
                macro_first
                | (macro_last << 1)
                | ((1 if bounds_guard else 0) << 2)
                | ((1 if ztso_ord else 0) << 3)
                | ((1 if foldable else 0) << 4)
            )
            aux3 = parse_int(op_spec.get("aux", 0)) & 0x7
            imm32 = parse_int(op_spec.get("imm32", 0)) & MASK32

            if is_omni_emit_kind:
                if kind == "tag_guard_eq":
                    for req_k in ("mask_imm", "expect_imm", "deopt_id"):
                        if req_k not in op_spec:
                            raise PackCompileError(
                                f"Template '{tname}' op[{idx_op}] (tag_guard_eq): missing required '{req_k}'"
                            )
                    g_mask = parse_int(op_spec["mask_imm"])
                    g_exp = parse_int(op_spec["expect_imm"])
                    g_deopt = parse_int(op_spec["deopt_id"])
                    if not (0 <= g_mask <= MASK64) or not (0 <= g_exp <= MASK64) or not (0 <= g_deopt <= 0xFFFF):
                        raise PackCompileError(
                            f"Template '{tname}' op[{idx_op}] (tag_guard_eq): invalid mask/expect/deopt_id"
                        )
                    imm32 = (g_deopt & 0xFFFF) | ((g_exp & 0xFFFF) << 16)
                elif kind == "shape_ic_guard":
                    for req_k in ("shape_off", "expect_shape", "deopt_id"):
                        if req_k not in op_spec:
                            raise PackCompileError(
                                f"Template '{tname}' op[{idx_op}] (shape_ic_guard): missing required '{req_k}'"
                            )
                    s_off = parse_int(op_spec["shape_off"])
                    s_exp = parse_int(op_spec["expect_shape"])
                    s_deopt = parse_int(op_spec["deopt_id"])
                    if not (0 <= s_off <= 0xFFFF) or not (0 <= s_exp <= MASK64) or not (0 <= s_deopt <= 0xFFFF):
                        raise PackCompileError(
                            f"Template '{tname}' op[{idx_op}] (shape_ic_guard): invalid shape_off/expect_shape/deopt_id"
                        )
                    imm32 = (s_deopt & 0xFFFF) | ((s_off & 0xFFFF) << 16)
                elif kind == "loop_bitmask":
                    max_iters = parse_int(op_spec.get("max_iters", 16))
                    if not (1 <= max_iters <= 16):
                        raise PackCompileError(
                            f"Template '{tname}' op[{idx_op}] (loop_bitmask): max_iters={max_iters} must be in 1..16 (I16)"
                        )
                elif kind == "loop_tile_mac":
                    tile_iters = parse_int(op_spec.get("tile_iters", 16))
                    if not (1 <= tile_iters <= 16):
                        raise PackCompileError(
                            f"Template '{tname}' op[{idx_op}] (loop_tile_mac): tile_iters={tile_iters} must be in 1..16 (I16)"
                        )
                elif kind == "fold_csum":
                    csum_mode = str(op_spec.get("csum_mode", "rfc1071"))
                    if csum_mode not in ("rfc1071", "crc32c"):
                        raise PackCompileError(
                            f"Template '{tname}' op[{idx_op}] (fold_csum): unknown csum_mode '{csum_mode}'"
                        )
                    if "imm32" not in op_spec:
                        imm32 = 1 if csum_mode == "crc32c" else 0
                word = _pack_omni_emit_op(
                    kind_code, uclass_code, rva23_code, wfmt_code, spop, spush, flags5, aux3, imm32
                )
            else:
                word = pack_v2_emit_op(
                    kind_code, uclass_code, rva23_code, wfmt_code, spop, spush, flags5, aux3, imm32
                )
            pc_here = len(emitter_prog)
            emitter_prog.append(word)
            lbl_prefix = f"{tname}: " if idx_op == 0 else "  "
            emitter_asm.append(
                f"[{pc_here:4d}] {lbl_prefix}{kind:<13} {uclass_name:<10} {rva23_name:<16} "
                f"w={wfmt_name:<8} pop={spop} push={spush} flg=0x{flags5:02x} imm=0x{imm32:08x}"
            )

        desc_word = pack_v2_tpl_desc(
            True,
            start_pc,
            len(ops),
            pop_arity,
            push_arity,
            foldable,
            tpl_linmem_guard,
            tpl_req_ztso,
            tpl_req_caps_mask,
            tpl_idx31_is_zero,
        )
        emitter_worst_uops = max(emitter_worst_uops, len(ops))
        ct = CompiledEmitterTemplateV2(
            tpl_id=tid,
            name=tname,
            start_pc=start_pc,
            uop_count=len(ops),
            pop_arity=pop_arity,
            push_arity=push_arity,
            foldable=foldable,
            linmem_guard=tpl_linmem_guard,
            req_ztso=tpl_req_ztso,
            req_caps=tpl_req_caps_mask,
            desc_word=desc_word,
            category=category,
        )
        tpl_by_name[tname] = ct
        compiled_templates.append(ct)

    compiled_templates.sort(key=lambda t: t.tpl_id)

    # 4. Tier 3 ParseVM v2 (256-entry SRAM, bounded LEB128 varint ops)
    pvm_opcodes: Dict[str, int] = dict(pvm_spec["opcodes"])
    pvm_opcodes.update(V2_EXTRA_PARSEVM_OPCODES)
    pvm_opcodes.update(OMNI_EXTRA_PARSEVM_OPCODES)

    raw_parse = pack_data.get("parsevm_program", [])
    if len(raw_parse) > max_parse_entries:
        raise PackCompileError(
            f"Pack '{pack_name}': parsevm_program length {len(raw_parse)} exceeds "
            f"ParseProgEntries ({max_parse_entries})"
        )

    parse_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw_parse):
        if "label" in insn:
            lbl = str(insn["label"])
            if lbl in parse_labels:
                raise PackCompileError(f"Pack '{pack_name}': duplicate parsevm v2 label '{lbl}'")
            parse_labels[lbl] = idx

    parse_prog: List[int] = []
    parse_asm: List[str] = []
    parse_meta: List[Dict[str, Any]] = []
    leb_entries: List[Dict[str, Any]] = []
    leb128_ops_used = 0
    cur_parse_label = "root"
    for idx, insn in enumerate(raw_parse):
        if "label" in insn:
            cur_parse_label = str(insn["label"])
        op_name = str(insn.get("op", ""))
        if op_name not in pvm_opcodes:
            raise PackCompileError(f"Pack '{pack_name}' parse v2 pc={idx}: undefined opcode '{op_name}'")
        op_code = pvm_opcodes[op_name]
        dst = parse_int(insn.get("dst", 0))
        src = parse_int(insn.get("src", 0))
        offset = parse_int(insn.get("offset", 0))
        width = parse_int(insn.get("width", 0))
        cm_raw = insn.get("cond_mode", 0)
        cmode = PVM_COND_MODE_NAME_TO_CODE[cm_raw] if isinstance(cm_raw, str) else parse_int(cm_raw)
        aux8 = parse_int(insn.get("aux_imm8", 0))
        imm32 = parse_int(insn.get("imm32", 0)) & MASK32

        if not (0 <= dst <= 3) or not (0 <= src <= 3):
            raise PackCompileError(f"ParseVM v2 pc={idx}: dst/src out of 0..3")
        if not (0 <= offset <= 63) or not (0 <= width <= 63):
            raise PackCompileError(f"ParseVM v2 pc={idx}: offset/width out of 0..63")

        step_cost = 1
        leb_entry_rec: Optional[Dict[str, Any]] = None
        if op_name in ("DECODE_ULEB128", "DECODE_SLEB128"):
            max_bytes = parse_int(insn.get("max_bytes", width))
            if not (1 <= max_bytes <= 10):
                raise PackCompileError(
                    f"ParseVM v2 pc={idx} ({op_name}): max_bytes={max_bytes} must be bounded in 1..10 (I16)"
                )
            is_signed = (op_name == "DECODE_SLEB128") or bool(insn.get("signed", False))
            is_wide = bool(insn.get("is64", max_bytes > 5))
            strict_end = bool(insn.get("strict_end", True))
            to_field = bool(insn.get("to_field", False))
            if is_signed:
                cmode |= 0x1
            if is_wide:
                cmode |= 0x2
            if strict_end:
                cmode |= 0x4
            if to_field:
                cmode |= 0x8
            width = max_bytes
            step_cost = max_bytes
            leb128_ops_used += 1
            leb_entry_rec = {
                "pc": idx,
                "label": cur_parse_label,
                "op": op_name,
                "width": 64 if is_wide else 32,
                "max_bytes": max_bytes,
                "signed": is_signed,
                "strict_end": strict_end,
                "to_field": to_field,
                "dst": dst,
            }
        elif op_name == "CONSUME" and (bool(insn.get("varint_vec", False)) or ((cmode & 0x2) != 0)):
            max_vec_bytes = parse_int(insn.get("max_vec_bytes", 56))
            if not (1 <= max_vec_bytes <= 62):
                raise PackCompileError(
                    f"ParseVM v2 pc={idx} (CONSUME varint_vec): max_vec_bytes={max_vec_bytes} out of 1..62"
                )
            cmode |= 0x2
            if bool(insn.get("strict_end", True)):
                cmode |= 0x4
            step_cost = max_vec_bytes
            leb128_ops_used += 1
        elif op_name == "PEEK_LE":
            nbytes = parse_int(insn.get("nbytes", width))
            if nbytes not in (1, 2, 4, 8, 16):
                raise PackCompileError(
                    f"ParseVM v2 pc={idx} (PEEK_LE): nbytes={nbytes} must be in {{1,2,4,8,16}}"
                )
            width = nbytes
            step_cost = 2 if nbytes == 16 else 1
        elif op_name == "PREFIX_ACC":
            if "max_prefixes" in insn:
                mp = parse_int(insn["max_prefixes"])
                if not (1 <= mp <= 4):
                    raise PackCompileError(f"ParseVM v2 pc={idx} (PREFIX_ACC): max_prefixes={mp} out of 1..4")
            if "mask" in insn or "pattern" in insn or "flags" in insn:
                pm = parse_int(insn.get("mask", 0xFF)) & 0xFF
                pp = parse_int(insn.get("pattern", 0)) & 0xFF
                pf = parse_int(insn.get("flags", 0)) & 0xFFFF
                imm32 = pm | (pp << 8) | (pf << 16)
            step_cost = 1
        elif op_name == "VEC_HINT":
            if "CAP_RVV128" not in req_cap_set:
                raise PackCompileError(f"ParseVM v2 pc={idx} (VEC_HINT) requires 'CAP_RVV128'")
            cmode = 0xC | (cmode & 0x3)
            if "hint" in insn:
                aux8 = parse_int(insn["hint"]) & 0xFF
            step_cost = 1
        elif op_name == "USTATE_SET":
            raw_cm = cmode
            cmode = 0x8
            imm_sel = 1 if ("ustate_val" in insn or ((raw_cm & 1) != 0)) else 0
            to_fld = 1 if bool(insn.get("to_field", False)) else 0
            offset = (imm_sel << 1) | to_fld
            aux8 = parse_int(insn.get("ustate_val", aux8)) & 0xFF
            imm32 = 0
            step_cost = 1
        elif op_name == "USTATE_CMP":
            raw_cm = cmode
            cmode = 0x9
            inv = 1 if (bool(insn.get("invert", False)) or ((raw_cm & 4) != 0)) else 0
            offset = inv
            aux8 = 0
            um = parse_int(insn.get("mask", 0xFF)) & 0xFF
            ue = parse_int(insn.get("expect", 0)) & 0xFF
            imm32 = um | (ue << 8)
            step_cost = 1
        elif op_name == "USTATE_SHIFT":
            cmode = 0xA
            offset = 0
            aux8 = 0
            imm32 = 0
            step_cost = 1
        elif op_name == "SUB_LUT":
            cmode = 0xB
            offset = 0
            aux8 = 0
            sm = parse_int(insn.get("mask", 0xFF)) & 0xFF
            sb = parse_int(insn.get("base", 0)) & 0xFF
            imm32 = sm | (sb << 8)
            step_cost = 1
        elif op_name == "SEC_DISPATCH":
            if "mask" in insn or "pattern" in insn:
                pm = parse_int(insn.get("mask", 0xFF)) & 0xFF
                pp = parse_int(insn.get("pattern", 0)) & 0xFF
                imm32 = pm | (pp << 8)
            step_cost = 1
        elif op_name == "BITFIELD_ASM":
            if "hi" in insn and "lo" in insn:
                hi_b = parse_int(insn["hi"])
                lo_b = parse_int(insn["lo"])
                if not (0 <= lo_b <= hi_b < 64):
                    raise PackCompileError(
                        f"ParseVM v2 pc={idx} (BITFIELD_ASM): invalid slice [{hi_b}:{lo_b}]"
                    )
                offset = lo_b
                width = (hi_b - lo_b + 1) & 0x3F
            if "shift" in insn:
                aux8 = parse_int(insn["shift"]) & 0x3F
            if bool(insn.get("from_window", False)):
                cmode |= 1
            if bool(insn.get("sign_ext", False)):
                cmode |= 2
            if bool(insn.get("or_acc", False)):
                cmode |= 4
            if bool(insn.get("to_field", False)):
                cmode |= 8
            step_cost = 1

        target_pc = -1
        if op_name == "BRANCH_FWD":
            if "target" in insn:
                tlbl = str(insn["target"])
                if tlbl not in parse_labels:
                    raise PackCompileError(f"ParseVM v2 pc={idx}: undefined target '{tlbl}'")
                target_pc = parse_labels[tlbl]
                cmode |= 8
                aux8 = target_pc & 0xFF
                if target_pc >= 256:
                    imm32 = target_pc
            else:
                if cmode & 8:
                    target_pc = aux8 & 0xFF
                else:
                    target_pc = idx + (aux8 & 0xFF)
        elif op_name == "SEC_DISPATCH" and "target" in insn:
            tlbl = str(insn["target"])
            if tlbl not in parse_labels:
                raise PackCompileError(f"ParseVM v2 pc={idx}: undefined SEC_DISPATCH target '{tlbl}'")
            target_pc = parse_labels[tlbl]
            cmode |= 8
            aux8 = target_pc
        elif op_name == "ACCEPT":
            if "template" in insn:
                tname = str(insn["template"])
                if tname not in tpl_by_name:
                    raise PackCompileError(f"ParseVM v2 pc={idx}: undefined template '{tname}'")
                aux8 = tpl_by_name[tname].tpl_id

        word = pack_pvm_insn(op_code, dst, src, offset, width, cmode, aux8, imm32)
        if leb_entry_rec is not None:
            leb_entry_rec["hw_word"] = f"0x{word:016x}"
            leb_entries.append(leb_entry_rec)
        parse_prog.append(word)
        lbl_str = f"{insn['label']}: " if "label" in insn else ""
        parse_asm.append(
            f"[{idx:3d}] {lbl_str}{op_name:<14} dst={dst} src={src} off={offset} wid={width} "
            f"cm=0x{cmode:x} aux8={aux8} imm=0x{imm32:08x} (cost<={step_cost})"
        )
        parse_meta.append({
            "op_code": op_code,
            "op_name": op_name,
            "cond_mode": cmode,
            "target_pc": target_pc,
            "step_cost": step_cost,
        })

    # 5. Tier 1 256-Entry 1RW SRAM Primary-Opcode LUT
    sram_lut = pack_data.get("sram_lut")
    if not isinstance(sram_lut, dict):
        raise PackCompileError(f"Pack '{pack_name}': Chimera v2 requires 'sram_lut' object")

    op_shift = parse_int(sram_lut.get("op_shift", 0))
    op_mask = parse_int(sram_lut.get("op_mask", 0xFF))
    lut_mode_val = parse_int(sram_lut.get("mode_val", 0x01)) & 0xFF
    lut_mode_mask = parse_int(sram_lut.get("mode_mask", 0xFF)) & 0xFF
    if not (0 <= op_shift <= 56):
        raise PackCompileError(f"Pack '{pack_name}': sram_lut.op_shift {op_shift} out of 0..56")
    if not (1 <= op_mask <= 0xFF):
        raise PackCompileError(f"Pack '{pack_name}': sram_lut.op_mask 0x{op_mask:x} out of 0x01..0xFF")
    if (lut_mode_val & ~lut_mode_mask) != 0:
        raise PackCompileError(f"Pack '{pack_name}': sram_lut mode_val bits outside mode_mask")

    raw_lut_entries = sram_lut.get("entries", [])
    if not isinstance(raw_lut_entries, list) or len(raw_lut_entries) == 0:
        raise PackCompileError(f"Pack '{pack_name}': sram_lut.entries cannot be empty")
    if len(raw_lut_entries) > V2_SRAM_LUT_ENTRIES:
        raise PackCompileError(
            f"Pack '{pack_name}': sram_lut.entries count {len(raw_lut_entries)} exceeds {V2_SRAM_LUT_ENTRIES}"
        )

    # Default unpopulated entries to invalid/trap cleanly
    sram_lut_words: List[int] = [
        pack_v2_lut_entry(False, V2_LUT_DELEGATE_CODES["trap"], 1, 0, 0, 0, 0, lut_mode_val, 0)
        for _ in range(V2_SRAM_LUT_ENTRIES)
    ]
    seen_lut_opcodes: Dict[int, str] = {}
    cam_delegate_prefixes: Set[int] = set()
    parse_entry_points: Dict[str, int] = {"root": 0}
    compiled_lut_entries: List[CompiledLutEntryV2] = []
    lut_category_counts: Dict[str, int] = {}

    for idx_e, entry in enumerate(raw_lut_entries):
        opcode = parse_int(entry["opcode"])
        ename = str(entry.get("name", f"op_0x{opcode:02x}"))
        if not (0 <= opcode < V2_SRAM_LUT_ENTRIES):
            raise PackCompileError(
                f"sram_lut entry '{ename}': opcode 0x{opcode:x} out of 0x00..0xFF"
            )
        if (opcode & ~op_mask) != 0:
            raise PackCompileError(
                f"sram_lut entry '{ename}': opcode 0x{opcode:02x} has bits outside op_mask 0x{op_mask:02x}"
            )
        if opcode in seen_lut_opcodes:
            raise PackCompileError(
                f"sram_lut conflict: duplicate opcode 0x{opcode:02x} between "
                f"'{seen_lut_opcodes[opcode]}' and '{ename}'"
            )
        seen_lut_opcodes[opcode] = ename

        delegate_tier = str(entry.get("delegate_tier", "emit"))
        if delegate_tier not in V2_LUT_DELEGATE_CODES:
            raise PackCompileError(
                f"sram_lut entry '{ename}': invalid delegate_tier '{delegate_tier}'"
            )
        delegate_code = V2_LUT_DELEGATE_CODES[delegate_tier]
        e_mode = parse_int(entry.get("mode_val", lut_mode_val)) & 0xFF
        insn_len = parse_int(entry.get("insn_len", 1))
        if not (1 <= insn_len <= consts["MAX_INSN_BYTES"]):
            raise PackCompileError(
                f"sram_lut entry '{ename}': insn_len {insn_len} out of 1..{consts['MAX_INSN_BYTES']}"
            )

        target_id = 0
        target_name = ""
        aux32 = parse_int(entry.get("aux32", 0)) & MASK32
        spop = 0
        spush = 0
        lut_flags = 0

        if delegate_tier == "emit":
            tname = str(entry.get("template", ""))
            if tname not in tpl_by_name:
                raise PackCompileError(
                    f"sram_lut entry '{ename}' (0x{opcode:02x}): undefined template '{tname}'"
                )
            ct = tpl_by_name[tname]
            target_id = ct.tpl_id
            target_name = tname
            spop = ct.pop_arity
            spush = ct.push_arity
            lut_flags = (
                (1 if ct.foldable else 0)
                | ((1 if ct.linmem_guard else 0) << 1)
                | ((1 if ct.req_ztso else 0) << 2)
            )
        elif delegate_tier == "parsevm":
            plbl = str(entry.get("parse_entry", ""))
            if plbl not in parse_labels:
                raise PackCompileError(
                    f"sram_lut entry '{ename}' (0x{opcode:02x}): undefined parse_entry '{plbl}'"
                )
            target_id = parse_labels[plbl]
            if target_id >= 256:
                raise PackCompileError(
                    f"sram_lut entry '{ename}' (0x{opcode:02x}): parse_entry '{plbl}' pc={target_id} must be < 256"
                )
            target_name = plbl
            parse_entry_points[plbl] = target_id
            if "template" in entry:
                tname = str(entry["template"])
                if tname not in tpl_by_name:
                    raise PackCompileError(
                        f"sram_lut entry '{ename}' (0x{opcode:02x}): undefined template '{tname}'"
                    )
                ct = tpl_by_name[tname]
                spop = ct.pop_arity
                spush = ct.push_arity
                aux32 = ct.tpl_id
                lut_flags = (
                    (1 if ct.foldable else 0)
                    | ((1 if ct.linmem_guard else 0) << 1)
                    | ((1 if ct.req_ztso else 0) << 2)
                )
        elif delegate_tier == "cam":
            cam_delegate_prefixes.add(opcode)
            target_name = "tier2_cam"
        else:  # trap
            target_name = "trap_illegal"

        cat = str(entry.get("category", "core"))
        lut_category_counts[cat] = lut_category_counts.get(cat, 0) + 1
        word = pack_v2_lut_entry(
            True, delegate_code, insn_len, target_id, spop, spush, lut_flags, e_mode, aux32
        )
        sram_lut_words[opcode] = word
        compiled_lut_entries.append(
            CompiledLutEntryV2(
                opcode=opcode,
                name=ename,
                delegate_tier=delegate_tier,
                insn_len=insn_len,
                target_id=target_id,
                target_name=target_name,
                mode_val=e_mode,
                stack_pop=spop,
                stack_push=spush,
                category=cat,
                word=word,
            )
        )

    compiled_lut_entries.sort(key=lambda e: e.opcode)

    # 6. Tier 2 Overflow Masked-CAM (multi-byte prefixes, overlap & shadowing checks preserved!)
    raw_cam = pack_data.get("cam_rules", [])
    if len(raw_cam) > max_cam_entries:
        raise PackCompileError(
            f"Pack '{pack_name}': Tier-2 cam_rules count {len(raw_cam)} exceeds {max_cam_entries}"
        )

    parsed_cam_rules: List[Dict[str, Any]] = []
    cam_prefixes_matched: Set[int] = set()
    for idx, rule in enumerate(raw_cam):
        rname = str(rule.get("name", f"cam_{idx}"))
        prio = parse_int(rule.get("priority", idx))
        mask = parse_int(rule["mask"]) & MASK64
        pattern = parse_int(rule["pattern"]) & MASK64
        if (pattern & ~mask) != 0:
            raise PackCompileError(f"Tier-2 CAM rule '{rname}' has pattern bits outside mask")
        mode_val = parse_int(rule.get("mode_val", lut_mode_val)) & 0xFF
        mode_mask = parse_int(rule.get("mode_mask", lut_mode_mask)) & 0xFF
        if (mode_val & ~mode_mask) != 0:
            raise PackCompileError(f"Tier-2 CAM rule '{rname}' has mode_val bits outside mode_mask")
        insn_len = parse_int(rule["insn_len"])
        if not (1 <= insn_len <= consts["MAX_INSN_BYTES"]):
            raise PackCompileError(f"Tier-2 CAM rule '{rname}' insn_len {insn_len} out of 1..16")

        # Cross-tier consistency: if byte-0 prefix is fixed by CAM mask, Tier-1 LUT must delegate to CAM
        if op_shift == 0 and ((mask & op_mask) == op_mask):
            prefix_b0 = pattern & op_mask
            if prefix_b0 in seen_lut_opcodes and prefix_b0 not in cam_delegate_prefixes:
                raise PackCompileError(
                    f"Tier-1/Tier-2 conflict: CAM rule '{rname}' matches byte-0 0x{prefix_b0:02x}, "
                    f"which is NOT marked delegate_tier='cam' in sram_lut"
                )
            cam_prefixes_matched.add(prefix_b0)

        delegate_pvm = False
        if "parse_entry" in rule:
            plbl = str(rule["parse_entry"])
            if plbl not in parse_labels:
                raise PackCompileError(f"Tier-2 CAM rule '{rname}' references undefined parse_entry '{plbl}'")
            target_id = parse_labels[plbl]
            parse_entry_points[plbl] = target_id
            delegate_pvm = True
            tname = str(rule.get("template", plbl))
            if "template" in rule and rule["template"] not in tpl_by_name:
                raise PackCompileError(
                    f"Tier-2 CAM rule '{rname}' references undefined template '{rule['template']}'"
                )
        else:
            tname = str(rule["template"])
            if tname not in tpl_by_name:
                raise PackCompileError(f"Tier-2 CAM rule '{rname}' references undefined template '{tname}'")
            target_id = tpl_by_name[tname].tpl_id

        imm_spec = rule.get("imm")
        imm_valid = imm_spec is not None
        imm_slot = parse_int(imm_spec.get("slot", 3)) if imm_valid else 3
        imm_val = (parse_int(imm_spec.get("val", 0)) & MASK64) if imm_valid else 0
        if not (0 <= imm_slot <= 3):
            raise PackCompileError(f"Tier-2 CAM rule '{rname}' imm slot {imm_slot} out of 0..3")

        fields = rule.get("fields", [])
        if len(fields) > 4:
            raise PackCompileError(f"Tier-2 CAM rule '{rname}' defines > 4 field descriptors")
        descs_word = 0
        used_slots: Set[int] = set()
        for f_idx, fspec in enumerate(fields):
            slot = parse_int(fspec["slot"])
            if slot in used_slots:
                raise PackCompileError(f"Tier-2 CAM rule '{rname}' assigns field slot {slot} twice")
            used_slots.add(slot)
            d_word = pack_cam_desc(
                parse_int(fspec["offset"]),
                parse_int(fspec["width"]),
                bool(fspec.get("sign_ext", False)),
                slot,
            )
            descs_word |= d_word << (f_idx * 16)

        ctrl_word = pack_v2_cam_ctrl(
            True, mode_val, mode_mask, insn_len, target_id, delegate_pvm, imm_valid, imm_slot
        )
        parsed_cam_rules.append({
            "orig_idx": idx,
            "name": rname,
            "priority": prio,
            "mask": mask,
            "pattern": pattern,
            "mode_val": mode_val,
            "mode_mask": mode_mask,
            "insn_len": insn_len,
            "tpl_id": target_id,
            "tpl_name": tname,
            "ctrl": ctrl_word,
            "descs": descs_word,
            "imm_val": imm_val,
        })

    _check_cam_overlaps(parsed_cam_rules)
    for pref in sorted(cam_delegate_prefixes):
        if pref not in cam_prefixes_matched:
            raise PackCompileError(
                f"sram_lut delegates opcode 0x{pref:02x} to Tier-2 CAM, but no cam_rule matches 0x{pref:02x}"
            )
    parsed_cam_rules.sort(key=lambda r: (r["priority"], r["orig_idx"]))

    cam_entries: List[CompiledCamEntry] = [
        CompiledCamEntry(
            index=hw_idx,
            name=r["name"],
            priority=r["priority"],
            mask=r["mask"],
            pattern=r["pattern"],
            ctrl=r["ctrl"],
            descs=r["descs"],
            imm_val=r["imm_val"],
            mode_val=r["mode_val"],
            mode_mask=r["mode_mask"],
            insn_len=r["insn_len"],
            tpl_id=r["tpl_id"],
            tpl_name=r["tpl_name"],
        )
        for hw_idx, r in enumerate(parsed_cam_rules)
    ]

    # 7. Verify Tier 3 ParseVM v2 CFG across root + every LUT/CAM entry point (I16 watchdog!)
    parse_worst_steps = _verify_parsevm_cfg_v2(
        parse_meta,
        list(parse_entry_points.values()),
        parse_step_budget,
        V2_PARSEVM_MAX_STEPS,
        pvm_opcodes["ACCEPT"],
        pvm_opcodes["REJECT"],
        pvm_opcodes["BRANCH_FWD"],
    )

    # 8. Compute deterministic SHA-256, CRC32 & non-zero 32-bit pack_hash over full binary payload
    payload = bytearray()
    payload.extend(struct.pack("<II", magic, 2))
    payload.extend(pack_name.encode("utf-8") + b"\0" + isa_family.encode("utf-8") + b"\0" + version.encode("utf-8") + b"\0")
    payload.extend(
        struct.pack(
            "<IIIIBBBB",
            req_caps & MASK32,
            pack_req_ztso,
            parse_step_budget,
            short_exp_max,
            op_shift & 0xFF,
            op_mask & 0xFF,
            lut_mode_val & 0xFF,
            lut_mode_mask & 0xFF,
        )
    )
    payload.extend(
        struct.pack(
            "<IIIII",
            len(sram_lut_words),
            len(cam_entries),
            len(parse_prog),
            len(compiled_templates),
            len(emitter_prog),
        )
    )
    for w in sram_lut_words:
        payload.extend(w.to_bytes(8, "little"))
    for c in cam_entries:
        for w in (c.mask, c.pattern, c.ctrl, c.descs, c.imm_val):
            payload.extend(w.to_bytes(8, "little"))
    for pw in parse_prog:
        payload.extend(pw.to_bytes(8, "little"))
    for t in compiled_templates:
        payload.extend(t.tpl_id.to_bytes(2, "little") + t.desc_word.to_bytes(8, "little"))
    for ew in emitter_prog:
        payload.extend(ew.to_bytes(8, "little"))
    if has_v25_meta:
        v25_meta_bytes = json.dumps(
            {
                "prefix_spec": prefix_spec_cfg,
                "macro_boundary": macro_boundary_cfg,
                "bitfield_profiles": bitfield_profiles_cfg,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        payload.extend(struct.pack("<I", len(v25_meta_bytes)))
        payload.extend(v25_meta_bytes)
    if has_omni_cfg:
        omni_bytes = json.dumps(omni_cfg, sort_keys=True, separators=(",", ":")).encode("utf-8")
        payload.extend(struct.pack("<I", len(omni_bytes)))
        payload.extend(omni_bytes)

    digest = hashlib.sha256(payload).digest()
    sha256_hex = digest.hex()
    crc32_val = zlib.crc32(payload) & MASK32
    pack_hash = int.from_bytes(digest[:4], "little")
    if pack_hash == 0:
        pack_hash = 1

    # Optional embedded signature verification
    sig_verified: Optional[bool] = None
    sig_block = pack_data.get("signature")
    if isinstance(sig_block, dict) and ("sha256" in sig_block or "crc32" in sig_block):
        sig_ok = True
        if "sha256" in sig_block and str(sig_block["sha256"]).lower() != sha256_hex:
            sig_ok = False
        if "crc32" in sig_block and parse_int(sig_block["crc32"]) != crc32_val:
            sig_ok = False
        if "pack_hash" in sig_block and parse_int(sig_block["pack_hash"]) != pack_hash:
            sig_ok = False
        sig_verified = sig_ok
        if verify_signature and not sig_ok:
            raise PackCompileError(
                f"Pack '{pack_name}': embedded signature mismatch! "
                f"computed sha256={sha256_hex} crc32=0x{crc32_val:08x} pack_hash=0x{pack_hash:08x}"
            )

    lut_direct = sum(1 for e in compiled_lut_entries if e.delegate_tier == "emit")
    lut_pvm = sum(1 for e in compiled_lut_entries if e.delegate_tier == "parsevm")
    lut_cam = sum(1 for e in compiled_lut_entries if e.delegate_tier == "cam")
    lut_trap = sum(1 for e in compiled_lut_entries if e.delegate_tier == "trap")
    foldable_tpls = sum(1 for t in compiled_templates if t.foldable)
    guarded_tpls = sum(1 for t in compiled_templates if t.linmem_guard)
    ztso_tpls = sum(1 for t in compiled_templates if t.req_ztso)

    utilization = {
        "sram_lut_used": len(compiled_lut_entries),
        "sram_lut_capacity": V2_SRAM_LUT_ENTRIES,
        "sram_lut_pct": round(100.0 * len(compiled_lut_entries) / V2_SRAM_LUT_ENTRIES, 1),
        "sram_lut_breakdown": {
            "direct_emit": lut_direct,
            "parsevm_imm": lut_pvm,
            "tier2_cam_prefix": lut_cam,
            "explicit_trap": lut_trap,
        },
        "sram_lut_categories": dict(sorted(lut_category_counts.items())),
        "cam_used": len(cam_entries),
        "cam_capacity": max_cam_entries,
        "cam_pct": round(100.0 * len(cam_entries) / max_cam_entries, 1),
        "parsevm_used": len(parse_prog),
        "parsevm_capacity": max_parse_entries,
        "parsevm_pct": round(100.0 * len(parse_prog) / max_parse_entries, 1),
        "parsevm_entry_points": len(parse_entry_points),
        "parsevm_leb128_ops": leb128_ops_used,
        "parsevm_worst_steps": parse_worst_steps,
        "parsevm_step_budget": parse_step_budget,
        "templates_used": len(compiled_templates),
        "templates_capacity": max_tpl_entries,
        "templates_pct": round(100.0 * len(compiled_templates) / max_tpl_entries, 1),
        "templates_foldable": foldable_tpls,
        "templates_linmem_guarded": guarded_tpls,
        "templates_ztso_ordered": ztso_tpls,
        "emitter_prog_used": len(emitter_prog),
        "emitter_prog_capacity": V2_EMITTER_PROG_ENTRIES,
        "emitter_prog_pct": round(100.0 * len(emitter_prog) / V2_EMITTER_PROG_ENTRIES, 1),
        "emitter_worst_uops": emitter_worst_uops,
        "short_expansion_max": short_exp_max,
        "total_mapped_opcodes": len(compiled_lut_entries) - lut_cam + len(cam_entries),
        "binary_bytes": len(payload) + 44,
    }

    return CompiledPackV2(
        schema_version=2,
        pack_name=pack_name,
        isa_family=isa_family,
        version=version,
        magic=magic,
        req_caps=req_caps,
        req_cap_names=req_cap_names,
        pack_req_ztso=pack_req_ztso,
        pack_hash=pack_hash,
        crc32=crc32_val,
        sha256_hex=sha256_hex,
        sram_lut_op_shift=op_shift,
        sram_lut_op_mask=op_mask,
        sram_lut_mode_val=lut_mode_val,
        sram_lut_mode_mask=lut_mode_mask,
        sram_lut_words=sram_lut_words,
        sram_lut_entries=compiled_lut_entries,
        cam_entries=cam_entries,
        parse_prog=parse_prog,
        parse_asm=parse_asm,
        parse_entry_points=parse_entry_points,
        parse_step_budget=parse_step_budget,
        parse_worst_steps=parse_worst_steps,
        templates=compiled_templates,
        emitter_prog=emitter_prog,
        emitter_asm=emitter_asm,
        short_expansion_max=short_exp_max,
        emitter_worst_uops=emitter_worst_uops,
        stack_rat_cfg=stack_rat_cfg,
        linmem_guard_cfg=linmem_cfg,
        utilization=utilization,
        signature_verified=sig_verified,
        prefix_spec_cfg=prefix_spec_cfg,
        macro_boundary_cfg=macro_boundary_cfg,
        bitfield_profiles_cfg=bitfield_profiles_cfg,
        leb_entries=leb_entries,
        omni_cfg=omni_cfg,
    )


def compile_pack(
    pack_data: dict,
    spec: dict,
    verify_signature: bool = False,
) -> Union[CompiledPack, CompiledPackV2]:
    """Auto-detect schema_version (1=v0.4 legacy, 2=Chimera v2) and compile/verify."""
    schema_ver = parse_int(pack_data.get("schema_version", 1))
    if schema_ver == 2:
        return compile_pack_v2(pack_data, spec, verify_signature=verify_signature)
    if schema_ver != 1:
        raise PackCompileError(f"Unsupported Chimera pack schema_version={schema_ver} (expected 1 or 2)")
    return compile_pack_v1(pack_data, spec)


def serialize_pack_v2_binary(cp: CompiledPackV2) -> bytes:
    """Emit deterministic Chimera v2 binary bundle (.bin) with header, CRC32 & SHA-256."""
    body = bytearray()
    body.extend(struct.pack("<II", cp.magic, cp.schema_version))
    body.extend(
        cp.pack_name.encode("utf-8")
        + b"\0"
        + cp.isa_family.encode("utf-8")
        + b"\0"
        + cp.version.encode("utf-8")
        + b"\0"
    )
    body.extend(
        struct.pack(
            "<IIIIBBBB",
            cp.req_caps & MASK32,
            cp.pack_req_ztso,
            cp.parse_step_budget,
            cp.short_expansion_max,
            cp.sram_lut_op_shift & 0xFF,
            cp.sram_lut_op_mask & 0xFF,
            cp.sram_lut_mode_val & 0xFF,
            cp.sram_lut_mode_mask & 0xFF,
        )
    )
    body.extend(
        struct.pack(
            "<IIIII",
            len(cp.sram_lut_words),
            len(cp.cam_entries),
            len(cp.parse_prog),
            len(cp.templates),
            len(cp.emitter_prog),
        )
    )
    for w in cp.sram_lut_words:
        body.extend(w.to_bytes(8, "little"))
    for c in cp.cam_entries:
        for w in (c.mask, c.pattern, c.ctrl, c.descs, c.imm_val):
            body.extend(w.to_bytes(8, "little"))
    for pw in cp.parse_prog:
        body.extend(pw.to_bytes(8, "little"))
    for t in cp.templates:
        body.extend(t.tpl_id.to_bytes(2, "little") + t.desc_word.to_bytes(8, "little"))
    for ew in cp.emitter_prog:
        body.extend(ew.to_bytes(8, "little"))
    if cp.prefix_spec_cfg or cp.macro_boundary_cfg or cp.bitfield_profiles_cfg:
        v25_meta_bytes = json.dumps(
            {
                "prefix_spec": cp.prefix_spec_cfg,
                "macro_boundary": cp.macro_boundary_cfg,
                "bitfield_profiles": cp.bitfield_profiles_cfg,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        body.extend(struct.pack("<I", len(v25_meta_bytes)))
        body.extend(v25_meta_bytes)
    if cp.omni_cfg:
        omni_bytes = json.dumps(cp.omni_cfg, sort_keys=True, separators=(",", ":")).encode("utf-8")
        body.extend(struct.pack("<I", len(omni_bytes)))
        body.extend(omni_bytes)

    header = (
        struct.pack("<III", cp.pack_hash, cp.crc32, len(body))
        + bytes.fromhex(cp.sha256_hex)
    )
    return header + bytes(body)


def serialize_pack_v2_json(cp: CompiledPackV2) -> dict:
    """Emit deterministic JSON compiled bundle + manifest hash + utilization report."""
    return {
        "schema_version": cp.schema_version,
        "pack_name": cp.pack_name,
        "isa_family": cp.isa_family,
        "version": cp.version,
        "manifest": {
            "magic": f"0x{cp.magic:08x}",
            "pack_hash": f"0x{cp.pack_hash:08x}",
            "crc32": f"0x{cp.crc32:08x}",
            "sha256": cp.sha256_hex,
            "hw_caps_req_mask": f"0x{cp.req_caps:08x}",
            "hw_caps_req": cp.req_cap_names,
            "pack_req_ztso": cp.pack_req_ztso,
            "signature_verified": cp.signature_verified,
            "sram_lut_cfg": {
                "op_shift": cp.sram_lut_op_shift,
                "op_mask": f"0x{cp.sram_lut_op_mask:02x}",
                "mode_val": f"0x{cp.sram_lut_mode_val:02x}",
                "mode_mask": f"0x{cp.sram_lut_mode_mask:02x}",
            },
            "stack_rat": cp.stack_rat_cfg,
            "linmem_guard": cp.linmem_guard_cfg,
            **({"prefix_spec": cp.prefix_spec_cfg} if cp.prefix_spec_cfg else {}),
            **({"macro_boundary": cp.macro_boundary_cfg} if cp.macro_boundary_cfg else {}),
            **({"bitfield_profiles": cp.bitfield_profiles_cfg} if cp.bitfield_profiles_cfg else {}),
            **({"omni_config": cp.omni_cfg} if cp.omni_cfg else {}),
        },
        "utilization": cp.utilization,
        "tables": {
            "sram_lut_hex": [f"0x{w:016x}" for w in cp.sram_lut_words],
            "cam_entries": [
                {
                    "index": c.index,
                    "name": c.name,
                    "priority": c.priority,
                    "mask": f"0x{c.mask:016x}",
                    "pattern": f"0x{c.pattern:016x}",
                    "ctrl": f"0x{c.ctrl:016x}",
                    "descs": f"0x{c.descs:016x}",
                    "imm_val": f"0x{c.imm_val:016x}",
                }
                for c in cp.cam_entries
            ],
            "parse_prog_hex": [f"0x{w:016x}" for w in cp.parse_prog],
            "leb_metadata": cp.leb_entries,
            "template_desc_hex": [
                {"tpl_id": t.tpl_id, "name": t.name, "desc": f"0x{t.desc_word:016x}"}
                for t in cp.templates
            ],
            "emitter_prog_hex": [f"0x{w:016x}" for w in cp.emitter_prog],
        },
    }


def serialize_pack_v2_sv_hex(cp: CompiledPackV2) -> str:
    """Emit deterministic SystemVerilog $readmemh-compatible hex image for 1RW SRAM loading."""
    lines: List[str] = [
        f"// Chimera v2 SV-Hex Pack Image: {cp.pack_name} ({cp.isa_family} v{cp.version})",
        f"// pack_hash=0x{cp.pack_hash:08x} crc32=0x{cp.crc32:08x} sha256={cp.sha256_hex}",
        f"// hw_caps_req=0x{cp.req_caps:08x} pack_req_ztso={cp.pack_req_ztso}",
        f"// [SECTION 0: TIER-1 256x64b 1RW SRAM PRIMARY-OPCODE LUT @0x0000]",
        "@0000",
    ]
    for w in cp.sram_lut_words:
        lines.append(f"{w:016x}")
    lines.append(f"// [SECTION 1: TIER-2 OVERFLOW MASKED-CAM ({len(cp.cam_entries)}x5x64b) @0x0100]")
    lines.append("@0100")
    for c in cp.cam_entries:
        lines.append(f"{c.mask:016x}")
        lines.append(f"{c.pattern:016x}")
        lines.append(f"{c.ctrl:016x}")
        lines.append(f"{c.descs:016x}")
        lines.append(f"{c.imm_val:016x}")
    lines.append(f"// [SECTION 2: TIER-3 PARSEVM PROGRAM ({len(cp.parse_prog)}x64b) @0x0200]")
    lines.append("@0200")
    for w in cp.parse_prog:
        lines.append(f"{w:016x}")
    lines.append(f"// [SECTION 3: EMITTER TEMPLATE DESCRIPTORS ({len(cp.templates)}x64b) @0x0300]")
    lines.append("@0300")
    tpl_map = {t.tpl_id: t.desc_word for t in cp.templates}
    for tid in range(V2_EMITTER_TEMPLATE_ENTRIES):
        lines.append(f"{tpl_map.get(tid, 0):016x}")
    lines.append(f"// [SECTION 4: EMITTER NATIVE UOP PROGRAM ({len(cp.emitter_prog)}x64b) @0x0400]")
    lines.append("@0400")
    for w in cp.emitter_prog:
        lines.append(f"{w:016x}")
    return "\n".join(lines) + "\n"


def format_utilization_report_v2(cp: CompiledPackV2) -> str:
    u = cp.utilization
    b = u["sram_lut_breakdown"]
    sig_str = (
        "VERIFIED" if cp.signature_verified is True
        else ("MISMATCH" if cp.signature_verified is False else "UNSIGNED")
    )
    lines: List[str] = [
        f"=== Chimera v2 Pack Report: {cp.pack_name} ({cp.isa_family} v{cp.version}) ===",
        f"  manifest   : magic=0x{cp.magic:08x} pack_hash=0x{cp.pack_hash:08x} crc32=0x{cp.crc32:08x} sig={sig_str}",
        f"  sha256     : {cp.sha256_hex}",
        f"  hw_caps_req: 0x{cp.req_caps:08x} [{', '.join(cp.req_cap_names)}] pack_req_ztso={cp.pack_req_ztso}",
        f"  stack_rat  : enabled={cp.stack_rat_cfg['enabled']} depth={cp.stack_rat_cfg['depth']} "
        f"locals={cp.stack_rat_cfg['local_slots']} temp_ssa={cp.stack_rat_cfg['temp_ssa_regs']} folding={cp.stack_rat_cfg['folding']}",
        f"  linmem_grd : enabled={cp.linmem_guard_cfg['enabled']} addr_bits={cp.linmem_guard_cfg['addr_bits']} "
        f"guard_width={cp.linmem_guard_cfg['guard_width_bits']}b",
        f"  Tier 1 LUT : {u['sram_lut_used']:3d}/{u['sram_lut_capacity']} ({u['sram_lut_pct']:5.1f}%) "
        f"[emit={b['direct_emit']}, parsevm={b['parsevm_imm']}, cam_prefix={b['tier2_cam_prefix']}, trap={b['explicit_trap']}]",
        f"  Tier 2 CAM : {u['cam_used']:3d}/{u['cam_capacity']} ({u['cam_pct']:5.1f}%) [0 overlaps, 0 shadowed]",
        f"  Tier 3 PVM : {u['parsevm_used']:3d}/{u['parsevm_capacity']} ({u['parsevm_pct']:5.1f}%) "
        f"[entries={u['parsevm_entry_points']}, leb128_ops={u['parsevm_leb128_ops']}, worst={u['parsevm_worst_steps']}/{u['parsevm_step_budget']}st I16]",
        f"  Templates  : {u['templates_used']:3d}/{u['templates_capacity']} ({u['templates_pct']:5.1f}%) "
        f"[foldable={u['templates_foldable']}, guarded={u['templates_linmem_guarded']}, ztso={u['templates_ztso_ordered']}]",
        f"  EmitterProg: {u['emitter_prog_used']:4d}/{u['emitter_prog_capacity']} ({u['emitter_prog_pct']:5.1f}%) "
        f"[worst={u['emitter_worst_uops']}/{u['short_expansion_max']} uops/tpl, total_opcodes={u['total_mapped_opcodes']}, bin={u['binary_bytes']}B]",
    ]
    if cp.macro_boundary_cfg:
        mb = cp.macro_boundary_cfg
        lines.append(
            f"  MacroBound : len={mb['min_bytes']}..{mb['max_bytes']}B atomic_rb={mb['atomic_rollback']} "
            f"sys_cause={mb['sys_intercept_cause']} aux6={mb['aux6_rename']} pmlen16={mb['pmlen16']}"
        )
    if cp.prefix_spec_cfg:
        ps = cp.prefix_spec_cfg
        lines.append(
            f"  PrefixSpec : max_prefixes={ps['max_prefixes']} escapes={[f'0x{b:02x}' for b in ps['escape_bytes']]}"
        )
    if cp.omni_cfg:
        oc = cp.omni_cfg
        cs_str = f" cstack_auto={oc['cstack_auto']}" if "cstack_auto" in oc else ""
        lines.append(
            f"  OmniConfig : ustate_mode={oc['ustate_mode']} be={oc['endian_be']} pkt_buf={oc['pkt_buf_mode']} "
            f"pkt_fast={oc['pkt_fast']} be_ext={oc['be_extract']} vreg_win={oc['vreg_win']} "
            f"vreg_acc={oc['vreg_acc']} vlen256={oc['vec_vlen256']}{cs_str}"
        )
    return "\n".join(lines)


def format_disasm_v2(cp: CompiledPackV2) -> str:
    lines: List[str] = [format_utilization_report_v2(cp)]
    lines.append("  [Tier 1 1RW SRAM Primary-Opcode LUT Entries]")
    for e in cp.sram_lut_entries:
        lines.append(
            f"    LUT[0x{e.opcode:02x}] {e.name:<26} tier={e.delegate_tier:<7} len={e.insn_len:2d} "
            f"tgt={e.target_id:3d}({e.target_name:<22}) pop={e.stack_pop} push={e.stack_push} word=0x{e.word:016x}"
        )
    lines.append("  [Tier 2 Overflow Masked-CAM Rules]")
    for c in cp.cam_entries:
        lines.append(
            f"    CAM[{c.index:2d}] {c.name:<28} prio={c.priority:2d} len={c.insn_len:2d} "
            f"tgt={c.tpl_id:3d}({c.tpl_name:<22}) mask=0x{c.mask:016x} pat=0x{c.pattern:016x}"
        )
    lines.append("  [Tier 3 ParseVM v2 Program]")
    for s in cp.parse_asm:
        lines.append(f"    {s}")
    lines.append("  [Chimera v2 Emitter Templates]")
    for t in cp.templates:
        lines.append(
            f"    TPL[{t.tpl_id:3d}] {t.name:<28} pc={t.start_pc:4d} uops={t.uop_count:2d} "
            f"pop={t.pop_arity} push={t.push_arity} fold={int(t.foldable)} grd={int(t.linmem_guard)} "
            f"ztso={int(t.req_ztso)} desc=0x{t.desc_word:016x}"
        )
    lines.append("  [Chimera v2 Native RVA23 Emitter Program]")
    for s in cp.emitter_asm:
        lines.append(f"    {s}")
    return "\n".join(lines)


def _format_u8_array(data: bytes, indent: str = "    ") -> str:
    rows: List[str] = []
    for i in range(0, len(data), 16):
        chunk = data[i : i + 16]
        rows.append(indent + ", ".join(f"0x{b:02x}u" for b in chunk))
    return ",\n".join(rows)


def _emit_fixture_cpp(var_prefix: str, suite_part: dict) -> List[str]:
    out: List[str] = []
    imem = suite_part["imem_bytes"]
    dmem_items = sorted(suite_part["dmem_init"].items())
    init_slots = suite_part["init_slots"]
    init_fp_slots = suite_part.get("init_fp_slots", [0] * 32)
    init_vec_slots = suite_part.get("init_vec_slots", [(0, 0)] * 32)
    commits: List[isa_oracles.CommitRecord] = suite_part["commits"]

    out.append(f"inline constexpr uint64_t {var_prefix}InitPc = 0x{suite_part['init_pc']:016x}ULL;")
    out.append(f"inline constexpr uint64_t {var_prefix}EndPc = 0x{suite_part['end_pc']:016x}ULL;")
    out.append(f"inline constexpr uint8_t {var_prefix}Imem[{len(imem)}] = {{")
    out.append(_format_u8_array(imem))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitSlots[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_slots[i+k]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitFpSlots[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_fp_slots[i+k]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitVecSlotsLo[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_vec_slots[i+k][0]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitVecSlotsHi[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_vec_slots[i+k][1]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr MemInit {var_prefix}Dmem[{len(dmem_items)}] = {{")
    for idx, (addr, val) in enumerate(dmem_items):
        comma = "," if idx + 1 < len(dmem_items) else ""
        out.append(f"    {{0x{addr:016x}ULL, 0x{val:016x}ULL}}{comma}")
    out.append("};")
    out.append(f"inline constexpr GoldenCommit {var_prefix}Commits[{len(commits)}] = {{")
    for idx, rec in enumerate(commits):
        mw = rec.mem_write
        mw_v = 1 if mw is not None else 0
        mw_a = mw[0] if mw is not None else 0
        mw_d = mw[1] if mw is not None else 0
        mw_s = mw[2] if mw is not None else 0
        mw_d_hi = mw[3] if (mw is not None and len(mw) > 3) else 0
        # Compact delta list (up to 4 slots modified per instruction, plus aux6 + slot31)
        changed_idxs = [s for s in range(32) if (rec.modified_slots_mask >> s) & 1]
        assert len(changed_idxs) <= 4, f"Too many modified slots ({len(changed_idxs)}) in golden commit!"
        d_pairs = [(s, rec.guest_slots[s]) for s in changed_idxs]
        while len(d_pairs) < 4:
            d_pairs.append((255, 0))
        deltas_str = ", ".join(f"{{{s}u, 0x{v:016x}ULL}}" for s, v in d_pairs)

        fp_mask = getattr(rec, "modified_fp_slots_mask", 0)
        fp_slots = getattr(rec, "fp_slots", [0] * 32)
        changed_fp = [s for s in range(32) if (fp_mask >> s) & 1]
        assert len(changed_fp) <= 2, f"Too many modified FP slots ({len(changed_fp)}) in golden commit!"
        fp_pairs = [(s, fp_slots[s]) for s in changed_fp]
        while len(fp_pairs) < 2:
            fp_pairs.append((255, 0))
        fp_deltas_str = ", ".join(f"{{{s}u, 0x{v:016x}ULL}}" for s, v in fp_pairs)

        vec_mask = getattr(rec, "modified_vec_slots_mask", 0)
        vec_slots = getattr(rec, "vec_slots", [(0, 0)] * 32)
        changed_vec = [s for s in range(32) if (vec_mask >> s) & 1]
        assert len(changed_vec) <= 2, f"Too many modified Vec slots ({len(changed_vec)}) in golden commit!"
        vec_pairs = [(s, vec_slots[s][0], vec_slots[s][1]) for s in changed_vec]
        while len(vec_pairs) < 2:
            vec_pairs.append((255, 0, 0))
        vec_deltas_str = ", ".join(f"{{{s}u, 0x{lo:016x}ULL, 0x{hi:016x}ULL}}" for s, lo, hi in vec_pairs)

        fp_aux5 = getattr(rec, "fp_aux5", 0)
        fp_rm = getattr(rec, "fp_rm", 0)
        vl = getattr(rec, "vl", 0)
        vsew = getattr(rec, "vsew", 0)
        vmask = getattr(rec, "vmask", 0xFFFF)
        comma = "," if idx + 1 < len(commits) else ""
        out.append(
            f"    {{0x{rec.commit_pc:016x}ULL, 0x{rec.next_pc:016x}ULL, {rec.insn_len}u, "
            f"0x{rec.modified_slots_mask:08x}u, 0x{rec.aux6:02x}u, "
            f"0x{fp_aux5:02x}u, {fp_rm}u, {vl}u, {vsew}u, 0x{vmask:04x}u, "
            f"{mw_v}u, 0x{mw_a:016x}ULL, 0x{mw_d:016x}ULL, 0x{mw_d_hi:016x}ULL, {mw_s}u, "
            f"{{{deltas_str}}}, {{{fp_deltas_str}}}, {{{vec_deltas_str}}}}}" + comma
        )
    out.append("};")
    return out


def _emit_pack_cpp(struct_name: str, cp: CompiledPack) -> List[str]:
    out: List[str] = []
    out.append(f"// Pack: {cp.pack_name} ({cp.isa_family} v{cp.version})")
    out.append(f"// SHA-256: {cp.sha256_hex}")
    out.append(f"inline constexpr PackManifest {struct_name}Manifest = {{")
    out.append(f"    0x{cp.pack_hash:08x}u, 0x{cp.magic:08x}u, 0x{cp.req_caps:08x}u,")
    out.append(
        f"    {len(cp.cam_entries)}u, {len(cp.parse_prog)}u, {len(cp.micro_prog)}u, "
        f"{cp.parse_step_budget}u, {len(cp.templates)}u, {cp.parse_worst_steps}u, {cp.micro_worst_steps}u"
    )
    out.append("};")
    out.append(f"inline constexpr const char* {struct_name}Sha256 = \"{cp.sha256_hex}\";")

    out.append(f"inline constexpr CamEntry {struct_name}Cam[{len(cp.cam_entries)}] = {{")
    for idx, c in enumerate(cp.cam_entries):
        comma = "," if idx + 1 < len(cp.cam_entries) else ""
        out.append(
            f"    {{0x{c.mask:016x}ULL, 0x{c.pattern:016x}ULL, 0x{c.ctrl:016x}ULL, "
            f"0x{c.descs:016x}ULL, 0x{c.imm_val:016x}ULL}}{comma}  // {c.name}"
        )
    out.append("};")

    out.append(f"inline constexpr uint64_t {struct_name}ParseProg[{len(cp.parse_prog)}] = {{")
    for idx, w in enumerate(cp.parse_prog):
        comma = "," if idx + 1 < len(cp.parse_prog) else ""
        out.append(f"    0x{w:016x}ULL{comma}")
    out.append("};")

    out.append(f"inline constexpr TplEntry {struct_name}Templates[{len(cp.templates)}] = {{")
    for idx, t in enumerate(cp.templates):
        comma = "," if idx + 1 < len(cp.templates) else ""
        out.append(f"    {{{t.tpl_id}u, 0x{t.desc_word:016x}ULL}}{comma}  // {t.name}")
    out.append("};")

    out.append(f"inline constexpr uint64_t {struct_name}MicroProg[{len(cp.micro_prog)}] = {{")
    for idx, w in enumerate(cp.micro_prog):
        comma = "," if idx + 1 < len(cp.micro_prog) else ""
        out.append(f"    0x{w:016x}ULL{comma}")
    out.append("};")
    return out


def generate_cpp_header(pack_a: CompiledPack, pack_b: CompiledPack, seed: int = 1) -> str:
    suite_a = isa_oracles.generate_fixed32_suite(seed=seed, rand_target_dynamic=240)
    suite_b = isa_oracles.generate_varlen_cisc_suite(seed=seed, rand_target_dynamic=240)

    lines: List[str] = [
        "// AUTO-GENERATED DETERMINISTICALLY BY tools/chimera/pack_compiler.py",
        "// Do NOT edit manually; re-run `python3 tools/chimera/pack_compiler.py --emit-header sim/unit/chimera_compiled_packs.h`.",
        "",
        "#ifndef MOSAIC_CHIMERA_COMPILED_PACKS_H_",
        "#define MOSAIC_CHIMERA_COMPILED_PACKS_H_",
        "",
        "#include <cstddef>",
        "#include <cstdint>",
        "",
        "namespace chimera_packs {",
        "",
        "struct PackManifest {",
        "  uint32_t pack_hash;",
        "  uint32_t magic;",
        "  uint32_t req_caps;",
        "  uint16_t cam_used;",
        "  uint16_t parse_used;",
        "  uint16_t micro_used;",
        "  uint16_t max_steps;",
        "  uint16_t tpl_count;",
        "  uint16_t parse_worst_steps;",
        "  uint16_t micro_worst_steps;",
        "};",
        "",
        "struct CamEntry {",
        "  uint64_t mask;",
        "  uint64_t pattern;",
        "  uint64_t ctrl;",
        "  uint64_t descs;",
        "  uint64_t imm_val;",
        "};",
        "",
        "struct TplEntry {",
        "  uint8_t tpl_id;",
        "  uint64_t desc;",
        "};",
        "",
        "struct MemInit {",
        "  uint64_t addr;",
        "  uint64_t val;",
        "};",
        "",
        "struct SlotDelta {",
        "  uint8_t slot;",
        "  uint64_t val;",
        "};",
        "",
        "struct FpDelta {",
        "  uint8_t slot;",
        "  uint64_t val;",
        "};",
        "",
        "struct VecDelta {",
        "  uint8_t slot;",
        "  uint64_t lo;",
        "  uint64_t hi;",
        "};",
        "",
        "struct GoldenCommit {",
        "  uint64_t commit_pc;",
        "  uint64_t next_pc;",
        "  uint8_t insn_len;",
        "  uint32_t slots_mask;",
        "  uint8_t aux6;",
        "  uint8_t fp_aux5;",
        "  uint8_t fp_rm;",
        "  uint8_t vl;",
        "  uint8_t vsew;",
        "  uint16_t vmask;",
        "  uint8_t mem_write_valid;",
        "  uint64_t mem_write_addr;",
        "  uint64_t mem_write_data;",
        "  uint64_t mem_write_data_hi;",
        "  uint8_t mem_write_size;",
        "  SlotDelta deltas[4];",
        "  FpDelta fp_deltas[2];",
        "  VecDelta vec_deltas[2];",
        "};",
        "",
    ]
    lines.extend(_emit_pack_cpp("kPackA", pack_a))
    lines.append("")
    lines.extend(_emit_pack_cpp("kPackB", pack_b))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackADir", suite_a["directed"]))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackARand", suite_a["randomized"]))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackBDir", suite_b["directed"]))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackBRand", suite_b["randomized"]))
    lines.extend([
        "",
        "}  // namespace chimera_packs",
        "",
        "#endif  // MOSAIC_CHIMERA_COMPILED_PACKS_H_",
        "",
    ])
    return "\n".join(lines)

def run_self_test(spec: dict, pack_a_raw: dict, pack_b_raw: dict) -> int:
    # 1. Negative test: overlapping equal-priority CAM rules MUST fail
    bad_overlap = copy.deepcopy(pack_a_raw)
    dup_rule = copy.deepcopy(bad_overlap["cam_rules"][0])
    dup_rule["name"] = "AMBIGUOUS_DUP"
    dup_rule["template"] = "SUB_W"
    bad_overlap["cam_rules"].append(dup_rule)
    try:
        compile_pack(bad_overlap, spec)
        raise AssertionError("Expected PackCompileError on ambiguous equal-priority overlap")
    except PackCompileError:
        pass

    # 2. Negative test: broader rule shadowing narrower lower-priority rule MUST fail
    bad_shadow = copy.deepcopy(pack_a_raw)
    bad_shadow["cam_rules"][1]["priority"] = 99
    broad = {
        "name": "BROAD_SHADOW",
        "priority": 0,
        "mask": "0x00000000",
        "pattern": "0x00000000",
        "mode_val": "0x01",
        "mode_mask": "0xFF",
        "insn_len": 4,
        "template": "ADD_W",
    }
    bad_shadow["cam_rules"].insert(0, broad)
    try:
        compile_pack(bad_shadow, spec)
        raise AssertionError("Expected PackCompileError on shadowed CAM rule")
    except PackCompileError:
        pass

    # 3. Negative test: undefined ParseVM opcode / undefined MicroVM opcode / undefined cap
    bad_cap = copy.deepcopy(pack_a_raw)
    bad_cap["required_caps"].append("NONEXISTENT_CAP")
    try:
        compile_pack(bad_cap, spec)
        raise AssertionError("Expected PackCompileError on undefined cap")
    except PackCompileError:
        pass

    bad_pvm = copy.deepcopy(pack_a_raw)
    bad_pvm["parsevm_program"][0]["op"] = "PVM_BOGUS_OP"
    try:
        compile_pack(bad_pvm, spec)
        raise AssertionError("Expected PackCompileError on undefined ParseVM opcode")
    except PackCompileError:
        pass

    bad_mvm = copy.deepcopy(pack_a_raw)
    bad_mvm["microvm_program"][0]["op"] = "UOP_BOGUS_OP"
    try:
        compile_pack(bad_mvm, spec)
        raise AssertionError("Expected PackCompileError on undefined MicroVM opcode")
    except PackCompileError:
        pass

    # 4. Negative test: ParseVM CFG cycle / budget exceeded
    bad_pcfg = copy.deepcopy(pack_a_raw)
    bad_pcfg["parsevm_program"] = [
        {"label": "loop", "op": "BRANCH_FWD", "cond_mode": 0, "target": "loop"}
    ]
    try:
        compile_pack(bad_pcfg, spec)
        raise AssertionError("Expected PackCompileError on ParseVM cycle")
    except PackCompileError:
        pass

    bad_pbudget = copy.deepcopy(pack_a_raw)
    bad_pbudget["budgets"]["ParseStepBudget"] = 3
    try:
        compile_pack(bad_pbudget, spec)
        raise AssertionError("Expected PackCompileError on ParseStepBudget exceeded")
    except PackCompileError:
        pass

    # 5. Negative test: MicroVM ShortExpansionMax exceeded & Delta Log > 4 writes
    bad_mbudget = copy.deepcopy(pack_a_raw)
    bad_mbudget["budgets"]["ShortExpansionMax"] = 8
    try:
        compile_pack(bad_mbudget, spec)
        raise AssertionError("Expected PackCompileError on ShortExpansionMax exceeded")
    except PackCompileError:
        pass

    bad_delta = copy.deepcopy(pack_a_raw)
    bad_delta["templates"]["ADD_X"] = {"id": 14, "entry_label": "ovf_test"}
    bad_delta["microvm_program"].extend([
        {"label": "ovf_test", "op": "UOP_ZERO_EXT", "dst": ["GUEST", 0], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 1], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 2], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 3], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 4], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_delta, spec)
        raise AssertionError("Expected PackCompileError on Delta Log > 4 writes")
    except PackCompileError:
        pass

    bad_fp_delta = copy.deepcopy(pack_a_raw)
    bad_fp_delta["templates"]["BAD_FP_OVF"] = {"id": 62, "entry_label": "fp_ovf_test"}
    bad_fp_delta["microvm_program"].extend([
        {"label": "fp_ovf_test", "op": "UOP_FP_OP", "dst": ["FP", 0], "s1": ["FP", 0], "s2": ["FP", 1], "fp_subop": "FADD"},
        {"op": "UOP_FP_OP", "dst": ["FP", 1], "s1": ["FP", 0], "s2": ["FP", 1], "fp_subop": "FADD"},
        {"op": "UOP_FP_OP", "dst": ["FP", 2], "s1": ["FP", 0], "s2": ["FP", 1], "fp_subop": "FADD"},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_fp_delta, spec)
        raise AssertionError("Expected PackCompileError on FP Delta Log > 2 writes")
    except PackCompileError:
        pass

    bad_vec_delta = copy.deepcopy(pack_a_raw)
    bad_vec_delta["templates"]["BAD_VEC_OVF"] = {"id": 63, "entry_label": "vec_ovf_test"}
    bad_vec_delta["microvm_program"].extend([
        {"label": "vec_ovf_test", "op": "UOP_VINT_OP", "dst": ["VEC", 0], "s1": ["VEC", 0], "s2": ["VEC", 1], "vec_subop": "VADD"},
        {"op": "UOP_VINT_OP", "dst": ["VEC", 1], "s1": ["VEC", 0], "s2": ["VEC", 1], "vec_subop": "VADD"},
        {"op": "UOP_VINT_OP", "dst": ["VEC", 2], "s1": ["VEC", 0], "s2": ["VEC", 1], "vec_subop": "VADD"},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_vec_delta, spec)
        raise AssertionError("Expected PackCompileError on Vec Delta Log > 2 writes")
    except PackCompileError:
        pass

    bad_vstore = copy.deepcopy(pack_a_raw)
    bad_vstore["templates"]["BAD_VST_OVF"] = {"id": 61, "entry_label": "vst_ovf_test"}
    bad_vstore["microvm_program"].extend([
        {"label": "vst_ovf_test", "op": "UOP_VSTORE", "s1": ["GUEST", 0], "s2": ["VEC", 0], "imm32": 0},
        {"op": "UOP_VSTORE", "s1": ["GUEST", 0], "s2": ["VEC", 1], "imm32": 16},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_vstore, spec)
        raise AssertionError("Expected PackCompileError on VSTORE > 1")
    except PackCompileError:
        pass

    # 6. CLI subprocess negative test with intentionally ambiguous overlapping pack JSON
    with tempfile.TemporaryDirectory() as tmpd:
        bad_path = os.path.join(tmpd, "ambiguous_pack.json")
        with open(bad_path, "w", encoding="utf-8") as fh:
            json.dump(bad_overlap, fh)
        proc = subprocess.run(
            [sys.executable, os.path.abspath(__file__), "--spec", DEFAULT_SPEC_PATH, "--pack", bad_path],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if proc.returncode == 0:
            raise AssertionError("Subprocess CLI must exit non-zero on ambiguous overlapping pack!")

    # 7. Positive compile check on Pack A and Pack B (v0.4 schema_version=1)
    cp_a = compile_pack(pack_a_raw, spec)
    cp_b = compile_pack(pack_b_raw, spec)

    # 8. Chimera v2 schema_version=2 negative & positive self-tests (10 negative controls)
    v2_base: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": "selftest_v2",
        "isa_family": "stack_bytecode_v2",
        "version": "2.0.0",
        "pack_req_ztso": 1,
        "hw_caps_req": [
            "CAP_ZTSO",
            "CAP_ZACAS",
            "CAP_ZFA",
            "CAP_ZBB",
            "CAP_ZICOND",
            "CAP_RVV128",
            "CAP_STACK_RAT",
            "CAP_LINMEM_GUARD",
        ],
        "budgets": {"ParseStepBudget": 32, "ShortExpansionMax": 8, "OverflowCamEntries": 32},
        "stack_rat": {"enabled": True, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": True},
        "linmem_guard": {"enabled": True, "addr_bits": 32, "guard_width_bits": 65, "page_bytes": 65536},
        "sram_lut": {
            "op_shift": 0,
            "op_mask": "0xFF",
            "mode_val": "0x02",
            "mode_mask": "0xFF",
            "entries": [
                {"opcode": "0x6A", "name": "i32.add", "delegate_tier": "emit", "insn_len": 1, "template": "T_ADD"},
                {"opcode": "0x28", "name": "i32.load", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_mem", "template": "T_LD"},
                {"opcode": "0xFD", "name": "prefix_simd", "delegate_tier": "cam", "insn_len": 2},
            ],
        },
        "cam_rules": [
            {
                "name": "v128_add",
                "priority": 0,
                "mask": "0x00FFFFFF",
                "pattern": "0x0001AEFD",
                "mode_val": "0x02",
                "mode_mask": "0xFF",
                "insn_len": 3,
                "template": "T_VADD",
            }
        ],
        "parsevm_program": [
            {"label": "root", "op": "REJECT", "aux_imm8": 1},
            {"label": "p_mem", "op": "CONSUME", "aux_imm8": 1},
            {"op": "DECODE_ULEB128", "dst": 0, "max_bytes": 5},
            {"op": "DECODE_ULEB128", "dst": 1, "max_bytes": 5},
            {"op": "SET_FIELD", "dst": 0, "src": 0, "cond_mode": 0},
            {"op": "SET_FIELD", "dst": 1, "src": 1, "cond_mode": 0},
            {"op": "SET_LEN", "cond_mode": 1},
            {"op": "ACCEPT", "template": "T_LD"},
        ],
        "emitter_templates": {
            "T_ADD": {
                "id": 0,
                "foldable": True,
                "pop_arity": 2,
                "push_arity": 1,
                "ops": [{"kind": "fold_binop", "uop_class": "UOP_ALU", "rva23_op": "ALU_ADDW", "width": "32b", "stack_pop": 2, "stack_push": 1}],
            },
            "T_LD": {
                "id": 1,
                "foldable": False,
                "pop_arity": 1,
                "push_arity": 1,
                "req_caps": ["CAP_LINMEM_GUARD"],
                "ops": [{"kind": "linmem_load", "uop_class": "UOP_LOAD", "rva23_op": "MEM_LW", "width": "32b", "stack_pop": 1, "stack_push": 1, "bounds_guard": True}],
            },
            "T_VADD": {
                "id": 2,
                "foldable": True,
                "pop_arity": 2,
                "push_arity": 1,
                "req_caps": ["CAP_RVV128"],
                "ops": [{"kind": "fold_binop", "uop_class": "UOP_VEC", "rva23_op": "RVV_VADD_VV", "width": "v128_i32", "stack_pop": 2, "stack_push": 1}],
            },
        },
    }
    cp_v2 = compile_pack(v2_base, spec)
    assert isinstance(cp_v2, CompiledPackV2)
    assert len(serialize_pack_v2_binary(cp_v2)) > 44
    assert "tables" in serialize_pack_v2_json(cp_v2)
    assert "@0000" in serialize_pack_v2_sv_hex(cp_v2)
    assert len(cp_v2.leb_entries) == 2 and all(e["strict_end"] is True and e["width"] == 32 for e in cp_v2.leb_entries)

    v2_sleb64_check = copy.deepcopy(v2_base)
    v2_sleb64_check["parsevm_program"].extend([
        {"label": "p_sleb64_test", "op": "DECODE_SLEB128", "dst": 0, "max_bytes": 10},
        {"op": "SET_LEN", "cond_mode": 1},
        {"op": "ACCEPT", "template": "T_ADD"},
    ])
    cp_sleb64 = compile_pack(v2_sleb64_check, spec)
    assert isinstance(cp_sleb64, CompiledPackV2)
    sleb64_meta = [e for e in cp_sleb64.leb_entries if e["label"] == "p_sleb64_test"]
    assert len(sleb64_meta) == 1
    assert sleb64_meta[0]["width"] == 64 and sleb64_meta[0]["signed"] is True and sleb64_meta[0]["strict_end"] is True
    assert ((int(sleb64_meta[0]["hw_word"], 16) >> 20) & 0xF) == 0x7

    v2_neg_cases: List[Tuple[str, Dict[str, Any]]] = []
    # (v2-1) Duplicate SRAM-LUT opcode
    c1 = copy.deepcopy(v2_base)
    c1["sram_lut"]["entries"].append({"opcode": "0x6A", "name": "dup_add", "delegate_tier": "emit", "insn_len": 1, "template": "T_ADD"})
    v2_neg_cases.append(("duplicate sram_lut opcode", c1))
    # (v2-2) LUT opcode outside op_mask
    c2 = copy.deepcopy(v2_base)
    c2["sram_lut"]["op_mask"] = "0x7F"
    v2_neg_cases.append(("sram_lut opcode outside op_mask", c2))
    # (v2-3) Tier-1/Tier-2 prefix conflict
    c3 = copy.deepcopy(v2_base)
    c3["cam_rules"].append({"name": "bad_pref", "priority": 1, "mask": "0xFFFF", "pattern": "0x016A", "mode_val": "0x02", "mode_mask": "0xFF", "insn_len": 2, "template": "T_ADD"})
    v2_neg_cases.append(("Tier-1/Tier-2 prefix conflict", c3))
    # (v2-4) Tier-2 CAM equal-priority overlap
    c4 = copy.deepcopy(v2_base)
    c4["cam_rules"].append({"name": "dup_cam", "priority": 0, "mask": "0x00FFFFFF", "pattern": "0x0001AEFD", "mode_val": "0x02", "mode_mask": "0xFF", "insn_len": 3, "template": "T_VADD"})
    v2_neg_cases.append(("Tier-2 CAM equal-priority overlap", c4))
    # (v2-5) ParseVM v2 CFG cycle
    c5 = copy.deepcopy(v2_base)
    c5["parsevm_program"][1] = {"label": "p_mem", "op": "BRANCH_FWD", "cond_mode": 0, "target": "p_mem"}
    v2_neg_cases.append(("ParseVM v2 CFG cycle", c5))
    # (v2-6) ParseVM v2 LEB128 I16 step budget overflow
    c6 = copy.deepcopy(v2_base)
    c6["budgets"]["ParseStepBudget"] = 10
    v2_neg_cases.append(("ParseVM v2 LEB128 I16 budget overflow", c6))
    # (v2-7) pack_req_ztso=1 without CAP_ZTSO
    c7 = copy.deepcopy(v2_base)
    c7["hw_caps_req"].remove("CAP_ZTSO")
    v2_neg_cases.append(("pack_req_ztso without CAP_ZTSO", c7))
    # (v2-8) Unguarded linmem_load under CAP_LINMEM_GUARD
    c8 = copy.deepcopy(v2_base)
    c8["emitter_templates"]["T_LD"]["ops"][0]["bounds_guard"] = False
    v2_neg_cases.append(("unguarded linmem_load in sandbox pack", c8))
    # (v2-9) Template uses RVV without CAP_RVV128
    c9 = copy.deepcopy(v2_base)
    c9["hw_caps_req"].remove("CAP_RVV128")
    v2_neg_cases.append(("template uses undeclared CAP_RVV128", c9))
    # (v2-10) Invalid native RVA23 op
    c10 = copy.deepcopy(v2_base)
    c10["emitter_templates"]["T_ADD"]["ops"][0]["rva23_op"] = "ALU_NOT_REAL"
    v2_neg_cases.append(("unknown native RVA23 op", c10))
    # (v2-11) prefix_spec max_prefixes > 4
    c11 = copy.deepcopy(v2_base)
    c11["hw_caps_req"].append("CAP_PARSEVM_PREFIX")
    c11["prefix_spec"] = {"max_prefixes": 5, "escape_bytes": ["0x0F"]}
    v2_neg_cases.append(("prefix_spec max_prefixes > 4", c11))
    # (v2-12) macro_boundary max_bytes > 15
    c12 = copy.deepcopy(v2_base)
    c12["macro_boundary"] = {"min_bytes": 1, "max_bytes": 16, "sys_intercept_cause": 22}
    v2_neg_cases.append(("macro_boundary max_bytes > 15", c12))
    # (v2-13) SEC_DISPATCH CFG cycle
    c13 = copy.deepcopy(v2_base)
    c13["parsevm_program"][1] = {"label": "p_mem", "op": "SEC_DISPATCH", "mask": "0xFF", "pattern": "0x0F", "target": "p_mem"}
    v2_neg_cases.append(("SEC_DISPATCH CFG cycle", c13))
    # (v2-14) is_sys_intercept without CAP_SYS_INTERCEPT
    c14 = copy.deepcopy(v2_base)
    c14["emitter_templates"]["T_ADD"]["is_sys_intercept"] = True
    v2_neg_cases.append(("is_sys_intercept without CAP_SYS_INTERCEPT", c14))
    # (v2-15) omni_config invalid ustate_mode > 3
    c15 = copy.deepcopy(v2_base)
    c15["omni_config"] = {"ustate_mode": 4}
    v2_neg_cases.append(("omni_config ustate_mode > 3", c15))
    # (v2-16) loop_bitmask max_iters > 16 (I16 violation)
    c16 = copy.deepcopy(v2_base)
    c16["emitter_templates"]["T_ADD"]["ops"][0] = {
        "kind": "loop_bitmask", "max_iters": 17, "uop_class": "UOP_LOAD", "rva23_op": "MEM_LW", "width": "32b"
    }
    v2_neg_cases.append(("loop_bitmask max_iters > 16", c16))
    # (v2-17) tag_guard_eq missing deopt_id
    c17 = copy.deepcopy(v2_base)
    c17["emitter_templates"]["T_ADD"]["ops"][0] = {
        "kind": "tag_guard_eq", "mask_imm": "0x7", "expect_imm": "0x1", "uop_class": "UOP_ALU", "rva23_op": "ALU_SNE"
    }
    v2_neg_cases.append(("tag_guard_eq missing deopt_id", c17))
    # (v2-18) fold_csum invalid csum_mode
    c18 = copy.deepcopy(v2_base)
    c18["emitter_templates"]["T_ADD"]["ops"][0] = {
        "kind": "fold_csum", "csum_mode": "adler32", "uop_class": "UOP_ALU", "rva23_op": "ALU_ADD"
    }
    v2_neg_cases.append(("fold_csum invalid csum_mode", c18))

    # Positive Chimera-Omni v2 self-test covering all 6 primitives
    v2_omni = copy.deepcopy(v2_base)
    v2_omni["omni_config"] = {
        "endian_be": True, "pkt_buf_mode": True, "pkt_fast": True, "be_extract": True,
        "ustate_mode": 3, "vreg_win": True, "vreg_acc": True, "vec_vlen256": True,
    }
    v2_omni["macro_boundary"] = {"min_bytes": 1, "max_bytes": 16, "sys_intercept_cause": 22}
    v2_omni["parsevm_program"].extend([
        {"label": "p_omni", "op": "USTATE_SET", "dst": 3, "ustate_val": 5, "to_field": True},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x05"},
        {"op": "USTATE_SHIFT", "dst": 3},
        {"op": "SUB_LUT", "dst": 0, "mask": "0x0F", "base": "0x20"},
        {"op": "ACCEPT", "template": "T_GUARD"},
    ])
    v2_omni["emitter_templates"]["T_GUARD"] = {
        "id": 10,
        "idx31_is_zero": True,
        "guest_len_min": 1,
        "guest_len_max": 16,
        "ops": [
            {"kind": "tag_guard_eq", "mask_imm": "0x7", "expect_imm": "0x1", "deopt_id": 9, "uop_class": "UOP_ALU", "rva23_op": "ALU_SNE"},
            {"kind": "shape_ic_guard", "shape_off": 8, "expect_shape": "0x42", "deopt_id": 11, "uop_class": "UOP_LOAD", "rva23_op": "MEM_LD"},
            {"kind": "loop_bitmask", "max_iters": 16, "uop_class": "UOP_LOAD", "rva23_op": "MEM_LW", "width": "32b"},
            {"kind": "loop_tile_mac", "tile_iters": 8, "uop_class": "UOP_VEC", "rva23_op": "RVV_VADD_VV", "width": "v128_i32"},
            {"kind": "fold_csum", "csum_mode": "rfc1071", "uop_class": "UOP_ALU", "rva23_op": "ALU_ADD", "width": "16b"},
        ],
    }
    cp_omni = compile_pack(v2_omni, spec)
    assert isinstance(cp_omni, CompiledPackV2)
    assert cp_omni.omni_cfg["ustate_mode"] == 3 and cp_omni.omni_cfg["vec_vlen256"] is True
    assert ((cp_omni.templates[-1].desc_word >> 24) & 1) == 1

    for desc, bad_v2 in v2_neg_cases:
        try:
            compile_pack(bad_v2, spec)
            raise AssertionError(f"Expected PackCompileError on Chimera v2 negative control: {desc}")
        except PackCompileError:
            pass

    extra_msg = ""
    for tag, ppath in (
        ("WasmV2", DEFAULT_WASM_PACK_PATH),
        ("CiscV2", DEFAULT_CISC_V2_PACK_PATH),
        ("Risc64V2", DEFAULT_RISC64_V2_PACK_PATH),
    ):
        if os.path.isfile(ppath):
            with open(ppath, "r", encoding="utf-8") as fh:
                praw = json.load(fh)
            cp_p = compile_pack(praw, spec, verify_signature=True)
            assert isinstance(cp_p, CompiledPackV2)
            extra_msg += (
                f" {tag}(hash=0x{cp_p.pack_hash:08x}, crc32=0x{cp_p.crc32:08x}, "
                f"lut={cp_p.utilization['sram_lut_used']}/256, cam={cp_p.utilization['cam_used']}/32, "
                f"parse={cp_p.utilization['parsevm_used']}/256/{cp_p.parse_worst_steps}st, "
                f"tpl={cp_p.utilization['templates_used']}/256, emit={cp_p.utilization['emitter_prog_used']}/1024)"
            )

    print(
        f"pack_compiler.py --self-test PASS: 12/12 v0.4 + {len(v2_neg_cases)}/{len(v2_neg_cases)} v2 negative controls rejected (incl. CLI rc!=0); "
        f"PackA(hash=0x{cp_a.pack_hash:08x}, cam={len(cp_a.cam_entries)}, parse={len(cp_a.parse_prog)}/{cp_a.parse_worst_steps}st, "
        f"micro={len(cp_a.micro_prog)}/{cp_a.micro_worst_steps}st) "
        f"PackB(hash=0x{cp_b.pack_hash:08x}, cam={len(cp_b.cam_entries)}, parse={len(cp_b.parse_prog)}/{cp_b.parse_worst_steps}st, "
        f"micro={len(cp_b.micro_prog)}/{cp_b.micro_worst_steps}st){extra_msg}"
    )
    return 0


def serialize_pack_v2_hw_cpp_header(
    raw: Dict[str, Any],
    cp: CompiledPackV2,
    *,
    linmem_guard_hw: bool = False,
) -> str:
    """Lower a compiled Chimera v2 register-direct pack to C++17 mosaic_chimera_v25_fe cfg tables."""
    ns = re.sub(r"[^a-zA-Z0-9_]", "_", cp.pack_name)
    guard = f"CHIMERA_V2_HW_{ns.upper()}_H_"

    # Hardware emitter template kinds & domains (archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv)
    TPL_ALU = 6
    TPL_MULDIV = 7
    TPL_VEC = 9
    TPL_LINMEM_LOAD = 10
    TPL_LINMEM_STORE = 11
    TPL_LINMEM_AMO = 12
    TPL_BRANCH = 13
    TPL_REG_DIRECT = 14

    DOM_INT = 0
    DOM_VEC = 2

    hw_alu = {
        "ALU_ADD": 0, "ALU_SUB": 1, "ALU_SLL": 2, "ALU_SLT": 3, "ALU_SLTU": 4,
        "ALU_XOR": 5, "ALU_SRL": 6, "ALU_SRA": 7, "ALU_OR": 8, "ALU_AND": 9,
        "ALU_ADDW": 10, "ALU_SUBW": 11, "ALU_SLLW": 12, "ALU_SRLW": 13, "ALU_SRAW": 14,
        "ALU_PASSB": 15, "ALU_CZERO_EQZ": 16, "ALU_CZERO_NEZ": 17,
        "ALU_SH1ADD": 18, "ALU_SH2ADD": 19, "ALU_SH3ADD": 20, "ALU_ADD_UW": 21, "ALU_SLLI_UW": 22,
        "ALU_ANDN": 23, "ALU_ORN": 24, "ALU_XNOR": 25,
        "ALU_CLZ": 26, "ALU_CTZ": 27, "ALU_CPOP": 28,
        "ALU_MAX": 29, "ALU_MAXU": 30, "ALU_MIN": 31, "ALU_MINU": 32,
        "ALU_SEXT_B": 33, "ALU_SEXT_H": 34, "ALU_ZEXT_H": 35,
        "ALU_ROL": 36, "ALU_ROR": 37, "ALU_RORI": 38, "ALU_ORC_B": 39, "ALU_REV8": 40,
        "ALU_BCLR": 41, "ALU_BCLRI": 42, "ALU_BEXT": 43, "ALU_BEXTI": 44,
        "ALU_BINV": 45, "ALU_BINVI": 46, "ALU_BSET": 47, "ALU_BSETI": 48,
        "ALU_ZERO": 49, "ALU_ROLW": 50, "ALU_RORW": 51, "ALU_RORIW": 52,
        "ALU_CLZW": 53, "ALU_CTZW": 54, "ALU_CPOPW": 55,
        "ALU_SH1ADD_UW": 56, "ALU_SH2ADD_UW": 57, "ALU_SH3ADD_UW": 58,
        "ALU_ADDS": 0, "ALU_SUBS": 1, "ALU_ADCS": 0, "ALU_SBCS": 1,
        "ALU_CMOV_AUX6": 16, "ALU_SEXT_W": 10, "ALU_ZEXT_W": 21,
        "ALU_SGE": 56, "ALU_SLEU": 57, "ALU_SLE": 58, "ALU_SEQZ": 59,
        "ALU_SEQ": 60, "ALU_SNE": 61, "ALU_SGT": 62, "ALU_SGTU": 63,
        "ALU_SGEU": 49, "ALU_SLTU": 4,
    }
    hw_md = {
        "MD_MUL": 0, "MD_MULH": 1, "MD_MULHSU": 2, "MD_MULHU": 3,
        "MD_DIV": 4, "MD_DIVU": 5, "MD_REM": 6, "MD_REMU": 7,
        "MD_MULW": 8, "MD_DIVW": 12, "MD_DIVUW": 13, "MD_REMW": 14, "MD_REMUW": 15,
    }
    hw_amo = {
        "AMO_ADD": 0, "AMO_SWAP": 1, "AMO_XOR": 2, "AMO_AND": 3, "AMO_OR": 4,
        "AMO_CAS": 9, "AMO_CASP": 9, "MEM_LR_D": 0, "MEM_SC_D": 1,
    }
    hw_vec = {
        "RVV_VADD_VV": 1, "RVV_VSUB_VV": 2, "RVV_VAND_VV": 3, "RVV_VOR_VV": 4,
        "RVV_VMUL_VV": 5, "RVV_VXOR_VV": 6, "RVV_VFMV_V_F": 8, "RVV_VFADD_VV": 9,
        "RVV_VFMUL_VV": 10, "RVV_VRGATHER_VV": 12, "RVV_VSLL_VX": 14, "RVV_VSRL_VX": 15,
        "RVV_VSRA_VX": 16, "RVV_VFMACC_VV": 22, "RVV_VSLIDEDOWN": 27, "RVV_VSETIVLI": 28,
        "RVV_VLE32": 29, "RVV_VSE32": 30,
    }
    width_msz = {"8b": 0, "16b": 1, "32b": 2, "64b": 3, "128b": 4, "v128_i32": 2, "v128_f32": 2}

    no_f0_ea = not bool(raw.get("linmem_guard", {}).get("enabled", True))

    def pack_tpl(
        kind: int, *, dom: int = DOM_INT, no_f0_off: bool = False, idx31_zero: bool = False,
        push_en: bool = False, use_imm: bool = False,
        wr_aux6: bool = False, rd_aux6: bool = False, is_ext_alu: bool = False,
        flag0: bool = False, flag1: bool = False, native_op: int = 0,
        aux_ctrl: int = 0, is_sys: bool = False,
        aux_ext: int = 0, aux_ext_en: bool = False, imm32: int = 0,
    ) -> int:
        return (
            (kind & 0xF)
            | ((dom & 0x3) << 4)
            | ((1 if no_f0_off else 0) << 6)
            | ((1 if idx31_zero else 0) << 7)
            | ((1 if push_en else 0) << 8)
            | ((1 if use_imm else 0) << 10)
            | ((1 if wr_aux6 else 0) << 11)
            | ((1 if rd_aux6 else 0) << 12)
            | ((1 if is_ext_alu else 0) << 13)
            | ((1 if flag0 else 0) << 14)
            | ((1 if flag1 else 0) << 15)
            | ((native_op & 0x3F) << 16)
            | ((aux_ctrl & 0x7) << 22)
            | ((1 if is_sys else 0) << 27)
            | ((aux_ext & 0x7) << 28)
            | ((1 if aux_ext_en else 0) << 31)
            | ((imm32 & MASK32) << 32)
        )

    parse_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw.get("parsevm_program", [])):
        if "label" in insn:
            parse_labels[str(insn["label"])] = idx

    tpl_words: List[Tuple[int, int]] = []
    tpl_flags: Dict[str, Tuple[int, bool, bool]] = {}  # name -> (tid, break_after, solo_before)
    for tname, tdef in raw["emitter_templates"].items():
        tid = parse_int(tdef["id"])
        op0 = tdef["ops"][0]
        kind0 = str(op0.get("kind", "native_uop"))
        ucls = str(op0.get("uop_class", "UOP_ALU"))
        rop = str(op0.get("rva23_op", "ALU_ADD"))
        wstr = str(op0.get("width", "64b"))
        aux = parse_int(op0.get("aux", 0)) & 0x7
        push_en = parse_int(tdef.get("push_arity", 0)) > 0
        wr_aux6 = bool(tdef.get("wr_aux6", False))
        rd_aux6 = bool(tdef.get("rd_aux6", False))
        idx31_z = bool(tdef.get("idx31_is_zero", False))
        op0_imm32 = parse_int(op0.get("imm32", 0)) & MASK32
        brk = False
        solo = False

        if kind0 == "tag_guard_eq":
            g_mask = parse_int(op0.get("mask_imm", 0xFFFF)) & 0xFFFF
            g_exp = parse_int(op0.get("expect_imm", 0)) & 0xFFFF
            g_deopt = parse_int(op0.get("deopt_id", 0)) & 0xFFFF
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_INT, push_en=False, use_imm=True,
                is_ext_alu=True, flag0=False, native_op=59, aux_ctrl=(g_mask & 0x7),
                aux_ext=((g_mask >> 3) & 0x7), aux_ext_en=True, idx31_zero=idx31_z,
                imm32=(g_deopt | (g_exp << 16)),
            )
            brk = True
        elif kind0 == "shape_ic_guard":
            s_off = parse_int(op0.get("shape_off", 0)) & 0x3F
            s_exp = parse_int(op0.get("expect_shape", 0)) & 0xFFFF
            s_deopt = parse_int(op0.get("deopt_id", 0)) & 0xFFFF
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_INT, push_en=push_en, use_imm=True,
                is_ext_alu=True, flag0=True, native_op=59,
                aux_ctrl=(s_off & 0x7), aux_ext=((s_off >> 3) & 0x7), aux_ext_en=True,
                idx31_zero=idx31_z, imm32=(s_deopt | (s_exp << 16)),
            )
            brk = True
            solo = True
        elif kind0 == "loop_bitmask":
            max_it = parse_int(op0.get("max_iters", 16)) & 0x1F
            msz = width_msz.get(wstr, 2)
            is_st = (ucls == "UOP_STORE")
            v26_m = bool(op0.get("v26_mode", False)) or bool(op0_imm32 & 0x80000000)
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_INT, push_en=False, is_ext_alu=True, flag0=v26_m, flag1=is_st,
                native_op=62, aux_ctrl=msz, aux_ext=(max_it & 0x7), aux_ext_en=(max_it >= 16),
                idx31_zero=idx31_z, imm32=(op0_imm32 if v26_m else max_it),
            )
            brk = True
            solo = True
        elif kind0 == "loop_tile_mac":
            t_it = parse_int(op0.get("tile_iters", 8)) & 0x1F
            vop = hw_vec.get(rop, 1) & 0x7
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_VEC, push_en=True, is_ext_alu=True, flag0=True,
                native_op=63, aux_ctrl=vop, idx31_zero=idx31_z, imm32=t_it,
            )
            brk = True
            solo = True
        elif kind0 == "fold_csum":
            cmode_hw = 1 if str(op0.get("csum_mode", "rfc1071")) == "crc32c" else 0
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_INT, push_en=push_en, use_imm=True,
                is_ext_alu=True, native_op=60, idx31_zero=idx31_z, imm32=cmode_hw,
            )
        elif ucls == "UOP_VEC":
            vop = hw_vec.get(rop, 1)
            msz = width_msz.get(wstr, 2)
            w64 = pack_tpl(
                TPL_VEC, dom=DOM_VEC, push_en=True, use_imm=(rop == "RVV_VSETIVLI"),
                native_op=vop, aux_ctrl=msz, idx31_zero=idx31_z,
            )
            brk = rop in ("RVV_VSETIVLI", "RVV_VLE32", "RVV_VSE32")
            solo = rop in ("RVV_VSETIVLI", "RVV_VLE32", "RVV_VSE32")
        elif ucls == "UOP_LOAD":
            msz = width_msz.get(wstr, 3)
            if kind0 == "linmem_atomic":
                w64 = pack_tpl(
                    TPL_LINMEM_AMO, dom=DOM_INT, no_f0_off=no_f0_ea, push_en=True,
                    flag0=True, flag1=True, native_op=hw_amo.get(rop, 0), aux_ctrl=msz,
                    idx31_zero=idx31_z,
                )
                brk = True
                solo = True
            else:
                unsigned_ld = rop in ("MEM_LBU", "MEM_LHU", "MEM_LWU")
                fused_idx = (aux == 4) or bool(op0.get("fused_idx", False))
                w64 = pack_tpl(
                    TPL_LINMEM_LOAD, dom=DOM_INT, no_f0_off=no_f0_ea, push_en=True,
                    is_ext_alu=fused_idx, flag0=unsigned_ld,
                    native_op=0, aux_ctrl=msz, idx31_zero=idx31_z,
                    aux_ext=(aux if fused_idx else 0), aux_ext_en=fused_idx,
                    imm32=op0_imm32,
                )
                brk = not fused_idx
        elif ucls == "UOP_STORE":
            msz = width_msz.get(wstr, 3)
            fused_idx = (aux == 4) or bool(op0.get("fused_idx", False))
            w64 = pack_tpl(
                TPL_LINMEM_STORE, dom=DOM_INT, no_f0_off=no_f0_ea, push_en=False,
                is_ext_alu=fused_idx, flag1=(rop == "MEM_SD_RL"),
                native_op=0, aux_ctrl=msz, idx31_zero=idx31_z,
                aux_ext=(aux if fused_idx else 0), aux_ext_en=fused_idx,
                imm32=op0_imm32,
            )
            brk = True
            solo = fused_idx
        elif ucls == "UOP_MULDIV":
            zext32 = bool(tdef.get("zext32", False) or op0.get("zext32", False))
            w64 = pack_tpl(
                TPL_MULDIV, dom=DOM_INT, push_en=push_en,
                is_ext_alu=zext32,
                flag0=(zext32 or bool(op0.get("flag0", False)) or (rop in ("MD_MULHU", "MD_DIVU", "MD_DIVUW", "MD_REMU", "MD_REMUW"))),
                native_op=(parse_int(op0["native_op"]) if "native_op" in op0 else hw_md.get(rop, 0)), idx31_zero=idx31_z,
                imm32=op0_imm32,
            )
            if zext32:
                brk = True
                solo = True
        elif ucls == "UOP_BRANCH":
            if rop == "BR_NOP":
                w64 = pack_tpl(0, dom=DOM_INT, idx31_zero=idx31_z)
                brk = False
                solo = False
            else:
                pc_rel_start = bool(tdef.get("pc_rel_start", False) or op0.get("pc_rel_start", False))
                pc_rel_end = bool(tdef.get("pc_rel_end", False) or op0.get("pc_rel_end", False))
                br_f1 = bool(op0.get("flag1", False)) or (rop == "BR_RET")
                if rop == "BR_JAL":
                    br_op = 4
                    br_push = push_en
                elif rop in ("BR_JALR", "BR_RET"):
                    br_op = 5
                    br_push = push_en
                else:
                    br_op = 1 if (wstr == "32b" or bool(op0.get("br_op1", False))) else 0
                    br_push = False
                w64 = pack_tpl(
                    TPL_BRANCH, dom=DOM_INT, push_en=br_push, use_imm=True,
                    rd_aux6=rd_aux6, is_ext_alu=pc_rel_end, flag0=(pc_rel_start or pc_rel_end),
                    flag1=br_f1, native_op=br_op, aux_ctrl=aux, idx31_zero=idx31_z,
                    imm32=op0_imm32,
                )
                brk = True
                solo = True
        elif ucls == "UOP_SYSTEM":
            is_int = bool(tdef.get("is_sys_intercept", False))
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_INT, push_en=False,
                native_op=(aux if is_int else parse_int(op0.get("sys_op", 2))),
                idx31_zero=idx31_z, is_sys=True,
            )
            brk = True
            solo = True
        else:
            aop = parse_int(op0["native_op"]) if "native_op" in op0 else hw_alu.get(rop, 0)
            if "native_op" not in op0:
                if rop == "ALU_ADDS" and wstr == "32b":
                    aop = 10
                elif rop == "ALU_SUBS" and wstr == "32b":
                    aop = 11
            zext32 = bool(tdef.get("zext32", False) or op0.get("zext32", False))
            msb_inv = bool(tdef.get("msb_index_invert", False) or op0.get("msb_index_invert", False))
            cmov2 = bool(tdef.get("cmov2_aux6", False) or op0.get("cmov2_aux6", False))
            post2 = zext32 or msb_inv
            has_amode = "amode" in op0
            amode_val = parse_int(op0.get("amode", 0)) & 0x7
            alu_f0 = post2 or bool(op0.get("flag0", False))
            alu_f1 = bool(op0.get("flag1", False))
            use_imm = (
                bool(op0["use_imm"]) if "use_imm" in op0
                else (((aux == 1) and not msb_inv and not cmov2 and not has_amode) or (rop in ("ALU_SEXT_W", "ALU_ZEXT_W")))
            )
            eff_aux = 1 if msb_inv else (aux if (cmov2 or post2) else parse_int(op0.get("aux_ctrl", 0)) & 0x7)
            w64 = pack_tpl(
                TPL_ALU, dom=DOM_INT, push_en=push_en, use_imm=use_imm,
                wr_aux6=wr_aux6, rd_aux6=rd_aux6,
                is_ext_alu=(post2 or cmov2 or bool(op0.get("is_ext_alu", False))),
                flag0=alu_f0, flag1=alu_f1,
                native_op=aop, aux_ctrl=eff_aux, idx31_zero=idx31_z,
                aux_ext=(amode_val if has_amode else 0), aux_ext_en=has_amode,
                imm32=op0_imm32,
            )
            if post2 or cmov2 or bool(tdef.get("solo", False)):
                brk = True
                solo = True
        tpl_words.append((tid, w64))
        tpl_flags[tname] = (tid, brk, solo)
    tpl_words.sort(key=lambda x: x[0])

    sram_lut = raw["sram_lut"]
    op_shift = parse_int(sram_lut.get("op_shift", 24))
    op_mask = parse_int(sram_lut.get("op_mask", 0xFF))
    mode_val = parse_int(sram_lut.get("mode_val", 0x09))
    mode_mask = parse_int(sram_lut.get("mode_mask", 0xFF))
    lut_ctrl = (
        1
        | ((op_shift & 0x3F) << 1)
        | ((op_mask & 0xFF) << 7)
        | ((mode_val & 0xFF) << 15)
        | ((mode_mask & 0xFF) << 23)
    )

    lut_hw: List[Tuple[int, int, int, int]] = []
    for entry in sram_lut["entries"]:
        tier = str(entry.get("delegate_tier", "emit"))
        if tier in ("cam", "trap"):
            continue
        opc = parse_int(entry["opcode"])
        ilen = parse_int(entry["insn_len"])
        has_tpl = "template" in entry
        if has_tpl:
            tname = str(entry["template"])
            tid, brk, solo = tpl_flags[tname]
        else:
            tid, brk, solo = (0, True, False)
        if ilen >= 4:
            # Keep >=4B DuC bundles at 1 op so warm hits stay aligned with fetch beats.
            brk = True
        to_vm = 1 if tier == "parsevm" else 0
        vm_pc = parse_labels[str(entry["parse_entry"])] if to_vm else 0
        imm_v = 1 if has_tpl else 0
        sw0 = (
            1
            | ((ilen & 0x1F) << 1)
            | ((tid & 0x3F) << 6)
            | ((to_vm & 1) << 12)
            | ((vm_pc & 0xFF) << 13)
            | (imm_v << 21)  # imm_valid
            | (3 << 22)      # imm_slot = 3 -> field3 carries full 8-bit tid + break/solo flags
        )
        sw1 = 0
        f3_tid_ovr = (
            ((tid & 0x1FF) | (1 << 12))
            if (tid >= 256 and not to_vm)
            else (((tid & 0xFF) | (1 << 8)) if ((not to_vm) or (tid >= 64)) else 0)
        )
        sw2 = (
            (f3_tid_ovr | ((1 if brk else 0) << 16) | ((1 if solo else 0) << 18))
            if has_tpl
            else 0
        )
        lut_hw.append((opc, sw0, sw1, sw2))
    lut_hw.sort(key=lambda x: x[0])

    cam_hw: List[Tuple[int, int, int, int, int, int]] = []
    raw_cam_by_name = {str(r.get("name", f"cam_{i}")): r for i, r in enumerate(raw.get("cam_rules", []))}
    for c in cp.cam_entries:
        r_raw = raw_cam_by_name.get(c.name, {})
        to_vm = 1 if ("parse_entry" in r_raw) else 0
        vm_pc = parse_labels[str(r_raw["parse_entry"])] if to_vm else 0
        tname = str(r_raw.get("template", c.tpl_name))
        tid, brk, solo = tpl_flags.get(tname, (c.tpl_id, True, True))
        if c.insn_len >= 4:
            brk = True
        ctrl_hw = (
            1
            | ((c.mode_val & 0xFF) << 1)
            | ((c.mode_mask & 0xFF) << 9)
            | ((c.insn_len & 0x1F) << 17)
            | ((tid & 0x3F) << 22)
            | (1 << 28)
            | (3 << 29)
            | ((to_vm & 1) << 31)
            | ((vm_pc & 0xFF) << 32)
        )
        imm_hw = (tid & 0xFF) | (1 << 8) | ((1 if brk else 0) << 16) | ((1 if solo else 0) << 18)
        cam_hw.append((c.index, c.mask, c.pattern, ctrl_hw, c.descs, imm_hw))

    # Mask caps to u_cvm_fe hw_caps_i (bits [19:0]) and control linmem_guard_en cleanly
    hw_caps_masked = cp.req_caps & 0x000FFFFF
    if not linmem_guard_hw:
        hw_caps_masked &= ~(1 << 15)  # CAP_LINMEM_GUARD
    pack_hash = cp.pack_hash & MASK32
    max_steps_hw = max(32, cp.parse_step_budget)
    sw0_m = pack_hash | (pack_hash << 32)
    sw1_m = 0x43484D34 | (hw_caps_masked << 32)
    sw2_m = (
        (len(cam_hw) & 0xFFFF)
        | ((len(cp.parse_prog) & 0xFFFF) << 16)
        | ((len(tpl_words) & 0xFFFF) << 32)
        | ((max_steps_hw & 0xFFFF) << 48)
    )
    sw3_m = (
        (1 if cp.pack_req_ztso else 0)
        | (0 << 1)
        | ((1 if linmem_guard_hw else 0) << 2)
        | (1 << 3)
    )

    oc = cp.omni_cfg
    omni_word = 0
    if oc:
        omni_word = (
            (1 if oc.get("endian_be", False) else 0)
            | ((1 if oc.get("pkt_buf_mode", False) else 0) << 1)
            | ((1 if oc.get("pkt_fast", False) else 0) << 2)
            | ((1 if oc.get("be_extract", False) else 0) << 3)
            | ((int(oc.get("ustate_mode", 0)) & 0x3) << 4)
            | ((1 if oc.get("vreg_win", False) else 0) << 6)
            | ((1 if oc.get("vreg_acc", False) else 0) << 7)
            | ((1 if oc.get("vec_vlen256", False) else 0) << 8)
        )

    lines: List[str] = [
        "// Auto-generated by tools/chimera/pack_compiler.py --emit-v2-hw-header",
        f"#ifndef {guard}",
        f"#define {guard}",
        "#include <cstdint>",
        "#include <vector>",
        f"namespace chimera_v2_hw_{ns} {{",
        f"constexpr uint8_t  kModeVal     = 0x{mode_val:02X}u;",
        f"constexpr uint32_t kPackHash    = 0x{pack_hash:08X}u;",
        f"constexpr uint32_t kPackCrc32   = 0x{cp.crc32:08X}u;",
        f"constexpr uint32_t kNumOpcodes  = {len(lut_hw)}u;",
        f"constexpr uint32_t kOmniCfgWord = 0x{omni_word:08X}u;",
        f"constexpr uint64_t kManifestSw0 = 0x{sw0_m:016X}ULL;",
        f"constexpr uint64_t kManifestSw1 = 0x{sw1_m:016X}ULL;",
        f"constexpr uint64_t kManifestSw2 = 0x{sw2_m:016X}ULL;",
        f"constexpr uint64_t kManifestSw3 = 0x{sw3_m:016X}ULL;",
        f"constexpr uint64_t kLutCtrlWord = 0x{lut_ctrl:016X}ULL;",
        "struct LutEntry { uint16_t idx; uint64_t sw0; uint64_t sw1; uint64_t sw2; };",
        "struct CamEntry { uint16_t idx; uint64_t mask; uint64_t pat; uint64_t ctrl; uint64_t desc; uint64_t imm; };",
        "struct TplEntry { uint16_t idx; uint64_t word; };",
        "inline const std::vector<LutEntry>& GetLutEntries() {",
        "  static const std::vector<LutEntry> v = {",
    ]
    for opc, sw0, sw1, sw2 in lut_hw:
        lines.append(f"    {{{opc}u, 0x{sw0:016X}ULL, 0x{sw1:016X}ULL, 0x{sw2:016X}ULL}},")
    lines += [
        "  }; return v; }",
        "inline const std::vector<CamEntry>& GetCamEntries() {",
        "  static const std::vector<CamEntry> v = {",
    ]
    for idx, mask, pat, ctrl_hw, desc_hw, imm_hw in cam_hw:
        lines.append(
            f"    {{{idx}u, 0x{mask:016X}ULL, 0x{pat:016X}ULL, 0x{ctrl_hw:016X}ULL, 0x{desc_hw:016X}ULL, 0x{imm_hw:016X}ULL}},"
        )
    lines += [
        "  }; return v; }",
        "inline const std::vector<uint64_t>& GetParseVmProg() {",
        "  static const std::vector<uint64_t> v = {",
    ]
    for w in cp.parse_prog:
        lines.append(f"    0x{w:016X}ULL,")
    lines += [
        "  }; return v; }",
        "inline const std::vector<TplEntry>& GetTplEntries() {",
        "  static const std::vector<TplEntry> v = {",
    ]
    for tid, w in tpl_words:
        lines.append(f"    {{{tid}u, 0x{w:016X}ULL}},")
    lines += [
        "  }; return v; }",
        f"}} // namespace chimera_v2_hw_{ns}",
        f"#endif // {guard}",
        "",
    ]
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Project Chimera v0.4 & v2 Pack Compiler")
    parser.add_argument("--spec", default=DEFAULT_SPEC_PATH, help="Path to spec/chimera_idl.json")
    parser.add_argument("--pack", help="Compile a single pack JSON (schema v1 or v2)")
    parser.add_argument("--pack-a", default=DEFAULT_PACK_A_PATH, help="Path to Pack A JSON")
    parser.add_argument("--pack-b", default=DEFAULT_PACK_B_PATH, help="Path to Pack B JSON")
    parser.add_argument("--disasm", action="store_true", help="Print pack disassembly and resource/budget map")
    parser.add_argument("--report", action="store_true", help="Print Chimera v2 table utilization & manifest report")
    parser.add_argument("--check-signature", action="store_true", help="Verify embedded SHA-256/CRC32 signature on v2 pack")
    parser.add_argument("--emit-header", help="Write deterministic C++17 compiled packs header to path (v0.4)")
    parser.add_argument("--emit-bin", help="Write deterministic Chimera v2 binary bundle (.bin) to path")
    parser.add_argument("--emit-json", help="Write deterministic Chimera v2 compiled JSON bundle to path")
    parser.add_argument("--emit-sv-hex", help="Write deterministic Chimera v2 SV $readmemh hex image to path")
    parser.add_argument("--emit-v2-hw-header", help="Write deterministic C++17 mosaic_chimera_v25_fe hw cfg header (v2)")
    parser.add_argument("--header", default=DEFAULT_HEADER_PATH, help="Header path checked by --verify")
    parser.add_argument("--verify", action="store_true", help="Compile Pack A & Pack B and verify header matches")
    parser.add_argument("--self-test", action="store_true", help="Run compiler negative & positive self-tests")
    parser.add_argument("--seed", type=int, default=1, help="Seed for embedded golden oracle test fixtures")
    args = parser.parse_args()

    spec = load_spec(args.spec)

    if args.pack:
        try:
            with open(args.pack, "r", encoding="utf-8") as fh:
                raw = json.load(fh)
            cp = compile_pack(raw, spec, verify_signature=args.check_signature)
            if isinstance(cp, CompiledPackV2):
                if args.emit_bin:
                    os.makedirs(os.path.dirname(os.path.abspath(args.emit_bin)), exist_ok=True)
                    bin_bytes = serialize_pack_v2_binary(cp)
                    with open(args.emit_bin, "wb") as bf:
                        bf.write(bin_bytes)
                if args.emit_json:
                    os.makedirs(os.path.dirname(os.path.abspath(args.emit_json)), exist_ok=True)
                    with open(args.emit_json, "w", encoding="utf-8") as jf:
                        json.dump(serialize_pack_v2_json(cp), jf, indent=2)
                        jf.write("\n")
                if args.emit_sv_hex:
                    os.makedirs(os.path.dirname(os.path.abspath(args.emit_sv_hex)), exist_ok=True)
                    with open(args.emit_sv_hex, "w", encoding="utf-8") as hf:
                        hf.write(serialize_pack_v2_sv_hex(cp))
                if args.emit_v2_hw_header:
                    os.makedirs(os.path.dirname(os.path.abspath(args.emit_v2_hw_header)), exist_ok=True)
                    with open(args.emit_v2_hw_header, "w", encoding="utf-8") as cf:
                        cf.write(serialize_pack_v2_hw_cpp_header(raw, cp))
                if args.disasm:
                    print(format_disasm_v2(cp))
                elif args.report:
                    print(format_utilization_report_v2(cp))
                else:
                    u = cp.utilization
                    print(
                        f"COMPILED [v2] {cp.pack_name}: hash=0x{cp.pack_hash:08x} crc32=0x{cp.crc32:08x} "
                        f"sha256={cp.sha256_hex[:16]}.. lut={u['sram_lut_used']}/256 cam={u['cam_used']}/32 "
                        f"parse={u['parsevm_used']}/256({u['parsevm_worst_steps']}st) "
                        f"tpl={u['templates_used']}/256 emit={u['emitter_prog_used']}/1024 "
                        f"opcodes={u['total_mapped_opcodes']} ztso={cp.pack_req_ztso}"
                    )
            else:
                if args.disasm:
                    print(format_disasm(cp))
                else:
                    print(
                        f"COMPILED {cp.pack_name}: hash=0x{cp.pack_hash:08x} "
                        f"cam={len(cp.cam_entries)} parse={len(cp.parse_prog)} micro={len(cp.micro_prog)}"
                    )
            return 0
        except (PackCompileError, json.JSONDecodeError, KeyError) as exc:
            print(f"COMPILE ERROR: {exc}", file=sys.stderr)
            return 1

    with open(args.pack_a, "r", encoding="utf-8") as fh:
        pack_a_raw = json.load(fh)
    with open(args.pack_b, "r", encoding="utf-8") as fh:
        pack_b_raw = json.load(fh)

    if args.self_test:
        try:
            return run_self_test(spec, pack_a_raw, pack_b_raw)
        except (PackCompileError, AssertionError) as exc:
            print(f"SELF-TEST FAIL: {exc}", file=sys.stderr)
            return 1

    try:
        cp_a = compile_pack(pack_a_raw, spec)
        cp_b = compile_pack(pack_b_raw, spec)
    except PackCompileError as exc:
        print(f"COMPILE ERROR: {exc}", file=sys.stderr)
        return 1

    if args.disasm:
        print(format_disasm(cp_a))
        print()
        print(format_disasm(cp_b))

    if args.emit_header:
        hdr_text = generate_cpp_header(cp_a, cp_b, seed=args.seed)
        os.makedirs(os.path.dirname(os.path.abspath(args.emit_header)), exist_ok=True)
        with open(args.emit_header, "w", encoding="utf-8") as fh:
            fh.write(hdr_text)
        print(
            f"EMITTED {args.emit_header} ({len(hdr_text)} bytes): "
            f"PackA=0x{cp_a.pack_hash:08x}, PackB=0x{cp_b.pack_hash:08x}"
        )

    if args.verify:
        expected = generate_cpp_header(cp_a, cp_b, seed=args.seed)
        if not os.path.isfile(args.header):
            print(f"VERIFY FAIL: header {args.header} missing; run --emit-header first", file=sys.stderr)
            return 1
        with open(args.header, "r", encoding="utf-8") as fh:
            actual = fh.read()
        if actual != expected:
            print(f"VERIFY FAIL: {args.header} differs from deterministic compiler output!", file=sys.stderr)
            return 1
        print(
            f"pack_compiler.py --verify PASS: PackA(hash=0x{cp_a.pack_hash:08x}, "
            f"cam={len(cp_a.cam_entries)}, parse={len(cp_a.parse_prog)}, tpl={len(cp_a.templates)}, "
            f"micro={len(cp_a.micro_prog)}, parse_worst={cp_a.parse_worst_steps}, micro_worst={cp_a.micro_worst_steps}) "
            f"PackB(hash=0x{cp_b.pack_hash:08x}, cam={len(cp_b.cam_entries)}, parse={len(cp_b.parse_prog)}, "
            f"tpl={len(cp_b.templates)}, micro={len(cp_b.micro_prog)}, parse_worst={cp_b.parse_worst_steps}, "
            f"micro_worst={cp_b.micro_worst_steps}) header_match=true"
        )

    return 0


if __name__ == "__main__":
    sys.exit(main())
