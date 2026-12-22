#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/packs_v32/pack_v32_compiler.py -- Chimera v3.2 Universal "CP32" Pack &
Post-Silicon Errata Microcode Patch Compiler, Disassembler, and Verifier.

Strictly bit-exact with `rtl/core/chimera/mosaic_chimera_v32_pkg.sv`,
`mosaic_chimera_bndry_predec_v32.sv`, `mosaic_chimera_d0_slicer_v32.sv`,
`mosaic_chimera_d1_d2_pipe_v32.sv`, `mosaic_slot0_hook_cam_v32.sv`, and
`mosaic_chimera_ucode_patch_ctrl_v32.sv`.

Supports:
  - Universal signed "CP32" binary generation (`.cp32`), 64-bit `.hex` dumps,
    self-contained C/C++ header bundle (`packs_v32_bundle.h`), and JSON manifest.
  - Hardware-identical reflected Castagnoli CRC-32C (`0x82F63B78`) over
    header words 0..6 (56B), header word 7 lo32 (`reserved_zero`), and every
    11-byte `v32_crc32c_cfg_step(op, idx, data)` write (pre-rewrite raw TPL).
  - Cross-profile capability negotiation (`V32_CAP_MASK_NANO` vs `V32_CAP_MASK_OMNI`)
    with `opt_fallback_flags.SOFT_FP64_BAILOUT` verification for W1.5 (`FP64_INSNS == 0`).
  - Full `--verify` validation (CRC-32C, 1-bit tamper kill, bounds, anti-x0 alias,
    hook written/bounds integrity, determinism, zero U+00B7, zero local paths)
    and `--disasm` human-readable binary disassembly.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import json
import struct
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

# ---------------------------------------------------------------------------
# Constants strictly matching `rtl/core/chimera/mosaic_chimera_v32_pkg.sv`
# ---------------------------------------------------------------------------
V32_PACK_MAGIC = 0x32335043        # "CP32" LE
V32_SCHEMA_VER = 0x0302            # Major 3, Minor 2
V32_PACK_ID_NATIVE = 0x00
V32_PACK_ID_MAX_VALID = 0xFE
V32_HDR_BYTES = 64
V32_SEC_DIR_ENTRIES = 8
V32_SEC_DIR_ENTRY_BYTES = 16
V32_SEC_DIR_BYTES = V32_SEC_DIR_ENTRIES * V32_SEC_DIR_ENTRY_BYTES  # 128 B
V32_CFG_REC_BYTES = 16             # {u8 op, u8 pad0, u16 idx, u32 pad1, u64 data}
V32_SIG_TRAILER_BYTES = 64

V32_CRC32C_POLY = 0x82F63B78
V32_CRC32C_INIT = 0xFFFFFFFF

# Header isa_class_flags bit positions (offset 0x07)
ISA_FLAG_BITS = {
    "VAR_LEN": 0,
    "BIG_ENDIAN": 1,
    "SRAT_TOS_EN": 2,
    "DELAY_SLOT": 3,
    "PRED_SHIFT": 4,
    "ZTSO_DEFAULT": 5,
    "ADDR32_WRAP": 6,
    "LINMEM_REQ": 7,
}

# Header req_profile_flags & opt_fallback_flags bit positions (0x08 / 0x0C)
CAP_FLAG_BITS = {
    "REQ_64B_GPR": 0,
    "64B_GPR": 0,
    "REQ_FP32": 1,
    "FP32": 1,
    "REQ_FP64": 2,
    "FP64": 2,
    "SOFT_FP64_BAILOUT": 2,
    "REQ_FP80": 3,
    "FP80": 3,
    "REQ_VEC128": 4,
    "VEC128": 4,
    "REQ_DUAL_FLAGS": 5,
    "DUAL_FLAGS": 5,
    "REQ_PTW2_GUEST": 6,
    "PTW2_GUEST": 6,
    "REQ_MICRO_IC": 7,
    "MICRO_IC": 7,
    "REQ_HOOK_PATCH": 8,
    "HOOK_PATCH": 8,
}

V32_CAP_MASK_NANO = (
    (1 << 0) | (1 << 1) | (1 << 7) | (1 << 8)
)  # 0x00000183 (bit 2 FP64 strictly 0!)
V32_CAP_MASK_OMNI = (
    (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4)
    | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 8)
)  # 0x000001FF

# 8-entry Section Directory IDs (`v32_sec_id_e`)
V32_SEC_TIER0_LUT = 0
V32_SEC_TIER1_CAM = 1
V32_SEC_FMT_TBL = 2
V32_SEC_REG_MAP = 3
V32_SEC_LEN_AUX_TBL = 4
V32_SEC_TPL_CODE = 5
V32_SEC_TAG_IC_CFG = 6
V32_SEC_HOOK_HELPER = 7

SEC_NAMES = [
    "TIER0_LUT",
    "TIER1_CAM",
    "FMT_TBL",
    "REG_MAP",
    "LEN_AUX_TBL",
    "TPL_CODE",
    "TAG_IC_CFG",
    "HOOK_HELPER",
]

# Config Write Operations (`v32_cfg_op_e`)
V32_CFG_HDR_WORD = 0
V32_CFG_TIER0_LUT = 1
V32_CFG_TIER1_CAM_LO = 2
V32_CFG_TIER1_CAM_HI = 3
V32_CFG_FMT_LO = 4
V32_CFG_FMT_HI = 5
V32_CFG_REG_MAP = 6
V32_CFG_LEN_LUT = 7
V32_CFG_AUX_LEN_TBL = 8
V32_CFG_PFX_LUT = 9
V32_CFG_TPL_SRAM = 10
V32_CFG_TAG_IC_CSR = 11
V32_CFG_HOOK_LO = 12
V32_CFG_HOOK_PC_LO = 13
V32_CFG_HOOK_PC_HI = 14
V32_CFG_HOOK_CTRL = 15
V32_CFG_HOOK_MILLI = 16

CFG_OP_NAMES = {
    0: "HDR_WORD",
    1: "TIER0_LUT",
    2: "TIER1_CAM_LO",
    3: "TIER1_CAM_HI",
    4: "FMT_LO",
    5: "FMT_HI",
    6: "REG_MAP",
    7: "LEN_LUT",
    8: "AUX_LEN_TBL",
    9: "PFX_LUT",
    10: "TPL_SRAM",
    11: "TAG_IC_CSR",
    12: "HOOK_LO",
    13: "HOOK_PC_LO",
    14: "HOOK_PC_HI",
    15: "HOOK_CTRL",
    16: "HOOK_MILLI",
}

# Sub-indices for `V32_CFG_TAG_IC_CSR`
V32_TIC_TAG_CFG0 = 0
V32_TIC_TAG_CFG1 = 1
V32_TIC_TAG_CFG2 = 2
V32_TIC_TAG_CFG3 = 3
V32_TIC_OBJ_CFG = 4
V32_TIC_HELPER_BASE = 5
V32_TIC_SP_BOUND = 6
V32_TIC_MODE_DEF = 7
V32_TIC_MAP_TPL_BASE = 8
V32_TIC_MILLI_BASE = 9

# Hardware table limits (Profile A Nano vs Profile B Omni)
NANO_LIMITS = {
    "lut_maps": 2,
    "cam_entries": 32,
    "fmt_entries": 16,
    "tpl_depth": 512,
    "hook_entries": 16,
}
OMNI_LIMITS = {
    "lut_maps": 4,
    "cam_entries": 64,
    "fmt_entries": 16,
    "tpl_depth": 2048,
    "hook_entries": 32,
}

# Symbolic enums strictly matching `mosaic_chimera_v32_pkg.sv` & `d1_d2_pipe_v32.sv`
BNDRY_MODE_MAP = {
    "FIXED32": 0,
    "FIXED16": 1,
    "VAR_LUT": 2,
    "FIXED32_BE": 3,
}

LEN_CLASS_MAP = {
    "FIXED": 0,
    "LEN_FIXED": 0,
    "PFX": 1,
    "LEN_PFX": 1,
    "AUX_MOD": 2,
    "LEN_AUX_MOD": 2,
    "LEN_MODRM": 2,
    "VARINT_1": 3,
    "LEN_VARINT_1": 3,
    "VARINT_2": 4,
    "LEN_VARINT_2": 4,
    "FIXED_OPSIZE": 5,
    "LEN_FIXED_OPSIZE": 5,
    "HALFWORD_ESC": 6,
    "LEN_HALFWORD_ESC": 6,
    "TRAP_1B": 7,
    "LEN_TRAP_1B": 7,
}

PC_BIAS_MAP = {
    "NONE": 0,
    "PLUS_LEN": 1,
    "PLUS_INSN_LEN": 1,
    "PLUS_2": 2,
    "PLUS_4": 3,
    "ALIGN4_PLUS4": 4,
    "ALIGN_4K_PAGE": 5,
}

OP_STREAM_MAP = {
    "BITFIELD_SEGS": 0,
    "AUX_2STG": 1,
    "MODRM_SIB_DISP_IMM": 1,
    "VARINT_1": 2,
    "VARINT_2": 3,
    "MOD_IMM_ROT": 4,
    "MOD_IMM_ROTATE": 4,
    "OP_MINUS_BASE": 5,
    "OPCODE_MINUS_BASE": 5,
    "LE_BYTES": 6,
    "BE_BYTES": 7,
    "DUAL_LE": 8,
}

CLS_MAP = {
    "ALU": 0,
    "BR": 1,
    "BRANCH": 1,
    "MD": 2,
    "MULDIV": 2,
    "LD": 3,
    "LOAD": 3,
    "ST": 4,
    "STORE": 4,
    "SYS": 5,
    "SYSTEM": 5,
    "FP": 6,
    "VEC": 7,
}

ALU_OP_MAP = {
    "ADD": 0, "SUB": 1, "SLL": 2, "SLT": 3, "SLTU": 4,
    "XOR": 5, "SRL": 6, "SRA": 7, "OR": 8, "AND": 9,
    "ADDW": 10, "SUBW": 11, "SLLW": 12, "SRLW": 13, "SRAW": 14,
    "PASSB": 15, "CZERO_EQZ": 16, "CZERO_NEZ": 17,
    "SH1ADD": 18, "SH2ADD": 19, "SH3ADD": 20, "ADD_UW": 21, "SLLI_UW": 22,
    "ANDN": 23, "ORN": 24, "XNOR": 25, "CLZ": 26, "CTZ": 27, "CPOP": 28,
    "MAX": 29, "MAXU": 30, "MIN": 31, "MINU": 32,
    "SEXT_B": 33, "SEXT_H": 34, "ZEXT_H": 35,
    "ROL": 36, "ROR": 37, "RORI": 38, "ORC_B": 39, "REV8": 40,
    "BCLR": 41, "BCLRI": 42, "BEXT": 43, "BEXTI": 44,
    "BINV": 45, "BINVI": 46, "BSET": 47, "BSETI": 48, "ZERO": 49,
    "SPAZO_ADD": 50, "SPAZO_SUB": 51, "CF_SET": 52,
    "TAG_GUARD_EQ": 59, "FOLD_CSUM": 60,
}

MD_OP_MAP = {
    "MUL": 0, "MULH": 1, "MULHSU": 2, "MULHU": 3,
    "DIV": 4, "DIVU": 5, "REM": 6, "REMU": 7,
    "MULW": 8, "DIVW": 12, "DIVUW": 13, "REMW": 14, "REMUW": 15,
}

BR_OP_MAP = {
    "COND": 0, "COND_HI": 1, "JAL": 4, "JALR": 5,
}

SYS_OP_MAP = {
    "ECALL": 0, "EBREAK": 1, "FENCE_I": 2, "FENCE": 3,
    "CSRRW": 4, "CSRRS": 5, "UEXIT": 6, "CALL_NATIVE": 7,
    "SFENCE_VMA": 8,
}

FP_OP_MAP = {
    "FADD": 0, "FSUB": 1, "FMUL": 2, "FDIV": 3, "FSQRT": 4,
    "FADD_D": 0, "FSUB_D": 1, "FMUL_D": 2, "FDIV_D": 3, "FSQRT_D": 4,
    "FCVT_IF": 17, "FMADD": 34,
}

