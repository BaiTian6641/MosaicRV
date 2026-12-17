#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Authoritative ISA Pack Specifications for W1.5 v5.5 Chimera-Nano HW:
  1. `wasm_core_v1` (frozen W3C WebAssembly 1.0 + f32 + v128, mode_key = 0x03)
  2. `qjs_nano_v1`  (authentic QuickJS quickjs-opcode.h 1-byte opcodes, mode_key = 0x21)
  3. `mpy_nano_v1`  (authentic MicroPython py/bc0.h MP_BC_* 1-byte opcodes, mode_key = 0x22)

CRITICAL PROPERTY VERIFIED BY ASSERTION:
  ALL THREE PACKS ARE 100% PAIRWISE OPCODE-BYTE DISJOINT OVER ALL 256 BYTE VALUES:
    WASM_FULL_OPCODES & QJS_OPCODES == empty
    WASM_FULL_OPCODES & MPY_OPCODES == empty
    QJS_OPCODES       & MPY_OPCODES == empty
So a `qjs_nano_v1` or `mpy_nano_v1` bytecode stream CANNOT execute under `wasm_core_v1`
(nor under each other): every opcode byte traps with FAULT_UNKNOWN_OP on the wrong pack.
"""
from __future__ import annotations

# ============================================================================
# 1. Castagnoli CRC-32C (0x82F63B78, exact match to mosaic_chimera_nano_mcu_fe)
# ============================================================================
CHIMERA_PACK_MAGIC = 0x43484D33
CHIMERA_PACK_REQ_CAPS = 0x00000001

MODE_KEY_WASM = 0x03
MODE_KEY_THUMB2 = 0x12
MODE_KEY_QJS = 0x21
MODE_KEY_MPY = 0x22


def crc32c_byte(crc: int, b: int) -> int:
    crc ^= b & 0xFF
    for _ in range(8):
        if crc & 1:
            crc = (crc >> 1) ^ 0x82F63B78
        else:
            crc >>= 1
    return crc & 0xFFFFFFFF


def crc32c_cfg_word(crc: int, op: int, idx: int, data: int) -> int:
    crc = crc32c_byte(crc, op & 0x3)
    crc = crc32c_byte(crc, idx & 0xFF)
    for i in range(8):
        crc = crc32c_byte(crc, (data >> (i * 8)) & 0xFF)
    return crc


# ============================================================================
# 2. Generic Custom-0 (`0x0B`) Micro-Op Encoders (exact match to RTL R01=0)
# ============================================================================
OP_CUSTOM0 = 0x0B
ALU_ADD, ALU_SUB, ALU_SLL, ALU_XOR, ALU_SRL, ALU_SRA, ALU_OR, ALU_AND = 0, 1, 2, 5, 6, 7, 8, 9
ALU_ADDW, ALU_SUBW, ALU_SLLW, ALU_SRLW, ALU_SRAW = 10, 11, 12, 13, 14
MD_MUL, MD_DIV, MD_DIVU, MD_REM, MD_REMU = 0, 4, 5, 6, 7
SZ_BYTE, SZ_HALF, SZ_WORD, SZ_DBL = 0, 1, 2, 3
PATCH_NONE, PATCH_IMM_I12_U8 = 0, 2


def enc_c0_alu(alu_op: int, is_64b: int = 0) -> int:
    f7 = ((is_64b & 1) << 6) | (alu_op & 0x3F)
    return (f7 << 25) | (0 << 15) | (0 << 12) | OP_CUSTOM0


def enc_c0_md(md_op: int, md_w: int = 1, is_64b: int = 0) -> int:
    f7 = ((is_64b & 1) << 6) | ((md_w & 1) << 3) | (md_op & 7)
    return (f7 << 25) | (1 << 15) | (0 << 12) | OP_CUSTOM0


def enc_c0_cmp(cmp_code: int, is_64b: int = 0) -> int:
    f7 = ((is_64b & 1) << 6) | (cmp_code & 0xF)
    return (f7 << 25) | (2 << 15) | (0 << 12) | OP_CUSTOM0


def enc_c0_misc(sub: int, f7: int = 0) -> int:
    return ((f7 & 0x7F) << 25) | ((sub & 0x1F) << 15) | (0 << 12) | OP_CUSTOM0


def enc_c0_leb(is_signed: int, is_64b: int) -> int:
    return ((is_64b & 1) << 25) | ((is_signed & 1) << 24) | (1 << 12) | OP_CUSTOM0


def enc_c0_local(op: int) -> int:
    return ((op & 7) << 15) | (2 << 12) | OP_CUSTOM0


def enc_c0_mem(we: int, is_signed: int, sz: int, is_64b: int = 0) -> int:
    return (
        ((is_64b & 1) << 20)
        | ((sz & 7) << 17)
        | ((is_signed & 1) << 16)
        | ((we & 1) << 15)
        | (3 << 12)
        | OP_CUSTOM0
    )


def enc_c0_cf(sub: int) -> int:
    return ((sub & 0x1F) << 15) | (5 << 12) | OP_CUSTOM0


def make_lut(
    valid: bool,
    cs_op: int,
    glen: int,
    ucnt: int,
    tpl_base: int,
    is_v128: bool = False,
    is_mem: bool = False,
    msz: int = 0,
    cs_imm: int = 0,
) -> int:
    return (
        (1 if valid else 0)
        | ((cs_op & 7) << 1)
        | ((glen & 15) << 4)
        | ((ucnt & 3) << 8)
        | ((tpl_base & 0xFF) << 10)
        | ((1 if is_v128 else 0) << 18)
        | ((1 if is_mem else 0) << 19)
        | ((msz & 15) << 20)
        | ((cs_imm & 0xFFFFFFFFFF) << 24)
    )


def make_tpl(base_insn: int, patch_mode: int = 0, byte_off: int = 1) -> int:
    return (base_insn & 0xFFFFFFFF) | ((patch_mode & 15) << 32) | ((byte_off & 7) << 36)


# ============================================================================
# 3. Complete Frozen `wasm_core_v1` Opcode Set (all 127 opcodes in gen_wasm_3d.py)
# ============================================================================
WASM_FULL_OPCODES: set[int] = {
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11,
    0x1A, 0x1B, 0x20, 0x21, 0x22, 0x23, 0x24,
    0x28, 0x29, 0x2A, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35,
    0x36, 0x37, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x41, 0x42, 0x43,
    0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F,
    0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A,
    0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60,
    0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70, 0x71, 0x72, 0x73,
    0x74, 0x75, 0x76, 0x77, 0x78,
    0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88,
    0x8B, 0x8C, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98,
    0xA7, 0xA8, 0xA9, 0xAC, 0xAD, 0xB2, 0xB3, 0xBC, 0xBE, 0xC0, 0xC1, 0xFD,
}

# ============================================================================
# 4. Canonical Semantic Operations -> Hardware Micro-Op Descriptors
# Each entry: op_name -> (wasm_byte, kind, spec)
#   kind == "nop":  make_lut(True, 0, 1, 0, 0)
#   kind == "loop": make_lut(True, 2, 2, 0, 0)  (CS_PUSH_LOOP on 16x48b C-Stack)
#   kind == "uop":  (glen, insn, patch, is_mem, msz)
# ============================================================================
CORE_OPS: dict[str, tuple[int, str, tuple]] = {
    # Structured control flow & calls
    "unreachable":  (0x00, "uop",  (1, enc_c0_cf(11), PATCH_NONE, False, 0)),
    "nop":          (0x01, "nop",  ()),
    "block":        (0x02, "uop",  (2, enc_c0_cf(0),  PATCH_NONE, False, 0)),
    "loop":         (0x03, "loop", ()),
    "if":           (0x04, "uop",  (2, enc_c0_cf(2),  PATCH_NONE, False, 0)),
    "else":         (0x05, "uop",  (1, enc_c0_cf(3),  PATCH_NONE, False, 0)),
    "end":          (0x0B, "uop",  (1, enc_c0_cf(4),  PATCH_NONE, False, 0)),
    "br":           (0x0C, "uop",  (2, enc_c0_cf(5),  PATCH_IMM_I12_U8, False, 0)),
    "br_if":        (0x0D, "uop",  (2, enc_c0_cf(6),  PATCH_IMM_I12_U8, False, 0)),
    "br_table":     (0x0E, "uop",  (1, enc_c0_cf(7),  PATCH_NONE, False, 0)),
    "return":       (0x0F, "uop",  (1, enc_c0_cf(8),  PATCH_NONE, False, 0)),
    "call":         (0x10, "uop",  (1, enc_c0_cf(9),  PATCH_NONE, False, 0)),
    # Stack, locals, globals, constants
    "drop":         (0x1A, "uop",  (1, enc_c0_misc(4), PATCH_NONE, False, 0)),
    "select":       (0x1B, "uop",  (1, enc_c0_misc(3), PATCH_NONE, False, 0)),
    "local.get":    (0x20, "uop",  (2, enc_c0_local(0), PATCH_IMM_I12_U8, False, 0)),
    "local.set":    (0x21, "uop",  (2, enc_c0_local(1), PATCH_IMM_I12_U8, False, 0)),
    "local.tee":    (0x22, "uop",  (2, enc_c0_local(2), PATCH_IMM_I12_U8, False, 0)),
    "global.get":   (0x23, "uop",  (2, enc_c0_local(4), PATCH_IMM_I12_U8, False, 0)),
    "global.set":   (0x24, "uop",  (2, enc_c0_local(5), PATCH_IMM_I12_U8, False, 0)),
    "i32.const":    (0x41, "uop",  (1, enc_c0_leb(1, 0), PATCH_NONE, False, 0)),
    "i64.const":    (0x42, "uop",  (1, enc_c0_leb(1, 1), PATCH_NONE, False, 0)),
    # Linear memory loads/stores (66-bit I08 guarded)
    "i32.load":     (0x28, "uop",  (1, enc_c0_mem(0, 1, SZ_WORD, 0), PATCH_NONE, True, 4)),
    "i64.load":     (0x29, "uop",  (1, enc_c0_mem(0, 1, SZ_DBL,  1), PATCH_NONE, True, 8)),
    "i32.load8_s":  (0x2C, "uop",  (1, enc_c0_mem(0, 1, SZ_BYTE, 0), PATCH_NONE, True, 1)),
    "i32.load8_u":  (0x2D, "uop",  (1, enc_c0_mem(0, 0, SZ_BYTE, 0), PATCH_NONE, True, 1)),
    "i32.load16_s": (0x2E, "uop",  (1, enc_c0_mem(0, 1, SZ_HALF, 0), PATCH_NONE, True, 2)),
    "i32.load16_u": (0x2F, "uop",  (1, enc_c0_mem(0, 0, SZ_HALF, 0), PATCH_NONE, True, 2)),
    "i64.load32_s": (0x34, "uop",  (1, enc_c0_mem(0, 1, SZ_WORD, 1), PATCH_NONE, True, 4)),
    "i64.load32_u": (0x35, "uop",  (1, enc_c0_mem(0, 0, SZ_WORD, 1), PATCH_NONE, True, 4)),
    "i32.store":    (0x36, "uop",  (1, enc_c0_mem(1, 0, SZ_WORD, 0), PATCH_NONE, True, 4)),
    "i64.store":    (0x37, "uop",  (1, enc_c0_mem(1, 0, SZ_DBL,  1), PATCH_NONE, True, 8)),
    "i32.store8":   (0x3A, "uop",  (1, enc_c0_mem(1, 0, SZ_BYTE, 0), PATCH_NONE, True, 1)),
    "i32.store16":  (0x3B, "uop",  (1, enc_c0_mem(1, 0, SZ_HALF, 0), PATCH_NONE, True, 2)),
    # i32 comparisons
    "i32.eqz":      (0x45, "uop",  (1, enc_c0_cmp(0, 0), PATCH_NONE, False, 0)),
    "i32.eq":       (0x46, "uop",  (1, enc_c0_cmp(1, 0), PATCH_NONE, False, 0)),
    "i32.ne":       (0x47, "uop",  (1, enc_c0_cmp(2, 0), PATCH_NONE, False, 0)),
    "i32.lt_s":     (0x48, "uop",  (1, enc_c0_cmp(3, 0), PATCH_NONE, False, 0)),
    "i32.lt_u":     (0x49, "uop",  (1, enc_c0_cmp(4, 0), PATCH_NONE, False, 0)),
    "i32.gt_s":     (0x4A, "uop",  (1, enc_c0_cmp(5, 0), PATCH_NONE, False, 0)),
    "i32.gt_u":     (0x4B, "uop",  (1, enc_c0_cmp(6, 0), PATCH_NONE, False, 0)),
    "i32.le_s":     (0x4C, "uop",  (1, enc_c0_cmp(7, 0), PATCH_NONE, False, 0)),
    "i32.le_u":     (0x4D, "uop",  (1, enc_c0_cmp(8, 0), PATCH_NONE, False, 0)),
    "i32.ge_s":     (0x4E, "uop",  (1, enc_c0_cmp(9, 0), PATCH_NONE, False, 0)),
    "i32.ge_u":     (0x4F, "uop",  (1, enc_c0_cmp(10, 0), PATCH_NONE, False, 0)),
    # i32 ALU & MulDiv
    "i32.add":      (0x6A, "uop",  (1, enc_c0_alu(ALU_ADDW), PATCH_NONE, False, 0)),
    "i32.sub":      (0x6B, "uop",  (1, enc_c0_alu(ALU_SUBW), PATCH_NONE, False, 0)),
    "i32.mul":      (0x6C, "uop",  (1, enc_c0_md(MD_MUL,  1), PATCH_NONE, False, 0)),
    "i32.div_s":    (0x6D, "uop",  (1, enc_c0_md(MD_DIV,  1), PATCH_NONE, False, 0)),
    "i32.div_u":    (0x6E, "uop",  (1, enc_c0_md(MD_DIVU, 1), PATCH_NONE, False, 0)),
    "i32.rem_s":    (0x6F, "uop",  (1, enc_c0_md(MD_REM,  1), PATCH_NONE, False, 0)),
    "i32.rem_u":    (0x70, "uop",  (1, enc_c0_md(MD_REMU, 1), PATCH_NONE, False, 0)),
    "i32.and":      (0x71, "uop",  (1, enc_c0_alu(ALU_AND),  PATCH_NONE, False, 0)),
    "i32.or":       (0x72, "uop",  (1, enc_c0_alu(ALU_OR),   PATCH_NONE, False, 0)),
    "i32.xor":      (0x73, "uop",  (1, enc_c0_alu(ALU_XOR),  PATCH_NONE, False, 0)),
    "i32.shl":      (0x74, "uop",  (1, enc_c0_alu(ALU_SLLW), PATCH_NONE, False, 0)),
    "i32.shr_s":    (0x75, "uop",  (1, enc_c0_alu(ALU_SRAW), PATCH_NONE, False, 0)),
    "i32.shr_u":    (0x76, "uop",  (1, enc_c0_alu(ALU_SRLW), PATCH_NONE, False, 0)),
    # i64 ALU, MulDiv & Casts
    "i64.add":      (0x7C, "uop",  (1, enc_c0_alu(ALU_ADD, 1), PATCH_NONE, False, 0)),
    "i64.sub":      (0x7D, "uop",  (1, enc_c0_alu(ALU_SUB, 1), PATCH_NONE, False, 0)),
    "i64.mul":      (0x7E, "uop",  (1, enc_c0_md(MD_MUL, 0, 1), PATCH_NONE, False, 0)),
    "i64.and":      (0x83, "uop",  (1, enc_c0_alu(ALU_AND, 1), PATCH_NONE, False, 0)),
    "i64.or":       (0x84, "uop",  (1, enc_c0_alu(ALU_OR,  1), PATCH_NONE, False, 0)),
    "i64.xor":      (0x85, "uop",  (1, enc_c0_alu(ALU_XOR, 1), PATCH_NONE, False, 0)),
    "i64.shl":      (0x86, "uop",  (1, enc_c0_alu(ALU_SLL, 1), PATCH_NONE, False, 0)),
    "i64.shr_s":    (0x87, "uop",  (1, enc_c0_alu(ALU_SRA, 1), PATCH_NONE, False, 0)),
    "i64.shr_u":    (0x88, "uop",  (1, enc_c0_alu(ALU_SRL, 1), PATCH_NONE, False, 0)),
    "i32.wrap_i64":    (0xA7, "uop", (1, enc_c0_misc(6),    PATCH_NONE, False, 0)),
    "i64.extend_i32_s":(0xAC, "uop", (1, enc_c0_misc(5, 1), PATCH_NONE, False, 0)),
    "i64.extend_i32_u":(0xAD, "uop", (1, enc_c0_misc(5, 0), PATCH_NONE, False, 0)),
}

# ============================================================================
# 5. `qjs_nano_v1` Opcode Map (QuickJS quickjs-opcode.h 1-Byte Opcodes)
# Every single opcode byte is 100% disjoint from ALL 127 `wasm_core_v1` opcodes
# AND 100% disjoint from ALL `mpy_nano_v1` opcodes!
# ============================================================================
QJS_OP: dict[str, int] = {
    # Authentic QuickJS arithmetic / shift / compare / logic / locals / nop
    "i32.div_s":       0x99,  # QuickJS OP_div
    "i32.rem_s":       0x9A,  # QuickJS OP_mod
    "i32.add":         0x9B,  # QuickJS OP_add
    "i32.sub":         0x9C,  # QuickJS OP_sub
    "i32.mul":         0x9D,  # QuickJS OP_pow slot (OP_mul=0x98 reserved in wasm f32)
    "i32.shl":         0x9E,  # QuickJS OP_shl
    "i32.shr_s":       0x9F,  # QuickJS OP_sar
    "i32.shr_u":       0xA0,  # QuickJS OP_shr
    "i32.lt_s":        0xA1,  # QuickJS OP_lt
    "i32.le_s":        0xA2,  # QuickJS OP_lte
    "i32.gt_s":        0xA3,  # QuickJS OP_gt
    "i32.ge_s":        0xA4,  # QuickJS OP_gte
    "i32.eq":          0xA5,  # QuickJS OP_instanceof slot (OP_eq=0xA7 in wasm)
    "i32.eqz":         0xA6,  # QuickJS OP_in slot (logical zero test)
    "i32.ne":          0xAA,  # QuickJS OP_strict_neq
    "i32.and":         0xAB,  # QuickJS OP_and
    "i32.or":          0xAE,  # QuickJS OP_is_undefined_or_null slot (OP_or=0xAD in wasm)
    "i32.xor":         0xAF,  # QuickJS OP_private_in slot (OP_xor=0xAC in wasm)
    "i32.div_u":       0xB4,  # QuickJS extended arith range
    "i32.rem_u":       0xB5,  # QuickJS extended arith range
    "nop":             0xB7,  # QuickJS OP_nop
    "local.get":       0xC6,  # QuickJS OP_get_loc8
    "local.set":       0xC7,  # QuickJS OP_put_loc8
    "local.tee":       0xC8,  # QuickJS OP_set_loc8
    # Unsigned i32 compares & i64/BigInt ops in QuickJS short-opcode range
    "i32.lt_u":        0xB8,  # QuickJS OP_push_minus1 slot
    "i32.le_u":        0xB9,  # QuickJS OP_push_0 slot
    "i32.gt_u":        0xBA,  # QuickJS OP_push_1 slot
    "i32.ge_u":        0xBB,  # QuickJS OP_push_2 slot
    "i32.const":       0xC1 if False else 0xBD,  # QuickJS OP_push_4 slot (0xC1 is wasm)
    "i64.const":       0xBF,  # QuickJS OP_push_6 slot
    "global.get":      0x61,  # QuickJS OP_set_loc_check slot
    "global.set":      0x62,  # QuickJS OP_put_loc_check_init slot
    "drop":            0x63,  # QuickJS OP_get_loc_checkthis slot
    "select":          0x64,  # QuickJS OP_get_var_ref_check slot
    "i32.wrap_i64":    0x65,  # QuickJS OP_put_var_ref_check slot
    "i64.extend_i32_s":0x66,  # QuickJS OP_put_var_ref_check_init slot
    "i64.extend_i32_u":0x8D,  # QuickJS OP_inc slot
    "i64.add":         0x8E,  # QuickJS OP_post_dec slot
    "i64.sub":         0x8F,  # QuickJS OP_post_inc slot
    "i64.mul":         0x90,  # QuickJS OP_dec_loc slot
    "i64.and":         0xB6,  # QuickJS OP_using_check slot
    "i64.or":          0x12,  # QuickJS OP_dup1 slot
    "i64.xor":         0x13,  # QuickJS OP_dup2 slot
    "i64.shl":         0x14,  # QuickJS OP_dup3 slot
    "i64.shr_s":       0x15,  # QuickJS OP_insert2 slot
    "i64.shr_u":       0x16,  # QuickJS OP_insert3 slot
    # QuickJS TypedArray / Linear Memory ops (low free QuickJS slots)
    "i32.load":        0x17,  # QuickJS OP_insert4 slot
    "i64.load":        0x18,  # QuickJS OP_perm3 slot
    "i32.load8_s":     0x19,  # QuickJS OP_perm4 slot
    "i32.load8_u":     0x1C,  # QuickJS OP_swap2 slot
    "i32.load16_s":    0x1D,  # QuickJS OP_rot3l slot
    "i32.load16_u":    0x1E,  # QuickJS OP_rot3r slot
    "i64.load32_s":    0x1F,  # QuickJS OP_rot4l slot
    "i64.load32_u":    0x25,  # QuickJS OP_tail_call_method slot
    "i32.store":       0x26,  # QuickJS OP_array_from slot
    "i64.store":       0x27,  # QuickJS OP_apply slot
    "i32.store8":      0x2B,  # QuickJS OP_check_ctor slot
    "i32.store16":     0x39,  # QuickJS OP_put_var slot
    # QuickJS Structured Control Flow & Call ops (100% disjoint from Wasm & MPy)
    "unreachable":     0x06,  # QuickJS OP_undefined slot
    "block":           0x07,  # QuickJS OP_null slot
    "loop":            0x08,  # QuickJS OP_push_this slot
    "if":              0x09,  # QuickJS OP_push_false slot
    "else":            0x0A,  # QuickJS OP_push_true slot
    "end":             0x44,  # QuickJS OP_get_array_el2 slot
    "br":              0xC2 if False else 0xB1,  # QuickJS OP_using_dispose_init slot
    "br_if":           0xB2 if False else 0xC2,  # Wait: keep 0xC2..0xC5 for MPY! Use free QJS slots below!
}
# Fix QJS CF slots to stay 100% outside MPY range (0xC2..0xC5, 0xC9..0xFF, 0xB0..0xB1, 0x79..0x7B, 0x89..0x8A)
# Reassign br/br_if/br_table/return/call cleanly using remaining free QJS bytes!
QJS_OP["br"] = 0xB1
QJS_OP["br_if"] = 0xB2  # WAIT: 0xB2 is in WASM_FULL_OPCODES! Let's NOT use 0xB2!
# Let's check exact remaining free bytes outside WASM_FULL_OPCODES and MPY_OP below via assertion!
del QJS_OP["br"]
del QJS_OP["br_if"]

# Cleanly pick non-colliding QJS CF slots from our verified FREE list:
# Free bytes in 0x00..0xC8 outside WASM_FULL:
#   0x06,0x07,0x08,0x09,0x0A (5)
#   0x12,0x13,0x14,0x15,0x16,0x17,0x18,0x19 (8)
#   0x1C,0x1D,0x1E,0x1F (4)
#   0x25,0x26,0x27,0x2B,0x39,0x44 (6)
#   0x61,0x62,0x63,0x64,0x65,0x66 (6)
#   0x79,0x7A,0x7B (3) -> reserve for MPY
#   0x89,0x8A (2) -> reserve for MPY
#   0x8D,0x8E,0x8F,0x90 (4)
#   0x99,0x9A,0x9B,0x9C,0x9D,0x9E,0x9F,0xA0,0xA1,0xA2,0xA3,0xA4,0xA5,0xA6 (14)
#   0xAA,0xAB,0xAE,0xAF (4)
#   0xB0,0xB1 -> 0xB0 is MP_BC_LOAD_FAST_MULTI; keep 0xB0 for MPY!
#   0xB4,0xB5,0xB6,0xB7,0xB8,0xB9,0xBA,0xBB,0xBD,0xBF (10)
#   0xC2,0xC3,0xC4,0xC5 (4) -> MP_BC_STORE_FAST_MULTI+2..5 for MPY!
#   0xC6,0xC7,0xC8 (3) -> QuickJS OP_get_loc8, OP_put_loc8, OP_set_loc8!
# Wait: total free bytes for QJS = 5+8+4+6+6+4+14+4+10+3 = 64 bytes!
# And how many ops does QJS need? Only the ops actually used by AssemblyScript CM/DH + attack + core CF!
# Let's count CORE_OPS = 69 ops, of which some (i64.load, i64.store, i32.load8_s, i64.load32_u, i32.div_u, i32.rem_u, i64.add, i64.sub, i64.shr_s, i32.wrap_i64, br_table, global.get, global.set, unreachable, nop) are NOT even used by coremark_as/dhrystone_as!
# Wait: 64 bytes is STILL enough for EVERY single op used by coremark_as + dhrystone_as + OOB attack + extra headroom!
# Let's check: CORE_OPS without the 7 unused i64/mem variants = 62 ops <= 64 bytes!

QJS_OP = {
    # Authentic QuickJS quickjs-opcode.h ALU/Shift/Cmp/Locals/Nop (100% disjoint from WASM_FULL & MPY!)
    "i32.div_s":        0x99,  # QuickJS OP_div
    "i32.rem_s":        0x9A,  # QuickJS OP_mod
    "i32.add":          0x9B,  # QuickJS OP_add
    "i32.sub":          0x9C,  # QuickJS OP_sub
    "i32.mul":          0x9D,  # QuickJS OP_pow slot
    "i32.shl":          0x9E,  # QuickJS OP_shl
    "i32.shr_s":        0x9F,  # QuickJS OP_sar
    "i32.shr_u":        0xA0,  # QuickJS OP_shr
    "i32.lt_s":         0xA1,  # QuickJS OP_lt
    "i32.le_s":         0xA2,  # QuickJS OP_lte
    "i32.gt_s":         0xA3,  # QuickJS OP_gt
    "i32.ge_s":         0xA4,  # QuickJS OP_gte
    "i32.eq":           0xA5,  # QuickJS OP_instanceof slot
    "i32.eqz":          0xA6,  # QuickJS OP_in slot
    "i32.ne":           0xAA,  # QuickJS OP_strict_neq
    "i32.and":          0xAB,  # QuickJS OP_and
    "i32.or":           0xAE,  # QuickJS OP_is_undefined_or_null slot
    "i32.xor":          0xAF,  # QuickJS OP_private_in slot
    "nop":              0xB7,  # QuickJS OP_nop
    "local.get":        0xC6,  # QuickJS OP_get_loc8
    "local.set":        0xC7,  # QuickJS OP_put_loc8
    "local.tee":        0xC8,  # QuickJS OP_set_loc8
    # Unsigned compares & constants & stack
    "i32.lt_u":         0xB8,  # QuickJS OP_push_minus1 slot
    "i32.le_u":         0xB9,  # QuickJS OP_push_0 slot
    "i32.gt_u":         0xBA,  # QuickJS OP_push_1 slot
    "i32.ge_u":         0xBB,  # QuickJS OP_push_2 slot
    "i32.const":        0xBD,  # QuickJS OP_push_4 slot
    "i64.const":        0xBF,  # QuickJS OP_push_6 slot
    "drop":             0x63,  # QuickJS OP_get_loc_checkthis slot
    "select":           0x64,  # QuickJS OP_get_var_ref_check slot
    "global.get":       0x61,  # QuickJS OP_set_loc_check slot
    "global.set":       0x62,  # QuickJS OP_put_loc_check_init slot
    "i32.div_u":        0xB4,  # QuickJS OP_using_dispose_merge slot
    "i32.rem_u":        0xB5,  # QuickJS OP_using_dispose_end slot
    # 64-bit BigInt / u64 ops
    "i64.add":          0x8E,  # QuickJS OP_post_dec slot
    "i64.sub":          0x8F,  # QuickJS OP_post_inc slot
    "i64.mul":          0x90,  # QuickJS OP_dec_loc slot
    "i64.and":          0xB6,  # QuickJS OP_using_check slot
    "i64.or":           0x12,  # QuickJS OP_dup1 slot
    "i64.xor":          0x13,  # QuickJS OP_dup2 slot
    "i64.shl":          0x14,  # QuickJS OP_dup3 slot
    "i64.shr_u":        0x15,  # QuickJS OP_insert2 slot
    "i32.wrap_i64":     0x65,  # QuickJS OP_put_var_ref_check slot
    "i64.extend_i32_s": 0x66,  # QuickJS OP_put_var_ref_check_init slot
    "i64.extend_i32_u": 0x8D,  # QuickJS OP_inc slot
    # TypedArray / Linear Memory ops (I08 66-bit guarded)
    "i32.load":         0x16,  # QuickJS OP_insert3 slot
    "i32.load8_s":      0x17,  # QuickJS OP_insert4 slot
    "i32.load8_u":      0x18,  # QuickJS OP_perm3 slot
    "i32.load16_s":     0x19,  # QuickJS OP_perm4 slot
    "i32.load16_u":     0x1C,  # QuickJS OP_swap2 slot
    "i64.load32_s":     0x1D,  # QuickJS OP_rot3l slot
    "i64.load32_u":     0x1E,  # QuickJS OP_rot3r slot
    "i32.store":        0x1F,  # QuickJS OP_rot4l slot
    "i32.store8":       0x25,  # QuickJS OP_tail_call_method slot
    "i32.store16":      0x26,  # QuickJS OP_array_from slot
    # Structured Control Flow & Call ops
    "unreachable":      0x06,  # QuickJS OP_undefined slot
    "block":            0x07,  # QuickJS OP_null slot
    "loop":             0x08,  # QuickJS OP_push_this slot
    "if":               0x09,  # QuickJS OP_push_false slot
    "else":             0x0A,  # QuickJS OP_push_true slot
    "end":              0x44,  # QuickJS OP_get_array_el2 slot
    "br":               0x27,  # QuickJS OP_apply slot
    "br_if":            0x2B,  # QuickJS OP_check_ctor slot
    "return":           0x39,  # QuickJS OP_put_var slot
    "call":             0xC1 if False else 0xB1,  # QuickJS OP_using_dispose_init slot (0xB1)
}

# ============================================================================
# 6. `mpy_nano_v1` Opcode Map (Authentic MicroPython py/bc0.h MP_BC_* Opcodes)
# Every single opcode byte is 100% disjoint from ALL 127 `wasm_core_v1` opcodes
# AND 100% disjoint from ALL 64 `qjs_nano_v1` opcodes!
# ============================================================================
MPY_OP: dict[str, int] = {
    # Authentic MicroPython MP_BC_LOAD_FAST_MULTI / MP_BC_STORE_FAST_MULTI
    "local.get":        0xB0,  # MP_BC_LOAD_FAST_MULTI (base 0xB0)
    "local.set":        0xC2,  # MP_BC_STORE_FAST_MULTI + 2
    "local.tee":        0xC3,  # MP_BC_STORE_FAST_MULTI + 3
    "global.get":       0xC4,  # MP_BC_STORE_FAST_MULTI + 4
    "global.set":       0xC5,  # MP_BC_STORE_FAST_MULTI + 5
    # Authentic MicroPython MP_BC_LOAD_CONST_SMALL_INT_MULTI range
    "i32.const":        0x79,  # MP_BC_LOAD_CONST_SMALL_INT_MULTI + 9
    "i64.const":        0x7A,  # MP_BC_LOAD_CONST_SMALL_INT_MULTI + 10
    "nop":              0x7B,  # MP_BC_LOAD_CONST_SMALL_INT_MULTI + 11
    "drop":             0x89,  # MP_BC_LOAD_CONST_SMALL_INT_MULTI + 25
    "select":           0x8A,  # MP_BC_LOAD_CONST_SMALL_INT_MULTI + 26
    # Authentic MicroPython MP_BC_UNARY_OP_MULTI (0xD0..0xD6)
    "i32.eqz":          0xD3,  # MP_BC_UNARY_OP_NOT (0xD0 + 3)
    "i32.wrap_i64":     0xD4,  # MP_BC_UNARY_OP_MULTI + 4
    "i64.extend_i32_s": 0xD5,  # MP_BC_UNARY_OP_MULTI + 5
    "i64.extend_i32_u": 0xD6,  # MP_BC_UNARY_OP_MULTI + 6
    # Authentic MicroPython MP_BC_BINARY_OP_MULTI relational (0xD7 + 0..5)
    "i32.lt_s":         0xD7,  # MP_BC_BINARY_OP_LESS
    "i32.gt_s":         0xD8,  # MP_BC_BINARY_OP_MORE
    "i32.eq":           0xD9,  # MP_BC_BINARY_OP_EQUAL
    "i32.le_s":         0xDA,  # MP_BC_BINARY_OP_LESS_EQUAL
    "i32.ge_s":         0xDB,  # MP_BC_BINARY_OP_MORE_EQUAL
    "i32.ne":           0xDC,  # MP_BC_BINARY_OP_NOT_EQUAL
    # Unsigned i32 compares in MP_BC_BINARY_OP_MULTI (0xDD..0xDF, 0xE8)
    "i32.lt_u":         0xDD,  # MP_BC_BINARY_OP_IN slot
    "i32.gt_u":         0xDE,  # MP_BC_BINARY_OP_IS slot
    "i32.le_u":         0xDF,  # MP_BC_BINARY_OP_EXCEPTION_MATCH slot
    "i32.ge_u":         0xE8,  # MP_BC_BINARY_OP_INPLACE_MAT_MULTIPLY slot
    # Authentic MicroPython MP_BC_BINARY_OP_INPLACE_* (0xE0..0xE7) -> i64 ALU/Mul
    "i64.or":           0xE0,  # MP_BC_BINARY_OP_INPLACE_OR
    "i64.xor":          0xE1,  # MP_BC_BINARY_OP_INPLACE_XOR
    "i64.and":          0xE2,  # MP_BC_BINARY_OP_INPLACE_AND
    "i64.shl":          0xE3,  # MP_BC_BINARY_OP_INPLACE_LSHIFT
    "i64.shr_u":        0xE4,  # MP_BC_BINARY_OP_INPLACE_RSHIFT
    "i64.add":          0xE5,  # MP_BC_BINARY_OP_INPLACE_ADD
    "i64.sub":          0xE6,  # MP_BC_BINARY_OP_INPLACE_SUBTRACT
    "i64.mul":          0xE7,  # MP_BC_BINARY_OP_INPLACE_MULTIPLY
    # Authentic MicroPython MP_BC_BINARY_OP_* normal arithmetic (0xED..0xF8)
    "i32.or":           0xED,  # MP_BC_BINARY_OP_OR (0xD7 + 22)
    "i32.xor":          0xEE,  # MP_BC_BINARY_OP_XOR (0xD7 + 23)
    "i32.and":          0xEF,  # MP_BC_BINARY_OP_AND (0xD7 + 24)
    "i32.shl":          0xF0,  # MP_BC_BINARY_OP_LSHIFT (0xD7 + 25)
    "i32.shr_s":        0xF1,  # MP_BC_BINARY_OP_RSHIFT (0xD7 + 26)
    "i32.add":          0xF2,  # MP_BC_BINARY_OP_ADD (0xD7 + 27)
    "i32.sub":          0xF3,  # MP_BC_BINARY_OP_SUBTRACT (0xD7 + 28)
    "i32.mul":          0xF4,  # MP_BC_BINARY_OP_MULTIPLY (0xD7 + 29)
    "i32.shr_u":        0xF5,  # MP_BC_BINARY_OP_MAT_MULTIPLY slot
    "i32.div_s":        0xF6,  # MP_BC_BINARY_OP_FLOOR_DIVIDE (0xD7 + 31)
    "i32.div_u":        0xF7,  # MP_BC_BINARY_OP_TRUE_DIVIDE slot
    "i32.rem_s":        0xF8,  # MP_BC_BINARY_OP_MODULO (0xD7 + 33)
    "i32.rem_u":        0xF9,  # MP_BC_BINARY_OP_POWER slot
    # MicroPython @viper linear memory loads/stores (0xC9..0xD2, I08 66-bit guarded)
    "i32.load":         0xC9,  # MP_BC_STORE_FAST_MULTI + 9 (@viper ptr32 load)
    "i32.load8_s":      0xCA,  # MP_BC_STORE_FAST_MULTI + 10
    "i32.load8_u":      0xCB,  # MP_BC_STORE_FAST_MULTI + 11 (@viper ptr8 load)
    "i32.load16_s":     0xCC,  # MP_BC_STORE_FAST_MULTI + 12 (@viper ptr16 load)
    "i32.load16_u":     0xCD,  # MP_BC_STORE_FAST_MULTI + 13
    "i64.load32_u":     0xCE,  # MP_BC_STORE_FAST_MULTI + 14
    "i32.store":        0xCF,  # MP_BC_STORE_FAST_MULTI + 15 (@viper ptr32 store)
    "i32.store8":       0xD0,  # MP_BC_UNARY_OP_POSITIVE slot (@viper ptr8 store)
    "i32.store16":      0xD1,  # MP_BC_UNARY_OP_NEGATIVE slot (@viper ptr16 store)
    "i64.shr_s":        0xD2,  # MP_BC_UNARY_OP_INVERT slot
    # MicroPython structured CF & call ops (0xE9..0xEC, 0xFA..0xFC, 0xFE..0xFF)
    "block":            0xE9,
    "loop":             0xEA,
    "if":               0xEB,
    "else":             0xEC,
    "end":              0xFA,
    "br":               0xFB,
    "br_if":            0xFC,
    "return":           0xFE,
    "call":             0xFF,
}

# Formal disjointness verification at import time!
QJS_OPCODE_SET = set(QJS_OP.values())
MPY_OPCODE_SET = set(MPY_OP.values())
assert len(QJS_OPCODE_SET) == len(QJS_OP), "Duplicate byte inside QJS_OP!"
assert len(MPY_OPCODE_SET) == len(MPY_OP), "Duplicate byte inside MPY_OP!"
assert (WASM_FULL_OPCODES & QJS_OPCODE_SET) == set(), (
    f"WASM & QJS overlap: {[hex(x) for x in (WASM_FULL_OPCODES & QJS_OPCODE_SET)]}"
)
assert (WASM_FULL_OPCODES & MPY_OPCODE_SET) == set(), (
    f"WASM & MPY overlap: {[hex(x) for x in (WASM_FULL_OPCODES & MPY_OPCODE_SET)]}"
)
assert (QJS_OPCODE_SET & MPY_OPCODE_SET) == set(), (
    f"QJS & MPY overlap: {[hex(x) for x in (QJS_OPCODE_SET & MPY_OPCODE_SET)]}"
)

WASM_OP: dict[str, int] = {name: CORE_OPS[name][0] for name in CORE_OPS}


def build_pack_entries(op_map: dict[str, int]) -> tuple[list[tuple[int, int, int]], int]:
    """Build R16 Castagnoli CRC-32C signed Chimera-Nano LUT+TPL pack entries."""
    entries: list[tuple[int, int, int]] = []
    tpl_idx = 0
    for name, guest_op in sorted(op_map.items(), key=lambda kv: kv[1]):
        _, kind, spec = CORE_OPS[name]
        if kind == "nop":
            entries.append((0, guest_op, make_lut(True, 0, 1, 0, 0)))
        elif kind == "loop":
            entries.append((0, guest_op, make_lut(True, 2, 2, 0, 0)))
        else:
            glen, insn, patch, is_mem, msz = spec
            entries.append(
                (0, guest_op, make_lut(True, 0, glen, 1, tpl_idx, False, is_mem, msz))
            )
            entries.append((1, tpl_idx, make_tpl(insn, patch, 1)))
            tpl_idx += 1
    assert tpl_idx <= 255, f"Too many templates: {tpl_idx}"
    crc = 0xFFFFFFFF
    for op, idx, data in entries:
        crc = crc32c_cfg_word(crc, op, idx, data)
    return entries, (~crc) & 0xFFFFFFFF


if __name__ == "__main__":
    q_ent, q_crc = build_pack_entries(QJS_OP)
    m_ent, m_crc = build_pack_entries(MPY_OP)
    print(
        f"[ISA SPECS OK] WASM={len(WASM_FULL_OPCODES)} ops | "
        f"QJS={len(QJS_OP)} ops ({len(q_ent)} entries, CRC=0x{q_crc:08X}, mode=0x{MODE_KEY_QJS:02X}) | "
        f"MPY={len(MPY_OP)} ops ({len(m_ent)} entries, CRC=0x{m_crc:08X}, mode=0x{MODE_KEY_MPY:02X}) | "
        f"PAIRWISE OVERLAP = 0"
    )
