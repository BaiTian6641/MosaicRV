#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/packs_v3/pack_v3_compiler.py -- W4 Chimera-Omni v3.1 Phase 5B
CRC-32C Signed Pack v3 Compiler & Self-Verifier

Compiles declarative JSON Pack v3 definitions (`sw/packs_v3/defs/*.json`) into
hardware-exact W4 v3.1 `u_v31_fe` CSR command streams:
  - `bndry_predec` (`VAR_LUT` / prefix rules via `CSR_V31_CMD=1`, flush `=8`)
  - `d1_d2_pipe` (`slot_cfg=2`, `l1=3`, `l1_clear=4`, `cam=5`, `tpl=6`, `fmt=7`)
  - `microstate` (`srat_rule=9`, `srat_rst=11`, delay-slot `has_delay_slot`)
  - M-mode write-locked `Slot 0` Escapement Hook CAM (`0x7C8..0x7CA`)
  - `CSR_SCFG_CHIMERA (0x5C0)` & `CSR_V31_CFG (0x5C8)` metadata

Every bit position is 100% aligned with frozen RTL:
  - `rtl/core/chimera/mosaic_chimera_bndry_predec.sv`
  - `rtl/core/chimera/mosaic_chimera_d0_slicer.sv`
  - `rtl/core/chimera/mosaic_chimera_microstate.sv`
  - `rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv`
  - `rtl/core/chimera/mosaic_chimera_uop_bridge.sv`
  - `rtl/core/backend/mosaic_core.sv`

Zero hardcoded guest opcodes in RTL (R01 == 0). Reflected Castagnoli CRC-32C
(polynomial 0x82F63B78, identical to `sw/millicode/build_millicode.py`).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import struct
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

# ---------------------------------------------------------------------------
# Binary Format Constants
# ---------------------------------------------------------------------------
PACK_V3_MAGIC = 0x334D4843       # "CHM3" little-endian
PACK_V3_VERSION = 0x00030100     # v3.1.0
PACK_V3_HEADER_BYTES = 64

# Hardware table capacities of W4 v3.1 `u_v31_fe`
MAX_L1_ENTRIES = 256
MAX_CAM_ENTRIES = 16
MAX_TPL_ENTRIES = 2048
MAX_FMT_ENTRIES = 4
MAX_BP_LUT_ENTRIES = 256
MAX_SRAT_RULES = 8
MAX_HOOK_ENTRIES = 16
MAX_UOPS_PER_INSN = 4

# V31_CMD opcode numbers (`CSR_V31_CMD = 0x5CA`)
V31_CMD_BP_LUT_WE = 1
V31_CMD_SLOT_CFG_WE = 2
V31_CMD_L1_CFG_WE = 3
V31_CMD_L1_CFG_CLEAR = 4
V31_CMD_CAM_CFG_WE = 5
V31_CMD_TPL_CFG_WE = 6
V31_CMD_FMT_CFG_WE = 7
V31_CMD_BP_FLUSH = 8
V31_CMD_SRAT_RULE_WE = 9
V31_CMD_SMT_CTRL = 10
V31_CMD_SRAT_RST = 11
V31_VALID_CMDS = frozenset({
    V31_CMD_BP_LUT_WE,
    V31_CMD_SLOT_CFG_WE,
    V31_CMD_L1_CFG_WE,
    V31_CMD_L1_CFG_CLEAR,
    V31_CMD_CAM_CFG_WE,
    V31_CMD_TPL_CFG_WE,
    V31_CMD_FMT_CFG_WE,
    V31_CMD_BP_FLUSH,
    V31_CMD_SRAT_RULE_WE,
    V31_CMD_SMT_CTRL,
    V31_CMD_SRAT_RST,
})

# Symbolic lookup tables (matching `mosaic_pkg.sv` & `mosaic_chimera_uop_bridge.sv`)
CLS_MAP = {
    "ALU": 0,
    "BR": 1,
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
    # Extended (`bit25=1`) generic Chimera ALU ops
    "ZEXT_W": 46,
    "SPAZO_ADD": 50,
    "SPAZO_SUB": 51,
    "CF_SET": 52,
    "TAG_GUARD_EQ": 59,
    "FOLD_CSUM": 60,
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
    "UEXIT": 6, "CALL_NATIVE": 7,
}

FP_OP_MAP = {
    "FADD": 0, "FSUB": 1, "FMUL": 2, "FDIV": 3, "FSQRT": 4,
    "GET_LO64": 14, "GET_HI16": 14, "FP80_PACK": 15, "MMX_WRITE": 15,
    "FISTP": 16, "FCVT_IF": 17, "FMADD": 34, "FMA": 34,
}

REG_SEL_RD = {
    "ZERO": 0, "F_RD": 1, "F_RS1": 2, "FIX_A": 3, "SRAT": 4, "FIX_B": 5, "F_RS2": 6,
}
REG_SEL_RS1 = {
    "ZERO": 0, "F_RS1": 1, "F_RD": 2, "FIX_A": 3, "SRAT": 4, "FIX_B": 5, "F_RS2": 6,
}
REG_SEL_RS2 = {
    "ZERO": 0, "F_RS2": 1, "F_RD": 2, "FIX_A": 3, "SRAT": 4, "FIX_B": 5, "F_RS1": 6,
}
IMM_SEL_MAP = {
    "ZERO": 0, "F_IMM": 1, "FIX8_SEXT": 2, "FIX8_ZEXT": 3,
    "FIX8_SEXT_ALT": 4, "F_IMM_SH12": 5, "F_IMM_SH1": 6, "F_IMM_SH2": 7,
}

BP_MODE_MAP = {
    "FIXED32": 0,
    "FIXED16": 1,
    "VAR_LUT": 2,
    "FIXED32_BE": 3,
}

SRAT_OP_MAP = {
    "NOP": 0, "PUSH": 1, "POP": 2, "SWAP": 3, "SET_TAG": 4,
}


# ---------------------------------------------------------------------------
# Reflected Castagnoli CRC-32C (matches sw/millicode/build_millicode.py)
# ---------------------------------------------------------------------------
def _make_crc32c_table() -> List[int]:
    poly = 0x82F63B78
    tbl = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ poly if (c & 1) else (c >> 1)
        tbl.append(c)
    return tbl


_CRC32C_TBL = _make_crc32c_table()