DYN_OP_MAP = {
    "NOP": 0,
    "TAG_CHK_UNBOX": 1,
    "UOP_TAG_CHK_UNBOX": 1,
    "TAG_ALU_OVF": 2,
    "UOP_TAG_ALU_OVF": 2,
    "TAG_REBOX": 3,
    "UOP_TAG_REBOX": 3,
    "GUARD_NONREF": 4,
    "UOP_GUARD_NONREF": 4,
    "IC_PROBE_LD": 5,
    "LD_IC_SLOT": 5,
    "IC_PROBE_ST": 6,
    "ST_IC_SLOT": 6,
    "BAILOUT_HELPER": 7,
    "CHIMERA_RESUME": 8,
}

TAG_ALU_SUBOP_MAP = {
    "ADD": 0,
    "SUB": 1,
    "MUL": 2,
    "CMP": 3,
}

BAIL_CLASS_MAP = {
    "UNMAPPED": 0,
    "TAG_MISS": 1,
    "ALU_OVF": 2,
    "REFCOUNT_DEC": 3,
    "IC_MISS": 4,
    "SOFT_FP64": 5,
    "SAFEPOINT_YIELD": 6,
    "MILLI_HOOK": 7,
}

# `mosaic_chimera_d1_d2_pipe_v32.sv:842-896` operand source selectors
RD_SRC_MAP = {
    "ZERO": 0, "F_RD": 1, "F_RS1": 2, "FIX_A": 3,
    "TOS_PUSH0": 4, "SRAT": 4, "FIX_B": 5, "F_RS2": 6, "TOS_TOP0": 7,
}
RS1_SRC_MAP = {
    "ZERO": 0, "F_RS1": 1, "F_RD": 2, "FIX_A": 3,
    "TOS_TOP0": 4, "SRAT": 4, "FIX_B": 5, "F_RS2": 6, "GUEST_SP_FP": 7,
}
RS2_SRC_MAP = {
    "ZERO": 0, "F_RS2": 1, "F_RD": 2, "FIX_A": 3,
    "TOS_TOP1": 4, "SRAT": 4, "FIX_B": 5, "F_RS1": 6, "TOS_TOP0": 7,
}
IMM_SEL_MAP = {
    "ZERO": 0, "F_IMM": 1, "FIX8_SEXT": 2, "FIX8_ZEXT": 3,
    "PC_BIAS_PLUS_IMM": 4, "F_IMM_SH12": 5, "F_IMM_SH1": 6, "F_IMM_SEC": 6, "F_IMM_SH2": 7,
}

TAG_MODE_MAP = {
    "DISABLED": 0,
    "LSB_MASK_EQ": 1,
    "HI16_TAG_EQ": 2,
    "HI16_NANBOX_FLT": 3,
    "HI32_TAG_EQ": 4,
}

HOOK_ACT_MAP = {
    "NONE": 0,
    "INLINE_UCODE": 1,
    "ACT_INLINE_UCODE": 1,
    "MILLI_TRAP": 2,
    "ACT_MILLI_TRAP": 2,
}

V32_REG_ARCH_PC = 48
V32_TOS_TOK_PUSH0 = 0x38  # 6'b111_000
V32_TOS_TOK_PUSH1 = 0x39  # 6'b111_001
V32_TOS_TOK_TOP0 = 0x3F   # 6'b111_111
V32_TOS_TOK_TOP1 = 0x3E   # 6'b111_110
V32_TOS_TOK_TOP2 = 0x3D   # 6'b111_101
V32_TOS_TOK_TOP3 = 0x3C   # 6'b111_100


# ---------------------------------------------------------------------------
# Bit-Exact Hardware Castagnoli CRC-32C (`mosaic_chimera_v32_pkg.sv:560-619`)
# ---------------------------------------------------------------------------
def _make_crc32c_table() -> List[int]:
    tbl = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = ((c >> 1) ^ V32_CRC32C_POLY) if (c & 1) else (c >> 1)
        tbl.append(c & 0xFFFFFFFF)
    return tbl


_CRC32C_TBL = _make_crc32c_table()


def crc32c_update(crc_in: int, data: bytes) -> int:
    c = crc_in & 0xFFFFFFFF
    for b in data:
        c = _CRC32C_TBL[(c ^ b) & 0xFF] ^ (c >> 8)
    return c & 0xFFFFFFFF


def crc32c_cfg_step(crc_in: int, op: int, idx: int, data64: int) -> int:
    """Bit-exact match for `mosaic_chimera_v32_pkg::v32_crc32c_cfg_step`."""
    step_bytes = struct.pack(
        "<BBBQ",
        op & 0x1F,
        idx & 0xFF,
        (idx >> 8) & 0x07,
        data64 & 0xFFFFFFFFFFFFFFFF,
    )
    return crc32c_update(crc_in, step_bytes)


def calc_hw_stream_crc32c(hdr_60b: bytes, cfg_writes: List[Tuple[int, int, int]]) -> int:
    """Exact hardware CRC-32C computed by `mosaic_chimera_ucode_patch_ctrl_v32`:
    Header words 0..6 (56B) + Header word 7 lo32 (4B reserved_zero) + each 11B cfg_step.
    """
    assert len(hdr_60b) == 60
    c = crc32c_update(V32_CRC32C_INIT, hdr_60b)
    for op, idx, data64 in cfg_writes:
        c = crc32c_cfg_step(c, op, idx, data64)
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF


# ---------------------------------------------------------------------------
# Helpers & Encoders
# ---------------------------------------------------------------------------
def _int_auto(v: Any) -> int:
    if isinstance(v, bool):
        return 1 if v else 0
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        return int(v, 0)
    raise ValueError(f"Expected integer, got {v!r}")


def _resolve_enum(v: Any, mapping: Dict[str, int], label: str) -> int:
    if isinstance(v, int) and not isinstance(v, bool):
        return v
    if isinstance(v, str):
        k = v.upper()
        if k in mapping:
            return mapping[k]
        return int(k, 0)
    raise ValueError(f"Invalid value for {label}: {v!r}")


def _encode_bitmask(spec: Any, bit_map: Dict[str, int], label: str) -> int:
    if spec is None:
        return 0
    if isinstance(spec, int):
        return spec
    if isinstance(spec, str):
        return int(spec, 0)
    if isinstance(spec, list):
        val = 0
        for item in spec:
            k = str(item).upper()
            if k not in bit_map:
                raise ValueError(f"Unknown flag {item!r} for {label}")
            val |= 1 << bit_map[k]
        return val
    if isinstance(spec, dict):
        val = 0
        for k, enabled in spec.items():
            ku = str(k).upper()
            if ku not in bit_map:
                raise ValueError(f"Unknown flag {k!r} for {label}")
            if enabled:
                val |= 1 << bit_map[ku]
        return val
    raise ValueError(f"Invalid bitmask spec for {label}: {spec!r}")


def encode_len_lut(spec: Dict[str, Any]) -> int:
    lc = _resolve_enum(spec.get("len_class", "FIXED"), LEN_CLASS_MAP, "len_class")
    param = _int_auto(spec.get("param", spec.get("base_len", 1)))
    if not (0 <= lc <= 7 and 0 <= param <= 31):
        raise ValueError(f"Invalid LenLUT entry: len_class={lc}, param={param}")
    return ((lc & 0x7) << 5) | (param & 0x1F)


def encode_aux_len(spec: Dict[str, Any]) -> int:
    has_aux2 = 1 if spec.get("has_aux2", False) else 0
    aux2_cond = 1 if spec.get("aux2_cond_disp4", False) else 0
    disp = _int_auto(spec.get("disp_bytes", 0))
    if not (0 <= disp <= 15):
        raise ValueError(f"Invalid aux_len disp_bytes={disp}")
    return (has_aux2 << 5) | (aux2_cond << 4) | (disp & 0xF)


def encode_pfx_lut(spec: Dict[str, Any]) -> int:
    is_pfx = 1 if spec.get("is_prefix", False) else 0
    is_esc = 1 if spec.get("is_escape", False) else 0
    op_or_map = _int_auto(spec.get("next_map_or_flag_op", 0))
    bit_set = _int_auto(spec.get("pfx_bit_set", 0))
    if not (0 <= op_or_map <= 7 and 0 <= bit_set <= 7):
        raise ValueError(f"Invalid PFX_LUT entry: {spec}")
    return (is_pfx << 7) | (is_esc << 6) | ((op_or_map & 0x7) << 3) | (bit_set & 0x7)


def encode_reg_desc(spec: Dict[str, Any]) -> int:
    bit_pos = _int_auto(spec.get("bit_pos", 0))
    width_m1 = _int_auto(spec.get("width_m1", 0))
    if not (0 <= bit_pos <= 31 and 0 <= width_m1 <= 1):
        raise ValueError(f"Invalid reg_desc: {spec}")
    return ((bit_pos & 0x1F) << 1) | (width_m1 & 0x1)


def encode_imm_seg(spec: Optional[Dict[str, Any]]) -> int:
    if not spec:
        return 0
    bit_pos = _int_auto(spec.get("bit_pos", 0))
    length = _int_auto(spec.get("len", 0))
    xnor_sign = 1 if spec.get("xnor_sign", False) else 0
    if not (0 <= bit_pos <= 63 and 0 <= length <= 15):
        raise ValueError(f"Invalid imm_seg: {spec}")
    return ((bit_pos & 0x3F) << 5) | ((length & 0xF) << 1) | xnor_sign


def encode_fmt(spec: Dict[str, Any]) -> Tuple[int, int]:
    """Encode 96-bit `v32_fmt_entry_t` -> (lo64, hi32)."""
    rd_d = encode_reg_desc(spec.get("rd_desc", {}))
    rs1_d = encode_reg_desc(spec.get("rs1_desc", {}))
    rs2_d = encode_reg_desc(spec.get("rs2_desc", {}))
    rd_ext = _int_auto(spec.get("rd_ext_sel", 0))
    rs1_ext = _int_auto(spec.get("rs1_ext_sel", 0))
    rs2_ext = _int_auto(spec.get("rs2_ext_sel", 0))
    segs = spec.get("imm_segs", [])
    if "sec_le_slice" in spec:
        sl = spec["sec_le_slice"]
        s_boff = _int_auto(sl.get("boff", 0))
        s_bcnt = _int_auto(sl.get("bcnt", 4))
        s_sg = 1 if sl.get("signed", True) else 0
        if not (0 <= s_boff <= 15 and 1 <= s_bcnt <= 4):
            raise ValueError(f"Invalid FMT.sec_le_slice: {sl}")
        s0 = (s_sg << 7) | ((s_bcnt & 0x7) << 4) | (s_boff & 0xF)
    else:
        s0 = encode_imm_seg(segs[0] if len(segs) > 0 else spec.get("imm_seg0"))
    s1 = encode_imm_seg(segs[1] if len(segs) > 1 else spec.get("imm_seg1"))
    s2 = encode_imm_seg(segs[2] if len(segs) > 2 else spec.get("imm_seg2"))
    s3 = encode_imm_seg(segs[3] if len(segs) > 3 else spec.get("imm_seg3"))
    sext_bit = _int_auto(spec.get("sext_bit", 0))
    scale_lshift = _int_auto(spec.get("scale_lshift", 0))
    pc_bias = _resolve_enum(spec.get("pc_bias_mode", "NONE"), PC_BIAS_MAP, "pc_bias_mode")
    stream_mode = _resolve_enum(
        spec.get("operand_stream_mode", "BITFIELD_SEGS"),
        OP_STREAM_MAP,
        "operand_stream_mode",
    )
    if len(segs) > 4:
        aux12 = encode_imm_seg(segs[4])
    else:
        aux12 = _int_auto(spec.get("aux_param12", 0))

    for label, v, hi in [
        ("rd_ext_sel", rd_ext, 3), ("rs1_ext_sel", rs1_ext, 3), ("rs2_ext_sel", rs2_ext, 3),
        ("sext_bit", sext_bit, 31), ("scale_lshift", scale_lshift, 12),
        ("pc_bias_mode", pc_bias, 7), ("operand_stream_mode", stream_mode, 15),
        ("aux_param12", aux12, 0xFFF),
    ]:
        if not (0 <= v <= hi):
            raise ValueError(f"FMT.{label}={v} out of range [0..{hi}]")

    val96 = (
        (rd_d << 0)
        | (rs1_d << 6)
        | (rs2_d << 12)
        | (rd_ext << 18)
        | (rs1_ext << 20)
        | (rs2_ext << 22)
        | (s0 << 24)
        | (s1 << 35)
        | (s2 << 46)
        | (s3 << 57)
        | (sext_bit << 68)
        | (scale_lshift << 73)
        | (pc_bias << 77)
        | (stream_mode << 80)
        | (aux12 << 84)
    )
    return (val96 & 0xFFFFFFFFFFFFFFFF), ((val96 >> 64) & 0xFFFFFFFF)


