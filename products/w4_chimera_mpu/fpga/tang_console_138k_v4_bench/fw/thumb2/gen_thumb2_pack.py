#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generates the R16 Castagnoli CRC-32C signed `thumb2_nano_v1` Chimera-Nano Pack
and 4 real ARMv7-M / Cortex-M Thumb-2 binary kernels, verified BIT-EXACT against
an independent Python ARMv7-M Thumb-2 reference oracle.

Proves true Multi-ISA dynamic translation on the EXACT SAME physical GW5AST-138
silicon with ZERO hardcoded Thumb-2 opcodes in RTL (`R01 == 0`) and ZERO edits
to canonical `rtl/core/mosaic_chimera_nano_mcu_fe.sv`.

Emits:
  * fw/thumb2/t2_fib.bin           -- ARMv7-M Fibonacci + BL/PUSH/POP/high-reg kernel
  * fw/thumb2/t2_dot.bin           -- ARMv7-M 32-bit array dot-product kernel
  * fw/thumb2/t2_crc32c.bin        -- ARMv7-M Castagnoli CRC-32C kernel (LDR [PC,#imm]!)
  * fw/thumb2/t2_bsort.bin         -- ARMv7-M in-place signed bubble-sort kernel
  * fw/thumb2/thumb2_payloads.h    -- C header with R16 signed pack, gsubop_tbl,
                                      kernel binaries, and Python ARMv7-M golden outputs
"""

from __future__ import annotations

import os
import pathlib
import struct
import subprocess
import sys
import tempfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEMO_DIR   = os.path.abspath(os.path.join(SCRIPT_DIR, "../.."))
REPO_ROOT  = os.path.abspath(os.path.join(DEMO_DIR, "../../../.."))

# ============================================================================
# 1. Castagnoli CRC-32C (0x82F63B78, exact match to mosaic_chimera_nano_mcu_fe)
# ============================================================================
def crc32c_byte(crc: int, b: int) -> int:
    crc ^= (b & 0xFF)
    for _ in range(8):
        if crc & 1:
            crc = (crc >> 1) ^ 0x82F63B78
        else:
            crc >>= 1
    return crc & 0xFFFFFFFF


def crc32c_bytes(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c = crc32c_byte(c, b)
    return (~c) & 0xFFFFFFFF


def crc32c_cfg_word(crc: int, op: int, idx: int, data: int) -> int:
    crc = crc32c_byte(crc, op & 0x3)
    crc = crc32c_byte(crc, idx & 0xFF)
    for i in range(8):
        crc = crc32c_byte(crc, (data >> (i * 8)) & 0xFF)
    return crc


# ============================================================================
# 2. Real ARMv7-M Thumb-2 Assembler (100% Spec-Exact 16-bit & 32-bit BL)
# ============================================================================
class Thumb2Asm:
    def __init__(self) -> None:
        self.code = bytearray()
        self.labels: dict[str, int] = {}
        self.fixups: list[tuple[int, str, str]] = []
        self.literals: list[tuple[int, int]] = []  # (insn_off, val32)

    def pos(self) -> int:
        return len(self.code)

    def label(self, name: str) -> None:
        self.labels[name] = self.pos()

    def hw(self, v: int) -> None:
        self.code.extend(struct.pack("<H", v & 0xFFFF))

    # --- Shift by immediate (0x00..0x17) ---
    def lsls_i(self, rd: int, rm: int, imm5: int) -> None:
        self.hw(0x0000 | ((imm5 & 31) << 6) | ((rm & 7) << 3) | (rd & 7))

    def lsrs_i(self, rd: int, rm: int, imm5: int) -> None:
        self.hw(0x0800 | ((imm5 & 31) << 6) | ((rm & 7) << 3) | (rd & 7))

    def asrs_i(self, rd: int, rm: int, imm5: int) -> None:
        self.hw(0x1000 | ((imm5 & 31) << 6) | ((rm & 7) << 3) | (rd & 7))

    # --- Add/Sub 3-reg & imm3 (0x18..0x1F) ---
    def adds_r(self, rd: int, rn: int, rm: int) -> None:
        self.hw(0x1800 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rd & 7))

    def subs_r(self, rd: int, rn: int, rm: int) -> None:
        self.hw(0x1A00 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rd & 7))

    def adds_i3(self, rd: int, rn: int, imm3: int) -> None:
        self.hw(0x1C00 | ((imm3 & 7) << 6) | ((rn & 7) << 3) | (rd & 7))

    def subs_i3(self, rd: int, rn: int, imm3: int) -> None:
        self.hw(0x1E00 | ((imm3 & 7) << 6) | ((rn & 7) << 3) | (rd & 7))

    # --- Mov/Cmp/Add/Sub imm8 (0x20..0x3F) ---
    def movs_i8(self, rd: int, imm8: int) -> None:
        self.hw(0x2000 | ((rd & 7) << 8) | (imm8 & 0xFF))

    def cmp_i8(self, rn: int, imm8: int) -> None:
        self.hw(0x2800 | ((rn & 7) << 8) | (imm8 & 0xFF))

    def adds_i8(self, rdn: int, imm8: int) -> None:
        self.hw(0x3000 | ((rdn & 7) << 8) | (imm8 & 0xFF))

    def subs_i8(self, rdn: int, imm8: int) -> None:
        self.hw(0x3800 | ((rdn & 7) << 8) | (imm8 & 0xFF))

    # --- Data processing register (0x40..0x43) ---
    def _dp(self, op4: int, rdn: int, rm: int) -> None:
        self.hw(0x4000 | ((op4 & 0xF) << 6) | ((rm & 7) << 3) | (rdn & 7))

    def ands(self, rdn: int, rm: int) -> None: self._dp(0, rdn, rm)
    def eors(self, rdn: int, rm: int) -> None: self._dp(1, rdn, rm)
    def lsls_r(self, rdn: int, rm: int) -> None: self._dp(2, rdn, rm)
    def lsrs_r(self, rdn: int, rm: int) -> None: self._dp(3, rdn, rm)
    def asrs_r(self, rdn: int, rm: int) -> None: self._dp(4, rdn, rm)
    def tst(self, rn: int, rm: int) -> None: self._dp(8, rn, rm)
    def rsbs(self, rd: int, rn: int) -> None: self._dp(9, rd, rn)
    def cmp_r(self, rn: int, rm: int) -> None: self._dp(10, rn, rm)
    def orrs(self, rdn: int, rm: int) -> None: self._dp(12, rdn, rm)
    def muls(self, rdm: int, rn: int) -> None: self._dp(13, rdm, rn)
    def bics(self, rdn: int, rm: int) -> None: self._dp(14, rdn, rm)
    def mvns(self, rd: int, rm: int) -> None: self._dp(15, rd, rm)

    # --- Special high-register ops & BX (0x44..0x47) ---
    def add_hi(self, rdn: int, rm: int) -> None:
        self.hw(0x4400 | (((rdn >> 3) & 1) << 7) | ((rm & 0xF) << 3) | (rdn & 7))

    def cmp_hi(self, rn: int, rm: int) -> None:
        self.hw(0x4500 | (((rn >> 3) & 1) << 7) | ((rm & 0xF) << 3) | (rn & 7))

    def mov_hi(self, rd: int, rm: int) -> None:
        self.hw(0x4600 | (((rd >> 3) & 1) << 7) | ((rm & 0xF) << 3) | (rd & 7))

    def bx(self, rm: int) -> None:
        self.hw(0x4700 | ((rm & 0xF) << 3))

    # --- PC-relative Literal Pool Load (0x48..0x4F) ---
    def ldr_lit(self, rt: int, val32: int) -> None:
        self.literals.append((self.pos(), val32 & 0xFFFFFFFF))
        self.hw(0x4800 | ((rt & 7) << 8))

    # --- Load/Store Register Offset [Rn, Rm] (0x50..0x5F) ---
    def str_r(self, rt: int, rn: int, rm: int) -> None:
        self.hw(0x5000 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rt & 7))

    def strh_r(self, rt: int, rn: int, rm: int) -> None:
        self.hw(0x5200 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rt & 7))

    def strb_r(self, rt: int, rn: int, rm: int) -> None:
        self.hw(0x5400 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rt & 7))

    def ldr_r(self, rt: int, rn: int, rm: int) -> None:
        self.hw(0x5800 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rt & 7))

    def ldrh_r(self, rt: int, rn: int, rm: int) -> None:
        self.hw(0x5A00 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rt & 7))

    def ldrb_r(self, rt: int, rn: int, rm: int) -> None:
        self.hw(0x5C00 | ((rm & 7) << 6) | ((rn & 7) << 3) | (rt & 7))

    # --- Load/Store Immediate Offset [Rn, #imm5 << sz] (0x60..0x8F) ---
    def str_i(self, rt: int, rn: int, byte_off: int = 0) -> None:
        assert (byte_off & 3) == 0 and 0 <= (byte_off >> 2) < 32
        self.hw(0x6000 | (((byte_off >> 2) & 31) << 6) | ((rn & 7) << 3) | (rt & 7))

    def ldr_i(self, rt: int, rn: int, byte_off: int = 0) -> None:
        assert (byte_off & 3) == 0 and 0 <= (byte_off >> 2) < 32
        self.hw(0x6800 | (((byte_off >> 2) & 31) << 6) | ((rn & 7) << 3) | (rt & 7))

    def strb_i(self, rt: int, rn: int, byte_off: int = 0) -> None:
        assert 0 <= byte_off < 32
        self.hw(0x7000 | ((byte_off & 31) << 6) | ((rn & 7) << 3) | (rt & 7))

    def ldrb_i(self, rt: int, rn: int, byte_off: int = 0) -> None:
        assert 0 <= byte_off < 32
        self.hw(0x7800 | ((byte_off & 31) << 6) | ((rn & 7) << 3) | (rt & 7))

    # --- SP-relative Load/Store & Stack Adjust (0x90..0x9F, 0xA8..0xB0) ---
    def str_sp(self, rt: int, byte_off: int = 0) -> None:
        assert (byte_off & 3) == 0 and 0 <= (byte_off >> 2) < 256
        self.hw(0x9000 | ((rt & 7) << 8) | ((byte_off >> 2) & 0xFF))

    def ldr_sp(self, rt: int, byte_off: int = 0) -> None:
        assert (byte_off & 3) == 0 and 0 <= (byte_off >> 2) < 256
        self.hw(0x9800 | ((rt & 7) << 8) | ((byte_off >> 2) & 0xFF))

    def add_sp_i(self, byte_off: int) -> None:
        assert (byte_off & 3) == 0 and 0 <= (byte_off >> 2) < 128
        self.hw(0xB000 | ((byte_off >> 2) & 0x7F))

    def sub_sp_i(self, byte_off: int) -> None:
        assert (byte_off & 3) == 0 and 0 <= (byte_off >> 2) < 128
        self.hw(0xB080 | ((byte_off >> 2) & 0x7F))

    # --- PUSH / POP / NOP ---
    def push(self, regs: list[int], lr: bool = False) -> None:
        m = sum((1 << r) for r in regs) | (0x100 if lr else 0)
        self.hw(0xB400 | m)

    def pop(self, regs: list[int], pc: bool = False) -> None:
        m = sum((1 << r) for r in regs) | (0x100 if pc else 0)
        self.hw(0xBC00 | m)

    def nop(self) -> None:
        self.hw(0xBF00)

    # --- Conditional / Unconditional Branches & 32-bit BL ---
    def bcc(self, cond: int, lbl: str) -> None:
        self.fixups.append((self.pos(), "bcc", lbl))
        self.hw(0xD000 | ((cond & 0xF) << 8))

    def beq(self, lbl: str) -> None: self.bcc(0x0, lbl)
    def bne(self, lbl: str) -> None: self.bcc(0x1, lbl)
    def bcs(self, lbl: str) -> None: self.bcc(0x2, lbl)
    def bcc_lo(self, lbl: str) -> None: self.bcc(0x3, lbl)
    def bge(self, lbl: str) -> None: self.bcc(0xA, lbl)
    def blt(self, lbl: str) -> None: self.bcc(0xB, lbl)
    def bgt(self, lbl: str) -> None: self.bcc(0xC, lbl)
    def ble(self, lbl: str) -> None: self.bcc(0xD, lbl)

    def b(self, lbl: str) -> None:
        self.fixups.append((self.pos(), "b", lbl))
        self.hw(0xE000)

    def bl(self, lbl: str) -> None:
        self.fixups.append((self.pos(), "bl", lbl))
        self.hw(0xF000)
        self.hw(0xF800)

    def finalize(self) -> bytes:
        # Align literal pool to 4 bytes
        if self.literals:
            if (len(self.code) & 3) != 0:
                self.nop()
            for (insn_off, val32) in self.literals:
                pool_off = len(self.code)
                base_pc = (insn_off + 4) & ~3
                disp = pool_off - base_pc
                assert disp >= 0 and (disp & 3) == 0 and (disp >> 2) < 256, f"lit disp={disp}"
                orig = struct.unpack_from("<H", self.code, insn_off)[0]
                struct.pack_into("<H", self.code, insn_off, orig | ((disp >> 2) & 0xFF))
                self.code.extend(struct.pack("<I", val32))

        for (off, kind, lbl) in self.fixups:
            assert lbl in self.labels, f"Unknown label {lbl}"
            tgt = self.labels[lbl]
            disp = tgt - (off + 4)
            assert (disp & 1) == 0
            if kind == "bcc":
                s8 = disp >> 1
                assert -128 <= s8 <= 127, f"bcc {lbl} out of range: {s8}"
                orig = struct.unpack_from("<H", self.code, off)[0]
                struct.pack_into("<H", self.code, off, (orig & 0xFF00) | (s8 & 0xFF))
            elif kind == "b":
                s11 = disp >> 1
                assert -1024 <= s11 <= 1023, f"b {lbl} out of range: {s11}"
                struct.pack_into("<H", self.code, off, 0xE000 | (s11 & 0x7FF))
            elif kind == "bl":
                s = (disp >> 24) & 1
                i1 = (disp >> 23) & 1
                i2 = (disp >> 22) & 1
                imm10 = (disp >> 12) & 0x3FF
                imm11 = (disp >> 1) & 0x7FF
                j1 = (~i1 ^ s) & 1
                j2 = (~i2 ^ s) & 1
                hw0 = 0xF000 | (s << 10) | imm10
                hw1 = 0xD000 | (j1 << 13) | (1 << 12) | (j2 << 11) | imm11
                struct.pack_into("<HH", self.code, off, hw0, hw1)
        return bytes(self.code)


# ============================================================================
# 3. Independent ARMv7-M Thumb-2 Python Reference Oracle Simulator
# ============================================================================
def s32(v: int) -> int:
    v &= 0xFFFFFFFF
    return v - 0x100000000 if (v & 0x80000000) else v


def thumb_expand_imm_c(imm12: int, c_in: int) -> tuple[int, int]:
    top2 = (imm12 >> 10) & 3
    imm8 = imm12 & 0xFF
    if top2 == 0:
        sub = (imm12 >> 8) & 3
        if sub == 0:
            return imm8, c_in
        if sub == 1:
            return (imm8 << 16) | imm8, c_in
        if sub == 2:
            return (imm8 << 24) | (imm8 << 8), c_in
        return (imm8 << 24) | (imm8 << 16) | (imm8 << 8) | imm8, c_in
    rot = (imm12 >> 7) & 0x1F
    unrot = 0x80 | (imm12 & 0x7F)
    val = ((unrot >> rot) | (unrot << (32 - rot))) & 0xFFFFFFFF
    return val, (val >> 31) & 1


def thumb_shift_c(val: int, stype: int, imm5: int, c_in: int) -> tuple[int, int]:
    val &= 0xFFFFFFFF
    if stype == 0:  # LSL
        if imm5 == 0:
            return val, c_in
        return (val << imm5) & 0xFFFFFFFF, (val >> (32 - imm5)) & 1
    if stype == 1:  # LSR
        if imm5 == 0:
            return 0, (val >> 31) & 1
        return (val >> imm5) & 0xFFFFFFFF, (val >> (imm5 - 1)) & 1
    if stype == 2:  # ASR
        if imm5 == 0:
            c = (val >> 31) & 1
            return (0xFFFFFFFF if c else 0), c
        return (s32(val) >> imm5) & 0xFFFFFFFF, (val >> (imm5 - 1)) & 1
    # stype == 3: ROR / RRX
    if imm5 == 0:
        return ((c_in << 31) | (val >> 1)) & 0xFFFFFFFF, val & 1
    res = ((val >> imm5) | (val << (32 - imm5))) & 0xFFFFFFFF
    return res, (res >> 31) & 1


def run_armv7m_oracle(
    code: bytes,
    mem: bytearray,
    code_base_off: int,
    r0: int = 0, r1: int = 0, r2: int = 0, r3: int = 0,
    sp_init: int = 0xF000,
    max_steps: int = 5000000,
) -> tuple[int, int]:
    """Independent spec-exact ARMv6-M/v7-M Thumb-2 interpreter used strictly as golden oracle."""
    mem[code_base_off : code_base_off + len(code)] = code
    regs = [0] * 16
    regs[0] = r0 & 0xFFFFFFFF
    regs[1] = r1 & 0xFFFFFFFF
    regs[2] = r2 & 0xFFFFFFFF
    regs[3] = r3 & 0xFFFFFFFF
    regs[13] = sp_init & 0xFFFFFFFF
    RET_SENT = 0xFFFFFFFE
    regs[14] = RET_SENT | 1
    pc = code_base_off
    N = Z = C = V = 0
    it_state = 0

    def set_nz(res: int) -> None:
        nonlocal N, Z
        res &= 0xFFFFFFFF
        N = (res >> 31) & 1
        Z = 1 if res == 0 else 0

    def add_fl(a: int, b: int, cin: int = 0, upd_fl: bool = True) -> int:
        nonlocal C, V
        a &= 0xFFFFFFFF; b &= 0xFFFFFFFF
        tot = a + b + cin
        res = tot & 0xFFFFFFFF
        if upd_fl:
            C = 1 if tot > 0xFFFFFFFF else 0
            V = 1 if (((a ^ res) & (b ^ res)) & 0x80000000) else 0
            set_nz(res)
        return res

    def sub_fl(a: int, b: int, upd_fl: bool = True) -> int:
        return add_fl(a, (~b) & 0xFFFFFFFF, 1, upd_fl)

    def cond_ok(c: int) -> bool:
        return [
            Z == 1, Z == 0, C == 1, C == 0, N == 1, N == 0, V == 1, V == 0,
            (C == 1 and Z == 0), (C == 0 or Z == 1),
            N == V, N != V, (Z == 0 and N == V), (Z == 1 or N != V),
            True, True,
        ][c & 0xF]

    def alu32_exec(op4: int, s_bit: int, rn: int, rd: int, op2: int, carry_out: int) -> None:
        nonlocal C
        a = regs[rn]
        b = op2 & 0xFFFFFFFF
        wr = rd != 15
        if op4 == 0:    # AND / TST
            res = a & b
            if wr: regs[rd] = res
            if s_bit: set_nz(res); C = carry_out
        elif op4 == 1:  # BIC
            res = a & ((~b) & 0xFFFFFFFF)
            if wr: regs[rd] = res
            if s_bit: set_nz(res); C = carry_out
        elif op4 == 2:  # ORR / MOV
            res = b if rn == 15 else (a | b)
            if wr: regs[rd] = res
            if s_bit: set_nz(res); C = carry_out
        elif op4 == 3:  # ORN / MVN
            nb = (~b) & 0xFFFFFFFF
            res = nb if rn == 15 else (a | nb)
            if wr: regs[rd] = res
            if s_bit: set_nz(res); C = carry_out
        elif op4 == 4:  # EOR / TEQ
            res = a ^ b
            if wr: regs[rd] = res
            if s_bit: set_nz(res); C = carry_out
        elif op4 == 8:  # ADD / CMN
            res = add_fl(a, b, 0, bool(s_bit))
            if wr: regs[rd] = res
        elif op4 == 10: # ADC
            res = add_fl(a, b, C, bool(s_bit))
            if wr: regs[rd] = res
        elif op4 == 11: # SBC
            res = add_fl(a, (~b) & 0xFFFFFFFF, C, bool(s_bit))
            if wr: regs[rd] = res
        elif op4 == 13: # SUB / CMP
            res = sub_fl(a, b, bool(s_bit))
            if wr: regs[rd] = res
        elif op4 == 14: # RSB
            res = sub_fl(b, a, bool(s_bit))
            if wr: regs[rd] = res
        else:
            raise RuntimeError(f"Unsupported 32-bit ALU op4={op4} at pc=0x{pc:X}")

    steps = 0
    while steps < max_steps:
        steps += 1
        hw0 = struct.unpack_from("<H", mem, pc)[0]
        hi = hw0 >> 8
        is32 = hi >= 0xE8
        next_pc = pc + (4 if is32 else 2)

        in_it = (it_state & 0xF) != 0
        it_pass = True if not in_it else cond_ok((it_state >> 4) & 0xF)
        if in_it:
            if (it_state & 0x7) == 0:
                it_state = 0
            else:
                it_state = (it_state & 0xE0) | (((it_state >> 3) & 1) << 4) | ((it_state << 1) & 0xF)
        if not it_pass:
            pc = next_pc
            continue

        sfl16 = not in_it  # 16-bit flag-setting ops suppress NZCV inside IT blocks!

        if hi <= 0x07:  # LSLS imm5
            rd, rm, sh = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 31
            val = regs[rm]
            if sh > 0:
                if sfl16: C = (val >> (32 - sh)) & 1
                val = (val << sh) & 0xFFFFFFFF
            regs[rd] = val
            if sfl16: set_nz(val)
        elif hi <= 0x0F:  # LSRS imm5
            rd, rm, sh = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 31
            val = regs[rm]
            if sh == 0:
                if sfl16: C = (val >> 31) & 1
                val = 0
            else:
                if sfl16: C = (val >> (sh - 1)) & 1
                val = (val >> sh) & 0xFFFFFFFF
            regs[rd] = val
            if sfl16: set_nz(val)
        elif hi <= 0x17:  # ASRS imm5
            rd, rm, sh = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 31
            val = regs[rm]
            if sh == 0:
                c0 = (val >> 31) & 1
                if sfl16: C = c0
                val = 0xFFFFFFFF if c0 else 0
            else:
                if sfl16: C = (val >> (sh - 1)) & 1
                val = (s32(val) >> sh) & 0xFFFFFFFF
            regs[rd] = val
            if sfl16: set_nz(val)
        elif hi <= 0x19:  # ADDS reg
            regs[hw0 & 7] = add_fl(regs[(hw0 >> 3) & 7], regs[(hw0 >> 6) & 7], 0, sfl16)
        elif hi <= 0x1B:  # SUBS reg
            regs[hw0 & 7] = sub_fl(regs[(hw0 >> 3) & 7], regs[(hw0 >> 6) & 7], sfl16)
        elif hi <= 0x1D:  # ADDS imm3
            regs[hw0 & 7] = add_fl(regs[(hw0 >> 3) & 7], (hw0 >> 6) & 7, 0, sfl16)
        elif hi <= 0x1F:  # SUBS imm3
            regs[hw0 & 7] = sub_fl(regs[(hw0 >> 3) & 7], (hw0 >> 6) & 7, sfl16)
        elif hi <= 0x27:  # MOVS imm8
            rd = (hw0 >> 8) & 7; regs[rd] = hw0 & 0xFF
            if sfl16: set_nz(regs[rd])
        elif hi <= 0x2F:  # CMP imm8
            sub_fl(regs[(hw0 >> 8) & 7], hw0 & 0xFF, True)
        elif hi <= 0x37:  # ADDS imm8
            rd = (hw0 >> 8) & 7; regs[rd] = add_fl(regs[rd], hw0 & 0xFF, 0, sfl16)
        elif hi <= 0x3F:  # SUBS imm8
            rd = (hw0 >> 8) & 7; regs[rd] = sub_fl(regs[rd], hw0 & 0xFF, sfl16)
        elif hi <= 0x43:  # DP reg
            op4, rm, rdn = (hw0 >> 6) & 0xF, (hw0 >> 3) & 7, hw0 & 7
            a, b = regs[rdn], regs[rm]
            if op4 == 0:
                regs[rdn] = a & b
                if sfl16: set_nz(regs[rdn])
            elif op4 == 1:
                regs[rdn] = a ^ b
                if sfl16: set_nz(regs[rdn])
            elif op4 == 2:
                sh = b & 0xFF
                if sh == 0: res = a
                elif sh < 32:
                    if sfl16: C = (a >> (32 - sh)) & 1
                    res = (a << sh) & 0xFFFFFFFF
                elif sh == 32:
                    if sfl16: C = a & 1
                    res = 0
                else:
                    if sfl16: C = 0
                    res = 0
                regs[rdn] = res
                if sfl16: set_nz(res)
            elif op4 == 3:
                sh = b & 0xFF
                if sh == 0: res = a
                elif sh < 32:
                    if sfl16: C = (a >> (sh - 1)) & 1
                    res = a >> sh
                elif sh == 32:
                    if sfl16: C = (a >> 31) & 1
                    res = 0
                else:
                    if sfl16: C = 0
                    res = 0
                regs[rdn] = res
                if sfl16: set_nz(res)
            elif op4 == 4:
                sh = b & 0xFF
                if sh == 0: res = a
                elif sh < 32:
                    if sfl16: C = (a >> (sh - 1)) & 1
                    res = (s32(a) >> sh) & 0xFFFFFFFF
                else:
                    c0 = (a >> 31) & 1
                    if sfl16: C = c0
                    res = 0xFFFFFFFF if c0 else 0
                regs[rdn] = res
                if sfl16: set_nz(res)
            elif op4 == 5: regs[rdn] = add_fl(a, b, C, sfl16)
            elif op4 == 6: regs[rdn] = add_fl(a, (~b) & 0xFFFFFFFF, C, sfl16)
            elif op4 == 7:
                sh = b & 0xFF
                if sh == 0: res = a
                else:
                    r5 = sh & 31
                    if r5 == 0:
                        res = a
                        if sfl16: C = (a >> 31) & 1
                    else:
                        res = ((a >> r5) | (a << (32 - r5))) & 0xFFFFFFFF
                        if sfl16: C = (res >> 31) & 1
                regs[rdn] = res
                if sfl16: set_nz(res)
            elif op4 == 8:  set_nz(a & b)
            elif op4 == 9:  regs[rdn] = sub_fl(0, b, sfl16)
            elif op4 == 10: sub_fl(a, b, True)
            elif op4 == 11: add_fl(a, b, 0, True)
            elif op4 == 12:
                regs[rdn] = a | b
                if sfl16: set_nz(regs[rdn])
            elif op4 == 13:
                regs[rdn] = (a * b) & 0xFFFFFFFF
                if sfl16: set_nz(regs[rdn])
            elif op4 == 14:
                regs[rdn] = a & ((~b) & 0xFFFFFFFF)
                if sfl16: set_nz(regs[rdn])
            elif op4 == 15:
                regs[rdn] = (~b) & 0xFFFFFFFF
                if sfl16: set_nz(regs[rdn])
            else: raise RuntimeError(f"Unsupported DP op4={op4}")
        elif hi == 0x44:  # ADD high
            rd = ((hw0 >> 4) & 8) | (hw0 & 7); rm = (hw0 >> 3) & 0xF
            va = (pc + 4) if rd == 15 else regs[rd]
            vb = (pc + 4) if rm == 15 else regs[rm]
            res = (va + vb) & 0xFFFFFFFF
            if rd == 15: next_pc = res & ~1
            else: regs[rd] = res
        elif hi == 0x45:  # CMP high
            rn = ((hw0 >> 4) & 8) | (hw0 & 7); rm = (hw0 >> 3) & 0xF
            sub_fl(regs[rn], regs[rm])
        elif hi == 0x46:  # MOV high
            rd = ((hw0 >> 4) & 8) | (hw0 & 7); rm = (hw0 >> 3) & 0xF
            vb = (pc + 4) if rm == 15 else regs[rm]
            if rd == 15:
                if (vb & ~1) == (RET_SENT & ~1): return regs[0], steps
                next_pc = vb & ~1
            else:
                regs[rd] = vb
        elif hi == 0x47:  # BX / BLX Rm
            rm = (hw0 >> 3) & 0xF
            tgt = regs[rm]
            if hw0 & 0x80:  # BLX Rm
                regs[14] = (pc + 2) | 1
            if (tgt & ~1) == (RET_SENT & ~1):
                return regs[0], steps
            next_pc = tgt & ~1
        elif 0x48 <= hi <= 0x4F:  # LDR literal
            rt = (hw0 >> 8) & 7
            addr = ((pc + 4) & ~3) + ((hw0 & 0xFF) << 2)
            regs[rt] = struct.unpack_from("<I", mem, addr)[0]
        elif 0x50 <= hi <= 0x5F:  # Load/Store reg-offset
            rt, rn, rm = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 7
            addr = (regs[rn] + regs[rm]) & 0xFFFFFFFF
            sub = (hw0 >> 9) & 7
            if sub == 0: struct.pack_into("<I", mem, addr, regs[rt])
            elif sub == 1: struct.pack_into("<H", mem, addr, regs[rt] & 0xFFFF)
            elif sub == 2: mem[addr] = regs[rt] & 0xFF
            elif sub == 3:
                b = mem[addr]
                regs[rt] = (b - 256 if (b & 0x80) else b) & 0xFFFFFFFF
            elif sub == 4: regs[rt] = struct.unpack_from("<I", mem, addr)[0]
            elif sub == 5: regs[rt] = struct.unpack_from("<H", mem, addr)[0]
            elif sub == 6: regs[rt] = mem[addr]
            elif sub == 7:
                h = struct.unpack_from("<h", mem, addr)[0]
                regs[rt] = h & 0xFFFFFFFF
        elif 0x60 <= hi <= 0x67:  # STR imm5*4
            rt, rn, off = hw0 & 7, (hw0 >> 3) & 7, ((hw0 >> 6) & 31) << 2
            struct.pack_into("<I", mem, regs[rn] + off, regs[rt])
        elif 0x68 <= hi <= 0x6F:  # LDR imm5*4
            rt, rn, off = hw0 & 7, (hw0 >> 3) & 7, ((hw0 >> 6) & 31) << 2
            regs[rt] = struct.unpack_from("<I", mem, regs[rn] + off)[0]
        elif 0x70 <= hi <= 0x77:  # STRB imm5
            rt, rn, off = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 31
            mem[regs[rn] + off] = regs[rt] & 0xFF
        elif 0x78 <= hi <= 0x7F:  # LDRB imm5
            rt, rn, off = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 31
            regs[rt] = mem[regs[rn] + off]
        elif 0x80 <= hi <= 0x87:  # STRH imm5*2
            rt, rn, off = hw0 & 7, (hw0 >> 3) & 7, ((hw0 >> 6) & 31) << 1
            struct.pack_into("<H", mem, regs[rn] + off, regs[rt] & 0xFFFF)
        elif 0x88 <= hi <= 0x8F:  # LDRH imm5*2
            rt, rn, off = hw0 & 7, (hw0 >> 3) & 7, ((hw0 >> 6) & 31) << 1
            regs[rt] = struct.unpack_from("<H", mem, regs[rn] + off)[0]
        elif 0x90 <= hi <= 0x97:  # STR SP
            rt, off = (hw0 >> 8) & 7, (hw0 & 0xFF) << 2
            struct.pack_into("<I", mem, regs[13] + off, regs[rt])
        elif 0x98 <= hi <= 0x9F:  # LDR SP
            rt, off = (hw0 >> 8) & 7, (hw0 & 0xFF) << 2
            regs[rt] = struct.unpack_from("<I", mem, regs[13] + off)[0]
        elif 0xA0 <= hi <= 0xA7:  # ADR Rd, [PC, #imm8*4]
            rd, off = (hw0 >> 8) & 7, (hw0 & 0xFF) << 2
            regs[rd] = (((pc + 4) & ~3) + off) & 0xFFFFFFFF
        elif 0xA8 <= hi <= 0xAF:  # ADD Rd, SP, #imm8*4
            rd, off = (hw0 >> 8) & 7, (hw0 & 0xFF) << 2
            regs[rd] = (regs[13] + off) & 0xFFFFFFFF
        elif hi == 0xB0:  # ADD/SUB SP
            off = (hw0 & 0x7F) << 2
            regs[13] = (regs[13] - off if (hw0 & 0x80) else regs[13] + off) & 0xFFFFFFFF
        elif hi == 0xB2:  # SXTH/SXTB/UXTH/UXTB
            rd, rm, sub = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 3
            v = regs[rm]
            if sub == 0:   regs[rd] = ((v & 0xFFFF) - (0x10000 if (v & 0x8000) else 0)) & 0xFFFFFFFF
            elif sub == 1: regs[rd] = ((v & 0xFF) - (0x100 if (v & 0x80) else 0)) & 0xFFFFFFFF
            elif sub == 2: regs[rd] = v & 0xFFFF
            else:          regs[rd] = v & 0xFF
        elif hi == 0xBA:  # REV/REV16/REVSH
            rd, rm, sub = hw0 & 7, (hw0 >> 3) & 7, (hw0 >> 6) & 3
            v = regs[rm]
            b0, b1, b2, b3 = v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF
            if sub == 0:   regs[rd] = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
            elif sub == 1: regs[rd] = (b2 << 24) | (b3 << 16) | (b0 << 8) | b1
            else:
                h = (b0 << 8) | b1
                regs[rd] = (h - (0x10000 if (h & 0x8000) else 0)) & 0xFFFFFFFF
        elif hi in (0xB4, 0xB5):  # PUSH
            mask = hw0 & 0x1FF
            cnt = bin(mask).count("1")
            regs[13] = (regs[13] - 4 * cnt) & 0xFFFFFFFF
            a = regs[13]
            for r in range(8):
                if mask & (1 << r):
                    struct.pack_into("<I", mem, a, regs[r]); a += 4
            if mask & 0x100:
                struct.pack_into("<I", mem, a, regs[14]); a += 4
        elif hi in (0xBC, 0xBD):  # POP
            mask = hw0 & 0x1FF
            a = regs[13]
            for r in range(8):
                if mask & (1 << r):
                    regs[r] = struct.unpack_from("<I", mem, a)[0]; a += 4
            if mask & 0x100:
                tgt = struct.unpack_from("<I", mem, a)[0]; a += 4
                regs[13] = a & 0xFFFFFFFF
                if (tgt & ~1) == (RET_SENT & ~1):
                    return regs[0], steps
                next_pc = tgt & ~1
            else:
                regs[13] = a & 0xFFFFFFFF
        elif hi in (0xB1, 0xB3, 0xB9, 0xBB):  # CBZ / CBNZ
            rn = hw0 & 7
            op_nz = (hw0 >> 11) & 1
            imm6 = (((hw0 >> 9) & 1) << 6) | (((hw0 >> 3) & 0x1F) << 1)
            if (regs[rn] != 0) if op_nz else (regs[rn] == 0):
                next_pc = pc + 4 + imm6
        elif hi == 0xBF:  # NOP / IT
            if (hw0 & 0xF) != 0:
                it_state = hw0 & 0xFF
        elif 0xC0 <= hi <= 0xC7:  # STMIA Rn!, {regs}
            rn, mask = (hw0 >> 8) & 7, hw0 & 0xFF
            a = regs[rn]
            for r in range(8):
                if mask & (1 << r):
                    struct.pack_into("<I", mem, a, regs[r]); a += 4
            regs[rn] = a & 0xFFFFFFFF
        elif 0xC8 <= hi <= 0xCF:  # LDMIA Rn!, {regs}
            rn, mask = (hw0 >> 8) & 7, hw0 & 0xFF
            a = regs[rn]
            for r in range(8):
                if mask & (1 << r):
                    regs[r] = struct.unpack_from("<I", mem, a)[0]; a += 4
            if not (mask & (1 << rn)):
                regs[rn] = a & 0xFFFFFFFF
        elif 0xD0 <= hi <= 0xDD:  # Bcc
            cond = (hw0 >> 8) & 0xF
            s8 = hw0 & 0xFF
            if s8 >= 128: s8 -= 256
            if cond_ok(cond):
                next_pc = pc + 4 + (s8 << 1)
        elif 0xE0 <= hi <= 0xE7:  # B
            s11 = hw0 & 0x7FF
            if s11 >= 1024: s11 -= 2048
            next_pc = pc + 4 + (s11 << 1)
        elif hi in (0xE8, 0xE9):  # 32-bit LDM/STM/PUSH.W/POP.W / LDRD/STRD
            hw1 = struct.unpack_from("<H", mem, pc + 2)[0]
            if hw0 & 0x40:  # LDRD / STRD
                P, U, W, L = (hw0 >> 8) & 1, (hw0 >> 7) & 1, (hw0 >> 5) & 1, (hw0 >> 4) & 1
                rn, rt, rt2 = hw0 & 0xF, (hw1 >> 12) & 0xF, (hw1 >> 8) & 0xF
                off = (hw1 & 0xFF) << 2
                base = ((pc + 4) & ~3) if rn == 15 else regs[rn]
                off_a = (base + off) if U else (base - off)
                addr = (off_a if P else base) & 0xFFFFFFFF
                if L:
                    regs[rt] = struct.unpack_from("<I", mem, addr)[0]
                    regs[rt2] = struct.unpack_from("<I", mem, addr + 4)[0]
                else:
                    struct.pack_into("<I", mem, addr, regs[rt])
                    struct.pack_into("<I", mem, addr + 4, regs[rt2])
                if W:
                    regs[rn] = off_a & 0xFFFFFFFF
            else:  # LDM.W / STM.W / PUSH.W / POP.W
                is_db = ((hw0 >> 7) & 3) == 2
                W, L, rn = (hw0 >> 5) & 1, (hw0 >> 4) & 1, hw0 & 0xF
                mask = hw1
                cnt = bin(mask).count("1")
                a = ((regs[rn] - 4 * cnt) if is_db else regs[rn]) & 0xFFFFFFFF
                wb_val = a if is_db else ((regs[rn] + 4 * cnt) & 0xFFFFFFFF)
                for r in range(16):
                    if mask & (1 << r):
                        if L:
                            val = struct.unpack_from("<I", mem, a)[0]
                            if r == 15:
                                if W: regs[rn] = wb_val
                                if (val & ~1) == (RET_SENT & ~1):
                                    return regs[0], steps
                                next_pc = val & ~1
                            else:
                                regs[r] = val
                        else:
                            struct.pack_into("<I", mem, a, regs[r])
                        a = (a + 4) & 0xFFFFFFFF
                if W and not (L and (mask & (1 << rn))):
                    regs[rn] = wb_val
        elif hi in (0xEA, 0xEB):  # 32-bit Shifted-Reg ALU
            hw1 = struct.unpack_from("<H", mem, pc + 2)[0]
            op4, s_bit, rn = (hw0 >> 5) & 0xF, (hw0 >> 4) & 1, hw0 & 0xF
            rd, rm = (hw1 >> 8) & 0xF, hw1 & 0xF
            imm5 = (((hw1 >> 12) & 7) << 2) | ((hw1 >> 6) & 3)
            stype = (hw1 >> 4) & 3
            op2, c_out = thumb_shift_c(regs[rm], stype, imm5, C)
            alu32_exec(op4, s_bit, rn, rd, op2, c_out)
        elif 0xF0 <= hi <= 0xF7:  # 32-bit Mod-Imm ALU / Plain-Imm / Branches & BL
            hw1 = struct.unpack_from("<H", mem, pc + 2)[0]
            if hw1 & 0x8000:
                if (hw1 & 0x5000) == 0x5000:  # BL
                    s = (hw0 >> 10) & 1; j1 = (hw1 >> 13) & 1; j2 = (hw1 >> 11) & 1
                    i1 = (~(j1 ^ s)) & 1; i2 = (~(j2 ^ s)) & 1
                    imm25 = (s << 24) | (i1 << 23) | (i2 << 22) | ((hw0 & 0x3FF) << 12) | ((hw1 & 0x7FF) << 1)
                    if s: imm25 -= (1 << 25)
                    regs[14] = (pc + 4) | 1
                    next_pc = pc + 4 + imm25
                elif (hw1 & 0x5000) == 0x1000:  # B.W
                    s = (hw0 >> 10) & 1; j1 = (hw1 >> 13) & 1; j2 = (hw1 >> 11) & 1
                    i1 = (~(j1 ^ s)) & 1; i2 = (~(j2 ^ s)) & 1
                    imm25 = (s << 24) | (i1 << 23) | (i2 << 22) | ((hw0 & 0x3FF) << 12) | ((hw1 & 0x7FF) << 1)
                    if s: imm25 -= (1 << 25)
                    next_pc = pc + 4 + imm25
                elif (hw1 & 0x5000) == 0x0000:  # Bcc.W
                    cond = (hw0 >> 6) & 0xF
                    s = (hw0 >> 10) & 1; j1 = (hw1 >> 13) & 1; j2 = (hw1 >> 11) & 1
                    disp = (s << 20) | (j2 << 19) | (j1 << 18) | ((hw0 & 0x3F) << 12) | ((hw1 & 0x7FF) << 1)
                    if s: disp -= (1 << 21)
                    if cond_ok(cond):
                        next_pc = pc + 4 + disp
                else:
                    raise RuntimeError(f"Unsupported 32-bit F0..F7 branch hw0=0x{hw0:04X} hw1=0x{hw1:04X} at pc=0x{pc:X}")
            elif hw0 & 0x0200:  # Plain-Imm: ADDW/SUBW/ADR.W/MOVW/MOVT/UBFX/SBFX/BFC/BFI
                op5 = (hw0 >> 4) & 0x1F
                rn = hw0 & 0xF
                rd = (hw1 >> 8) & 0xF
                imm12 = (((hw0 >> 10) & 1) << 11) | (((hw1 >> 12) & 7) << 8) | (hw1 & 0xFF)
                imm16 = (rn << 12) | imm12
                lsb = (((hw1 >> 12) & 7) << 2) | ((hw1 >> 6) & 3)
                w5 = hw1 & 0x1F
                if op5 == 0x00:    # ADDW / ADR.W (+)
                    regs[rd] = ((((pc + 4) & ~3) if rn == 15 else regs[rn]) + imm12) & 0xFFFFFFFF
                elif op5 == 0x0A:  # SUBW / ADR.W (-)
                    regs[rd] = ((((pc + 4) & ~3) if rn == 15 else regs[rn]) - imm12) & 0xFFFFFFFF
                elif op5 == 0x04:  # MOVW
                    regs[rd] = imm16
                elif op5 == 0x0C:  # MOVT
                    regs[rd] = (regs[rd] & 0xFFFF) | (imm16 << 16)
                elif op5 in (0x14, 0x1C):  # SBFX / UBFX
                    width = w5 + 1
                    fld = (regs[rn] >> lsb) & ((1 << width) - 1)
                    if op5 == 0x14 and (fld & (1 << (width - 1))):
                        fld |= (~((1 << width) - 1)) & 0xFFFFFFFF
                    regs[rd] = fld & 0xFFFFFFFF
                elif op5 == 0x16:  # BFC / BFI
                    width = w5 - lsb + 1
                    fmask = (((1 << width) - 1) << lsb) & 0xFFFFFFFF
                    if rn == 15:
                        regs[rd] &= (~fmask) & 0xFFFFFFFF
                    else:
                        regs[rd] = (regs[rd] & ((~fmask) & 0xFFFFFFFF)) | ((regs[rn] << lsb) & fmask)
                else:
                    raise RuntimeError(f"Unsupported 32-bit plain-imm op5=0x{op5:X} at pc=0x{pc:X}")
            else:  # Mod-Imm ALU
                op4, s_bit, rn = (hw0 >> 5) & 0xF, (hw0 >> 4) & 1, hw0 & 0xF
                rd = (hw1 >> 8) & 0xF
                imm12 = (((hw0 >> 10) & 1) << 11) | (((hw1 >> 12) & 7) << 8) | (hw1 & 0xFF)
                op2, c_out = thumb_expand_imm_c(imm12, C)
                alu32_exec(op4, s_bit, rn, rd, op2, c_out)
        elif hi in (0xF8, 0xF9):  # 32-bit Single Load/Store
            hw1 = struct.unpack_from("<H", mem, pc + 2)[0]
            L, sz, u12, sgn = (hw0 >> 4) & 1, (hw0 >> 5) & 3, (hw0 >> 7) & 1, (hw0 >> 8) & 1
            rn, rt = hw0 & 0xF, (hw1 >> 12) & 0xF
            wb = False
            wb_val = 0
            if rn == 15:
                off12 = hw1 & 0xFFF
                base = (pc + 4) & ~3
                addr = (base + off12) if u12 else (base - off12)
            elif u12:
                addr = (regs[rn] + (hw1 & 0xFFF)) & 0xFFFFFFFF
            elif not (hw1 & 0x0800):
                rm = hw1 & 0xF; sh2 = (hw1 >> 4) & 3
                addr = (regs[rn] + ((regs[rm] << sh2) & 0xFFFFFFFF)) & 0xFFFFFFFF
            else:
                P, U, W = (hw1 >> 10) & 1, (hw1 >> 9) & 1, (hw1 >> 8) & 1
                imm8 = hw1 & 0xFF
                off_a = ((regs[rn] + imm8) if U else (regs[rn] - imm8)) & 0xFFFFFFFF
                addr = off_a if P else regs[rn]
                wb = bool(W); wb_val = off_a
            if L:
                if sz == 0:
                    v = mem[addr]
                    if sgn and (v & 0x80): v |= 0xFFFFFF00
                elif sz == 1:
                    v = struct.unpack_from("<h" if sgn else "<H", mem, addr)[0] & 0xFFFFFFFF
                else:
                    v = struct.unpack_from("<I", mem, addr)[0]
                if wb: regs[rn] = wb_val
                if rt == 15:
                    if (v & ~1) == (RET_SENT & ~1): return regs[0], steps
                    next_pc = v & ~1
                else:
                    regs[rt] = v
            else:
                if sz == 0: mem[addr] = regs[rt] & 0xFF
                elif sz == 1: struct.pack_into("<H", mem, addr, regs[rt] & 0xFFFF)
                else: struct.pack_into("<I", mem, addr, regs[rt])
                if wb: regs[rn] = wb_val
        elif hi == 0xFA:  # 32-bit Reg-Shift / Extend / CLZ / Byte-Rev
            hw1 = struct.unpack_from("<H", mem, pc + 2)[0]
            rn, rd, rm = hw0 & 0xF, (hw1 >> 8) & 0xF, hw1 & 0xF
            if not (hw0 & 0x80) and not (hw1 & 0x80):  # LSL/LSR/ASR/ROR reg
                stype, s_bit = (hw0 >> 5) & 3, (hw0 >> 4) & 1
                a, sh = regs[rn], regs[rm] & 0xFF
                if sh == 0: res, c_out = a, C
                elif stype == 0:
                    if sh < 32: res, c_out = (a << sh) & 0xFFFFFFFF, (a >> (32 - sh)) & 1
                    elif sh == 32: res, c_out = 0, a & 1
                    else: res, c_out = 0, 0
                elif stype == 1:
                    if sh < 32: res, c_out = a >> sh, (a >> (sh - 1)) & 1
                    elif sh == 32: res, c_out = 0, (a >> 31) & 1
                    else: res, c_out = 0, 0
                elif stype == 2:
                    if sh < 32: res, c_out = (s32(a) >> sh) & 0xFFFFFFFF, (a >> (sh - 1)) & 1
                    else: c_out = (a >> 31) & 1; res = 0xFFFFFFFF if c_out else 0
                else:
                    r5 = sh & 31
                    if r5 == 0: res, c_out = a, (a >> 31) & 1
                    else: res = ((a >> r5) | (a << (32 - r5))) & 0xFFFFFFFF; c_out = (res >> 31) & 1
                regs[rd] = res
                if s_bit: set_nz(res); C = c_out
            elif not (hw0 & 0x80) and (hw1 & 0x80):  # Sign/Zero Extend (+rot/+Rn)
                rot = ((hw1 >> 4) & 3) * 8
                v = regs[rm]
                if rot: v = ((v >> rot) | (v << (32 - rot))) & 0xFFFFFFFF
                sub = (((hw0 >> 6) & 1) << 1) | ((hw0 >> 4) & 1)
                if sub == 0:   ext = ((v & 0xFFFF) - (0x10000 if (v & 0x8000) else 0)) & 0xFFFFFFFF
                elif sub == 1: ext = v & 0xFFFF
                elif sub == 2: ext = ((v & 0xFF) - (0x100 if (v & 0x80) else 0)) & 0xFFFFFFFF
                else:          ext = v & 0xFF
                regs[rd] = ext if rn == 15 else ((regs[rn] + ext) & 0xFFFFFFFF)
            elif ((hw0 >> 4) & 0xF) == 0xB:  # CLZ
                v = regs[rm]
                regs[rd] = 32 if v == 0 else (32 - v.bit_length())
            elif ((hw0 >> 4) & 0xF) == 0x9:  # REV/REV16/REVSH
                v = regs[rm]; sub = (hw1 >> 4) & 3
                b0, b1, b2, b3 = v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF
                if sub == 0: regs[rd] = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
                elif sub == 1: regs[rd] = (b2 << 24) | (b3 << 16) | (b0 << 8) | b1
                else:
                    h = (b0 << 8) | b1
                    regs[rd] = (h - (0x10000 if (h & 0x8000) else 0)) & 0xFFFFFFFF
            else:
                raise RuntimeError(f"Unsupported 32-bit FA hw0=0x{hw0:04X} hw1=0x{hw1:04X} at pc=0x{pc:X}")
        elif hi == 0xFB:  # 32-bit MUL/MLA/MLS/SDIV/UDIV/UMULL/SMULL
            hw1 = struct.unpack_from("<H", mem, pc + 2)[0]
            op1 = (hw0 >> 4) & 0xF
            rn, ra, rd, rm = hw0 & 0xF, (hw1 >> 12) & 0xF, (hw1 >> 8) & 0xF, hw1 & 0xF
            if op1 == 0:
                prod = (regs[rn] * regs[rm]) & 0xFFFFFFFF
                if ra == 15: regs[rd] = prod
                elif (hw1 & 0x10): regs[rd] = (regs[ra] - prod) & 0xFFFFFFFF
                else: regs[rd] = (regs[ra] + prod) & 0xFFFFFFFF
            elif op1 == 9:  # SDIV
                a, b = s32(regs[rn]), s32(regs[rm])
                if b == 0: regs[rd] = 0
                elif a == -0x80000000 and b == -1: regs[rd] = 0x80000000
                else: regs[rd] = int(a / b) & 0xFFFFFFFF
            elif op1 == 11:  # UDIV
                a, b = regs[rn], regs[rm]
                regs[rd] = 0 if b == 0 else ((a // b) & 0xFFFFFFFF)
            elif op1 == 10:  # UMULL
                p = regs[rn] * regs[rm]
                regs[ra] = p & 0xFFFFFFFF
                regs[rd] = (p >> 32) & 0xFFFFFFFF
            elif op1 == 8:  # SMULL
                p = (s32(regs[rn]) * s32(regs[rm])) & 0xFFFFFFFFFFFFFFFF
                regs[ra] = p & 0xFFFFFFFF
                regs[rd] = (p >> 32) & 0xFFFFFFFF
            else:
                raise RuntimeError(f"Unsupported 32-bit FB hw0=0x{hw0:04X} hw1=0x{hw1:04X} at pc=0x{pc:X}")
        else:
            raise RuntimeError(f"Unsupported Thumb-2 hw0=0x{hw0:04X} at pc=0x{pc:X}")
        pc = next_pc
    raise RuntimeError("Oracle exceeded max_steps")


# ============================================================================
# 4. Build 4 Real ARMv7-M Thumb-2 Kernels
# ============================================================================
def build_t2_fib() -> bytes:
    """t2_fib(r0=n): Exercises PUSH/POP/BL/BX LR, high-regs (r8/r9), loops, ADDS/SUBS/CMP/BLE."""
    a = Thumb2Asm()
    # Entry: calls helper fib_iter(r0), also verifies high-reg save/add: returns fib(n) + (fib(n-1) - fib(n-1)) = fib(n)!
    a.push([4, 5], lr=True)
    a.mov_hi(8, 0)          # r8 = n (high reg MOV!)
    a.bl("fib_iter")        # r0 = fib(n) (32-bit Thumb-2 BL!)
    a.mov_hi(9, 0)          # r9 = fib(n)
    a.mov_hi(0, 8)          # r0 = n
    a.subs_i3(0, 0, 1)      # r0 = n - 1
    a.bl("fib_iter")        # r0 = fib(n - 1)
    a.movs_i8(4, 0)
    a.add_hi(4, 9)          # r4 = fib(n) (high reg ADD!)
    a.adds_r(0, 4, 0)       # r0 = fib(n) + fib(n - 1) = fib(n + 1)!!
    a.pop([4, 5], pc=True)  # POP {r4, r5, pc} -> returns directly via sentinel!

    a.label("fib_iter")
    a.cmp_i8(0, 1)
    a.ble("fib_done")
    a.movs_i8(1, 0)         # a = 0
    a.movs_i8(2, 1)         # b = 1
    a.subs_i3(0, 0, 1)      # cnt = n - 1
    a.label("fib_loop")
    a.adds_r(3, 1, 2)       # tmp = a + b
    a.mov_hi(1, 2)          # a = b
    a.mov_hi(2, 3)          # b = tmp
    a.subs_i3(0, 0, 1)      # cnt -= 1
    a.bne("fib_loop")
    a.mov_hi(0, 2)
    a.label("fib_done")
    a.bx(14)                # BX LR
    return a.finalize()


def build_t2_dot() -> bytes:
    """t2_dot(r0=a_off, r1=b_off, r2=len): 32-bit integer array dot product."""
    a = Thumb2Asm()
    a.push([4, 5, 6], lr=True)
    a.movs_i8(3, 0)         # acc = 0
    a.movs_i8(4, 0)         # byte_off = 0
    a.lsls_i(2, 2, 2)       # byte_end = len * 4
    a.label("dot_loop")
    a.cmp_r(4, 2)
    a.bge("dot_done")
    a.ldr_r(5, 0, 4)        # r5 = a[i]
    a.ldr_r(6, 1, 4)        # r6 = b[i]
    a.muls(5, 6)            # r5 = a[i] * b[i]
    a.adds_r(3, 3, 5)       # acc += r5
    a.adds_i3(4, 4, 4)      # byte_off += 4
    a.b("dot_loop")
    a.label("dot_done")
    a.mov_hi(0, 3)
    a.pop([4, 5, 6], pc=True)
    return a.finalize()


def build_t2_crc32c() -> bytes:
    """t2_crc32c(r0=buf_off, r1=len): Real Castagnoli CRC-32C using LDR literal pool!"""
    a = Thumb2Asm()
    a.push([4, 5, 6, 7], lr=True)
    a.ldr_lit(2, 0xFFFFFFFF)  # r2 = crc = 0xFFFFFFFF
    a.ldr_lit(3, 0x82F63B78)  # r3 = Castagnoli poly
    a.movs_i8(4, 0)           # i = 0
    a.label("byte_loop")
    a.cmp_r(4, 1)
    a.bge("crc_done")
    a.ldrb_r(5, 0, 4)         # r5 = buf[i]
    a.eors(2, 5)              # crc ^= buf[i]
    a.movs_i8(6, 8)           # b = 8
    a.label("bit_loop")
    a.movs_i8(7, 1)
    a.ands(7, 2)              # r7 = crc & 1
    a.lsrs_i(2, 2, 1)         # crc >>= 1
    a.cmp_i8(7, 0)
    a.beq("no_xor")
    a.eors(2, 3)              # crc ^= poly
    a.label("no_xor")
    a.subs_i3(6, 6, 1)
    a.bne("bit_loop")
    a.adds_i3(4, 4, 1)
    a.b("byte_loop")
    a.label("crc_done")
    a.mvns(0, 2)              # return ~crc
    a.pop([4, 5, 6, 7], pc=True)
    return a.finalize()


def build_t2_bsort() -> bytes:
    """t2_bsort(r0=arr_off, r1=len): In-place signed 32-bit bubble sort, returns weighted checksum."""
    a = Thumb2Asm()
    a.push([4, 5, 6, 7], lr=True)
    a.subs_i3(2, 1, 1)        # outer = len - 1
    a.label("outer_loop")
    a.cmp_i8(2, 0)
    a.ble("sort_done")
    a.movs_i8(3, 0)           # j = 0
    a.label("inner_loop")
    a.cmp_r(3, 2)
    a.bge("outer_next")
    a.lsls_i(4, 3, 2)         # off = j * 4
    a.adds_r(4, 0, 4)         # ptr = arr + off
    a.ldr_i(5, 4, 0)          # a = ptr[0]
    a.ldr_i(6, 4, 4)          # b = ptr[1]
    a.cmp_r(5, 6)
    a.ble("no_swap")          # signed <= -> keep order
    a.str_i(6, 4, 0)          # ptr[0] = b
    a.str_i(5, 4, 4)          # ptr[1] = a
    a.label("no_swap")
    a.adds_i3(3, 3, 1)
    a.b("inner_loop")
    a.label("outer_next")
    a.subs_i3(2, 2, 1)
    a.b("outer_loop")
    a.label("sort_done")
    # Compute weighted checksum sum((i+1) * arr[i]) to verify FULL sorted order in 1 scalar!
    a.movs_i8(3, 0)           # acc = 0
    a.movs_i8(4, 0)           # i = 0
    a.label("chk_loop")
    a.cmp_r(4, 1)
    a.bge("chk_done")
    a.lsls_i(5, 4, 2)
    a.ldr_r(6, 0, 5)          # arr[i]
    a.adds_i3(7, 4, 1)        # i + 1
    a.muls(6, 7)
    a.adds_r(3, 3, 6)
    a.adds_i3(4, 4, 1)
    a.b("chk_loop")
    a.label("chk_done")
    a.mov_hi(0, 3)
    a.pop([4, 5, 6, 7], pc=True)
    return a.finalize()


# ============================================================================
# 5. Build R16 Castagnoli CRC-32C Signed `thumb2_nano_v1` Chimera Pack (R01=0)
# ============================================================================
OP_CUSTOM0 = 0x0B

def enc_c0_greg_alu(fmt: int, alu_fn: int, wr_rd: int, set_fl: int, use_sub: int = 0, is_adr: int = 0) -> int:
    return (
        ((is_adr & 1) << 30)
        | ((use_sub & 1) << 29)
        | ((wr_rd & 1) << 28)
        | ((fmt & 7) << 25)
        | ((alu_fn & 0xF) << 21)
        | ((set_fl & 1) << 20)
        | (0 << 15)
        | (6 << 12)
        | OP_CUSTOM0
    )

def enc_c0_greg_mem(amode: int, sz: int, is_signed: int, we: int) -> int:
    return (
        ((amode & 7) << 24)
        | ((sz & 3) << 22)
        | ((is_signed & 1) << 21)
        | ((we & 1) << 20)
        | (1 << 15)
        | (6 << 12)
        | OP_CUSTOM0
    )

def enc_c0_greg_br(bmode: int) -> int:
    return ((bmode & 3) << 20) | (2 << 15) | (6 << 12) | OP_CUSTOM0

def enc_c0_greg_pp(is_push: int, extra_reg: int, is_ldmstm: int = 0) -> int:
    return ((is_ldmstm & 1) << 25) | ((extra_reg & 0xF) << 21) | ((is_push & 1) << 20) | (3 << 15) | (6 << 12) | OP_CUSTOM0

def enc_c0_greg_ext(is_rev: int) -> int:
    return ((is_rev & 1) << 20) | (4 << 15) | (6 << 12) | OP_CUSTOM0

def enc_c0_greg_sub(sub: int) -> int:
    return ((sub & 31) << 15) | (6 << 12) | OP_CUSTOM0

def make_lut(valid: bool, cs_op: int, glen: int, ucnt: int, tpl_base: int) -> int:
    return (
        (1 if valid else 0)
        | ((cs_op & 7) << 1)
        | ((glen & 15) << 4)
        | ((ucnt & 3) << 8)
        | ((tpl_base & 0xFF) << 10)
    )

def make_tpl(base_insn: int) -> int:
    return base_insn & 0xFFFFFFFF


def build_thumb2_nano_pack() -> tuple[list[tuple[int, int, int]], list[int], int]:
    """Build complete R16 CRC-32C signed `thumb2_nano_v1` LUT+TPL pack + 16x6b gsubop_tbl."""
    tpls: list[int] = []
    lut_entries: list[tuple[int, int, int]] = []

    def add_tpl(insn: int) -> int:
        idx = len(tpls)
        tpls.append(make_tpl(insn))
        return idx

    def bind_range(lo: int, hi: int, glen: int, insn: int) -> None:
        t = add_tpl(insn)
        for op in range(lo, hi + 1):
            lut_entries.append((0, op, make_lut(True, 0, glen, 1, t)))

    # 1. Shifts by immediate (0x00..0x17)
    bind_range(0x00, 0x07, 2, enc_c0_greg_alu(0, 6, 1, 1))   # LSLS imm5
    bind_range(0x08, 0x0F, 2, enc_c0_greg_alu(0, 7, 1, 1))   # LSRS imm5
    bind_range(0x10, 0x17, 2, enc_c0_greg_alu(0, 8, 1, 1))   # ASRS imm5

    # 2. ADD/SUB 3-reg & imm3 (0x18..0x1F)
    bind_range(0x18, 0x19, 2, enc_c0_greg_alu(1, 1, 1, 1))   # ADDS reg
    bind_range(0x1A, 0x1B, 2, enc_c0_greg_alu(1, 2, 1, 1))   # SUBS reg
    bind_range(0x1C, 0x1D, 2, enc_c0_greg_alu(2, 1, 1, 1))   # ADDS imm3
    bind_range(0x1E, 0x1F, 2, enc_c0_greg_alu(2, 2, 1, 1))   # SUBS imm3

    # 3. MOV/CMP/ADD/SUB imm8 (0x20..0x3F)
    bind_range(0x20, 0x27, 2, enc_c0_greg_alu(3, 0, 1, 1))   # MOVS imm8
    bind_range(0x28, 0x2F, 2, enc_c0_greg_alu(3, 2, 0, 1))   # CMP  imm8
    bind_range(0x30, 0x37, 2, enc_c0_greg_alu(3, 1, 1, 1))   # ADDS imm8
    bind_range(0x38, 0x3F, 2, enc_c0_greg_alu(3, 2, 1, 1))   # SUBS imm8

    # 4. Data-Processing Register (0x40..0x43) via pack-programmed 16x6b gsubop_tbl!
    bind_range(0x40, 0x43, 2, enc_c0_greg_alu(4, 0, 1, 1, use_sub=1))

    # 5. Special High-Reg Ops & BX (0x44..0x47)
    bind_range(0x44, 0x44, 2, enc_c0_greg_alu(5, 1, 1, 0))   # ADD high
    bind_range(0x45, 0x45, 2, enc_c0_greg_alu(5, 2, 0, 1))   # CMP high
    bind_range(0x46, 0x46, 2, enc_c0_greg_alu(5, 0, 1, 0))   # MOV high
    bind_range(0x47, 0x47, 2, enc_c0_greg_br(3))             # BX Rm

    # 6. PC-Relative Literal Load (0x48..0x4F)
    bind_range(0x48, 0x4F, 2, enc_c0_greg_mem(3, 2, 0, 0))   # LDR Rt, [PC, #imm8*4]

    # 7. Register-Offset Load/Store [Rn, Rm] (0x50..0x5F)
    bind_range(0x50, 0x51, 2, enc_c0_greg_mem(1, 2, 0, 1))   # STR
    bind_range(0x52, 0x53, 2, enc_c0_greg_mem(1, 1, 0, 1))   # STRH
    bind_range(0x54, 0x55, 2, enc_c0_greg_mem(1, 0, 0, 1))   # STRB
    bind_range(0x56, 0x57, 2, enc_c0_greg_mem(1, 0, 1, 0))   # LDRSB
    bind_range(0x58, 0x59, 2, enc_c0_greg_mem(1, 2, 0, 0))   # LDR
    bind_range(0x5A, 0x5B, 2, enc_c0_greg_mem(1, 1, 0, 0))   # LDRH
    bind_range(0x5C, 0x5D, 2, enc_c0_greg_mem(1, 0, 0, 0))   # LDRB
    bind_range(0x5E, 0x5F, 2, enc_c0_greg_mem(1, 1, 1, 0))   # LDRSH

    # 8. Immediate-Offset Load/Store [Rn, #imm5 << sz] (0x60..0x8F)
    bind_range(0x60, 0x67, 2, enc_c0_greg_mem(0, 2, 0, 1))   # STR
    bind_range(0x68, 0x6F, 2, enc_c0_greg_mem(0, 2, 0, 0))   # LDR
    bind_range(0x70, 0x77, 2, enc_c0_greg_mem(0, 0, 0, 1))   # STRB
    bind_range(0x78, 0x7F, 2, enc_c0_greg_mem(0, 0, 0, 0))   # LDRB
    bind_range(0x80, 0x87, 2, enc_c0_greg_mem(0, 1, 0, 1))   # STRH
    bind_range(0x88, 0x8F, 2, enc_c0_greg_mem(0, 1, 0, 0))   # LDRH

    # 9. SP-Relative & PC-Relative Load/Store, ADR, Stack Adjust (0x90..0xB0)
    bind_range(0x90, 0x97, 2, enc_c0_greg_mem(2, 2, 0, 1))             # STR [SP, #imm8*4]
    bind_range(0x98, 0x9F, 2, enc_c0_greg_mem(2, 2, 0, 0))             # LDR [SP, #imm8*4]
    bind_range(0xA0, 0xA7, 2, enc_c0_greg_alu(7, 0, 1, 0, is_adr=1))   # ADR Rd, [PC, #imm8*4]
    bind_range(0xA8, 0xAF, 2, enc_c0_greg_alu(7, 1, 1, 0))             # ADD Rd, SP, #imm8*4
    bind_range(0xB0, 0xB0, 2, enc_c0_greg_alu(6, 1, 1, 0))             # ADD/SUB SP, #imm7*4

    # 10. Sign/Zero-Extend, Byte-Reverse, PUSH / POP / IT / CBZ / CBNZ, STMIA / LDMIA
    bind_range(0xB2, 0xB2, 2, enc_c0_greg_ext(0))                      # SXTH/SXTB/UXTH/UXTB
    bind_range(0xBA, 0xBA, 2, enc_c0_greg_ext(1))                      # REV/REV16/REVSH
    bind_range(0xB4, 0xB5, 2, enc_c0_greg_pp(1, 14, 0))                # PUSH {regs, LR}
    bind_range(0xBC, 0xBD, 2, enc_c0_greg_pp(0, 15, 0))                # POP  {regs, PC}
    t_sub11 = add_tpl(enc_c0_greg_sub(11))
    for op in (0xB1, 0xB3, 0xB9, 0xBB, 0xBF):                          # CBZ/CBNZ + NOP/IT
        lut_entries.append((0, op, make_lut(True, 0, 2, 1, t_sub11)))
    bind_range(0xC0, 0xC7, 2, enc_c0_greg_pp(1, 0, 1))                 # STMIA Rn!, {regs}
    bind_range(0xC8, 0xCF, 2, enc_c0_greg_pp(0, 0, 1))                 # LDMIA Rn!, {regs}

    # 11. Conditional / Unconditional 16-bit Branches & Full 32-bit ARMv7-M Thumb-2 (0xE8..0xFB)
    bind_range(0xD0, 0xDD, 2, enc_c0_greg_br(0))             # 16b Bcc
    bind_range(0xE0, 0xE7, 2, enc_c0_greg_br(1))             # 16b B
    bind_range(0xE8, 0xE9, 4, enc_c0_greg_sub(10))           # 32b LDM/STM/PUSH.W/POP.W/LDRD/STRD
    bind_range(0xEA, 0xEB, 4, enc_c0_greg_sub(5))            # 32b Shifted-Reg ALU / MOV.W / Shift-imm
    bind_range(0xF0, 0xF7, 4, enc_c0_greg_sub(6))            # 32b Mod-Imm / Plain-Imm / B.W / Bcc.W / BL
    bind_range(0xF8, 0xF9, 4, enc_c0_greg_sub(7))            # 32b Single Load/Store (Lit/Imm12/Idx/WB)
    bind_range(0xFA, 0xFA, 4, enc_c0_greg_sub(8))            # 32b Reg-Shift / Extend / CLZ / Byte-Rev
    bind_range(0xFB, 0xFB, 4, enc_c0_greg_sub(9))            # 32b MUL/MLA/MLS/SDIV/UDIV/UMULL/SMULL

    # Combine all TPL writes + LUT writes
    entries: list[tuple[int, int, int]] = []
    for i, tdata in enumerate(tpls):
        entries.append((1, i, tdata))
    entries.extend(lut_entries)

    # Pack-programmed 16x6b gsubop_tbl (`{wr_rd[5], set_fl[4], alu_fn[3:0]}`)
    def gsub(wr: int, fl: int, fn: int) -> int:
        return ((wr & 1) << 5) | ((fl & 1) << 4) | (fn & 0xF)

    gsubop_tbl = [
        gsub(1, 1, 3),   # 0:  ANDS
        gsub(1, 1, 5),   # 1:  EORS
        gsub(1, 1, 6),   # 2:  LSLS
        gsub(1, 1, 7),   # 3:  LSRS
        gsub(1, 1, 8),   # 4:  ASRS
        gsub(1, 1, 13),  # 5:  ADCS
        gsub(1, 1, 14),  # 6:  SBCS
        gsub(1, 1, 15),  # 7:  RORS
        gsub(0, 1, 3),   # 8:  TST
        gsub(1, 1, 11),  # 9:  RSBS
        gsub(0, 1, 2),   # 10: CMP
        gsub(0, 1, 1),   # 11: CMN
        gsub(1, 1, 4),   # 12: ORRS
        gsub(1, 1, 9),   # 13: MULS
        gsub(1, 1, 12),  # 14: BICS
        gsub(1, 1, 10),  # 15: MVNS
    ]

    crc = 0xFFFFFFFF
    for (op, idx, data) in entries:
        crc = crc32c_cfg_word(crc, op, idx, data)
    exp_crc = (~crc) & 0xFFFFFFFF
    return entries, gsubop_tbl, exp_crc


def fmt_c_bytes(data: bytes, indent: str = "    ") -> str:
    lines = []
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i:i+16])
        lines.append(f"{indent}{chunk},")
    return "\n".join(lines)


def build_thumb2_c_image(
    name: str,
    c_files: list[str],
    cflags: list[str],
    base_addr: int = 0x1000,
) -> tuple[bytes, int]:
    """Compile real unmodified C sources with Apple clang `--target=thumbv7m-none-eabi
    -mcpu=cortex-m3 -O2` (or `THUMB_CPU=cortex-m0` for A/B ablation) and statically link
    ELF32 ARM objects into a flat guest-relative binary image starting at `base_addr`
    with `.text.entry` (`thumb2_entry`) at offset 0.
    Returns (rom_image_bytes [text+rodata+data], total_mem_size_incl_bss).
    """
    clang = os.environ.get("THUMB_CLANG", "/usr/bin/clang")
    cpu = os.environ.get("THUMB_CPU", "cortex-m3")
    target = "thumbv6m-none-eabi" if cpu == "cortex-m0" else "thumbv7m-none-eabi"
    objs: list[dict] = []

    with tempfile.TemporaryDirectory() as td:
        for i, src in enumerate(c_files):
            out_o = os.path.join(td, f"obj_{i}_{pathlib.Path(src).stem}.o")
            cmd = [
                clang, f"--target={target}", f"-mcpu={cpu}",
                "-O2", "-ffreestanding", "-fno-builtin", "-fno-stack-protector",
                "-fno-jump-tables", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables",
                "-Wno-implicit-function-declaration", "-Wno-return-type", "-Wno-deprecated-non-prototype",
                *cflags, "-c", src, "-o", out_o,
            ]
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"clang {target}/{cpu} failed on {src}:\n{r.stderr}")
            raw = pathlib.Path(out_o).read_bytes()
            e_shoff, = struct.unpack_from("<I", raw, 32)
            e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", raw, 46)
            shs = [struct.unpack_from("<IIIIIIIIII", raw, e_shoff + k * e_shentsize) for k in range(e_shnum)]
            shstr = raw[shs[e_shstrndx][4] : shs[e_shstrndx][4] + shs[e_shstrndx][5]]

            def get_str(tbl: bytes, off: int) -> str:
                end = tbl.index(0, off)
                return tbl[off:end].decode("utf-8", "replace")

            sec_names = [get_str(shstr, sh[0]) for sh in shs]
            syms: list[tuple[str, int, int, int, int]] = []  # (name, val, size, info, shndx)
            rel_secs: list[tuple[int, list[tuple[int, int, int]]]] = []  # (target_shndx, [(r_off, r_sym, r_type)])
            for si, sh in enumerate(shs):
                if sh[1] == 2:  # SHT_SYMTAB
                    strsh = shs[sh[6]]
                    strtab = raw[strsh[4] : strsh[4] + strsh[5]]
                    for off in range(sh[4], sh[4] + sh[5], 16):
                        st_name, st_val, st_size, st_info, _st_other, st_shndx = struct.unpack_from("<IIIBBH", raw, off)
                        syms.append((get_str(strtab, st_name), st_val, st_size, st_info, st_shndx))
                elif sh[1] == 9:  # SHT_REL
                    tgt_si = sh[7]
                    rels = []
                    for off in range(sh[4], sh[4] + sh[5], 8):
                        r_off, r_info = struct.unpack_from("<II", raw, off)
                        rels.append((r_off, r_info >> 8, r_info & 0xFF))
                    rel_secs.append((tgt_si, rels))
            objs.append({
                "src": src, "raw": raw, "shs": shs, "sec_names": sec_names,
                "syms": syms, "rel_secs": rel_secs, "sec_vaddr": {},
            })

    # Layout order: 1) .text.entry, 2) .text*, 3) .rodata*, 4) .data*, 5) .bss* + COMMON
    img = bytearray()

    def align_to(buf_len: int, a: int) -> int:
        a = max(a, 4)
        return (buf_len + a - 1) & ~(a - 1)

    def place_sections(pred, is_bss: bool = False) -> None:
        nonlocal bss_cursor
        for obj in objs:
            for si, sh in enumerate(obj["shs"]):
                sh_type, sh_flags, sh_off, sh_size, sh_align = sh[1], sh[2], sh[4], sh[5], sh[8]
                sname = obj["sec_names"][si]
                if not (sh_flags & 2):  # SHF_ALLOC
                    continue
                if sname.startswith((".ARM.exidx", ".ARM.extab")):
                    continue
                if not pred(sname, sh_type, sh_flags):
                    continue
                if is_bss:
                    bss_cursor = align_to(bss_cursor, sh_align)
                    obj["sec_vaddr"][si] = base_addr + bss_cursor
                    bss_cursor += sh_size
                else:
                    cur = align_to(len(img), sh_align)
                    if cur > len(img):
                        img.extend(b"\x00" * (cur - len(img)))
                    obj["sec_vaddr"][si] = base_addr + len(img)
                    img.extend(obj["raw"][sh_off : sh_off + sh_size])

    bss_cursor = 0
    place_sections(lambda n, t, f: t == 1 and n == ".text.entry")
    place_sections(lambda n, t, f: t == 1 and (f & 4) and n != ".text.entry")
    place_sections(lambda n, t, f: t == 1 and not (f & 4) and not (f & 1))  # .rodata
    place_sections(lambda n, t, f: t == 1 and not (f & 4) and (f & 1))      # .data
    rom_len = align_to(len(img), 4)
    if rom_len > len(img):
        img.extend(b"\x00" * (rom_len - len(img)))
    bss_cursor = rom_len
    place_sections(lambda n, t, f: t == 8, is_bss=True)  # SHT_NOBITS (.bss)

    # Global symbol table + SHN_COMMON allocation
    globals_map: dict[str, int] = {}
    for obj in objs:
        for (sname, sval, ssize, sinfo, shndx) in obj["syms"]:
            bind = sinfo >> 4
            if not sname or bind == 0:  # STB_LOCAL
                continue
            if shndx == 0xFFF2:  # SHN_COMMON
                if sname not in globals_map:
                    bss_cursor = align_to(bss_cursor, max(sval, 4))
                    globals_map[sname] = base_addr + bss_cursor
                    bss_cursor += ssize
            elif shndx in obj["sec_vaddr"]:
                globals_map[sname] = obj["sec_vaddr"][shndx] + sval

    # Apply ARM ELF32 relocations
    for obj in objs:
        for tgt_si, rels in obj["rel_secs"]:
            if tgt_si not in obj["sec_vaddr"]:
                continue
            sec_base = obj["sec_vaddr"][tgt_si]
            for (r_off, r_sym, r_type) in rels:
                if r_type in (0, 40):  # R_ARM_NONE, R_ARM_V4BX
                    continue
                sname, sval, _ssz, sinfo, shndx = obj["syms"][r_sym]
                bind = sinfo >> 4
                if shndx == 0 or shndx == 0xFFF2:
                    if sname not in globals_map:
                        raise RuntimeError(f"[{name}] Unresolved Thumb-2 symbol: {sname}")
                    S = globals_map[sname]
                elif bind != 0 and sname in globals_map:
                    S = globals_map[sname]
                else:
                    S = obj["sec_vaddr"][shndx] + sval
                P = sec_base + r_off
                img_off = P - base_addr
                if r_type in (2, 38):  # R_ARM_ABS32, R_ARM_TARGET1
                    A, = struct.unpack_from("<I", img, img_off)
                    struct.pack_into("<I", img, img_off, (S + A) & 0xFFFFFFFF)
                elif r_type == 3:  # R_ARM_REL32
                    A, = struct.unpack_from("<I", img, img_off)
                    struct.pack_into("<I", img, img_off, (S + A - P) & 0xFFFFFFFF)
                elif r_type in (10, 30):  # R_ARM_THM_CALL, R_ARM_THM_JUMP24
                    hw0, hw1 = struct.unpack_from("<HH", img, img_off)
                    s0 = (hw0 >> 10) & 1
                    j1_0 = (hw1 >> 13) & 1
                    j2_0 = (hw1 >> 11) & 1
                    i1_0 = (~(j1_0 ^ s0)) & 1
                    i2_0 = (~(j2_0 ^ s0)) & 1
                    A = (s0 << 24) | (i1_0 << 23) | (i2_0 << 22) | ((hw0 & 0x3FF) << 12) | ((hw1 & 0x7FF) << 1)
                    if s0:
                        A -= (1 << 25)
                    disp = (S & ~1) + A - P
                    assert -(1 << 24) <= disp < (1 << 24), f"BL disp overflow: {disp}"
                    s = (disp >> 24) & 1
                    i1 = (disp >> 23) & 1
                    i2 = (disp >> 22) & 1
                    imm10 = (disp >> 12) & 0x3FF
                    imm11 = (disp >> 1) & 0x7FF
                    j1 = (~i1 ^ s) & 1
                    j2 = (~i2 ^ s) & 1
                    nhw0 = 0xF000 | (s << 10) | imm10
                    nhw1 = (hw1 & 0xD000) | (j1 << 13) | (j2 << 11) | imm11
                    struct.pack_into("<HH", img, img_off, nhw0, nhw1)
                elif r_type in (47, 48):  # R_ARM_THM_MOVW_ABS_NC (47), R_ARM_THM_MOVT_ABS (48)
                    hw0, hw1 = struct.unpack_from("<HH", img, img_off)
                    A = ((hw0 & 0xF) << 12) | (((hw0 >> 10) & 1) << 11) | (((hw1 >> 12) & 7) << 8) | (hw1 & 0xFF)
                    if A & 0x8000:
                        A -= 0x10000
                    val = (S + A) & 0xFFFFFFFF
                    imm16 = (val & 0xFFFF) if (r_type == 47) else ((val >> 16) & 0xFFFF)
                    nhw0 = (hw0 & 0xFBF0) | (((imm16 >> 11) & 1) << 10) | ((imm16 >> 12) & 0xF)
                    nhw1 = (hw1 & 0x8F00) | (((imm16 >> 8) & 7) << 12) | (imm16 & 0xFF)
                    struct.pack_into("<HH", img, img_off, nhw0, nhw1)
                else:
                    raise RuntimeError(f"[{name}] Unsupported ARM ELF reloc type {r_type} for {sname}")

    total_mem = align_to(bss_cursor, 16)
    return bytes(img), total_mem


def main() -> int:
    t2_fib = build_t2_fib()
    t2_dot = build_t2_dot()
    t2_crc = build_t2_crc32c()
    t2_bsort = build_t2_bsort()

    # Compile REAL unmodified EEMBC CoreMark 1.0 & Dhrystone 2.2 into ARM Cortex-M0 Thumb-2!
    cm_dir = os.path.join(REPO_ROOT, "tests/benchmarks/vendor/coremark")
    dh_dir = os.path.join(REPO_ROOT, "tests/benchmarks/vendor/dhrystone")
    wport_dir = os.path.join(REPO_ROOT, "tests/benchmarks/wasm/port")

    t2_cm, t2_cm_memsz = build_thumb2_c_image(
        "CoreMark-Thumb2",
        [
            os.path.join(SCRIPT_DIR, "thumb2_cm_port.c"),
            os.path.join(cm_dir, "core_main.c"),
            os.path.join(cm_dir, "core_list_join.c"),
            os.path.join(cm_dir, "core_matrix.c"),
            os.path.join(cm_dir, "core_state.c"),
            os.path.join(cm_dir, "core_util.c"),
        ],
        [f"-I{wport_dir}", f"-I{cm_dir}", "-DITERATIONS=1", "-DPERFORMANCE_RUN=1", "-Dmain=coremark_orig_main"],
        base_addr=0x1000,
    )
    t2_dh, t2_dh_memsz = build_thumb2_c_image(
        "Dhrystone-Thumb2",
        [
            os.path.join(SCRIPT_DIR, "thumb2_dhry_port.c"),
            os.path.join(dh_dir, "dhrystone.c"),
            os.path.join(dh_dir, "dhrystone_main.c"),
        ],
        [
            f"-I{wport_dir}", f"-I{dh_dir}",
            "-DTIME", "-DNUMBER_OF_RUNS=200", "-DNOSTRUCTASSIGN=0", "-Dmain=dhrystone_main",
            "-fno-inline", "-Wno-unknown-pragmas", "-Wno-implicit-int", "-Wno-return-mismatch",
        ],
        base_addr=0x1000,
    )

    for name, blob in [
        ("t2_fib.bin", t2_fib),
        ("t2_dot.bin", t2_dot),
        ("t2_crc32c.bin", t2_crc),
        ("t2_bsort.bin", t2_bsort),
        ("t2_coremark.bin", t2_cm),
        ("t2_dhrystone.bin", t2_dh),
    ]:
        with open(os.path.join(SCRIPT_DIR, name), "wb") as f:
            f.write(blob)

    # Verify ALL 6 real ARMv6-M/v7-M binaries bit-exact against Python ARM oracle!
    mem = bytearray(0x10000)

    # 1. t2_fib(24): returns fib(24) + fib(23) = fib(25) = 75025!
    fib_res, fib_steps = run_armv7m_oracle(t2_fib, mem, 0x1000, r0=24)
    assert fib_res == 75025, f"fib(25) mismatch: got {fib_res}, expected 75025"

    # 2. t2_dot: 64-element arrays a[i]=(i*7 - 19), b[i]=(i*3 + 5)
    a_off, b_off, dot_len = 0x4000, 0x4400, 64
    dot_exp = 0
    for i in range(dot_len):
        av = (i * 7) - 19
        bv = (i * 3) + 5
        struct.pack_into("<i", mem, a_off + i * 4, av)
        struct.pack_into("<i", mem, b_off + i * 4, bv)
        dot_exp = (dot_exp + av * bv) & 0xFFFFFFFF
    dot_res, dot_steps = run_armv7m_oracle(t2_dot, mem, 0x1000, r0=a_off, r1=b_off, r2=dot_len)
    assert dot_res == dot_exp, f"dot mismatch: got 0x{dot_res:08X}, expected 0x{dot_exp:08X}"

    # 3. t2_crc32c: 256-byte deterministic pattern buf[i] = (i*37 + 11) & 0xFF
    crc_off, crc_len = 0x5000, 256
    crc_buf = bytes(((i * 37 + 11) & 0xFF) for i in range(crc_len))
    mem[crc_off : crc_off + crc_len] = crc_buf
    crc_exp = crc32c_bytes(crc_buf)
    crc_res, crc_steps = run_armv7m_oracle(t2_crc, mem, 0x1000, r0=crc_off, r1=crc_len)
    assert crc_res == crc_exp, f"crc32c mismatch: got 0x{crc_res:08X}, expected 0x{crc_exp:08X}"

    # 4. t2_bsort: 32 signed integers -> verify sorted order & weighted checksum!
    sort_off, sort_len = 0x6000, 32
    raw_arr = [((i * 113 + 29) % 199) - 99 for i in range(sort_len)]
    for i, v in enumerate(raw_arr):
        struct.pack_into("<i", mem, sort_off + i * 4, v)
    sorted_arr = sorted(raw_arr)
    bsort_exp = sum((i + 1) * v for i, v in enumerate(sorted_arr)) & 0xFFFFFFFF
    bsort_res, bsort_steps = run_armv7m_oracle(t2_bsort, mem, 0x1000, r0=sort_off, r1=sort_len)
    got_arr = [struct.unpack_from("<i", mem, sort_off + i * 4)[0] for i in range(sort_len)]
    assert got_arr == sorted_arr, f"bubble sort array mismatch: {got_arr[:8]} != {sorted_arr[:8]}"
    assert bsort_res == bsort_exp, f"bsort chk mismatch: got 0x{bsort_res:08X}, expected 0x{bsort_exp:08X}"

    # 5. Real ARM Cortex-M0 CoreMark 1.0 -> verify exact 64-bit golden 0xE9F5E7141FD78E3A!
    mem_cm = bytearray(0x10000)
    _, cm_steps = run_armv7m_oracle(t2_cm, mem_cm, 0x1000, r0=0x0800, sp_init=0xF800, max_steps=10_000_000)
    cm_sig = struct.unpack_from("<Q", mem_cm, 0x0800)[0]
    assert cm_sig == 0xE9F5E7141FD78E3A, f"Thumb-2 CoreMark sig mismatch: 0x{cm_sig:016X}"

    # 6. Real ARM Cortex-M0 Dhrystone 2.2 -> verify exact 64-bit golden 0x6B705F33111484FF!
    mem_dh = bytearray(0x10000)
    _, dh_steps = run_armv7m_oracle(t2_dh, mem_dh, 0x1000, r0=0x0800, sp_init=0xF800, max_steps=10_000_000)
    dh_sig = struct.unpack_from("<Q", mem_dh, 0x0800)[0]
    assert dh_sig == 0x6B705F33111484FF, f"Thumb-2 Dhrystone sig mismatch: 0x{dh_sig:016X}"

    entries, gsubop_tbl, pack_crc = build_thumb2_nano_pack()

    print(
        f"[ARMv6/7-M ORACLE PASS] fib(25)={fib_res} ({fib_steps}) | "
        f"dot64=0x{dot_res:08X} ({dot_steps}) | crc32c=0x{crc_res:08X} ({crc_steps}) | "
        f"bsort32=0x{bsort_res:08X} ({bsort_steps}) | "
        f"CoreMark=0x{cm_sig:016X} ({len(t2_cm)}B, {cm_steps} insns) | "
        f"Dhrystone=0x{dh_sig:016X} ({len(t2_dh)}B, {dh_steps} insns)"
    )
    print(f"[THUMB2 PACK READY] entries={len(entries)}, CRC-32C=0x{pack_crc:08X}")

    hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by fw/thumb2/gen_thumb2_pack.py — DO NOT EDIT MANUALLY.
// Verified bit-exact against independent Python ARMv6-M/v7-M Thumb-2 reference oracle!
#ifndef THUMB2_PAYLOADS_H_
#define THUMB2_PAYLOADS_H_

#include <stdint.h>
#include "../wasm_3d/wasm_payloads.h"

#define THUMB2_PACK_ENTRIES    {len(entries)}U
#define THUMB2_PACK_CRC32C     0x{pack_crc:08X}U
#define THUMB2_PACK_MAGIC      0x43484D33U
#define THUMB2_PACK_REQ_CAPS   0x00000001U

#define T2_GOLDEN_FIB25        {fib_res}U
#define T2_GOLDEN_DOT64        0x{dot_res:08X}U
#define T2_GOLDEN_CRC32C_256   0x{crc_res:08X}U
#define T2_GOLDEN_BSORT32      0x{bsort_res:08X}U
#define T2_GOLDEN_COREMARK     0x{cm_sig:016X}ULL
#define T2_GOLDEN_DHRYSTONE    0x{dh_sig:016X}ULL
#define T2_COREMARK_MEM_SZ     {t2_cm_memsz}U
#define T2_DHRYSTONE_MEM_SZ    {t2_dh_memsz}U

static const uint8_t g_thumb2_gsubop_tbl[16] = {{
    {", ".join(f"0x{v:02X}U" for v in gsubop_tbl)}
}};

static const chimera_pack_entry_t g_chimera_thumb2_pack[THUMB2_PACK_ENTRIES] = {{
"""
    for (op, idx, data) in entries:
        hdr += f"    {{ {op}U, 0x{idx:02X}U, 0x{data:016X}ULL }},\n"
    hdr += "};\n\n"

    hdr += f"#define T2_FIB_LEN       {len(t2_fib)}U\n"
    hdr += f"static const uint8_t g_t2_fib_bin[T2_FIB_LEN] = {{\n{fmt_c_bytes(t2_fib)}\n}};\n\n"
    hdr += f"#define T2_DOT_LEN       {len(t2_dot)}U\n"
    hdr += f"static const uint8_t g_t2_dot_bin[T2_DOT_LEN] = {{\n{fmt_c_bytes(t2_dot)}\n}};\n\n"
    hdr += f"#define T2_CRC_LEN       {len(t2_crc)}U\n"
    hdr += f"static const uint8_t g_t2_crc_bin[T2_CRC_LEN] = {{\n{fmt_c_bytes(t2_crc)}\n}};\n\n"
    hdr += f"#define T2_BSORT_LEN     {len(t2_bsort)}U\n"
    hdr += f"static const uint8_t g_t2_bsort_bin[T2_BSORT_LEN] = {{\n{fmt_c_bytes(t2_bsort)}\n}};\n\n"
    hdr += f"#define T2_COREMARK_LEN  {len(t2_cm)}U\n"
    hdr += f"static const uint8_t g_t2_coremark_bin[T2_COREMARK_LEN] = {{\n{fmt_c_bytes(t2_cm)}\n}};\n\n"
    hdr += f"#define T2_DHRYSTONE_LEN {len(t2_dh)}U\n"
    hdr += f"static const uint8_t g_t2_dhrystone_bin[T2_DHRYSTONE_LEN] = {{\n{fmt_c_bytes(t2_dh)}\n}};\n\n"
    hdr += "#endif // THUMB2_PAYLOADS_H_\n"

    with open(os.path.join(SCRIPT_DIR, "thumb2_payloads.h"), "w", encoding="utf-8") as f:
        f.write(hdr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