def crc32c(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c = _CRC32C_TBL[(c ^ b) & 0xFF] ^ (c >> 8)
    return (c ^ 0xFFFFFFFF) & 0xFFFFFFFF


def _resolve_enum(val: Any, mapping: Dict[str, int], field_name: str) -> int:
    if isinstance(val, int):
        return val
    if isinstance(val, str):
        key = val.upper()
        if key in mapping:
            return mapping[key]
        if key.startswith("0X"):
            return int(key, 16)
        return int(key)
    raise ValueError(f"Invalid value for {field_name}: {val!r}")


# ---------------------------------------------------------------------------
# Exact Hardware Field Encoders
# ---------------------------------------------------------------------------
def encode_tpl(spec: Dict[str, Any]) -> int:
    cls = _resolve_enum(spec.get("cls", 0), CLS_MAP, "cls")
    if not (0 <= cls <= 7):
        raise ValueError(f"cls out of range: {cls}")

    raw_op = spec.get("op", 0)
    if cls == 0:
        op = _resolve_enum(raw_op, ALU_OP_MAP, "alu op")
    elif cls == 1:
        op = _resolve_enum(raw_op, BR_OP_MAP, "br op")
    elif cls == 2:
        op = _resolve_enum(raw_op, MD_OP_MAP, "md op")
    elif cls == 5:
        op = _resolve_enum(raw_op, SYS_OP_MAP, "sys op")
    elif cls == 6:
        op = _resolve_enum(raw_op, FP_OP_MAP, "fp op")
    else:
        op = int(raw_op, 0) if isinstance(raw_op, str) else int(raw_op)

    if not (0 <= op <= 63):
        raise ValueError(f"op out of range: {op}")

    rd_sel = _resolve_enum(spec.get("rd_sel", 0), REG_SEL_RD, "rd_sel")
    rs1_sel = _resolve_enum(spec.get("rs1_sel", 0), REG_SEL_RS1, "rs1_sel")
    rs2_sel = _resolve_enum(spec.get("rs2_sel", 0), REG_SEL_RS2, "rs2_sel")
    imm_sel = _resolve_enum(spec.get("imm_sel", 0), IMM_SEL_MAP, "imm_sel")
    aux_lo2 = int(spec.get("aux_lo2", 0))
    dom = int(spec.get("dom", 0))
    bit25 = 1 if spec.get("bit25", spec.get("ext", False)) else 0
    bit26 = 1 if spec.get("bit26", spec.get("wr_aux6", False)) else 0
    bit27 = 1 if spec.get("bit27", spec.get("rd_aux6", False)) else 0
    bit28 = 1 if spec.get("bit28", spec.get("is_amo", False)) else 0
    bit29 = 1 if spec.get("bit29", spec.get("ztso", spec.get("mmx", False))) else 0
    bit30 = 1 if spec.get("bit30", spec.get("flag1", False)) else 0
    use_imm = 1 if spec.get("use_imm", False) else 0
    has_rd = 1 if spec.get("has_rd", False) else 0
    bit33 = 1 if spec.get("bit33", spec.get("fp80_en", spec.get("fsh_hi16", False))) else 0
    ffmt = int(spec.get("ffmt", 0))
    aux_hi2 = int(spec.get("aux_hi2", 0))
    fix_a = int(spec.get("fix_a", 0))
    fix_b = int(spec.get("fix_b", 0))
    raw_fix_imm8 = int(spec.get("fix_imm8", 0))
    if not (-128 <= raw_fix_imm8 <= 255):
        raise ValueError(f"tpl.fix_imm8={raw_fix_imm8} out of range [-128..255]")
    fix_imm8 = raw_fix_imm8 & 0xFF
    msz_or_pc = int(spec.get("msz_or_pc", spec.get("msz", 0)))
    flag0 = 1 if spec.get("flag0", False) else 0

    for name, v, hi in [
        ("rd_sel", rd_sel, 7), ("rs1_sel", rs1_sel, 7), ("rs2_sel", rs2_sel, 7),
        ("imm_sel", imm_sel, 7), ("aux_lo2", aux_lo2, 3), ("dom", dom, 3),
        ("ffmt", ffmt, 15), ("aux_hi2", aux_hi2, 3),
        ("fix_a", fix_a, 63), ("fix_b", fix_b, 63), ("msz_or_pc", msz_or_pc, 7),
    ]:
        if not (0 <= v <= hi):
            raise ValueError(f"tpl.{name}={v} out of range [0..{hi}]")

    val = (
        ((cls & 0x7) << 0)
        | ((op & 0x3F) << 3)
        | ((rd_sel & 0x7) << 9)
        | ((rs1_sel & 0x7) << 12)
        | ((rs2_sel & 0x7) << 15)
        | ((imm_sel & 0x7) << 18)
        | ((aux_lo2 & 0x3) << 21)
        | ((dom & 0x3) << 23)
        | (bit25 << 25)
        | (bit26 << 26)
        | (bit27 << 27)
        | (bit28 << 28)
        | (bit29 << 29)
        | (bit30 << 30)
        | (use_imm << 31)
        | (has_rd << 32)
        | (bit33 << 33)
        | ((ffmt & 0xF) << 34)
        | ((aux_hi2 & 0x3) << 38)
        | ((fix_a & 0x3F) << 40)
        | ((fix_b & 0x3F) << 46)
        | ((fix_imm8 & 0xFF) << 52)
        | ((msz_or_pc & 0x7) << 60)
        | (flag0 << 63)
    )
    return val & 0xFFFFFFFFFFFFFFFF


def encode_fmt(spec: Dict[str, Any]) -> int:
    rd_pos = int(spec.get("rd_pos", 0))
    rd_w = int(spec.get("rd_w", 0))
    rd_base = int(spec.get("rd_base", 0))
    rs1_pos = int(spec.get("rs1_pos", 0))
    rs1_w = int(spec.get("rs1_w", 0))
    rs1_base = int(spec.get("rs1_base", 0))
    rs2_pos = int(spec.get("rs2_pos", 0))
    rs2_w = int(spec.get("rs2_w", 0))
    rs2_base = int(spec.get("rs2_base", 0))
    imm_boff = int(spec.get("imm_boff", 0))
    imm_bitoff = int(spec.get("imm_bitoff", 0))
    imm_wc = int(spec.get("imm_wc", 0))
    imm_sext = 1 if spec.get("imm_sext", False) else 0

    for name, v, hi in [
        ("rd_pos", rd_pos, 63), ("rd_w", rd_w, 3), ("rd_base", rd_base, 3),
        ("rs1_pos", rs1_pos, 63), ("rs1_w", rs1_w, 3), ("rs1_base", rs1_base, 3),
        ("rs2_pos", rs2_pos, 63), ("rs2_w", rs2_w, 3), ("rs2_base", rs2_base, 3),
        ("imm_boff", imm_boff, 15), ("imm_bitoff", imm_bitoff, 7), ("imm_wc", imm_wc, 7),
    ]:
        if not (0 <= v <= hi):
            raise ValueError(f"fmt.{name}={v} out of range [0..{hi}]")

    rd_f = (rd_pos & 0x3F) | ((rd_w & 0x3) << 6) | ((rd_base & 0x3) << 8)
    rs1_f = (rs1_pos & 0x3F) | ((rs1_w & 0x3) << 6) | ((rs1_base & 0x3) << 8)
    rs2_f = (rs2_pos & 0x3F) | ((rs2_w & 0x3) << 6) | ((rs2_base & 0x3) << 8)
    imm_f = (imm_boff & 0xF) | ((imm_bitoff & 0x7) << 4) | ((imm_wc & 0x7) << 7) | (imm_sext << 10)
    return (rd_f | (rs1_f << 10) | (rs2_f << 20) | (imm_f << 30)) & ((1 << 41) - 1)


def encode_bp_lut(spec: Dict[str, Any]) -> int:
    is_pfx = 1 if spec.get("is_prefix", False) else 0
    has_aux = 1 if spec.get("has_aux", False) else 0
    base_len = int(spec.get("base_len", 1))
    if not (0 <= base_len <= 15):
        raise ValueError(f"bp_lut base_len out of range: {base_len}")
    return ((is_pfx << 5) | (has_aux << 4) | (base_len & 0xF)) & 0x3F


def encode_srat_rule(spec: Dict[str, Any]) -> int:
    valid = 1 if spec.get("valid", True) else 0
    mask = _int_auto(spec.get("mask", 0xFF))
    match = _int_auto(spec.get("match", 0))
    op = _resolve_enum(spec.get("op", 0), SRAT_OP_MAP, "srat.op")
    dst_idx = int(spec.get("dst_idx", 0))
    tag = int(spec.get("tag", 0))
    src0 = int(spec.get("src0", 0))
    src1 = int(spec.get("src1", 0))
    is_br = 1 if spec.get("is_br", False) else 0
    for name, v, hi in [
        ("mask", mask, 255), ("match", match, 255), ("op", op, 7),
        ("dst_idx", dst_idx, 7), ("tag", tag, 3), ("src0", src0, 7), ("src1", src1, 7),
    ]:
        if not (0 <= v <= hi):
            raise ValueError(f"srat.{name}={v} out of range [0..{hi}]")
    return (
        (valid << 31)
        | (mask << 23)
        | (match << 15)
        | (op << 12)
        | (dst_idx << 9)
        | (tag << 7)
        | (src0 << 4)
        | (src1 << 1)
        | is_br
    ) & 0xFFFFFFFF


def encode_scfg_chimera(cfg: Dict[str, Any]) -> int:
    linmem_en = 1 if cfg.get("linmem_guard_en", cfg.get("linmem_en", False)) else 0
    aux6_en = 1 if cfg.get("aux6_en", False) else 0
    mode_key = int(cfg.get("mode_key", 0))
    uoc_dis = 1 if cfg.get("scfg_uoc_dis", False) else 0
    overlay_fp_vec = 1 if cfg.get("overlay_fp_vec", False) else 0
    ext_rat_en = 1 if cfg.get("ext_rat_en", False) else 0
    v31_partition_en = 1 if cfg.get("v31_partition_en", False) else 0
    d3_fuse_dis = 1 if cfg.get("d3_fuse_dis", False) else 0
    if not (0 <= mode_key <= 255):
        raise ValueError(f"mode_key out of range: {mode_key}")
    return (
        (linmem_en << 0)
        | (aux6_en << 1)
        | ((mode_key & 0xFF) << 3)
        | (uoc_dis << 11)
        | (overlay_fp_vec << 12)
        | (ext_rat_en << 13)
        | (v31_partition_en << 14)
        | (d3_fuse_dis << 15)
    )


def encode_v31_cfg(cfg: Dict[str, Any]) -> int:
    slot_id = int(cfg.get("slot_id", 1))
    bp_mode = _resolve_enum(cfg.get("bp_mode", "FIXED32"), BP_MODE_MAP, "bp_mode")
    srat_en = 1 if cfg.get("srat_en", False) else 0
    smt_coexec_en = 1 if cfg.get("smt_coexec_en", False) else 0
    uoc_dis = 1 if cfg.get("uoc_dis", False) else 0
    ztso_en = 1 if cfg.get("ztso", cfg.get("ztso_guest_en", False)) else 0
    endian_swap = 1 if cfg.get("tb_endian_swap", False) else 0
    has_delay_slot = 1 if cfg.get("has_delay_slot", False) else 0
    d3_sp_reg_id = int(cfg.get("d3_sp_reg_id", 2))
    if not (0 <= slot_id <= 3):
        raise ValueError(f"slot_id out of range: {slot_id}")
    if not (0 <= d3_sp_reg_id <= 63):
        raise ValueError(f"d3_sp_reg_id out of range: {d3_sp_reg_id}")
    return (
        (slot_id & 0x7)
        | ((bp_mode & 0x3) << 3)
        | (srat_en << 5)
        | (smt_coexec_en << 6)
        | (uoc_dis << 7)
        | (ztso_en << 8)
        | (endian_swap << 9)
        | (has_delay_slot << 10)
        | ((d3_sp_reg_id & 0x3F) << 11)
    )


def _int_auto(v: Any) -> int:
    return int(v, 0) if isinstance(v, str) else int(v)


# ---------------------------------------------------------------------------
# Pack Compiler Core
# ---------------------------------------------------------------------------
def compile_pack(defn: Dict[str, Any]) -> Tuple[bytes, Dict[str, Any]]:
    name = str(defn["name"])
    pack_id = int(defn["pack_id"])
    tier = int(defn.get("tier", 1))
    isa_family = str(defn.get("isa_family", name))
    description = str(defn.get("description", ""))

    cfg = defn.get("config", {})
    scfg_chimera = encode_scfg_chimera(cfg)
    v31_cfg = encode_v31_cfg(cfg)

    cmds: List[Tuple[int, int]] = []  # (cmd64, data0_64)
    hooks: List[Tuple[int, int, int]] = []  # (mask_match64, ctrl64, target_pc64)

    # 1. Clear L1 + CAM valid arrays
    cmds.append((V31_CMD_L1_CFG_CLEAR, 0))

    # 2. Slot primary-key config(s)
    slot_cfgs = defn.get("slot_cfgs", [])
    if not slot_cfgs and "slot_cfg" in defn:
        slot_cfgs = [defn["slot_cfg"]]
    for sc in slot_cfgs:
        sid = int(sc.get("slot", cfg.get("slot_id", 1)))
        byte_sel = int(sc.get("byte_sel", 0))
        shift = int(sc.get("shift", 0))
        mask = _int_auto(sc.get("mask", 0xFF))
        if not (0 <= sid <= 3 and 0 <= byte_sel <= 3 and 0 <= shift <= 7 and 0 <= mask <= 255):
            raise ValueError(f"[{name}] invalid slot_cfg: {sc}")
        d0 = (byte_sel & 3) | ((shift & 7) << 2) | ((mask & 0xFF) << 5)
        cmd = V31_CMD_SLOT_CFG_WE | ((sid & 3) << 4)
        cmds.append((cmd, d0))

    # 3. Boundary Pre-Decoder VAR_LUT entries (up to 256)
    bp_lut_entries = defn.get("bp_lut", [])
    bp_seen = set()
    for ent in bp_lut_entries:
        op_list = ent["opcodes"] if "opcodes" in ent else [ent["opcode"]]
        desc6 = encode_bp_lut(ent)
        for raw_op in op_list:
            op = _int_auto(raw_op)
            if not (0 <= op < MAX_BP_LUT_ENTRIES):
                raise ValueError(f"[{name}] bp_lut opcode out of range: {op}")
            if op in bp_seen:
                raise ValueError(f"[{name}] duplicate bp_lut entry for opcode 0x{op:02X}")
            bp_seen.add(op)
            cmds.append((V31_CMD_BP_LUT_WE | (op << 4), desc6))

    # 4. Format Descriptors (strictly 0..3)
    fmts = defn.get("formats", [])
    if len(fmts) > MAX_FMT_ENTRIES:
        raise ValueError(f"[{name}] formats count {len(fmts)} exceeds HW max {MAX_FMT_ENTRIES}")
    fmt_seen = set()
    for i, fspec in enumerate(fmts):
        idx = int(fspec.get("idx", i))
        if not (0 <= idx < MAX_FMT_ENTRIES):
            raise ValueError(f"[{name}] format idx {idx} out of range 0..3")
        if idx in fmt_seen:
            raise ValueError(f"[{name}] duplicate format idx {idx}")
        fmt_seen.add(idx)
        fmt41 = encode_fmt(fspec)
        cmds.append((V31_CMD_FMT_CFG_WE | (idx << 4), fmt41))

    # Track TPL SRAM allocation for strict zero-collision verification
    tpl_owner: Dict[int, str] = {}
    tpl_writes: List[Tuple[int, int]] = []

    def alloc_tpl(addr: int, tpl64: int, owner: str) -> None:
        if not (0 <= addr < MAX_TPL_ENTRIES):
            raise ValueError(f"[{name}] TPL addr {addr} out of range 0..{MAX_TPL_ENTRIES - 1} ({owner})")
        if addr in tpl_owner:
            raise ValueError(
                f"[{name}] TPL SRAM collision at 0x{addr:03X}: {tpl_owner[addr]} vs {owner}"
            )
        tpl_owner[addr] = owner
        tpl_writes.append((addr, tpl64))

    def validate_tpl_fmt(tspec: Dict[str, Any], owner: str) -> None:
        ffmt = int(tspec.get("ffmt", 0))
        fidx = ffmt & 0x3
        uses_fmt_field = (
            _resolve_enum(tspec.get("rd_sel", 0), REG_SEL_RD, "rd_sel") in (1, 2, 6)
            or _resolve_enum(tspec.get("rs1_sel", 0), REG_SEL_RS1, "rs1_sel") in (1, 2, 6)
            or _resolve_enum(tspec.get("rs2_sel", 0), REG_SEL_RS2, "rs2_sel") in (1, 2, 6)
            or _resolve_enum(tspec.get("imm_sel", 0), IMM_SEL_MAP, "imm_sel") in (1, 5, 6, 7)
        )
        if uses_fmt_field and fidx not in fmt_seen:
            raise ValueError(f"[{name}] {owner} references undefined format idx {fidx}")

    # 5. L1 entries (up to 256)
    l1_entries = defn.get("l1", [])
    l1_seen = set()
    l1_cmds: List[Tuple[int, int]] = []
    for ent in l1_entries:
        op_list = ent["opcodes"] if "opcodes" in ent else [ent["opcode"]]
        tpls = ent["uops"] if "uops" in ent else [ent["tpl"]]
        uop_cnt = len(tpls)
        if not (1 <= uop_cnt <= MAX_UOPS_PER_INSN):
            raise ValueError(f"[{name}] L1 uop_cnt={uop_cnt} must be 1..4")
        page = int(ent.get("tpl_page", 1 if uop_cnt > 1 else 0))
        if not (0 <= page <= 7):
            raise ValueError(f"[{name}] L1 tpl_page={page} out of range 0..7")

        for raw_op in op_list:
            op = _int_auto(raw_op)
            if not (0 <= op < MAX_L1_ENTRIES):
                raise ValueError(f"[{name}] L1 opcode 0x{op:X} out of range 0..255")
            if op in l1_seen:
                raise ValueError(f"[{name}] duplicate L1 opcode 0x{op:02X}")
            l1_seen.add(op)

            # Exact `mosaic_chimera_d1_d2_pipe.sv:746-747` TPL addressing!
            if uop_cnt == 1:
                base_addr = (page << 8) | op
            else:
                base_addr = (page << 8) | ((op & 0x3F) << 2)

            for u, tspec in enumerate(tpls):
                owner = f"L1[0x{op:02X}].u{u}"
                validate_tpl_fmt(tspec, owner)
                alloc_tpl(base_addr + u, encode_tpl(tspec), owner)

            d0 = 1 | ((uop_cnt & 0x7) << 1) | ((page & 0x7) << 4)
            l1_cmds.append((V31_CMD_L1_CFG_WE | (op << 4), d0))

    # 6. CAM entries (up to 16; auto-allocate TPL slots from page 7 downward if desc_idx omitted)
    cam_entries = defn.get("cam", [])
    if len(cam_entries) > MAX_CAM_ENTRIES:
        raise ValueError(f"[{name}] CAM count {len(cam_entries)} exceeds HW max {MAX_CAM_ENTRIES}")
    cam_seen = set()
    cam_mm_seen = set()
    cam_cmds: List[Tuple[int, int]] = []
    next_cam_tpl = MAX_TPL_ENTRIES - 4  # allocate from top of 2048-entry TPL SRAM downward

    for i, ent in enumerate(cam_entries):
        idx = int(ent.get("idx", i))
        if not (0 <= idx < MAX_CAM_ENTRIES):
            raise ValueError(f"[{name}] CAM idx {idx} out of range 0..15")
        if idx in cam_seen:
            raise ValueError(f"[{name}] duplicate CAM idx {idx}")
        cam_seen.add(idx)

        mask = _int_auto(ent["mask"])
        match = _int_auto(ent["match"])
        if not (0 <= mask <= 0xFFFFFFFF):
            raise ValueError(f"[{name}] CAM[{idx}] mask 0x{mask:X} out of uint32 range")
        if not (0 <= match <= 0xFFFFFFFF):
            raise ValueError(f"[{name}] CAM[{idx}] match 0x{match:X} out of uint32 range")
        if (match & ~mask) != 0:
            raise ValueError(
                f"[{name}] CAM[{idx}] match 0x{match:08X} has 1-bits outside mask 0x{mask:08X}"
            )
        if (mask, match) in cam_mm_seen:
            raise ValueError(f"[{name}] duplicate CAM (mask=0x{mask:08X}, match=0x{match:08X})")
        cam_mm_seen.add((mask, match))

        tpls = ent["uops"] if "uops" in ent else [ent["tpl"]]
        uop_cnt = len(tpls)
        if not (1 <= uop_cnt <= MAX_UOPS_PER_INSN):
            raise ValueError(f"[{name}] CAM[{idx}] uop_cnt={uop_cnt} must be 1..4")

        if "desc_idx" in ent:
            base_addr = _int_auto(ent["desc_idx"])
        else:
            # Find contiguous free block from top downward (aligned to 4 for clarity)
            while next_cam_tpl >= 0:
                if all((next_cam_tpl + u) not in tpl_owner for u in range(uop_cnt)):
                    break
                next_cam_tpl -= 4
            if next_cam_tpl < 0:
                raise ValueError(f"[{name}] TPL SRAM exhausted allocating CAM[{idx}]")
            base_addr = next_cam_tpl
            next_cam_tpl -= 4

        for u, tspec in enumerate(tpls):
            owner = f"CAM[{idx}].u{u}"
            validate_tpl_fmt(tspec, owner)
            alloc_tpl(base_addr + u, encode_tpl(tspec), owner)

        d0 = mask | (match << 32)
        cmd = (
            V31_CMD_CAM_CFG_WE
            | ((idx & 0xF) << 4)
            | (1 << 8)  # valid=1
            | ((base_addr & 0x7FF) << 9)
            | ((uop_cnt & 0x7) << 20)
        )
        cam_cmds.append((cmd, d0))

    # Emit all TPL writes first, then L1 and CAM enables
    for addr, tpl64 in sorted(tpl_writes, key=lambda x: x[0]):
        cmds.append((V31_CMD_TPL_CFG_WE | ((addr & 0x7FF) << 4), tpl64))
    cmds.extend(l1_cmds)
    cmds.extend(cam_cmds)

    # 7. Stack-RAT & Delay-Slot microstate rules (0..7)
    srat_rules = defn.get("srat_rules", [])
    if len(srat_rules) > MAX_SRAT_RULES:
        raise ValueError(f"[{name}] srat_rules count {len(srat_rules)} exceeds HW max {MAX_SRAT_RULES}")
    if srat_rules or cfg.get("srat_en", False) or cfg.get("has_delay_slot", False):
        cmds.append((V31_CMD_SRAT_RST, 0))
    srat_seen = set()
    for i, rspec in enumerate(srat_rules):
        rule_idx = int(rspec.get("rule_idx", i))
        if not (0 <= rule_idx < MAX_SRAT_RULES):
            raise ValueError(f"[{name}] srat_rule rule_idx {rule_idx} out of range 0..7")
        if rule_idx in srat_seen:
            raise ValueError(f"[{name}] duplicate srat_rule rule_idx {rule_idx}")
        srat_seen.add(rule_idx)
        cmds.append((V31_CMD_SRAT_RULE_WE | ((rule_idx & 0x7) << 4), encode_srat_rule(rspec)))

    # 8. Always flush boundary pre-decoder cache after programming tables
    cmds.append((V31_CMD_BP_FLUSH, 0))

    # 9. Optional M-mode Slot-0 Escapement Hook CAM entries
    hook_entries = defn.get("hooks", [])
    if len(hook_entries) > MAX_HOOK_ENTRIES:
        raise ValueError(f"[{name}] hooks count {len(hook_entries)} exceeds HW max {MAX_HOOK_ENTRIES}")
    hook_seen = set()
    for i, hspec in enumerate(hook_entries):
        idx = int(hspec.get("idx", i))
        if not (0 <= idx < MAX_HOOK_ENTRIES):
            raise ValueError(f"[{name}] hook idx {idx} out of range 0..15")
        if idx in hook_seen:
            raise ValueError(f"[{name}] duplicate hook idx {idx}")
        hook_seen.add(idx)
        mask = _int_auto(hspec["mask"])
        match = _int_auto(hspec["match"])
        if not (0 <= mask <= 0xFFFFFFFF):
            raise ValueError(f"[{name}] hook[{idx}] mask 0x{mask:X} out of uint32 range")
        if not (0 <= match <= 0xFFFFFFFF):
            raise ValueError(f"[{name}] hook[{idx}] match 0x{match:X} out of uint32 range")
        if (match & ~mask) != 0:
            raise ValueError(f"[{name}] hook[{idx}] match has bits outside mask")
        tgt_slot = int(hspec.get("target_slot", 1))
        if not (0 <= tgt_slot <= 3):
            raise ValueError(f"[{name}] hook[{idx}] target_slot={tgt_slot} out of range [0..3]")
        tag = _int_auto(hspec.get("tag", 0))
        if not (0 <= tag <= 0x3FF):
            raise ValueError(f"[{name}] hook[{idx}] tag={tag} out of range [0..1023]")
        allow_u = 1 if hspec.get("allow_u", True) else 0
        allow_s = 1 if hspec.get("allow_s", False) else 0
        en = 1 if hspec.get("en", True) else 0
        lock = 1 if hspec.get("lock", True) else 0
        target_pc = _int_auto(hspec.get("target_pc", 0))
        if not (0 <= target_pc <= 0xFFFFFFFFFFFFFFFF):
            raise ValueError(f"[{name}] hook[{idx}] target_pc out of uint64 range")
        mask_match = mask | (match << 32)
        ctrl = (
            (idx & 0xF)
            | (1 << 4)  # valid=1
            | ((tgt_slot & 0x3) << 5)
            | ((tag & 0x3FF) << 7)
            | (allow_u << 17)
            | (allow_s << 18)
            | (1 << 19)  # we_pulse
            | (lock << 20)
            | (en << 21)
        )
        hooks.append((mask_match, ctrl, target_pc))

    # Pack binary payload
    payload = bytearray()
    for cmd64, d0_64 in cmds:
        payload.extend(struct.pack("<QQ", cmd64 & 0xFFFFFFFFFFFFFFFF, d0_64 & 0xFFFFFFFFFFFFFFFF))
    for mm64, ctrl64, tpc64 in hooks:
        payload.extend(struct.pack("<QQQ", mm64 & 0xFFFFFFFFFFFFFFFF, ctrl64 & 0xFFFFFFFFFFFFFFFF, tpc64 & 0xFFFFFFFFFFFFFFFF))

    total_size = PACK_V3_HEADER_BYTES + len(payload)
    assert total_size % 8 == 0

    def make_header(crc_val: int) -> bytes:
        return struct.pack(
            "<16I",
            PACK_V3_MAGIC,
            PACK_V3_VERSION,
            pack_id,
            total_size,
            crc_val,
            tier,
            scfg_chimera & 0xFFFFFFFF,
            v31_cfg & 0xFFFFFFFF,
            len(cmds),
            len(hooks),
            len(l1_seen),
            len(cam_seen),
            len(tpl_owner),
            len(fmt_seen),
            len(bp_seen),
            len(srat_seen),
        )

    blob_zero = make_header(0) + bytes(payload)
    digest_crc = crc32c(blob_zero)
    blob = make_header(digest_crc) + bytes(payload)
    sha256_hex = hashlib.sha256(blob).hexdigest()

    meta = {
        "name": name,
        "pack_id": pack_id,
        "tier": tier,
        "isa_family": isa_family,
        "description": description,
        "size_bytes": total_size,
        "crc32c": f"0x{digest_crc:08X}",
        "crc32c_u32": digest_crc,
        "sha256": sha256_hex,
        "scfg_chimera": f"0x{scfg_chimera:08X}",
        "scfg_chimera_u32": scfg_chimera,
        "v31_cfg": f"0x{v31_cfg:08X}",
        "v31_cfg_u32": v31_cfg,
        "features": {
            "bp_mode": str(cfg.get("bp_mode", "FIXED32")),
            "mode_key": int(cfg.get("mode_key", 0)),
            "ztso": bool(cfg.get("ztso", cfg.get("ztso_guest_en", False))),
            "srat_en": bool(cfg.get("srat_en", False)),
            "has_delay_slot": bool(cfg.get("has_delay_slot", False)),
            "smt_coexec_en": bool(cfg.get("smt_coexec_en", False)),
            "l1_uoc_en": (not bool(cfg.get("uoc_dis", False))) and (not bool(cfg.get("srat_en", False))) and (not bool(cfg.get("scfg_uoc_dis", False))),
            "ext_rat_en": bool(cfg.get("ext_rat_en", False)),
            "v31_partition_en": bool(cfg.get("v31_partition_en", False)),
            "linmem_guard_en": bool(cfg.get("linmem_guard_en", cfg.get("linmem_en", False))),
            "aux6_en": bool(cfg.get("aux6_en", False)),
            "d3_fuse_en": not bool(cfg.get("d3_fuse_dis", False)),
            "d3_sp_reg_id": int(cfg.get("d3_sp_reg_id", 2)),
            "slot0_hooks": len(hooks),
        },
        "utilization": {
            "l1_used": len(l1_seen),
            "l1_cap": MAX_L1_ENTRIES,
            "cam_used": len(cam_seen),
            "cam_cap": MAX_CAM_ENTRIES,
            "tpl_used": len(tpl_owner),
            "tpl_cap": MAX_TPL_ENTRIES,
            "fmt_used": len(fmt_seen),
            "fmt_cap": MAX_FMT_ENTRIES,
            "bp_lut_used": len(bp_seen),
            "bp_lut_cap": MAX_BP_LUT_ENTRIES,
            "srat_used": len(srat_seen),
            "srat_cap": MAX_SRAT_RULES,
            "hook_used": len(hooks),
            "hook_cap": MAX_HOOK_ENTRIES,
            "csr_cmd_count": len(cmds),
        },
    }
    return blob, meta


# ---------------------------------------------------------------------------
# Binary Self-Verification (--verify)
# ---------------------------------------------------------------------------
def verify_p3bin(blob: bytes, expected_name: str = "") -> Tuple[bool, str]:
    if len(blob) < PACK_V3_HEADER_BYTES or (len(blob) % 8 != 0):
        return False, f"invalid size {len(blob)}"
    hdr = struct.unpack("<16I", blob[:PACK_V3_HEADER_BYTES])
    (
        magic, version, pack_id, size_bytes, stored_crc, tier,
        scfg, v31_cfg, cmd_cnt, hook_cnt,
        l1_used, cam_used, tpl_used, fmt_used, bp_used, srat_used,
    ) = hdr

    if magic != PACK_V3_MAGIC:
        return False, f"bad magic 0x{magic:08X}"
    if version != PACK_V3_VERSION:
        return False, f"bad version 0x{version:08X}"
    if size_bytes != len(blob):
        return False, f"size mismatch hdr={size_bytes} actual={len(blob)}"
    exp_size = PACK_V3_HEADER_BYTES + cmd_cnt * 16 + hook_cnt * 24
    if size_bytes != exp_size:
        return False, f"payload length mismatch hdr={size_bytes} expected={exp_size}"

    # Verify Castagnoli CRC-32C
    zeroed = bytearray(blob)
    struct.pack_into("<I", zeroed, 0x10, 0)
    calc_crc = crc32c(bytes(zeroed))
    if calc_crc != stored_crc:
        return False, f"CRC-32C mismatch stored=0x{stored_crc:08X} calc=0x{calc_crc:08X}"

    # Negative check: 1-bit tamper MUST fail CRC-32C
    tampered = bytearray(zeroed)
    tampered[-1] ^= 0x01
    if crc32c(bytes(tampered)) == stored_crc:
        return False, "1-bit tamper check failed to alter CRC-32C"

    # Bounds checks
    for label, val, cap in [
        ("l1_used", l1_used, MAX_L1_ENTRIES),
        ("cam_used", cam_used, MAX_CAM_ENTRIES),
        ("tpl_used", tpl_used, MAX_TPL_ENTRIES),
        ("fmt_used", fmt_used, MAX_FMT_ENTRIES),
        ("bp_used", bp_used, MAX_BP_LUT_ENTRIES),
        ("srat_used", srat_used, MAX_SRAT_RULES),
        ("hook_cnt", hook_cnt, MAX_HOOK_ENTRIES),
    ]:
        if val > cap:
            return False, f"{label}={val} exceeds hardware cap {cap}"

    # Parse and cross-check every command in payload
    off = PACK_V3_HEADER_BYTES
    seen_tpl = set()
    seen_l1 = set()
    seen_cam = set()
    seen_fmt = set()
    seen_bp = set()
    seen_srat = set()

    for _ in range(cmd_cnt):
        cmd64, d0_64 = struct.unpack_from("<QQ", blob, off)
        off += 16
        op = cmd64 & 0xF
        if op not in V31_VALID_CMDS:
            return False, f"unknown V31_CMD opcode {op}"
        if op == V31_CMD_BP_LUT_WE:
            addr = (cmd64 >> 4) & 0xFF
            if addr in seen_bp:
                return False, f"duplicate BP_LUT 0x{addr:02X}"
            seen_bp.add(addr)
        elif op == V31_CMD_L1_CFG_WE:
            addr = (cmd64 >> 4) & 0xFF
            uop_cnt = (d0_64 >> 1) & 0x7
            if not (1 <= uop_cnt <= 4):
                return False, f"L1[0x{addr:02X}] invalid uop_cnt={uop_cnt}"
            if addr in seen_l1:
                return False, f"duplicate L1 0x{addr:02X}"
            seen_l1.add(addr)
        elif op == V31_CMD_CAM_CFG_WE:
            idx = (cmd64 >> 4) & 0xF
            uop_cnt = (cmd64 >> 20) & 0x7
            desc_idx = (cmd64 >> 9) & 0x7FF
            if not (1 <= uop_cnt <= 4) or (desc_idx + uop_cnt > MAX_TPL_ENTRIES):
                return False, f"CAM[{idx}] invalid desc_idx={desc_idx} uop_cnt={uop_cnt}"
            if idx in seen_cam:
                return False, f"duplicate CAM idx {idx}"
            seen_cam.add(idx)
        elif op == V31_CMD_TPL_CFG_WE:
            addr = (cmd64 >> 4) & 0x7FF
            if addr in seen_tpl:
                return False, f"TPL SRAM collision at 0x{addr:03X}"
            seen_tpl.add(addr)
        elif op == V31_CMD_FMT_CFG_WE:
            idx = (cmd64 >> 4) & 0xF
            if idx >= MAX_FMT_ENTRIES:
                return False, f"FMT idx {idx} >= {MAX_FMT_ENTRIES}"
            if idx in seen_fmt:
                return False, f"duplicate FMT idx {idx}"
            seen_fmt.add(idx)
        elif op == V31_CMD_SRAT_RULE_WE:
            idx = (cmd64 >> 4) & 0x7
            if idx in seen_srat:
                return False, f"duplicate SRAT idx {idx}"
            seen_srat.add(idx)

    if (
        len(seen_l1) != l1_used
        or len(seen_cam) != cam_used
        or len(seen_tpl) != tpl_used
        or len(seen_fmt) != fmt_used
        or len(seen_bp) != bp_used
        or len(seen_srat) != srat_used
    ):
        return False, "header utilization counts mismatch decoded command stream"

    return True, f"OK ({expected_name} id={pack_id} {size_bytes}B crc32c=0x{stored_crc:08X})"


# ---------------------------------------------------------------------------
# C Header Bundle Generator
# ---------------------------------------------------------------------------
def emit_c_header(
    out_path: Path,
    compiled: List[Tuple[Dict[str, Any], bytes]],
) -> None:
    lines: List[str] = [
        "/* SPDX-License-Identifier: Apache-2.0 */",
        "/* AUTO-GENERATED by sw/packs_v3/pack_v3_compiler.py -- DO NOT EDIT BY HAND */",
        "#ifndef MOSAIC_W4_V31_PACKS_V3_BUNDLE_H_",
        "#define MOSAIC_W4_V31_PACKS_V3_BUNDLE_H_",
        "",
        "#include <stdint.h>",
        "#include <stddef.h>",
        "",
        f"#define PACK_V3_MAGIC_U32        0x{PACK_V3_MAGIC:08X}U",
        f"#define PACK_V3_VERSION_U32      0x{PACK_V3_VERSION:08X}U",
        f"#define PACK_V3_HEADER_SIZE_U32  {PACK_V3_HEADER_BYTES}U",
        f"#define PACK_V3_COUNT            {len(compiled)}U",
        "",
        "typedef struct {",
        "    uint32_t magic;",
        "    uint32_t version;",
        "    uint32_t pack_id;",
        "    uint32_t size_bytes;",
        "    uint32_t crc32c;",
        "    uint32_t tier;",
        "    uint32_t scfg_chimera;",
        "    uint32_t v31_cfg;",
        "    uint32_t cmd_count;",
        "    uint32_t hook_count;",
        "    uint32_t l1_used;",
        "    uint32_t cam_used;",
        "    uint32_t tpl_used;",
        "    uint32_t fmt_used;",
        "    uint32_t bp_lut_used;",
        "    uint32_t srat_used;",
        "} pack_v3_header_t;",
        "",
        "typedef struct {",
        "    uint64_t cmd;",
        "    uint64_t data0;",
        "} pack_v3_cmd_t;",
        "",
        "typedef struct {",
        "    uint64_t mask_match;",
        "    uint64_t ctrl;",
        "    uint64_t target_pc;",
        "} pack_v3_hook_t;",
        "",
        "typedef struct {",
        "    const char*    name;",
        "    uint32_t       pack_id;",
        "    uint32_t       tier;",
        "    uint32_t       size_bytes;",
        "    uint32_t       crc32c;",
        "    const uint8_t* data;",
        "} pack_v3_bundle_entry_t;",
        "",
    ]

    for meta, blob in compiled:
        cname = meta["name"].upper()
        lines.append(f"#define PACK_V3_ID_{cname:<24s} {meta['pack_id']}U")
    lines.append("")

    for meta, blob in compiled:
        sym = f"kPackV3Bin_{meta['name']}"
        lines.append(
            f"/* {meta['name']}: {len(blob)} bytes, CRC-32C={meta['crc32c']}, "
            f"L1={meta['utilization']['l1_used']}/256, CAM={meta['utilization']['cam_used']}/16, "
            f"TPL={meta['utilization']['tpl_used']}/2048, FMT={meta['utilization']['fmt_used']}/4 */"
        )
        lines.append(f"static const uint8_t {sym}[{len(blob)}] = {{")
        for off in range(0, len(blob), 12):
            chunk = ", ".join(f"0x{b:02X}" for b in blob[off : off + 12])
            lines.append(f"    {chunk},")
        lines.append("};")
        lines.append("")

    lines.append("static const pack_v3_bundle_entry_t kPackV3Bundle[PACK_V3_COUNT] = {")
    for meta, blob in compiled:
        sym = f"kPackV3Bin_{meta['name']}"
        lines.append(
            f"    {{\"{meta['name']}\", {meta['pack_id']}U, {meta['tier']}U, "
            f"{len(blob)}U, 0x{meta['crc32c_u32']:08X}U, {sym}}},"
        )
    lines.append("};")
    lines.append("")

    # Inline C/C++ Castagnoli CRC-32C verifier for live testbench / runtime verification
    lines.extend([
        "static inline uint32_t PackV3CalcCrc32c(const uint8_t* data, size_t len) {",
        "    uint32_t c = 0xFFFFFFFFU;",
        "    for (size_t i = 0; i < len; ++i) {",
        "        uint8_t b = (i >= 16U && i < 20U) ? 0U : data[i];",
        "        c ^= (uint32_t)b;",
        "        for (int k = 0; k < 8; ++k) {",
        "            c = (c & 1U) ? ((c >> 1) ^ 0x82F63B78U) : (c >> 1);",
        "        }",
        "    }",
        "    return c ^ 0xFFFFFFFFU;",
        "}",
        "",
        "static inline int PackV3VerifyBlob(const uint8_t* data, size_t len) {",
        "    if (len < PACK_V3_HEADER_SIZE_U32 || (len & 7U) != 0U) return 0;",
        "    const pack_v3_header_t* h = (const pack_v3_header_t*)data;",
        "    if (h->magic != PACK_V3_MAGIC_U32 || h->version != PACK_V3_VERSION_U32) return 0;",
        "    if (h->size_bytes != (uint32_t)len) return 0;",
        "    const uint32_t exp_sz = PACK_V3_HEADER_SIZE_U32 + h->cmd_count * 16U + h->hook_count * 24U;",
        "    if (h->size_bytes != exp_sz) return 0;",
        "    return (PackV3CalcCrc32c(data, len) == h->crc32c) ? 1 : 0;",
        "}",
        "",
        "#endif /* MOSAIC_W4_V31_PACKS_V3_BUNDLE_H_ */",
        "",
    ])

    text = "\n".join(lines)
    if "\u00b7" in text:
        raise ValueError("Forbidden U+00B7 character detected in generated C header!")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(text, encoding="utf-8")


# ---------------------------------------------------------------------------
# CLI Driver
# ---------------------------------------------------------------------------
def main() -> int:
    parser = argparse.ArgumentParser(description="W4 Chimera-Omni v3.1 CRC-32C Pack v3 Compiler")
    parser.add_argument(
        "--defs-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "defs",
        help="Directory containing Pack v3 JSON definitions",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "generated",
        help="Directory for emitted .p3bin files and packs_v3_bundle.h",
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=Path(__file__).resolve().parent / "pack_v3_manifest.json",
        help="Path for emitted pack_v3_manifest.json",
    )
    parser.add_argument(
        "--verify",
        action="store_true",
        help="Run strict post-compile verification (CRC-32C, 1-bit tamper, bounds, collisions, determinism)",
    )
    args = parser.parse_args()

    def_files = sorted(args.defs_dir.glob("*.json"))
    if not def_files:
        print(f"ERROR: no Pack v3 definition files found in {args.defs_dir}", file=sys.stderr)
        return 1

    compiled: List[Tuple[Dict[str, Any], bytes]] = []
    seen_ids = set()
    seen_names = set()

    args.out_dir.mkdir(parents=True, exist_ok=True)

    for df in def_files:
        raw_text = df.read_text(encoding="utf-8")
        if "\u00b7" in raw_text:
            print(f"ERROR: forbidden U+00B7 found in {df}", file=sys.stderr)
            return 1
        defn = json.loads(raw_text)
        blob, meta = compile_pack(defn)
        if meta["pack_id"] in seen_ids:
            print(f"ERROR: duplicate pack_id {meta['pack_id']} in {df}", file=sys.stderr)
            return 1
        if meta["name"] in seen_names:
            print(f"ERROR: duplicate pack name {meta['name']} in {df}", file=sys.stderr)
            return 1
        seen_ids.add(meta["pack_id"])
        seen_names.add(meta["name"])
        compiled.append((meta, blob))

    # Sort deterministically by pack_id
    compiled.sort(key=lambda x: x[0]["pack_id"])

    repo_root = Path(__file__).resolve().parent.parent.parent

    def _portable_path(p: Path) -> str:
        try:
            return str(p.resolve().relative_to(repo_root.resolve()))
        except ValueError:
            return p.name

    # Emit .p3bin binaries
    for meta, blob in compiled:
        p3_path = args.out_dir / f"{meta['name']}.p3bin"
        p3_path.write_bytes(blob)
        meta["p3bin_path"] = _portable_path(p3_path)

    # Emit C header bundle
    header_path = args.out_dir / "packs_v3_bundle.h"
    emit_c_header(header_path, compiled)

    # Emit JSON manifest
    manifest = {
        "schema": "w4_v31_pack_v3_manifest_v1",
        "compiler": "sw/packs_v3/pack_v3_compiler.py",
        "version": "3.1.0",
        "crc_algorithm": "CRC-32C (Castagnoli reflected poly 0x82F63B78)",
        "pack_count": len(compiled),
        "tier1_count": sum(1 for m, _ in compiled if m["tier"] == 1),
        "tier2_count": sum(1 for m, _ in compiled if m["tier"] == 2),
        "bundle_header": _portable_path(header_path),
        "packs": [
            {k: v for k, v in m.items() if not k.endswith("_u32")}
            for m, _ in compiled
        ],
    }
    manifest_text = json.dumps(manifest, indent=2) + "\n"
    if "\u00b7" in manifest_text:
        print("ERROR: forbidden U+00B7 found in manifest!", file=sys.stderr)
        return 1
    args.manifest.write_text(manifest_text, encoding="utf-8")

    print(f"Compiled {len(compiled)} Pack v3 binaries -> {args.out_dir}")
    for meta, _ in compiled:
        u = meta["utilization"]
        print(
            f"  [#{meta['pack_id']:02d} T{meta['tier']}] {meta['name']:<22s} "
            f"{meta['size_bytes']:5d}B  CRC32C={meta['crc32c']}  "
            f"L1={u['l1_used']:3d}/256 CAM={u['cam_used']:2d}/16 "
            f"TPL={u['tpl_used']:3d}/2048 FMT={u['fmt_used']}/4 "
            f"LUT={u['bp_lut_used']:3d}/256 SRAT={u['srat_used']}/8 HOOK={u['hook_used']}/16"
        )

    if args.verify:
        print("Running --verify self-check across all Pack v3 binaries...")
        for meta, orig_blob in compiled:
            p3_path = args.out_dir / f"{meta['name']}.p3bin"
            disk_blob = p3_path.read_bytes()
            if disk_blob != orig_blob:
                print(f"FAIL: disk blob mismatch for {meta['name']}", file=sys.stderr)
                return 1
            ok, msg = verify_p3bin(disk_blob, meta["name"])
            if not ok:
                print(f"FAIL: {meta['name']}: {msg}", file=sys.stderr)
                return 1
            # Recompile determinism check
            df = args.defs_dir / f"{meta['name']}.json"
            if df.exists():
                blob2, _ = compile_pack(json.loads(df.read_text(encoding="utf-8")))
                if blob2 != orig_blob:
                    print(f"FAIL: non-deterministic recompile for {meta['name']}", file=sys.stderr)
                    return 1
            print(f"  [VERIFY PASS] {msg}")
        print(f"ALL {len(compiled)} PACK v3 BINARIES PASSED --verify (0 conflicts, CRC-32C + 1-bit tamper OK)!")

    return 0


if __name__ == "__main__":
    sys.exit(main())