def encode_regmap(spec: Dict[str, Any], ctx_sel: int, g_reg: int) -> int:
    mem_spill = 1 if spec.get("mem_spill_slot", False) else 0
    zero_sink = 1 if spec.get("zero_sink", False) else 0
    if spec.get("is_arch_pc_reg", False):
        host_reg = V32_REG_ARCH_PC
    else:
        host_reg = _int_auto(spec.get("host_reg", 0))
    if not (0 <= host_reg <= 63):
        raise ValueError(f"REG_MAP[{ctx_sel}][{g_reg}] host_reg={host_reg} out of range")
    # Hardware anti-x0-alias invariant (CO-P0-01): fail-closed!
    if zero_sink == 0 and mem_spill == 0 and host_reg == 0:
        raise ValueError(
            f"REG_MAP[{ctx_sel}][{g_reg}] violates CO-P0-01 anti-x0 guard: "
            "host_reg=0 requires zero_sink=true or mem_spill_slot=true"
        )
    return (mem_spill << 7) | (zero_sink << 6) | (host_reg & 0x3F)


FIX_REG_MAP = {
    "ZERO": 0,
    "E8": 40,
    "E9": 41,
    "E10": 42,
    "ARCH_PC": V32_REG_ARCH_PC,
    "TOS_PUSH0": V32_TOS_TOK_PUSH0,
    "TOS_PUSH1": V32_TOS_TOK_PUSH1,
    "TOS_TOP0": V32_TOS_TOK_TOP0,
    "TOS_TOP1": V32_TOS_TOK_TOP1,
    "TOS_TOP2": V32_TOS_TOK_TOP2,
    "TOS_TOP3": V32_TOS_TOK_TOP3,
}


def encode_tpl(spec: Dict[str, Any]) -> Tuple[int, bool]:
    """Encode 64-bit `v32_tpl_word_t` -> (word64, is_fp64_req)."""
    is_dyn = 1 if spec.get("is_dyn_uop", False) else 0
    cls = _resolve_enum(spec.get("cls", spec.get("uop_cls", "ALU")), CLS_MAP, "uop_cls")
    raw_op = spec.get("op", spec.get("uop_op", 0))
    if is_dyn:
        op = _resolve_enum(raw_op, DYN_OP_MAP, "dyn_op")
    elif cls == 0:
        op = _resolve_enum(raw_op, ALU_OP_MAP, "alu_op")
    elif cls == 1:
        op = _resolve_enum(raw_op, BR_OP_MAP, "br_op")
    elif cls == 2:
        op = _resolve_enum(raw_op, MD_OP_MAP, "md_op")
    elif cls == 5:
        op = _resolve_enum(raw_op, SYS_OP_MAP, "sys_op")
    elif cls == 6:
        op = _resolve_enum(raw_op, FP_OP_MAP, "fp_op")
    else:
        op = _int_auto(raw_op)

    rd_src = _resolve_enum(spec.get("rd_src", spec.get("rd_sel", "ZERO")), RD_SRC_MAP, "rd_src")
    rs1_src = _resolve_enum(spec.get("rs1_src", spec.get("rs1_sel", "ZERO")), RS1_SRC_MAP, "rs1_src")
    rs2_src = _resolve_enum(spec.get("rs2_src", spec.get("rs2_sel", "ZERO")), RS2_SRC_MAP, "rs2_src")
    imm_sel = _resolve_enum(spec.get("imm_sel", "ZERO"), IMM_SEL_MAP, "imm_sel")
    dom = _int_auto(spec.get("dom", 0))
    flag_or_tcfg = _int_auto(spec.get("flag_or_tcfg", spec.get("tag_cfg_id", 0)))
    is_fp64_req = 1 if spec.get("is_fp64_req", False) else 0
    wr_aux6 = 1 if spec.get("wr_aux6", False) else 0
    rd_aux6 = 1 if spec.get("rd_aux6", False) else 0
    is_amo = 1 if spec.get("is_amo", False) else 0
    is_linmem = 1 if spec.get("is_linmem", False) else 0
    ztso = 1 if spec.get("ztso", False) else 0
    use_imm = 1 if spec.get("use_imm", False) else 0
    wr_rd = 1 if spec.get("wr_rd", spec.get("has_rd", False)) else 0
    reg_ctx_sel = _int_auto(spec.get("reg_ctx_sel", 0))
    tos_pop_cnt = _int_auto(spec.get("tos_pop_cnt", 0))
    tos_push_cnt = _int_auto(spec.get("tos_push_cnt", 0))
    fix_a = _resolve_enum(spec.get("fix_a", 0), FIX_REG_MAP, "fix_a")
    fix_b = _resolve_enum(spec.get("fix_b", 0), FIX_REG_MAP, "fix_b")

    if "bail_class" in spec:
        fix_imm8 = _resolve_enum(spec["bail_class"], BAIL_CLASS_MAP, "bail_class") & 0x7F
    else:
        raw_imm8 = _int_auto(spec.get("fix_imm8", 0))
        if not (-128 <= raw_imm8 <= 255):
            raise ValueError(f"tpl.fix_imm8={raw_imm8} out of [-128..255]")
        fix_imm8 = raw_imm8 & 0xFF

    raw_msz = spec.get("msz_or_subop", spec.get("msz", spec.get("subop", 0)))
    if isinstance(raw_msz, str) and raw_msz.upper() in TAG_ALU_SUBOP_MAP:
        msz_or_subop = TAG_ALU_SUBOP_MAP[raw_msz.upper()]
    else:
        msz_or_subop = _int_auto(raw_msz)

    for label, v, hi in [
        ("uop_cls", cls, 7), ("uop_op", op, 63),
        ("rd_src", rd_src, 7), ("rs1_src", rs1_src, 7), ("rs2_src", rs2_src, 7),
        ("imm_sel", imm_sel, 7), ("dom", dom, 3), ("flag_or_tcfg", flag_or_tcfg, 3),
        ("reg_ctx_sel", reg_ctx_sel, 1), ("tos_pop_cnt", tos_pop_cnt, 7),
        ("tos_push_cnt", tos_push_cnt, 3), ("fix_a", fix_a, 63),
        ("fix_b", fix_b, 63), ("msz_or_subop", msz_or_subop, 15),
    ]:
        if not (0 <= v <= hi):
            raise ValueError(f"TPL.{label}={v} out of range [0..{hi}]")

    # Enforce I08 invariant: linear memory / dom=2 atomics must declare dom=2
    if is_linmem and dom != 2:
        raise ValueError("TPL with is_linmem=true MUST set dom=2 (I08 invariant)")

    # Mirror `v32_tpl_uses_fp64`: explicit is_fp64_req OR CLS_FP with double-format bit0==0
    uses_fp64 = bool(is_fp64_req) or (cls == CLS_MAP["FP"] and (msz_or_subop & 1) == 0)

    val64 = (
        (cls << 0)
        | (op << 3)
        | (rd_src << 9)
        | (rs1_src << 12)
        | (rs2_src << 15)
        | (imm_sel << 18)
        | (dom << 21)
        | (flag_or_tcfg << 23)
        | (is_fp64_req << 25)
        | (wr_aux6 << 26)
        | (rd_aux6 << 27)
        | (is_amo << 28)
        | (is_linmem << 29)
        | (ztso << 30)
        | (use_imm << 31)
        | (wr_rd << 32)
        | (reg_ctx_sel << 33)
        | (tos_pop_cnt << 34)
        | (tos_push_cnt << 37)
        | (is_dyn << 39)
        | (fix_a << 40)
        | (fix_b << 46)
        | (fix_imm8 << 52)
        | (msz_or_subop << 60)
    )
    return (val64 & 0xFFFFFFFFFFFFFFFF), uses_fp64


def rewrite_tpl_soft_fp64(tpl64: int, hw_has_fp64: bool, opt_soft_fp64_en: bool) -> int:
    """Bit-exact mirror of `mosaic_chimera_v32_pkg::v32_rewrite_tpl_soft_fp64`
    (with tos_pop_cnt=0 so BAILOUT_HELPER flushes intact operands to [guest_sp]).
    """
    is_fp64_req = (tpl64 >> 25) & 1
    uop_cls = tpl64 & 0x7
    msz_b0 = (tpl64 >> 60) & 1
    uses_fp64 = bool(is_fp64_req) or (uop_cls == CLS_MAP["FP"] and msz_b0 == 0)
    if uses_fp64 and (not hw_has_fp64) and opt_soft_fp64_en:
        return (
            (CLS_MAP["SYSTEM"] << 0)
            | (DYN_OP_MAP["BAILOUT_HELPER"] << 3)
            | (1 << 39)  # is_dyn_uop
            | (BAIL_CLASS_MAP["SOFT_FP64"] << 52)
        )
    return tpl64


def encode_tag_cfg(spec: Dict[str, Any]) -> int:
    tag_mode = _resolve_enum(spec.get("tag_mode", "DISABLED"), TAG_MODE_MAP, "tag_mode")
    shift = _int_auto(spec.get("payload_shift", 0))
    w32 = 1 if spec.get("payload_w32", False) else 0
    bail_cls = _resolve_enum(spec.get("bail_class", "TAG_MISS"), BAIL_CLASS_MAP, "bail_class")
    mask16 = _int_auto(spec.get("mask16", 0))
    pat16 = _int_auto(spec.get("pat16", 0))
    refcnt16 = _int_auto(spec.get("refcnt_mask16", 0))
    for label, v, hi in [
        ("tag_mode", tag_mode, 7), ("payload_shift", shift, 31),
        ("bail_class", bail_cls, 127), ("mask16", mask16, 0xFFFF),
        ("pat16", pat16, 0xFFFF), ("refcnt_mask16", refcnt16, 0xFFFF),
    ]:
        if not (0 <= v <= hi):
            raise ValueError(f"TAG_CFG.{label}={v} out of range")
    return (
        (tag_mode << 0)
        | (shift << 3)
        | (w32 << 8)
        | (bail_cls << 9)
        | (mask16 << 16)
        | (pat16 << 32)
        | (refcnt16 << 48)
    ) & 0xFFFFFFFFFFFFFFFF


def encode_obj_cfg(spec: Dict[str, Any]) -> int:
    shape_off = _int_auto(spec.get("shape_ptr_off", 0))
    shape_sz = 1 if spec.get("shape_word_sz", 0) else 0
    prop_base = _int_auto(spec.get("inline_prop_base_off", 0))
    stride_sh = _int_auto(spec.get("prop_stride_shift", 3))
    ptr_tcfg = _int_auto(spec.get("obj_ptr_tag_cfg_id", 0))
    miss_cls = _resolve_enum(spec.get("ic_miss_bail_class", "IC_MISS"), BAIL_CLASS_MAP, "ic_miss_bail_class")
    return (
        ((shape_off & 0x3F) << 0)
        | (shape_sz << 6)
        | ((prop_base & 0x7F) << 7)
        | ((stride_sh & 0x3) << 14)
        | ((ptr_tcfg & 0x3) << 16)
        | ((miss_cls & 0x7F) << 18)
    ) & 0xFFFFFFFFFFFFFFFF


def encode_uop_cnt_or_mode(uop_cnt: int, is_bailout: bool = False) -> int:
    if is_bailout:
        return 7
    if 1 <= uop_cnt <= 6:
        return uop_cnt - 1
    if uop_cnt == 8:
        return 6
    raise ValueError(f"Unsupported uop_cnt={uop_cnt} (valid: 1..6 or 8, or bailout)")


# ---------------------------------------------------------------------------
# Compiler Core
# ---------------------------------------------------------------------------
def compile_pack_v32(
    defn: Dict[str, Any],
    hmac_key: Optional[bytes] = None,
) -> Tuple[bytes, Dict[str, Any]]:
    name = str(defn["name"])
    pack_id = _int_auto(defn["pack_id"])
    if not (0 <= pack_id <= V32_PACK_ID_MAX_VALID):
        raise ValueError(f"[{name}] pack_id {pack_id} out of range 0..{V32_PACK_ID_MAX_VALID}")

    isa_family = str(defn.get("isa_family", name))
    description = str(defn.get("description", ""))
    abi_tag_str = str(defn.get("build_git_and_abi_tag", name.upper()[:16]))
    abi_tag_bytes = abi_tag_str.encode("ascii")[:16].ljust(16, b"\x00")

    sec_key_hex = str(defn.get("sec_key_id", "00" * 16))
    sec_key_bytes = bytes.fromhex(sec_key_hex.replace("0x", "").replace("_", "").zfill(32))[:16]

    isa_class_flags = _encode_bitmask(defn.get("isa_class_flags"), ISA_FLAG_BITS, "isa_class_flags")
    req_profile_flags = _encode_bitmask(defn.get("req_profile_flags"), CAP_FLAG_BITS, "req_profile_flags")
    opt_fallback_flags = _encode_bitmask(defn.get("opt_fallback_flags"), CAP_FLAG_BITS, "opt_fallback_flags")

    if pack_id == V32_PACK_ID_NATIVE and ((req_profile_flags >> 8) & 1) == 0:
        raise ValueError(
            f"[{name}] pack_id=0 (V32_PACK_ID_NATIVE) is only legal for Hook/Errata bundles "
            "(req_profile_flags must set HOOK_PATCH bit 8)"
        )

    # Cross-profile compatibility checks
    nano_compat = ((req_profile_flags & (~V32_CAP_MASK_NANO) & (~opt_fallback_flags)) & 0xFFFFFFFF) == 0
    omni_compat = ((req_profile_flags & (~V32_CAP_MASK_OMNI) & (~opt_fallback_flags)) & 0xFFFFFFFF) == 0
    target_nano = bool(defn.get("supports_nano", nano_compat))
    if target_nano and not nano_compat:
        raise ValueError(
            f"[{name}] declares supports_nano=true but req_profile_flags=0x{req_profile_flags:X} "
            f"exceeds Nano caps 0x{V32_CAP_MASK_NANO:X} without opt_fallback_flags=0x{opt_fallback_flags:X}"
        )
    if not omni_compat:
        raise ValueError(
            f"[{name}] req_profile_flags=0x{req_profile_flags:X} exceeds Omni caps 0x{V32_CAP_MASK_OMNI:X}"
        )

    limits = NANO_LIMITS if target_nano else OMNI_LIMITS
    max_maps = limits["lut_maps"]
    max_cam = limits["cam_entries"]
    max_tpl = limits["tpl_depth"]
    max_hooks = limits["hook_entries"]

    # Section write buckets (each holds tuples (cfg_op, cfg_idx, cfg_data64))
    sec_writes: Dict[int, List[Tuple[int, int, int]]] = {i: [] for i in range(V32_SEC_DIR_ENTRIES)}

    # Template SRAM allocation tracker (strict zero-collision + written verification)
    tpl_owner: Dict[int, str] = {}
    tpl_words: Dict[int, int] = {}
    fp64_tpl_addrs: List[int] = []

    def alloc_tpl(addr: int, tpl64: int, is_fp64: bool, owner: str) -> None:
        if not (0 <= addr < max_tpl):
            raise ValueError(f"[{name}] TPL addr {addr} exceeds profile cap {max_tpl} ({owner})")
        if addr in tpl_owner:
            raise ValueError(f"[{name}] TPL collision at 0x{addr:03X}: {tpl_owner[addr]} vs {owner}")
        tpl_owner[addr] = owner
        tpl_words[addr] = tpl64
        if is_fp64:
            fp64_tpl_addrs.append(addr)

    # Map page bases for Tier-0 direct addressing: eff_tpl = {map_page_base[map_id], tpl_base_lo[6:0]}
    map_page_bases = [_int_auto(x) for x in defn.get("map_tpl_page_base", [0, 1, 2, 3])]
    if len(map_page_bases) != 4 or any(not (0 <= b <= 15) for b in map_page_bases):
        raise ValueError(f"[{name}] map_tpl_page_base must be 4 entries in 0..15")

    # 1. FMT_TBL (`V32_SEC_FMT_TBL`, 0..15)
    fmt_seen = set()
    for i, fspec in enumerate(defn.get("formats", [])):
        fidx = _int_auto(fspec.get("idx", i))
        if not (0 <= fidx < 16):
            raise ValueError(f"[{name}] FMT idx {fidx} out of range 0..15")
        if fidx in fmt_seen:
            raise ValueError(f"[{name}] duplicate FMT idx {fidx}")
        fmt_seen.add(fidx)
        lo64, hi32 = encode_fmt(fspec)
        sec_writes[V32_SEC_FMT_TBL].append((V32_CFG_FMT_LO, fidx, lo64))
        sec_writes[V32_SEC_FMT_TBL].append((V32_CFG_FMT_HI, fidx, hi32))

    # 2. REG_MAP (`V32_SEC_REG_MAP`, 2 ctx x 32 regs)
    regmap_seen = set()
    for rspec in defn.get("reg_map", []):
        ctx_sel = _int_auto(rspec.get("ctx", 0))
        if ctx_sel not in (0, 1):
            raise ValueError(f"[{name}] reg_map ctx {ctx_sel} must be 0 or 1")
        g_list = rspec["g_regs"] if "g_regs" in rspec else [rspec["g_reg"]]
        for raw_g in g_list:
            g = _int_auto(raw_g)
            if not (0 <= g <= 31):
                raise ValueError(f"[{name}] reg_map g_reg {g} out of range 0..31")
            key = (ctx_sel, g)
            if key in regmap_seen:
                raise ValueError(f"[{name}] duplicate reg_map ctx={ctx_sel} g_reg={g}")
            regmap_seen.add(key)
            entry8 = encode_regmap(rspec, ctx_sel, g)
            sec_writes[V32_SEC_REG_MAP].append((V32_CFG_REG_MAP, (ctx_sel << 5) | g, entry8))

    # 3. LEN_LUT + AUX_LEN_TBL + PFX_LUT (`V32_SEC_LEN_AUX_TBL`)
    len_seen = set()
    for lspec in defn.get("len_lut", []):
        m = _int_auto(lspec.get("map", 0))
        if not (0 <= m < max_maps):
            raise ValueError(f"[{name}] len_lut map {m} >= {max_maps}")
        if "opcode_range" in lspec:
            lo_op = _int_auto(lspec["opcode_range"][0])
            hi_op = _int_auto(lspec["opcode_range"][1])
            if not (0 <= lo_op <= hi_op <= 255):
                raise ValueError(f"[{name}] invalid len_lut opcode_range {lspec['opcode_range']}")
            op_list = list(range(lo_op, hi_op + 1))
        elif "opcodes" in lspec:
            op_list = lspec["opcodes"]
        else:
            op_list = [lspec["opcode"]]
        desc8 = encode_len_lut(lspec)
        for raw_op in op_list:
            op = _int_auto(raw_op)
            if not (0 <= op <= 255):
                raise ValueError(f"[{name}] len_lut opcode {op} out of range")
            if (m, op) in len_seen:
                raise ValueError(f"[{name}] duplicate len_lut map={m} op=0x{op:02X}")
            len_seen.add((m, op))
            sec_writes[V32_SEC_LEN_AUX_TBL].append((V32_CFG_LEN_LUT, (m << 8) | op, desc8))

    aux_seen = set()
    for aspec in defn.get("aux_len_tbl", []):
        aidx_list = aspec["indices"] if "indices" in aspec else [aspec["idx"]]
        desc6 = encode_aux_len(aspec)
        for raw_a in aidx_list:
            aidx = _int_auto(raw_a)
            if not (0 <= aidx <= 31):
                raise ValueError(f"[{name}] aux_len_tbl idx {aidx} out of 0..31")
            if aidx in aux_seen:
                raise ValueError(f"[{name}] duplicate aux_len_tbl idx {aidx}")
            aux_seen.add(aidx)
            sec_writes[V32_SEC_LEN_AUX_TBL].append((V32_CFG_AUX_LEN_TBL, aidx, desc6))

    pfx_seen = set()
    for pspec in defn.get("pfx_lut", []):
        b_list = pspec["bytes"] if "bytes" in pspec else [pspec["byte"]]
        desc8 = encode_pfx_lut(pspec)
        for raw_b in b_list:
            b = _int_auto(raw_b)
            if not (0 <= b <= 255):
                raise ValueError(f"[{name}] pfx_lut byte {b} out of range")
            if b in pfx_seen:
                raise ValueError(f"[{name}] duplicate pfx_lut byte 0x{b:02X}")
            pfx_seen.add(b)
            sec_writes[V32_SEC_LEN_AUX_TBL].append((V32_CFG_PFX_LUT, b, desc8))

    # 4. Tier-0 Direct LUT (`V32_SEC_TIER0_LUT`) + template allocation per map
    t0_seen = set()
    next_map_tpl_lo = {m: 0 for m in range(4)}

    for ent in defn.get("tier0", []):
        m = _int_auto(ent.get("map", 0))
        if not (0 <= m < max_maps):
            raise ValueError(f"[{name}] tier0 map {m} >= {max_maps}")
        op_list = ent["opcodes"] if "opcodes" in ent else [ent["opcode"]]
        use_cam = 1 if ent.get("use_tier1_cam", False) else 0
        is_bail = bool(ent.get("bailout", False))
        fmt_id = _int_auto(ent.get("fmt_id", 0))
        if not (0 <= fmt_id <= 15):
            raise ValueError(f"[{name}] tier0 fmt_id {fmt_id} out of range")
        if (not use_cam) and (not is_bail) and (fmt_id not in fmt_seen):
            raise ValueError(f"[{name}] tier0 references unwritten fmt_id {fmt_id} (P0-FE-2)")

        if use_cam:
            uop_mode = 0
            tpl_lo = 0
        elif is_bail:
            uop_mode = 7  # V32_UOP_MODE_BAILOUT
            tpl_lo = _resolve_enum(ent.get("bail_class", "UNMAPPED"), BAIL_CLASS_MAP, "bail_class") & 0x7F
        else:
            tpls = ent["uops"] if "uops" in ent else [ent["tpl"]]
            uop_cnt = len(tpls)
            uop_mode = encode_uop_cnt_or_mode(uop_cnt, is_bailout=False)
            if "tpl_base_lo" in ent:
                tpl_lo = _int_auto(ent["tpl_base_lo"])
            else:
                tpl_lo = next_map_tpl_lo[m]
                if tpl_lo + uop_cnt > 128:
                    raise ValueError(f"[{name}] Tier-0 map {m} 128-entry TPL page exhausted")
                next_map_tpl_lo[m] = tpl_lo + uop_cnt
            base_addr = (map_page_bases[m] << 7) | (tpl_lo & 0x7F)
            for u, tspec in enumerate(tpls):
                if uop_cnt > 1 and u < (uop_cnt - 1):
                    # P0-TOP-6(b): non-final uops must have net ToS delta == 0 (pop == push)
                    # so mid-sequence guard/bailout uops never corrupt the guest operand stack!
                    u_pop = _int_auto(tspec.get("tos_pop_cnt", 0))
                    u_push = _int_auto(tspec.get("tos_push_cnt", 0))
                    if u_pop != u_push:
                        raise ValueError(
                            f"[{name}] T0[m{m}:0x{_int_auto(op_list[0]):02X}].u{u}: "
                            f"non-final uop has destructive ToS delta (pop={u_pop}, push={u_push}); "
                            "must be net-0 (pop==push) until final uop (P0-TOP-6b)"
                        )
                w64, is_fp64 = encode_tpl(tspec)
                alloc_tpl(base_addr + u, w64, is_fp64, f"T0[m{m}:0x{_int_auto(op_list[0]):02X}].u{u}")

        t0_word16 = (
            (1 << 15)  # valid
            | (use_cam << 14)
            | ((uop_mode & 0x7) << 11)
            | ((fmt_id & 0xF) << 7)
            | (tpl_lo & 0x7F)
        )
        for raw_op in op_list:
            op = _int_auto(raw_op)
            if not (0 <= op <= 255):
                raise ValueError(f"[{name}] tier0 opcode 0x{op:X} out of range")
            if (m, op) in t0_seen:
                raise ValueError(f"[{name}] duplicate tier0 map={m} op=0x{op:02X}")
            t0_seen.add((m, op))
            sec_writes[V32_SEC_TIER0_LUT].append((V32_CFG_TIER0_LUT, (m << 8) | op, t0_word16))

    # 5. Tier-1 Priority CAM (`V32_SEC_TIER1_CAM`) -- allocate TPL slots from top downward
    cam_seen = set()
    next_cam_tpl = max_tpl - 1

    def alloc_top_block(uop_cnt: int, owner: str) -> int:
        nonlocal next_cam_tpl
        cand = next_cam_tpl - uop_cnt + 1
        while cand >= 0:
            if all((cand + u) not in tpl_owner for u in range(uop_cnt)):
                next_cam_tpl = cand - 1
                return cand
            cand -= 1
        raise ValueError(f"[{name}] TPL_SRAM ({max_tpl}) exhausted allocating {owner}")

    for i, cent in enumerate(defn.get("tier1_cam", [])):
        cidx = _int_auto(cent.get("idx", i))
        if not (0 <= cidx < max_cam):
            raise ValueError(f"[{name}] Tier-1 CAM idx {cidx} >= {max_cam}")
        if cidx in cam_seen:
            raise ValueError(f"[{name}] duplicate Tier-1 CAM idx {cidx}")
        cam_seen.add(cidx)

        mask40 = _int_auto(cent["mask"])
        match40 = _int_auto(cent["match"])
        if not (0 <= mask40 <= 0xFFFFFFFFFF and 0 <= match40 <= 0xFFFFFFFFFF):
            raise ValueError(f"[{name}] Tier-1 CAM[{cidx}] 40b mask/match out of range")
        if (match40 & ~mask40) != 0:
            raise ValueError(f"[{name}] Tier-1 CAM[{cidx}] match has 1-bits outside mask")

        fmt_id = _int_auto(cent.get("fmt_id", 0))
        is_bail = bool(cent.get("bailout", False))
        if (not is_bail) and (fmt_id not in fmt_seen):
            raise ValueError(f"[{name}] Tier-1 CAM[{cidx}] references unwritten fmt_id {fmt_id} (P0-FE-2)")
        if is_bail:
            uop_mode = 7
            base_addr = _resolve_enum(cent.get("bail_class", "UNMAPPED"), BAIL_CLASS_MAP, "bail_class") & 0x7F
        else:
            tpls = cent["uops"] if "uops" in cent else [cent["tpl"]]
            uop_cnt = len(tpls)
            uop_mode = encode_uop_cnt_or_mode(uop_cnt, is_bailout=False)
            base_addr = _int_auto(cent["tpl_addr"]) if "tpl_addr" in cent else alloc_top_block(uop_cnt, f"CAM[{cidx}]")
            for u, tspec in enumerate(tpls):
                if uop_cnt > 1 and u < (uop_cnt - 1):
                    u_pop = _int_auto(tspec.get("tos_pop_cnt", 0))
                    u_push = _int_auto(tspec.get("tos_push_cnt", 0))
                    if u_pop != u_push:
                        raise ValueError(
                            f"[{name}] CAM[{cidx}].u{u}: non-final uop has destructive ToS delta "
                            f"(pop={u_pop}, push={u_push}; P0-TOP-6b)"
                        )
                w64, is_fp64 = encode_tpl(tspec)
                alloc_tpl(base_addr + u, w64, is_fp64, f"CAM[{cidx}].u{u}")

        # Exact `mosaic_chimera_d1_d2_pipe_v32.sv:156-161` bit positions!
        cam_lo = (
            (mask40 & 0xFFFFFFFFFF)
            | ((fmt_id & 0xF) << 46)
            | ((uop_mode & 0x7) << 50)
            | ((base_addr & 0x7FF) << 53)
        )
        cam_hi = (match40 & 0xFFFFFFFFFF) | (1 << 63)  # valid=1
        sec_writes[V32_SEC_TIER1_CAM].append((V32_CFG_TIER1_CAM_LO, cidx, cam_lo))
        sec_writes[V32_SEC_TIER1_CAM].append((V32_CFG_TIER1_CAM_HI, cidx, cam_hi))

    # 6. Slot-0 Post-Silicon Errata & Extension Hooks (`V32_SEC_HOOK_HELPER`)
    hook_seen = set()
    for i, hspec in enumerate(defn.get("hooks", [])):
        hidx = _int_auto(hspec.get("idx", i))
        if not (0 <= hidx < max_hooks):
            raise ValueError(f"[{name}] Hook idx {hidx} >= {max_hooks}")
        if hidx in hook_seen:
            raise ValueError(f"[{name}] duplicate Hook idx {hidx}")
        hook_seen.add(hidx)

        mask32 = _int_auto(hspec["mask"])
        match32 = _int_auto(hspec["match"])
        if not (0 <= mask32 <= 0xFFFFFFFF and 0 <= match32 <= 0xFFFFFFFF):
            raise ValueError(f"[{name}] Hook[{hidx}] mask/match out of uint32 range")
        if (match32 & ~mask32) != 0:
            raise ValueError(f"[{name}] Hook[{hidx}] match has 1-bits outside mask")

        action = _resolve_enum(hspec["action"], HOOK_ACT_MAP, "hook.action")
        if action not in (1, 2):
            raise ValueError(f"[{name}] Hook[{hidx}] action must be INLINE_UCODE(1) or MILLI_TRAP(2)")

        priv_mask = _int_auto(hspec.get("priv_mask", 0xB))  # M(3)+S(1)+U(0), bit 2 MUST be 0!
        if (priv_mask & 0x4) != 0 or not (0 <= priv_mask <= 0xF):
            raise ValueError(f"[{name}] Hook[{hidx}] invalid priv_mask=0x{priv_mask:X} (bit 2 reserved must be 0)")
        mode_mask = _int_auto(hspec.get("mode_mask", 0x1))  # [0]=Native Slot-0, [1]=Guest
        if not (1 <= mode_mask <= 3):
            raise ValueError(f"[{name}] Hook[{hidx}] mode_mask={mode_mask} out of 1..3")

        pc_guard_en = 1 if hspec.get("pc_guard_en", False) else 0
        pc_lo = _int_auto(hspec.get("pc_lo", 0))
        pc_hi = _int_auto(hspec.get("pc_hi", 0xFFFFFFFFFFFFFFFF))
        if pc_guard_en and pc_lo > pc_hi:
            raise ValueError(f"[{name}] Hook[{hidx}] pc_lo > pc_hi")

        milli_pc = _int_auto(hspec.get("milli_target_pc", 0))
        tpl_base = 0
        uop_cnt_m1 = 0

        if action == 1:  # ACT_INLINE_UCODE
            tpls = hspec.get("uops", [])
            if not (1 <= len(tpls) <= 8):
                raise ValueError(f"[{name}] Hook[{hidx}] ACT_INLINE_UCODE requires 1..8 uops")
            uop_cnt_m1 = len(tpls) - 1
            tpl_base = _int_auto(hspec["tpl_base"]) if "tpl_base" in hspec else alloc_top_block(len(tpls), f"HOOK[{hidx}]")
            if tpl_base + len(tpls) > max_tpl:
                raise ValueError(f"[{name}] Hook[{hidx}] TPL range wraps profile TPL_DEPTH={max_tpl}")
            for u, tspec in enumerate(tpls):
                w64, is_fp64 = encode_tpl(tspec)
                if pack_id == V32_PACK_ID_NATIVE:
                    # P0-PK-4 guard: native RV64 errata hooks must never clobber live x1..x31 via FIX_A/FIX_B!
                    rd_src_v = (w64 >> 9) & 0x7
                    wr_rd_v = (w64 >> 32) & 0x1
                    fix_a_v = (w64 >> 40) & 0x3F
                    fix_b_v = (w64 >> 46) & 0x3F
                    if wr_rd_v and rd_src_v == 3 and (1 <= fix_a_v <= 31):
                        raise ValueError(
                            f"[{name}] HOOK[{hidx}].u{u} writes architectural native GPR x{fix_a_v} via FIX_A "
                            "(P0-PK-4: use transient micro-scratch slots 32..47 such as e8=40/e9=41!)"
                        )
                    if wr_rd_v and rd_src_v == 5 and (1 <= fix_b_v <= 31):
                        raise ValueError(
                            f"[{name}] HOOK[{hidx}].u{u} writes architectural native GPR x{fix_b_v} via FIX_B "
                            "(P0-PK-4: use transient micro-scratch slots 32..47 such as e8=40/e9=41!)"
                        )
                alloc_tpl(tpl_base + u, w64, is_fp64, f"HOOK[{hidx}].u{u}")

        ctrl_word = (
            ((priv_mask & 0xF) << 0)
            | ((mode_mask & 0x3) << 4)
            | ((tpl_base & 0x7FF) << 6)
            | ((uop_cnt_m1 & 0x7) << 17)
            | ((action & 0x3) << 20)
            | (pc_guard_en << 22)
            | (1 << 23)  # valid=1
            | ((milli_pc & 0xFFFFFFFF) << 32)
        )
        # Emit ALL 5 hook words with HOOK_CTRL LAST (P0-A3 complete-write safety!)
        sec_writes[V32_SEC_HOOK_HELPER].append((V32_CFG_HOOK_LO, hidx, mask32 | (match32 << 32)))
        sec_writes[V32_SEC_HOOK_HELPER].append((V32_CFG_HOOK_PC_LO, hidx, pc_lo))
        sec_writes[V32_SEC_HOOK_HELPER].append((V32_CFG_HOOK_PC_HI, hidx, pc_hi))
        sec_writes[V32_SEC_HOOK_HELPER].append((V32_CFG_HOOK_MILLI, hidx, milli_pc))
        sec_writes[V32_SEC_HOOK_HELPER].append((V32_CFG_HOOK_CTRL, hidx, ctrl_word))

    # Cross-check FP64 fallback consistency (P0-A2)
    soft_fp64_opt = bool((opt_fallback_flags >> 2) & 1)
    if fp64_tpl_addrs and target_nano and not soft_fp64_opt:
        raise ValueError(
            f"[{name}] contains {len(fp64_tpl_addrs)} is_fp64_req templates and supports_nano=true, "
            "but opt_fallback_flags.SOFT_FP64_BAILOUT is NOT set!"
        )

    # 7. Emit sorted TPL_SRAM writes (`V32_SEC_TPL_CODE`)
    for addr in sorted(tpl_words.keys()):
        sec_writes[V32_SEC_TPL_CODE].append((V32_CFG_TPL_SRAM, addr, tpl_words[addr]))

    # 8. TAG_IC_CFG + Mode/Map/Helper/SP/Milli CSRs (`V32_SEC_TAG_IC_CFG`)
    tag_cfgs = defn.get("tag_cfgs", [])
    if len(tag_cfgs) > 4:
        raise ValueError(f"[{name}] tag_cfgs count {len(tag_cfgs)} > 4")
    for i, tspec in enumerate(tag_cfgs):
        tidx = _int_auto(tspec.get("idx", i))
        if not (0 <= tidx <= 3):
            raise ValueError(f"[{name}] tag_cfg idx {tidx} out of 0..3")
        sec_writes[V32_SEC_TAG_IC_CFG].append((V32_CFG_TAG_IC_CSR, tidx, encode_tag_cfg(tspec)))

    if "obj_cfg" in defn:
        sec_writes[V32_SEC_TAG_IC_CFG].append(
            (V32_CFG_TAG_IC_CSR, V32_TIC_OBJ_CFG, encode_obj_cfg(defn["obj_cfg"]))
        )
    if "helper_base" in defn:
        sec_writes[V32_SEC_TAG_IC_CFG].append(
            (V32_CFG_TAG_IC_CSR, V32_TIC_HELPER_BASE, _int_auto(defn["helper_base"]))
        )
    if "sp_bound" in defn:
        sec_writes[V32_SEC_TAG_IC_CFG].append(
            (V32_CFG_TAG_IC_CSR, V32_TIC_SP_BOUND, _int_auto(defn["sp_bound"]))
        )
    if "milli_base" in defn:
        sec_writes[V32_SEC_TAG_IC_CFG].append(
            (V32_CFG_TAG_IC_CSR, V32_TIC_MILLI_BASE, _int_auto(defn["milli_base"]))
        )

    # Mode definition word strictly matching `v32_mode_def_t` (`mosaic_chimera_v32_pkg.sv:263-276`):
    # [2:0]   aux2_disp4_code
    # [10:3]  map_key_boff[3:0][1:0]  ({map3[1:0], map2[1:0], map1[1:0], map0[1:0]})
    # [11]    varint_msb_default
    # [13:12] bndry_mode
    # [14]    endian_swap
    # [15]    has_delay_slot
    # [16]    tos_en
    # [17]    ic_en
    # [18]    dyn_bailout_en
    # [24:19] guest_sp_reg (default 2)
    # [30:25] guest_fp_reg (default 8)
    mcfg = defn.get("mode_cfg", {})
    bndry_mode = _resolve_enum(mcfg.get("bndry_mode", "VAR_LUT"), BNDRY_MODE_MAP, "bndry_mode")
    endian_swap = 1 if mcfg.get("endian_swap", False) else 0
    has_delay_slot = 1 if mcfg.get("has_delay_slot", False) else 0
    varint_msb = 1 if mcfg.get("varint_msb_default", False) else 0
    aux2_code = _int_auto(mcfg.get("aux2_disp4_code", 5))
    key_boffs = [_int_auto(x) for x in mcfg.get("map_key_boff", [0, 0, 0, 0])]
    if len(key_boffs) != 4 or any(not (0 <= k <= 3) for k in key_boffs):
        raise ValueError(f"[{name}] map_key_boff must be 4 entries in 0..3")
    guest_sp_reg = _int_auto(mcfg.get("guest_sp_reg", 2))
    guest_fp_reg = _int_auto(mcfg.get("guest_fp_reg", 8))
    cam_hi_byte4_en = 1 if mcfg.get("cam_hi_byte4_en", False) else 0
    if not (0 <= guest_sp_reg <= 63 and 0 <= guest_fp_reg <= 63):
        raise ValueError(f"[{name}] guest_sp_reg/guest_fp_reg out of range")
    mode_def_val = (
        ((aux2_code & 0x7) << 0)
        | ((key_boffs[0] & 0x3) << 3)
        | ((key_boffs[1] & 0x3) << 5)
        | ((key_boffs[2] & 0x3) << 7)
        | ((key_boffs[3] & 0x3) << 9)
        | (varint_msb << 11)
        | ((bndry_mode & 0x3) << 12)
        | (endian_swap << 14)
        | (has_delay_slot << 15)
        | ((1 if mcfg.get("tos_en", False) else 0) << 16)
        | ((1 if mcfg.get("ic_en", False) else 0) << 17)
        | ((1 if mcfg.get("dyn_bailout_en", False) else 0) << 18)
        | ((guest_sp_reg & 0x3F) << 19)
        | ((guest_fp_reg & 0x3F) << 25)
        | (cam_hi_byte4_en << 31)
    )
    sec_writes[V32_SEC_TAG_IC_CFG].append((V32_CFG_TAG_IC_CSR, V32_TIC_MODE_DEF, mode_def_val))

    map_base_val = (
        (map_page_bases[0] & 0xF)
        | ((map_page_bases[1] & 0xF) << 4)
        | ((map_page_bases[2] & 0xF) << 8)
        | ((map_page_bases[3] & 0xF) << 12)
    )
    sec_writes[V32_SEC_TAG_IC_CFG].append((V32_CFG_TAG_IC_CSR, V32_TIC_MAP_TPL_BASE, map_base_val))

    # Assemble deterministic Section Directory + Section Payloads (in canonical write order!)
    # Emit TPL_CODE before TIER0_LUT/TIER1_CAM/HOOK_HELPER in execution order?
    # Wait: hardware accepts cfg writes in any section order while STAGED (validates on VALIDATE!).
    # Keeping section IDs 0..7 in ascending order makes the binary layout 100% canonical.
    all_cfg_writes: List[Tuple[int, int, int]] = []
    sec_dir_bytes = bytearray()
    sec_payload_bytes = bytearray()
    cur_off = V32_HDR_BYTES + V32_SEC_DIR_BYTES  # 0xC0

    for sid in range(V32_SEC_DIR_ENTRIES):
        recs = sec_writes[sid]
        sec_len = len(recs) * V32_CFG_REC_BYTES
        sec_dir_bytes.extend(struct.pack("<IIII", sid, cur_off, sec_len, len(recs)))
        for op, idx, data64 in recs:
            sec_payload_bytes.extend(
                struct.pack("<BBHIQ", op & 0xFF, 0, idx & 0xFFFF, 0, data64 & 0xFFFFFFFFFFFFFFFF)
            )
            all_cfg_writes.append((op, idx, data64))
        cur_off += sec_len

    # Total payload bytes hashed by hardware stream: 64B header + 10B * cfg_write_count
    # Wait: store exact file payload_byte_len = 64 + 128 + 16*N (everything before 64B sig trailer),
    # and verify both hw_cfg_count = (payload_byte_len - 192) / 16 and exact hardware CRC-32C!
    payload_byte_len = V32_HDR_BYTES + V32_SEC_DIR_BYTES + len(sec_payload_bytes)
    assert payload_byte_len == cur_off and (payload_byte_len % 8 == 0)

    hdr_60b = struct.pack(
        "<IHBBIIII16s16sI",
        V32_PACK_MAGIC,
        V32_SCHEMA_VER,
        pack_id,
        isa_class_flags,
        req_profile_flags,
        opt_fallback_flags,
        V32_HDR_BYTES,       # section_dir_off = 0x40
        payload_byte_len,    # bytes before 64B signature trailer
        abi_tag_bytes,
        sec_key_bytes,
        0,                   # reserved_zero MUST be 0
    )
    assert len(hdr_60b) == 60

    hw_crc32c = calc_hw_stream_crc32c(hdr_60b, all_cfg_writes)
    header_64b = hdr_60b + struct.pack("<I", hw_crc32c)
    assert len(header_64b) == V32_HDR_BYTES

    body = header_64b + bytes(sec_dir_bytes) + bytes(sec_payload_bytes)
    if sec_key_bytes != (b"\x00" * 16):
        key = hmac_key if hmac_key is not None else b"MOSAICRV_V32_DEV_TRUST_ANCHOR_V1"
        sig_lo = hmac.new(key, body, hashlib.sha256).digest()
        sig_hi = hashlib.sha256(sig_lo + sec_key_bytes).digest()
        sig_trailer = sig_lo + sig_hi
    else:
        sig_trailer = b"\x00" * V32_SIG_TRAILER_BYTES
    assert len(sig_trailer) == V32_SIG_TRAILER_BYTES

    blob = body + sig_trailer
    sha256_hex = hashlib.sha256(blob).hexdigest()

    meta = {
        "name": name,
        "pack_id": pack_id,
        "isa_family": isa_family,
        "description": description,
        "abi_tag": abi_tag_str,
        "size_bytes": len(blob),
        "payload_byte_len": payload_byte_len,
        "crc32c": f"0x{hw_crc32c:08X}",
        "crc32c_u32": hw_crc32c,
        "sha256": sha256_hex,
        "signed_manifest": sec_key_bytes != (b"\x00" * 16),
        "isa_class_flags": f"0x{isa_class_flags:02X}",
        "req_profile_flags": f"0x{req_profile_flags:08X}",
        "opt_fallback_flags": f"0x{opt_fallback_flags:08X}",
        "profiles": {
            "nano_v32_compatible": nano_compat,
            "omni_v32_compatible": omni_compat,
            "soft_fp64_bailout_en": soft_fp64_opt,
            "fp64_templates_rewritten_on_nano": len(fp64_tpl_addrs) if (nano_compat and soft_fp64_opt) else 0,
        },
        "utilization": {
            "tier0_used": len(t0_seen),
            "tier1_cam_used": len(cam_seen),
            "tier1_cam_cap_nano": NANO_LIMITS["cam_entries"],
            "tier1_cam_cap_omni": OMNI_LIMITS["cam_entries"],
            "fmt_used": len(fmt_seen),
            "fmt_cap": 16,
            "regmap_used": len(regmap_seen),
            "len_lut_used": len(len_seen),
            "aux_len_used": len(aux_seen),
            "pfx_lut_used": len(pfx_seen),
            "tpl_used": len(tpl_words),
            "tpl_cap_nano": NANO_LIMITS["tpl_depth"],
            "tpl_cap_omni": OMNI_LIMITS["tpl_depth"],
            "hook_used": len(hook_seen),
            "hook_cap_nano": NANO_LIMITS["hook_entries"],
            "hook_cap_omni": OMNI_LIMITS["hook_entries"],
            "cfg_write_count": len(all_cfg_writes),
        },
    }
    return blob, meta


# ---------------------------------------------------------------------------
# Binary Parser, Verifier (`--verify`), and Disassembler (`--disasm`)
# ---------------------------------------------------------------------------
def parse_cp32(blob: bytes) -> Dict[str, Any]:
    if len(blob) < V32_HDR_BYTES + V32_SEC_DIR_BYTES + V32_SIG_TRAILER_BYTES:
        raise ValueError(f"blob too small ({len(blob)}B)")
    if len(blob) % 8 != 0:
        raise ValueError(f"blob size {len(blob)}B not 8-byte aligned")

    (
        magic, schema_ver, pack_id, isa_flags, req_caps, opt_caps,
        sec_dir_off, payload_len, abi_raw, sec_key_raw, rsvd_zero, stored_crc,
    ) = struct.unpack_from("<IHBBIIII16s16sII", blob, 0)

    if magic != V32_PACK_MAGIC:
        raise ValueError(f"bad magic 0x{magic:08X} (expected 0x{V32_PACK_MAGIC:08X})")
    if schema_ver != V32_SCHEMA_VER:
        raise ValueError(f"bad schema_ver 0x{schema_ver:04X} (expected 0x{V32_SCHEMA_VER:04X})")
    if pack_id > V32_PACK_ID_MAX_VALID:
        raise ValueError(f"reserved pack_id 0x{pack_id:02X}")
    if sec_dir_off != V32_HDR_BYTES:
        raise ValueError(f"unexpected section_dir_off 0x{sec_dir_off:X}")
    if rsvd_zero != 0:
        raise ValueError(f"reserved_zero non-zero: 0x{rsvd_zero:08X}")
    if payload_len + V32_SIG_TRAILER_BYTES != len(blob):
        raise ValueError(f"payload_byte_len={payload_len} + 64 != blob_len={len(blob)}")

    sections: List[Dict[str, Any]] = []
    all_cfg_writes: List[Tuple[int, int, int]] = []
    exp_off = V32_HDR_BYTES + V32_SEC_DIR_BYTES

    for i in range(V32_SEC_DIR_ENTRIES):
        sid, boff, blen, cnt = struct.unpack_from(
            "<IIII", blob, sec_dir_off + i * V32_SEC_DIR_ENTRY_BYTES
        )
        if sid != i:
            raise ValueError(f"section dir[{i}] has mismatched sec_id={sid}")
        if boff != exp_off:
            raise ValueError(f"section[{i}] offset 0x{boff:X} != expected 0x{exp_off:X}")
        if blen != cnt * V32_CFG_REC_BYTES:
            raise ValueError(f"section[{i}] byte_len={blen} != {cnt}*16")
        recs: List[Tuple[int, int, int]] = []
        for k in range(cnt):
            op, pad0, idx, pad1, data64 = struct.unpack_from(
                "<BBHIQ", blob, boff + k * V32_CFG_REC_BYTES
            )
            if pad0 != 0 or pad1 != 0:
                raise ValueError(f"section[{i}] rec[{k}] non-zero padding")
            if op not in CFG_OP_NAMES or op == V32_CFG_HDR_WORD:
                raise ValueError(f"section[{i}] rec[{k}] invalid cfg op {op}")
            recs.append((op, idx, data64))
            all_cfg_writes.append((op, idx, data64))
        sections.append({"id": sid, "name": SEC_NAMES[sid], "offset": boff, "len": blen, "records": recs})
        exp_off += blen

    if exp_off != payload_len:
        raise ValueError(f"section end 0x{exp_off:X} != payload_byte_len 0x{payload_len:X}")

    return {
        "magic": magic,
        "schema_ver": schema_ver,
        "pack_id": pack_id,
        "isa_class_flags": isa_flags,
        "req_profile_flags": req_caps,
        "opt_fallback_flags": opt_caps,
        "section_dir_off": sec_dir_off,
        "payload_byte_len": payload_len,
        "abi_tag": abi_raw.rstrip(b"\x00").decode("ascii", errors="replace"),
        "sec_key_id": sec_key_raw.hex(),
        "crc32c": stored_crc,
        "hdr_60b": blob[:60],
        "sections": sections,
        "cfg_writes": all_cfg_writes,
        "sig_trailer": blob[payload_len:],
    }


def verify_cp32(blob: bytes, label: str = "") -> Tuple[bool, str]:
    try:
        parsed = parse_cp32(blob)
    except Exception as exc:
        return False, f"{label}: parse error: {exc}"

    stored_crc = parsed["crc32c"]
    calc_crc = calc_hw_stream_crc32c(parsed["hdr_60b"], parsed["cfg_writes"])
    if calc_crc != stored_crc:
        return False, f"{label}: CRC-32C mismatch stored=0x{stored_crc:08X} calc=0x{calc_crc:08X}"

    # 1-bit tamper check on header
    hdr_tampered = bytearray(parsed["hdr_60b"])
    hdr_tampered[6] ^= 0x01
    if calc_hw_stream_crc32c(bytes(hdr_tampered), parsed["cfg_writes"]) == stored_crc:
        return False, f"{label}: header 1-bit tamper did not alter CRC-32C"

    # 1-bit tamper check on last payload cfg write
    if parsed["cfg_writes"]:
        op, idx, d64 = parsed["cfg_writes"][-1]
        tampered_writes = list(parsed["cfg_writes"][:-1]) + [(op, idx, d64 ^ 1)]
        if calc_hw_stream_crc32c(parsed["hdr_60b"], tampered_writes) == stored_crc:
            return False, f"{label}: payload 1-bit tamper did not alter CRC-32C"

    # Semantic cross-checks on decoded records (anti-x0 REG_MAP, complete hooks, written TPLs)
    tpl_written = set()
    hook_words: Dict[int, set] = {}
    hook_ctrl_data: Dict[int, int] = {}

    for op, idx, data64 in parsed["cfg_writes"]:
        if op == V32_CFG_REG_MAP:
            zero_sink = (data64 >> 6) & 1
            mem_spill = (data64 >> 7) & 1
            host_reg = data64 & 0x3F
            if zero_sink == 0 and mem_spill == 0 and host_reg == 0:
                return False, f"{label}: REG_MAP idx={idx} aliases host x0 without zero_sink"
        elif op == V32_CFG_TPL_SRAM:
            if idx in tpl_written:
                return False, f"{label}: duplicate TPL_SRAM write at 0x{idx:03X}"
            tpl_written.add(idx)
        elif op in (V32_CFG_HOOK_LO, V32_CFG_HOOK_PC_LO, V32_CFG_HOOK_PC_HI, V32_CFG_HOOK_MILLI, V32_CFG_HOOK_CTRL):
            hook_words.setdefault(idx, set()).add(op)
            if op == V32_CFG_HOOK_CTRL:
                hook_ctrl_data[idx] = data64

    req_hook_ops = {V32_CFG_HOOK_LO, V32_CFG_HOOK_PC_LO, V32_CFG_HOOK_PC_HI, V32_CFG_HOOK_MILLI, V32_CFG_HOOK_CTRL}
    for hidx, ops in hook_words.items():
        if ops != req_hook_ops:
            return False, f"{label}: Hook[{hidx}] partial write set {sorted(ops)} (P0-A3 violation)"
        ctrl = hook_ctrl_data[hidx]
        priv_mask = ctrl & 0xF
        if priv_mask & 0x4:
            return False, f"{label}: Hook[{hidx}] reserved priv_mask bit 2 set"
        action = (ctrl >> 20) & 0x3
        if action == 1:  # ACT_INLINE_UCODE
            tpl_base = (ctrl >> 6) & 0x7FF
            uop_cnt = ((ctrl >> 17) & 0x7) + 1
            for u in range(uop_cnt):
                if (tpl_base + u) not in tpl_written:
                    return False, f"{label}: Hook[{hidx}] references unwritten TPL 0x{tpl_base + u:03X}"

    return True, (
        f"OK ({label} id={parsed['pack_id']} {len(blob)}B "
        f"cfg={len(parsed['cfg_writes'])} crc32c=0x{stored_crc:08X})"
    )


def disassemble_cp32(blob: bytes, title: str = "") -> str:
    p = parse_cp32(blob)
    nano_ok = ((p["req_profile_flags"] & (~V32_CAP_MASK_NANO) & (~p["opt_fallback_flags"])) & 0xFFFFFFFF) == 0
    omni_ok = ((p["req_profile_flags"] & (~V32_CAP_MASK_OMNI) & (~p["opt_fallback_flags"])) & 0xFFFFFFFF) == 0
    soft_fp64 = bool((p["opt_fallback_flags"] >> 2) & 1)

    lines = [
        f"=== Chimera Pack v3.2 Disassembly: {title or p['abi_tag']} ===",
        f"  Magic=CP32 (0x{p['magic']:08X})  Schema=v{p['schema_ver'] >> 8}.{p['schema_ver'] & 0xFF}  "
        f"PackID={p['pack_id']}  ABI='{p['abi_tag']}'",
        f"  Size={len(blob)}B (payload={p['payload_byte_len']}B + 64B trailer)  HW-CRC32C=0x{p['crc32c']:08X}",
        f"  ISAFlags=0x{p['isa_class_flags']:02X}  ReqCaps=0x{p['req_profile_flags']:08X}  "
        f"OptFallback=0x{p['opt_fallback_flags']:08X}  NanoOK={nano_ok}  OmniOK={omni_ok}  SoftFP64={soft_fp64}",
        "  Section Directory:",
    ]
    for sec in p["sections"]:
        lines.append(
            f"    [{sec['id']}] {sec['name']:<12s} off=0x{sec['offset']:04X} "
            f"len={sec['len']:5d}B recs={len(sec['records'])}"
        )

    # Summarize key tables concisely
    fp64_rewrites = 0
    for sec in p["sections"]:
        if not sec["records"]:
            continue
        if sec["id"] == V32_SEC_TPL_CODE:
            for _, addr, w64 in sec["records"]:
                if (w64 >> 25) & 1:
                    fp64_rewrites += 1
        elif sec["id"] == V32_SEC_HOOK_HELPER:
            lines.append("  Slot-0 Post-Silicon Hooks:")
            for op, hidx, d64 in sec["records"]:
                if op == V32_CFG_HOOK_CTRL:
                    act = (d64 >> 20) & 0x3
                    act_s = {1: "ACT_INLINE_UCODE", 2: "ACT_MILLI_TRAP"}.get(act, f"ACT_{act}")
                    pm = d64 & 0xF
                    mm = (d64 >> 4) & 0x3
                    tbase = (d64 >> 6) & 0x7FF
                    ucnt = ((d64 >> 17) & 0x7) + 1
                    pcg = (d64 >> 22) & 1
                    lines.append(
                        f"    Hook[{hidx:02d}] {act_s:<16s} priv=0x{pm:X} mode=0x{mm:X} "
                        f"tpl=0x{tbase:03X} uops={ucnt} pc_guard={pcg}"
                    )
        elif sec["id"] == V32_SEC_TAG_IC_CFG:
            lines.append("  Tag/IC/Mode CSRs:")
            for _, tidx, d64 in sec["records"]:
                lines.append(f"    TIC[{tidx}] = 0x{d64:016X}")

    if fp64_rewrites:
        lines.append(
            f"  Cross-Profile Soft-FP64: {fp64_rewrites} template(s) flagged is_fp64_req=1 "
            f"(HW FP64 on Omni; auto-rewritten to V32_BAIL_SOFT_FP64 on Nano)"
        )
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Output Generators (`.hex` + `packs_v32_bundle.h`)
# ---------------------------------------------------------------------------
def emit_hex64(out_path: Path, blob: bytes) -> None:
    assert len(blob) % 8 == 0
    lines = []
    for off in range(0, len(blob), 8):
        (w64,) = struct.unpack_from("<Q", blob, off)
        lines.append(f"{w64:016X}")
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def emit_c_header(out_path: Path, compiled: List[Tuple[Dict[str, Any], bytes]]) -> None:
    lines: List[str] = [
        "/* SPDX-License-Identifier: Apache-2.0 */",
        "/* AUTO-GENERATED by sw/packs_v32/pack_v32_compiler.py -- DO NOT EDIT BY HAND */",
        "#ifndef MOSAIC_CHIMERA_V32_PACKS_BUNDLE_H_",
        "#define MOSAIC_CHIMERA_V32_PACKS_BUNDLE_H_",
        "",
        "#include <stdint.h>",
        "#include <stddef.h>",
        "",
        f"#define PACK_V32_MAGIC_U32            0x{V32_PACK_MAGIC:08X}U",
        f"#define PACK_V32_SCHEMA_VER_U16       0x{V32_SCHEMA_VER:04X}U",
        f"#define PACK_V32_HDR_BYTES_U32        {V32_HDR_BYTES}U",
        f"#define PACK_V32_SEC_DIR_ENTRIES_U32  {V32_SEC_DIR_ENTRIES}U",
        f"#define PACK_V32_SEC_DIR_BYTES_U32    {V32_SEC_DIR_BYTES}U",
        f"#define PACK_V32_SIG_TRAILER_U32      {V32_SIG_TRAILER_BYTES}U",
        f"#define PACK_V32_CAP_MASK_NANO_U32    0x{V32_CAP_MASK_NANO:08X}U",
        f"#define PACK_V32_CAP_MASK_OMNI_U32    0x{V32_CAP_MASK_OMNI:08X}U",
        f"#define PACK_V32_COUNT                {len(compiled)}U",
        "",
        "/* v32_cfg_op_e matching rtl/core/chimera/mosaic_chimera_v32_pkg.sv */",
        "#define V32_CFG_HDR_WORD_U8           0U",
        "#define V32_CFG_TIER0_LUT_U8          1U",
        "#define V32_CFG_TIER1_CAM_LO_U8       2U",
        "#define V32_CFG_TIER1_CAM_HI_U8       3U",
        "#define V32_CFG_FMT_LO_U8             4U",
        "#define V32_CFG_FMT_HI_U8             5U",
        "#define V32_CFG_REG_MAP_U8            6U",
        "#define V32_CFG_LEN_LUT_U8            7U",
        "#define V32_CFG_AUX_LEN_TBL_U8        8U",
        "#define V32_CFG_PFX_LUT_U8            9U",
        "#define V32_CFG_TPL_SRAM_U8           10U",
        "#define V32_CFG_TAG_IC_CSR_U8         11U",
        "#define V32_CFG_HOOK_LO_U8            12U",
        "#define V32_CFG_HOOK_PC_LO_U8         13U",
        "#define V32_CFG_HOOK_PC_HI_U8         14U",
        "#define V32_CFG_HOOK_CTRL_U8          15U",
        "#define V32_CFG_HOOK_MILLI_U8         16U",
        "",
        "/* v32_xcmd_op_e matching rtl/core/chimera/mosaic_chimera_v32_pkg.sv */",
        "#define V32_XCMD_QUERY_U8             0U",
        "#define V32_XCMD_STAGE_U8             1U",
        "#define V32_XCMD_VALIDATE_U8          2U",
        "#define V32_XCMD_ACTIVATE_U8          3U",
        "#define V32_XCMD_ENTER_U8             4U",
        "#define V32_XCMD_LEAVE_U8             5U",
        "#define V32_XCMD_INVALIDATE_U8        6U",
        "#define V32_XCMD_LOCK_PATCH_U8        7U",
        "",
        "/* V32_CFG_TAG_IC_CSR sub-indices */",
        "#define V32_TIC_TAG_CFG0_U8           0U",
        "#define V32_TIC_TAG_CFG1_U8           1U",
        "#define V32_TIC_TAG_CFG2_U8           2U",
        "#define V32_TIC_TAG_CFG3_U8           3U",
        "#define V32_TIC_OBJ_CFG_U8            4U",
        "#define V32_TIC_HELPER_BASE_U8        5U",
        "#define V32_TIC_SP_BOUND_U8           6U",
        "#define V32_TIC_MODE_DEF_U8           7U",
        "#define V32_TIC_MAP_TPL_BASE_U8       8U",
        "#define V32_TIC_MILLI_BASE_U8         9U",
        "",
        "typedef struct {",
        "    uint32_t magic;",
        "    uint16_t schema_ver;",
        "    uint8_t  pack_id;",
        "    uint8_t  isa_class_flags;",
        "    uint32_t req_profile_flags;",
        "    uint32_t opt_fallback_flags;",
        "    uint32_t section_dir_off;",
        "    uint32_t payload_byte_len;",
        "    char     build_git_and_abi_tag[16];",
        "    uint8_t  sec_key_id[16];",
        "    uint32_t reserved_zero;",
        "    uint32_t crc32c_castagnoli;",
        "} pack_v32_header_t;",
        "",
        "typedef struct {",
        "    uint32_t sec_id;",
        "    uint32_t byte_off;",
        "    uint32_t byte_len;",
        "    uint32_t entry_cnt;",
        "} pack_v32_sec_dir_entry_t;",
        "",
        "typedef struct {",
        "    uint8_t  op;",
        "    uint8_t  pad0;",
        "    uint16_t idx;",
        "    uint32_t pad1;",
        "    uint64_t data;",
        "} pack_v32_cfg_write_t;",
        "",
        "typedef struct {",
        "    const char*    name;",
        "    uint8_t        pack_id;",
        "    uint8_t        nano_compat;",
        "    uint8_t        omni_compat;",
        "    uint8_t        soft_fp64_en;",
        "    uint32_t       size_bytes;",
        "    uint32_t       cfg_write_count;",
        "    uint32_t       crc32c;",
        "    const uint8_t* data;",
        "} pack_v32_bundle_entry_t;",
        "",
    ]

    for meta, _ in compiled:
        cname = meta["name"].upper()
        lines.append(f"#define PACK_V32_ID_{cname:<24s} {meta['pack_id']}U")
    lines.append("")

    for meta, blob in compiled:
        sym = f"kPackV32Bin_{meta['name']}"
        u = meta["utilization"]
        lines.append(
            f"/* {meta['name']}: {len(blob)}B, CRC-32C={meta['crc32c']}, "
            f"T0={u['tier0_used']}, CAM={u['tier1_cam_used']}, FMT={u['fmt_used']}/16, "
            f"TPL={u['tpl_used']}, HOOK={u['hook_used']}, CFG={u['cfg_write_count']} */"
        )
        lines.append(f"static const uint8_t {sym}[{len(blob)}] = {{")
        for off in range(0, len(blob), 12):
            chunk = ", ".join(f"0x{b:02X}" for b in blob[off : off + 12])
            lines.append(f"    {chunk},")
        lines.append("};")
        lines.append("")

    lines.append("static const pack_v32_bundle_entry_t kPackV32Bundle[PACK_V32_COUNT] = {")
    for meta, blob in compiled:
        sym = f"kPackV32Bin_{meta['name']}"
        pr = meta["profiles"]
        u = meta["utilization"]
        lines.append(
            f"    {{\"{meta['name']}\", {meta['pack_id']}U, "
            f"{1 if pr['nano_v32_compatible'] else 0}U, "
            f"{1 if pr['omni_v32_compatible'] else 0}U, "
            f"{1 if pr['soft_fp64_bailout_en'] else 0}U, "
            f"{len(blob)}U, {u['cfg_write_count']}U, 0x{meta['crc32c_u32']:08X}U, {sym}}},"
        )
    lines.append("};")
    lines.append("")

    lines.extend([
        "static inline uint32_t PackV32Crc32cByte(uint32_t c, uint8_t b) {",
        "    c ^= (uint32_t)b;",
        "    for (int k = 0; k < 8; ++k) {",
        "        c = (c & 1U) ? ((c >> 1) ^ 0x82F63B78U) : (c >> 1);",
        "    }",
        "    return c;",
        "}",
        "",
        "static inline uint32_t PackV32Crc32cCfgStep(uint32_t c, uint8_t op, uint16_t idx, uint64_t data) {",
        "    c = PackV32Crc32cByte(c, (uint8_t)(op & 0x1FU));",
        "    c = PackV32Crc32cByte(c, (uint8_t)(idx & 0xFFU));",
        "    c = PackV32Crc32cByte(c, (uint8_t)((idx >> 8) & 0x07U));",
        "    for (int b = 0; b < 8; ++b) {",
        "        c = PackV32Crc32cByte(c, (uint8_t)((data >> (b * 8)) & 0xFFU));",
        "    }",
        "    return c;",
        "}",
        "",
        "static inline uint32_t PackV32CalcHwCrc32c(const uint8_t* blob, size_t len) {",
        "    if (len < (PACK_V32_HDR_BYTES_U32 + PACK_V32_SEC_DIR_BYTES_U32 + PACK_V32_SIG_TRAILER_U32)) return 0U;",
        "    const pack_v32_header_t* h = (const pack_v32_header_t*)blob;",
        "    uint32_t c = 0xFFFFFFFFU;",
        "    for (size_t i = 0; i < 60U; ++i) {",
        "        c = PackV32Crc32cByte(c, blob[i]);",
        "    }",
        "    size_t cfg_off = PACK_V32_HDR_BYTES_U32 + PACK_V32_SEC_DIR_BYTES_U32;",
        "    size_t cfg_cnt = (h->payload_byte_len > cfg_off) ? ((h->payload_byte_len - cfg_off) / 16U) : 0U;",
        "    const pack_v32_cfg_write_t* recs = (const pack_v32_cfg_write_t*)(blob + cfg_off);",
        "    for (size_t k = 0; k < cfg_cnt; ++k) {",
        "        c = PackV32Crc32cCfgStep(c, recs[k].op, recs[k].idx, recs[k].data);",
        "    }",
        "    return c ^ 0xFFFFFFFFU;",
        "}",
        "",
        "static inline int PackV32VerifyBlob(const uint8_t* blob, size_t len) {",
        "    const size_t min_pay = PACK_V32_HDR_BYTES_U32 + PACK_V32_SEC_DIR_BYTES_U32;",
        "    if (len < (min_pay + PACK_V32_SIG_TRAILER_U32)) return 0;",
        "    if ((len & 7U) != 0U) return 0;",
        "    const pack_v32_header_t* h = (const pack_v32_header_t*)blob;",
        "    if (h->magic != PACK_V32_MAGIC_U32 || h->schema_ver != PACK_V32_SCHEMA_VER_U16) return 0;",
        "    if (h->pack_id > 0xFEU || h->reserved_zero != 0U || h->section_dir_off != PACK_V32_HDR_BYTES_U32) return 0;",
        "    if (h->payload_byte_len < min_pay || ((h->payload_byte_len - min_pay) & 15U) != 0U) return 0;",
        "    if ((size_t)h->payload_byte_len + PACK_V32_SIG_TRAILER_U32 != len) return 0;",
        "    return (PackV32CalcHwCrc32c(blob, len) == h->crc32c_castagnoli) ? 1 : 0;",
        "}",
        "",
        "static inline const pack_v32_cfg_write_t* PackV32GetCfgWrites(const uint8_t* blob, size_t* out_cnt) {",
        "    const pack_v32_header_t* h = (const pack_v32_header_t*)blob;",
        "    size_t cfg_off = PACK_V32_HDR_BYTES_U32 + PACK_V32_SEC_DIR_BYTES_U32;",
        "    if (out_cnt) {",
        "        *out_cnt = (h->payload_byte_len > cfg_off) ? ((h->payload_byte_len - cfg_off) / 16U) : 0U;",
        "    }",
        "    return (const pack_v32_cfg_write_t*)(blob + cfg_off);",
        "}",
        "",
        "#endif /* MOSAIC_CHIMERA_V32_PACKS_BUNDLE_H_ */",
        "",
    ])

    text = "\n".join(lines)
    if "\u00b7" in text:
        raise ValueError("Forbidden U+00B7 detected in generated C header!")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text, encoding="utf-8")


# ---------------------------------------------------------------------------
# CLI Driver
# ---------------------------------------------------------------------------
def main() -> int:
    parser = argparse.ArgumentParser(
        description="Chimera v3.2 Universal CP32 Pack & Post-Silicon Errata Compiler"
    )
    parser.add_argument(
        "--defs-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "defs",
        help="Directory containing Pack v3.2 JSON definitions",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "generated",
        help="Directory for emitted .cp32, .hex, and packs_v32_bundle.h",
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=Path(__file__).resolve().parent / "pack_v32_manifest.json",
        help="Path for emitted pack_v32_manifest.json",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Run strict post-compile verification (HW CRC-32C, 1-bit tamper, bounds, hooks, determinism)",
    )
    parser.add_argument(
        "--disasm",
        type=str,
        default=None,
        help="Disassemble a compiled pack by name (or 'ALL')",
    )
    args = parser.parse_args()

    def_files = sorted(args.defs_dir.glob("*.json"))
    if not def_files:
        print(f"ERROR: no Pack v3.2 definitions found in {args.defs_dir}", file=sys.stderr)
        return 1

    compiled: List[Tuple[Dict[str, Any], bytes]] = []
    seen_ids = set()
    seen_names = set()
    args.out_dir.mkdir(parents=True, exist_ok=True)

    for df in def_files:
        raw_text = df.read_text(encoding="utf-8")
        if "\u00b7" in raw_text:
            print(f"ERROR: forbidden U+00B7 found in {df.name}", file=sys.stderr)
            return 1
        defn = json.loads(raw_text)
        blob, meta = compile_pack_v32(defn)
        if meta["pack_id"] in seen_ids:
            print(f"ERROR: duplicate pack_id {meta['pack_id']} in {df.name}", file=sys.stderr)
            return 1
        if meta["name"] in seen_names:
            print(f"ERROR: duplicate pack name {meta['name']} in {df.name}", file=sys.stderr)
            return 1
        seen_ids.add(meta["pack_id"])
        seen_names.add(meta["name"])
        compiled.append((meta, blob))

    compiled.sort(key=lambda x: x[0]["pack_id"])
    repo_root = Path(__file__).resolve().parent.parent.parent

    def _portable_path(p: Path) -> str:
        try:
            return str(p.resolve().relative_to(repo_root.resolve()))
        except ValueError:
            return p.name

    for meta, blob in compiled:
        cp_path = args.out_dir / f"{meta['name']}.cp32"
        hx_path = args.out_dir / f"{meta['name']}.hex"
        cp_path.write_bytes(blob)
        emit_hex64(hx_path, blob)
        meta["cp32_path"] = _portable_path(cp_path)
        meta["hex_path"] = _portable_path(hx_path)

    header_path = args.out_dir / "packs_v32_bundle.h"
    emit_c_header(header_path, compiled)

    manifest = {
        "schema": "chimera_v32_pack_manifest_v1",
        "compiler": "sw/packs_v32/pack_v32_compiler.py",
        "magic": "CP32",
        "schema_ver": "0x0302",
        "crc_algorithm": "Reflected Castagnoli CRC-32C (poly 0x82F63B78, HW v32_crc32c_cfg_step exact)",
        "pack_count": len(compiled),
        "bundle_header": _portable_path(header_path),
        "packs": [{k: v for k, v in m.items() if not k.endswith("_u32")} for m, _ in compiled],
    }
    manifest_text = json.dumps(manifest, indent=2) + "\n"
    if "\u00b7" in manifest_text:
        print("ERROR: forbidden U+00B7 in manifest!", file=sys.stderr)
        return 1
    args.manifest.write_text(manifest_text, encoding="utf-8")

    print(f"Compiled {len(compiled)} Pack v3.2 ('CP32') binaries -> {_portable_path(args.out_dir)}")
    for meta, _ in compiled:
        u = meta["utilization"]
        pr = meta["profiles"]
        prof = "Nano+Omni" if (pr["nano_v32_compatible"] and pr["omni_v32_compatible"]) else "Omni-only"
        print(
            f"  [id={meta['pack_id']:3d} {prof:<9s}] {meta['name']:<24s} "
            f"{meta['size_bytes']:5d}B  CRC32C={meta['crc32c']}  "
            f"T0={u['tier0_used']:3d} CAM={u['tier1_cam_used']:2d} FMT={u['fmt_used']:2d}/16 "
            f"TPL={u['tpl_used']:3d} HOOK={u['hook_used']:2d} FP64rw={pr['fp64_templates_rewritten_on_nano']}"
        )

    if args.disasm:
        target = args.disasm.strip()
        matched = False
        for meta, blob in compiled:
            if target.upper() == "ALL" or meta["name"] == target:
                print()
                print(disassemble_cp32(blob, meta["name"]))
                matched = True
        if not matched:
            print(f"ERROR: pack '{target}' not found for --disasm", file=sys.stderr)
            return 1

    if args.verify:
        print("Running --verify self-check across all Pack v3.2 ('CP32') binaries...")
        for meta, orig_blob in compiled:
            cp_path = args.out_dir / f"{meta['name']}.cp32"
            disk_blob = cp_path.read_bytes()
            if disk_blob != orig_blob:
                print(f"FAIL: disk blob mismatch for {meta['name']}", file=sys.stderr)
                return 1
            ok, msg = verify_cp32(disk_blob, meta["name"])
            if not ok:
                print(f"FAIL: {msg}", file=sys.stderr)
                return 1
            df = args.defs_dir / f"{meta['name']}.json"
            if df.exists():
                blob2, _ = compile_pack_v32(json.loads(df.read_text(encoding="utf-8")))
                if blob2 != orig_blob:
                    print(f"FAIL: non-deterministic recompile for {meta['name']}", file=sys.stderr)
                    return 1
            print(f"  [VERIFY PASS] {msg}")
        print(f"ALL {len(compiled)} PACK v3.2 ('CP32') BINARIES PASSED --verify!")

    return 0


if __name__ == "__main__":
    sys.exit(main())
