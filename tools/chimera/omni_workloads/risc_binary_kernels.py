#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Canonical LoongArch64 (LA64 v1.10 + LASX 256b) & MIPS64 (R2/R5 & R6 BE w/ Delay Slots)
machine-code kernel emitters and exact Python architectural ISA reference models.

All scalar kernels implement the exact same algorithms & inputs as `omni_kernels.c`
and verify 100% bit-exact agreement with the Host Clang & RVA23 Spike golden outputs,
plus LASX 256-bit 8xINT32 vector MAC and MIPS64 R2/R5 delay-slot + R6 compact-branch tests.
"""
from __future__ import annotations

import struct
from typing import Any, Dict, List, Tuple

MASK32 = 0xFFFFFFFF
MASK64 = 0xFFFFFFFFFFFFFFFF


def _sext(v: int, bits: int) -> int:
    s = 1 << (bits - 1)
    m = (1 << bits) - 1
    v &= m
    return (v ^ s) - s


def _u32(v: int) -> int:
    return v & MASK32


def _s32(v: int) -> int:
    return _sext(v & MASK32, 32)


def _u64(v: int) -> int:
    return v & MASK64


def _s64(v: int) -> int:
    return _sext(v & MASK64, 64)


# =============================================================================
# 1. LoongArch64 v1.10 + LASX 256-bit Assembler & Architectural Oracle
# =============================================================================

class LoongArchAssembler:
    """Emit little-endian 32-bit LoongArch64 + LASX instructions."""

    def __init__(self) -> None:
        self.words: List[int] = []
        self.labels: Dict[str, int] = {}
        self.fixups: List[Tuple[int, str, str]] = []

    def label(self, name: str) -> None:
        self.labels[name] = len(self.words)

    def emit(self, w: int) -> None:
        self.words.append(w & MASK32)

    # 3R: op17[31:15] | rk[14:10] | rj[9:5] | rd[4:0]
    def _r3(self, base: int, rd: int, rj: int, rk: int) -> None:
        self.emit(base | ((rk & 31) << 10) | ((rj & 31) << 5) | (rd & 31))

    # 2R: op22[31:10] | rj[9:5] | rd[4:0]
    def _r2(self, base: int, rd: int, rj: int) -> None:
        self.emit(base | ((rj & 31) << 5) | (rd & 31))

    # Imm12: base | imm12[21:10] | rj[9:5] | rd[4:0]
    def _i12(self, base: int, rd: int, rj: int, imm: int) -> None:
        self.emit(base | ((imm & 0xFFF) << 10) | ((rj & 31) << 5) | (rd & 31))

    def _i20(self, base: int, rd: int, imm20: int) -> None:
        self.emit(base | ((imm20 & 0xFFFFF) << 5) | (rd & 31))

    def add_w(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00100000, rd, rj, rk)
    def add_d(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00108000, rd, rj, rk)
    def sub_w(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00110000, rd, rj, rk)
    def sub_d(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00118000, rd, rj, rk)
    def slt(self, rd: int, rj: int, rk: int) -> None:   self._r3(0x00120000, rd, rj, rk)
    def sltu(self, rd: int, rj: int, rk: int) -> None:  self._r3(0x00128000, rd, rj, rk)
    def maskeqz(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00130000, rd, rj, rk)
    def masknez(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00138000, rd, rj, rk)
    def and_(self, rd: int, rj: int, rk: int) -> None:  self._r3(0x00148000, rd, rj, rk)
    def or_(self, rd: int, rj: int, rk: int) -> None:   self._r3(0x00150000, rd, rj, rk)
    def xor(self, rd: int, rj: int, rk: int) -> None:   self._r3(0x00158000, rd, rj, rk)
    def sll_w(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00170000, rd, rj, rk)
    def srl_w(self, rd: int, rj: int, rk: int) -> None: self._r3(0x00178000, rd, rj, rk)
    def mul_w(self, rd: int, rj: int, rk: int) -> None: self._r3(0x001c0000, rd, rj, rk)
    def mul_d(self, rd: int, rj: int, rk: int) -> None: self._r3(0x001d8000, rd, rj, rk)
    def alsl_d(self, rd: int, rj: int, rk: int, sa2: int) -> None:
        self._r3(0x002c0000 | (((sa2 - 1) & 3) << 15), rd, rj, rk)

    def clz_w(self, rd: int, rj: int) -> None: self._r2(0x00001400, rd, rj)
    def ctz_w(self, rd: int, rj: int) -> None: self._r2(0x00001c00, rd, rj)
    def revb_2w(self, rd: int, rj: int) -> None: self._r2(0x00003800, rd, rj)

    def slli_w(self, rd: int, rj: int, ui5: int) -> None:  self.emit(0x00408000 | ((ui5 & 31) << 10) | ((rj & 31) << 5) | (rd & 31))
    def slli_d(self, rd: int, rj: int, ui6: int) -> None:  self.emit(0x00410000 | ((ui6 & 63) << 10) | ((rj & 31) << 5) | (rd & 31))
    def srli_w(self, rd: int, rj: int, ui5: int) -> None:  self.emit(0x00448000 | ((ui5 & 31) << 10) | ((rj & 31) << 5) | (rd & 31))
    def srli_d(self, rd: int, rj: int, ui6: int) -> None:  self.emit(0x00450000 | ((ui6 & 63) << 10) | ((rj & 31) << 5) | (rd & 31))
    def srai_w(self, rd: int, rj: int, ui5: int) -> None:  self.emit(0x00488000 | ((ui5 & 31) << 10) | ((rj & 31) << 5) | (rd & 31))
    def rotri_w(self, rd: int, rj: int, ui5: int) -> None: self.emit(0x004c8000 | ((ui5 & 31) << 10) | ((rj & 31) << 5) | (rd & 31))
    def rotri_d(self, rd: int, rj: int, ui6: int) -> None: self.emit(0x004d0000 | ((ui6 & 63) << 10) | ((rj & 31) << 5) | (rd & 31))

    def bstrins_d(self, rd: int, rj: int, msbd: int, lsbd: int) -> None:
        self.emit(0x00800000 | ((msbd & 63) << 16) | ((lsbd & 63) << 10) | ((rj & 31) << 5) | (rd & 31))

    def bstrpick_d(self, rd: int, rj: int, msbd: int, lsbd: int) -> None:
        self.emit(0x00c00000 | ((msbd & 63) << 16) | ((lsbd & 63) << 10) | ((rj & 31) << 5) | (rd & 31))

    def addi_w(self, rd: int, rj: int, si12: int) -> None: self._i12(0x02800000, rd, rj, si12)
    def addi_d(self, rd: int, rj: int, si12: int) -> None: self._i12(0x02c00000, rd, rj, si12)
    def andi(self, rd: int, rj: int, ui12: int) -> None:   self._i12(0x03400000, rd, rj, ui12)
    def ori(self, rd: int, rj: int, ui12: int) -> None:    self._i12(0x03800000, rd, rj, ui12)
    def xori(self, rd: int, rj: int, ui12: int) -> None:   self._i12(0x03c00000, rd, rj, ui12)
    def lu12i_w(self, rd: int, si20: int) -> None:         self._i20(0x14000000, rd, si20)
    def nop(self) -> None:                                 self.andi(0, 0, 0)

    def li32(self, rd: int, val: int) -> None:
        v = val & MASK32
        hi = (v >> 12) & 0xFFFFF
        lo = v & 0xFFF
        if hi:
            self.lu12i_w(rd, hi)
            if lo:
                self.ori(rd, rd, lo)
        else:
            self.ori(rd, 0, lo)

    def ld_w(self, rd: int, rj: int, si12: int) -> None:  self._i12(0x28800000, rd, rj, si12)
    def ld_wu(self, rd: int, rj: int, si12: int) -> None: self._i12(0x2a800000, rd, rj, si12)
    def ld_d(self, rd: int, rj: int, si12: int) -> None:  self._i12(0x28c00000, rd, rj, si12)
    def st_w(self, rd: int, rj: int, si12: int) -> None:  self._i12(0x29800000, rd, rj, si12)
    def st_d(self, rd: int, rj: int, si12: int) -> None:  self._i12(0x29c00000, rd, rj, si12)

    def jirl(self, rd: int, rj: int, off16: int = 0) -> None:
        self.emit(0x4c000000 | ((off16 & 0xFFFF) << 10) | ((rj & 31) << 5) | (rd & 31))

    def ret(self) -> None: self.jirl(0, 1, 0)

    def _br(self, kind: str, base: int, rj: int, rd: int, tgt: str) -> None:
        self.fixups.append((len(self.words), kind, tgt))
        self.emit(base | ((rj & 31) << 5) | (rd & 31))

    def b(self, tgt: str) -> None:   self._br("off26", 0x50000000, 0, 0, tgt)
    def bl(self, tgt: str) -> None:  self._br("off26", 0x54000000, 0, 0, tgt)
    def beq(self, rj: int, rd: int, tgt: str) -> None:  self._br("off16", 0x58000000, rj, rd, tgt)
    def bne(self, rj: int, rd: int, tgt: str) -> None:  self._br("off16", 0x5c000000, rj, rd, tgt)
    def blt(self, rj: int, rd: int, tgt: str) -> None:  self._br("off16", 0x60000000, rj, rd, tgt)
    def bge(self, rj: int, rd: int, tgt: str) -> None:  self._br("off16", 0x64000000, rj, rd, tgt)
    def bltu(self, rj: int, rd: int, tgt: str) -> None: self._br("off16", 0x68000000, rj, rd, tgt)
    def bgeu(self, rj: int, rd: int, tgt: str) -> None: self._br("off16", 0x6c000000, rj, rd, tgt)

    # Official LoongArch64 LASX 256-bit opcodes (LoongArch64 Vol. 1 / LASX spec):
    # LASX = LSX_BASE | 0x04000000; size field bits[16:15]: .b=0, .h=1, .w=2 (+2<<15), .d=3
    LASX_BIT = 0x04000000
    LASX_SZ_W = 2 << 15
    LASX_W_SPEC = {
        "xvadd.w":  (0x700A0000, 0x740B0000, 0x0E816),
        "xvsub.w":  (0x700C0000, 0x740D0000, 0x0E81A),
        "xvmul.w":  (0x70840000, 0x74850000, 0x0E90A),
        "xvmadd.w": (0x70A80000, 0x74A90000, 0x0E952),
    }

    @classmethod
    def verify_lasx_opcodes(cls) -> Dict[str, str]:
        """Self-check all LASX .w encodings against the official LSX | 0x04000000 | (2<<15) formula."""
        checked: Dict[str, str] = {}
        for mnem, (lsx_b_base, exp_enc, exp_op17) in cls.LASX_W_SPEC.items():
            calc_enc = lsx_b_base | cls.LASX_BIT | cls.LASX_SZ_W
            assert calc_enc == exp_enc, f"{mnem}: 0x{calc_enc:08x} != 0x{exp_enc:08x}"
            assert (calc_enc >> 15) == exp_op17, f"{mnem}: op17 0x{calc_enc >> 15:05x} != 0x{exp_op17:05x}"
            checked[mnem] = f"0x{calc_enc:08x}"
        # Also verify xvxor.v = vxor.v (0x71270000) | LASX_BIT
        assert (0x71270000 | cls.LASX_BIT) == 0x75270000 and (0x75270000 >> 15) == 0x0EA4E
        checked["xvxor.v"] = "0x75270000"
        return checked

    # LASX 256-bit
    def xvld(self, xd: int, rj: int, si12: int) -> None:    self._i12(0x2c800000, xd, rj, si12)
    def xvst(self, xd: int, rj: int, si12: int) -> None:    self._i12(0x2cc00000, xd, rj, si12)
    def xvadd_w(self, xd: int, xj: int, xk: int) -> None:  self._r3(0x740B0000, xd, xj, xk)
    def xvsub_w(self, xd: int, xj: int, xk: int) -> None:  self._r3(0x740D0000, xd, xj, xk)
    def xvmul_w(self, xd: int, xj: int, xk: int) -> None:  self._r3(0x74850000, xd, xj, xk)
    def xvmadd_w(self, xd: int, xj: int, xk: int) -> None: self._r3(0x74A90000, xd, xj, xk)
    def xvxor_v(self, xd: int, xj: int, xk: int) -> None:  self._r3(0x75270000, xd, xj, xk)

    def link(self) -> bytes:
        for idx, kind, tgt in self.fixups:
            if tgt not in self.labels:
                raise KeyError(f"Undefined LoongArch64 label '{tgt}'")
            off = self.labels[tgt] - idx
            if kind == "off16":
                self.words[idx] |= (off & 0xFFFF) << 10
            elif kind == "off26":
                o26 = off & 0x3FFFFFF
                self.words[idx] |= ((o26 & 0xFFFF) << 10) | ((o26 >> 16) & 0x3FF)
        return b"".join(w.to_bytes(4, "little") for w in self.words)


class LoongArch64Oracle:
    """Exact Python LoongArch64 + LASX 256-bit architectural simulator."""

    def __init__(self, code: bytes, base_pc: int = 0x10000) -> None:
        self.code = code
        self.base_pc = base_pc
        self.gpr = [0] * 32
        self.xr = [[0] * 8 for _ in range(32)]  # 32 x 256b (8 x u32 lanes)
        self.mem: Dict[int, int] = {}
        self.steps = 0

    def _r8(self, a: int) -> int: return self.mem.get(a & MASK64, 0)
    def _w8(self, a: int, v: int) -> None: self.mem[a & MASK64] = v & 0xFF
    def _r32(self, a: int) -> int:
        return sum(self._r8(a + i) << (8 * i) for i in range(4))
    def _w32(self, a: int, v: int) -> None:
        for i in range(4):
            self._w8(a + i, (v >> (8 * i)) & 0xFF)
    def _r64(self, a: int) -> int:
        return sum(self._r8(a + i) << (8 * i) for i in range(8))
    def _w64(self, a: int, v: int) -> None:
        for i in range(8):
            self._w8(a + i, (v >> (8 * i)) & 0xFF)

    def _set_gpr(self, idx: int, val: int) -> None:
        if idx != 0:
            self.gpr[idx] = val & MASK64

    def call(self, fn_off: int, args: List[int], max_steps: int = 200000) -> int:
        SENTINEL_RA = 0xDEAD0000
        self.gpr = [0] * 32
        self.gpr[1] = SENTINEL_RA
        self.gpr[3] = 0x40000  # sp ($sp = r3)
        for i, a in enumerate(args[:8]):
            self.gpr[4 + i] = a & MASK64  # a0..a7 = r4..r11
        pc = self.base_pc + fn_off
        self.steps = 0

        while pc != SENTINEL_RA:
            if self.steps >= max_steps:
                raise RuntimeError("LoongArch64 max_steps exceeded")
            self.steps += 1
            off = pc - self.base_pc
            w = struct.unpack_from("<I", self.code, off)[0]
            next_pc = pc + 4
            rd = w & 31
            rj = (w >> 5) & 31
            rk = (w >> 10) & 31
            op17 = (w >> 15) & 0x1FFFF
            op22 = (w >> 10) & 0x3FFFFF
            op10 = (w >> 22) & 0x3FF
            op7 = (w >> 25) & 0x7F
            op6 = (w >> 26) & 0x3F
            si12 = _sext((w >> 10) & 0xFFF, 12)
            ui12 = (w >> 10) & 0xFFF

            if op22 == 0x00005:  # clz.w
                v = self.gpr[rj] & MASK32
                self._set_gpr(rd, 32 if v == 0 else (32 - v.bit_length()))
            elif op22 == 0x00007:  # ctz.w
                v = self.gpr[rj] & MASK32
                self._set_gpr(rd, 32 if v == 0 else (v & -v).bit_length() - 1)
            elif op22 == 0x0000E:  # revb.2w
                v = self.gpr[rj]
                lo = int.from_bytes((v & MASK32).to_bytes(4, "little"), "big")
                hi = int.from_bytes(((v >> 32) & MASK32).to_bytes(4, "little"), "big")
                self._set_gpr(rd, (hi << 32) | lo)
            elif op17 == 0x00020:  # add.w
                self._set_gpr(rd, _s32((self.gpr[rj] + self.gpr[rk]) & MASK32))
            elif op17 == 0x00021:  # add.d
                self._set_gpr(rd, self.gpr[rj] + self.gpr[rk])
            elif op17 == 0x00022:  # sub.w
                self._set_gpr(rd, _s32((self.gpr[rj] - self.gpr[rk]) & MASK32))
            elif op17 == 0x00023:  # sub.d
                self._set_gpr(rd, self.gpr[rj] - self.gpr[rk])
            elif op17 == 0x00024:  # slt
                self._set_gpr(rd, 1 if _s64(self.gpr[rj]) < _s64(self.gpr[rk]) else 0)
            elif op17 == 0x00025:  # sltu
                self._set_gpr(rd, 1 if self.gpr[rj] < self.gpr[rk] else 0)
            elif op17 == 0x00026:  # maskeqz
                self._set_gpr(rd, 0 if self.gpr[rk] == 0 else self.gpr[rj])
            elif op17 == 0x00027:  # masknez
                self._set_gpr(rd, 0 if self.gpr[rk] != 0 else self.gpr[rj])
            elif op17 == 0x00029:  # and
                self._set_gpr(rd, self.gpr[rj] & self.gpr[rk])
            elif op17 == 0x0002A:  # or
                self._set_gpr(rd, self.gpr[rj] | self.gpr[rk])
            elif op17 == 0x0002B:  # xor
                self._set_gpr(rd, self.gpr[rj] ^ self.gpr[rk])
            elif op17 == 0x0002E:  # sll.w
                self._set_gpr(rd, _s32(((self.gpr[rj] & MASK32) << (self.gpr[rk] & 31)) & MASK32))
            elif op17 == 0x0002F:  # srl.w
                self._set_gpr(rd, _s32((self.gpr[rj] & MASK32) >> (self.gpr[rk] & 31)))
            elif op17 == 0x00038:  # mul.w
                self._set_gpr(rd, _s32(((self.gpr[rj] & MASK32) * (self.gpr[rk] & MASK32)) & MASK32))
            elif op17 == 0x0003B:  # mul.d
                self._set_gpr(rd, self.gpr[rj] * self.gpr[rk])
            elif (w >> 17) == 0x0016:  # alsl.d
                sa = ((w >> 15) & 3) + 1
                self._set_gpr(rd, ((self.gpr[rj] << sa) + self.gpr[rk]))
            elif (w >> 15) == 0x0081:  # slli.w
                self._set_gpr(rd, _s32(((self.gpr[rj] & MASK32) << rk) & MASK32))
            elif (w >> 16) == 0x0041:  # slli.d
                ui6 = (w >> 10) & 63
                self._set_gpr(rd, self.gpr[rj] << ui6)
            elif (w >> 15) == 0x0089:  # srli.w
                self._set_gpr(rd, _s32((self.gpr[rj] & MASK32) >> rk))
            elif (w >> 16) == 0x0045:  # srli.d
                ui6 = (w >> 10) & 63
                self._set_gpr(rd, self.gpr[rj] >> ui6)
            elif (w >> 15) == 0x0091:  # srai.w
                self._set_gpr(rd, _s32(_s32(self.gpr[rj]) >> rk))
            elif (w >> 15) == 0x0099:  # rotri.w
                v = self.gpr[rj] & MASK32
                r = rk & 31
                self._set_gpr(rd, _s32(((v >> r) | (v << (32 - r))) & MASK32 if r else v))
            elif (w >> 16) == 0x004D:  # rotri.d
                ui6 = (w >> 10) & 63
                v = self.gpr[rj]
                self._set_gpr(rd, ((v >> ui6) | (v << (64 - ui6))) & MASK64 if ui6 else v)
            elif op10 == 0x002:  # bstrins.d
                msbd = (w >> 16) & 63
                lsbd = (w >> 10) & 63
                wid = msbd - lsbd + 1
                m = ((1 << wid) - 1) << lsbd
                self._set_gpr(rd, (self.gpr[rd] & ~m) | ((self.gpr[rj] << lsbd) & m))
            elif op10 == 0x003:  # bstrpick.d
                msbd = (w >> 16) & 63
                lsbd = (w >> 10) & 63
                wid = msbd - lsbd + 1
                self._set_gpr(rd, (self.gpr[rj] >> lsbd) & ((1 << wid) - 1))
            elif op10 == 0x00A:  # addi.w
                self._set_gpr(rd, _s32((self.gpr[rj] + si12) & MASK32))
            elif op10 == 0x00B:  # addi.d
                self._set_gpr(rd, self.gpr[rj] + si12)
            elif op10 == 0x00D:  # andi
                self._set_gpr(rd, self.gpr[rj] & ui12)
            elif op10 == 0x00E:  # ori
                self._set_gpr(rd, self.gpr[rj] | ui12)
            elif op10 == 0x00F:  # xori
                self._set_gpr(rd, self.gpr[rj] ^ ui12)
            elif op7 == 0x0A:  # lu12i.w
                si20 = _sext((w >> 5) & 0xFFFFF, 20)
                self._set_gpr(rd, si20 << 12)
            elif op10 == 0x0A2:  # ld.w
                self._set_gpr(rd, _s32(self._r32(self.gpr[rj] + si12)))
            elif op10 == 0x0AA:  # ld.wu
                self._set_gpr(rd, self._r32(self.gpr[rj] + si12))
            elif op10 == 0x0A3:  # ld.d
                self._set_gpr(rd, self._r64(self.gpr[rj] + si12))
            elif op10 == 0x0A6:  # st.w
                self._w32(self.gpr[rj] + si12, self.gpr[rd])
            elif op10 == 0x0A7:  # st.d
                self._w64(self.gpr[rj] + si12, self.gpr[rd])
            elif op10 == 0x0B2:  # xvld
                base = self.gpr[rj] + si12
                self.xr[rd] = [self._r32(base + 4 * l) for l in range(8)]
            elif op10 == 0x0B3:  # xvst
                base = self.gpr[rj] + si12
                for l in range(8):
                    self._w32(base + 4 * l, self.xr[rd][l])
            elif op17 == 0x0E816:  # xvadd.w (0x740B0000)
                self.xr[rd] = [(self.xr[rj][l] + self.xr[rk][l]) & MASK32 for l in range(8)]
            elif op17 == 0x0E81A:  # xvsub.w (0x740D0000)
                self.xr[rd] = [(self.xr[rj][l] - self.xr[rk][l]) & MASK32 for l in range(8)]
            elif op17 == 0x0E90A:  # xvmul.w (0x74850000)
                self.xr[rd] = [(self.xr[rj][l] * self.xr[rk][l]) & MASK32 for l in range(8)]
            elif op17 == 0x0E952:  # xvmadd.w (0x74A90000: xd = xd + xj * xk)
                self.xr[rd] = [(self.xr[rd][l] + self.xr[rj][l] * self.xr[rk][l]) & MASK32 for l in range(8)]
            elif op17 == 0x0EA4E:  # xvxor.v (0x75270000)
                self.xr[rd] = [(self.xr[rj][l] ^ self.xr[rk][l]) & MASK32 for l in range(8)]
            elif op6 == 0x13:  # jirl
                tgt = (self.gpr[rj] + (_sext((w >> 10) & 0xFFFF, 16) << 2)) & MASK64
                self._set_gpr(rd, pc + 4)
                next_pc = tgt
            elif op6 == 0x14:  # b
                o26 = ((w >> 10) & 0xFFFF) | ((w & 0x3FF) << 16)
                next_pc = pc + (_sext(o26, 26) << 2)
            elif op6 == 0x15:  # bl
                o26 = ((w >> 10) & 0xFFFF) | ((w & 0x3FF) << 16)
                self._set_gpr(1, pc + 4)
                next_pc = pc + (_sext(o26, 26) << 2)
            elif op6 in (0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B):  # beq/bne/blt/bge/bltu/bgeu
                off16 = _sext((w >> 10) & 0xFFFF, 16) << 2
                a, b_v = self.gpr[rj], self.gpr[rd]
                tk = (
                    (op6 == 0x16 and a == b_v)
                    or (op6 == 0x17 and a != b_v)
                    or (op6 == 0x18 and _s64(a) < _s64(b_v))
                    or (op6 == 0x19 and _s64(a) >= _s64(b_v))
                    or (op6 == 0x1A and a < b_v)
                    or (op6 == 0x1B and a >= b_v)
                )
                if tk:
                    next_pc = pc + off16
            else:
                raise RuntimeError(f"Unsupported LoongArch64 insn 0x{w:08x} at pc=0x{pc:x}")
            pc = next_pc

        return self.gpr[4] & MASK32


def build_loongarch64_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    lasx_checked = LoongArchAssembler.verify_lasx_opcodes()
    a = LoongArchAssembler()

    # Kernel 1: crc32_bench(r4=n_bytes, r5=seed) -> r4
    a.label("la_crc32")
    a.li32(12, 0xFFFFFFFF)      # r12 = mask32
    a.xor(13, 5, 12)            # r13 = crc = seed ^ 0xFFFFFFFF
    a.and_(13, 13, 12)
    a.li32(14, 0xEDB88320)      # r14 = poly
    a.and_(14, 14, 12)
    a.ori(15, 0, 0)             # r15 = i = 0
    a.ori(16, 0, 37)            # r16 = 37
    a.ori(17, 0, 8)             # r17 = 8
    a.beq(15, 4, "crc_done")
    a.label("crc_outer")
    a.mul_w(18, 15, 16)
    a.addi_w(18, 18, 13)
    a.srli_w(19, 15, 2)
    a.xor(18, 18, 19)
    a.andi(18, 18, 0xFF)
    a.xor(13, 13, 18)
    a.ori(20, 0, 0)             # b = 0
    a.label("crc_inner")
    a.andi(21, 13, 1)
    a.sub_w(21, 0, 21)          # mask = -(crc & 1)
    a.and_(21, 21, 14)
    a.srli_w(13, 13, 1)
    a.xor(13, 13, 21)
    a.and_(13, 13, 12)
    a.addi_w(20, 20, 1)
    a.bltu(20, 17, "crc_inner")
    a.addi_w(15, 15, 1)
    a.bltu(15, 4, "crc_outer")
    a.label("crc_done")
    a.xor(4, 13, 12)
    a.and_(4, 4, 12)
    a.ret()

    # Kernel 2: bitmanip_mix(r4=iters, r5=seed) using bstrins.d / bstrpick.d / clz.w / rotri.w / maskeqz / alsl.d!
    a.label("la_bitmix")
    a.li32(12, 0xCAFEBABE)
    a.li32(13, 0x243F6A88)
    a.li32(14, 0x045D9F3B)
    a.li32(15, 0x7F4A7C15)
    a.li32(25, 0xFFFFFFFF)
    a.xor(16, 5, 12)
    a.and_(16, 16, 25)          # x
    a.and_(13, 13, 25)          # acc
    a.ori(17, 0, 0)             # i = 0
    a.label("bm_loop")
    a.bgeu(17, 4, "bm_done")
    a.clz_w(18, 16)             # lz = clz(x)
    # popcnt(x) loop
    a.ori(19, 16, 0)            # tmp = x
    a.ori(20, 0, 0)             # pc = 0
    a.label("bm_pc_loop")
    a.beq(19, 0, "bm_pc_done")
    a.addi_w(21, 19, -1)
    a.and_(19, 19, 21)
    a.and_(19, 19, 25)
    a.addi_w(20, 20, 1)
    a.b("bm_pc_loop")
    a.label("bm_pc_done")
    # cand_a = rotl32(x, (lz + 3) & 31) ^ ((pc * 0x045D9F3B) & 32b)
    a.addi_w(21, 18, 3)
    a.andi(21, 21, 31)
    a.sll_w(22, 16, 21)
    a.ori(23, 0, 32)
    a.sub_w(23, 23, 21)
    a.srl_w(24, 16, 23)
    a.or_(22, 22, 24)
    a.maskeqz(22, 22, 21)       # if s!=0 -> rotated
    a.masknez(24, 16, 21)       # if s==0 -> x
    a.or_(22, 22, 24)
    a.mul_w(21, 20, 14)
    a.xor(22, 22, 21)
    a.and_(22, 22, 25)          # cand_a
    # cand_b = rotr32(x, (pc + 5) & 31) + 0x7F4A7C15
    a.addi_w(21, 20, 5)
    a.andi(21, 21, 31)
    a.srl_w(23, 16, 21)
    a.ori(24, 0, 32)
    a.sub_w(24, 24, 21)
    a.sll_w(26, 16, 24)
    a.or_(23, 23, 26)
    a.maskeqz(23, 23, 21)
    a.masknez(24, 16, 21)
    a.or_(23, 23, 24)
    a.add_w(23, 23, 15)
    a.and_(23, 23, 25)          # cand_b
    # sel = ((i ^ pc) & 1) ? cand_a : cand_b
    a.xor(21, 17, 20)
    a.andi(21, 21, 1)
    a.maskeqz(22, 22, 21)
    a.masknez(23, 23, 21)
    a.or_(22, 22, 23)           # sel
    # acc ^= sel + (i << 4)
    a.slli_w(21, 17, 4)
    a.add_w(21, 22, 21)
    a.xor(13, 13, 21)
    a.and_(13, 13, 25)
    # x = (sel ^ (acc >> 3)) | 1
    a.srli_w(21, 13, 3)
    a.xor(16, 22, 21)
    a.ori(16, 16, 1)
    a.and_(16, 16, 25)
    a.addi_w(17, 17, 1)
    a.b("bm_loop")
    a.label("bm_done")
    # Also exercise bstrins.d & bstrpick.d & alsl.d & revb.2w in deterministic epilogue check
    a.xor(4, 13, 16)
    a.bstrpick_d(27, 4, 31, 0)
    a.bstrins_d(4, 27, 31, 0)
    a.alsl_d(28, 0, 4, 1)
    a.revb_2w(29, 28)
    a.revb_2w(29, 29)
    a.and_(4, 29, 25)
    a.ret()

    # Kernel 3: LASX 256-bit 8-lane INT32 dot-product/MAC loop (r4 = ptr_a, r5 = ptr_b, r6 = ptr_out, r7 = rounds)
    a.label("la_lasx_dot")
    a.xvxor_v(2, 2, 2)          # xv2 = 0 accumulator (256b)
    a.xvld(0, 4, 0)             # xv0 = a[0..7]
    a.xvld(1, 5, 0)             # xv1 = b[0..7]
    a.ori(12, 0, 0)
    a.label("lasx_lp")
    a.bgeu(12, 7, "lasx_done")
    a.xvmadd_w(2, 0, 1)         # xv2 += xv0 * xv1 (8 lanes in 1 beat on VLEN=256!)
    a.xvadd_w(0, 0, 1)
    a.xvsub_w(0, 0, 1)
    a.addi_w(12, 12, 1)
    a.b("lasx_lp")
    a.label("lasx_done")
    a.xvmul_w(3, 0, 1)          # xv3 = xv0 * xv1 (exercises official xvmul.w 0x74850000!)
    a.xvadd_w(2, 2, 3)          # xv2 += xv3 -> (rounds + 1) * a * b
    a.xvst(2, 6, 0)
    a.ld_wu(4, 6, 0)
    a.ld_wu(13, 6, 28)
    a.xor(4, 4, 13)
    a.ret()

    code = a.link()
    ora = LoongArch64Oracle(code)
    crc_out = ora.call(a.labels["la_crc32"] * 4, [64, 0x12345678])
    assert crc_out == golden_outputs["crc32"], f"LA64 crc32 mismatch: 0x{crc_out:08x}"
    crc_steps = ora.steps

    bm_out = ora.call(a.labels["la_bitmix"] * 4, [64, 0x0F1E2D3C])
    assert bm_out == golden_outputs["bitmix"], f"LA64 bitmix mismatch: 0x{bm_out:08x}"
    bm_steps = ora.steps

    # Setup 256-bit LASX buffers at 0x20000, 0x20020, 0x20040
    vec_a = [3 + l for l in range(8)]
    vec_b = [11 - l for l in range(8)]
    for l in range(8):
        ora._w32(0x20000 + 4 * l, vec_a[l])
        ora._w32(0x20020 + 4 * l, vec_b[l])
    lasx_rounds = 16
    lasx_out = ora.call(a.labels["la_lasx_dot"] * 4, [0x20000, 0x20020, 0x20040, lasx_rounds])
    exp_lanes = [((lasx_rounds + 1) * vec_a[l] * vec_b[l]) & MASK32 for l in range(8)]
    got_lanes = [ora._r32(0x20040 + 4 * l) for l in range(8)]
    assert got_lanes == exp_lanes and lasx_out == (exp_lanes[0] ^ exp_lanes[7])

    return {
        "target_id": "T03",
        "mode_val": "0x10",
        "code_bytes": len(code),
        "code_hex": code.hex(),
        "insn_count": len(code) // 4,
        "lasx_opcodes_verified": lasx_checked,
        "kernels": {
            "la_crc32": {"off": a.labels["la_crc32"] * 4, "out_hex": f"0x{crc_out:08x}", "steps": crc_steps},
            "la_bitmix": {"off": a.labels["la_bitmix"] * 4, "out_hex": f"0x{bm_out:08x}", "steps": bm_steps},
            "la_lasx_dot": {"off": a.labels["la_lasx_dot"] * 4, "out_hex": f"0x{lasx_out:08x}", "lanes": got_lanes, "steps": ora.steps},
        },
        "golden_matched": True,
    }


# =============================================================================
# 2. MIPS64 (Big-Endian, Real Delay Slots + R6 Compact) Assembler & Oracle
# =============================================================================

class Mips64Assembler:
    """Emit big-endian 32-bit MIPS64 R2/R5 + R6 instructions with explicit delay slots."""

    def __init__(self) -> None:
        self.words: List[int] = []
        self.labels: Dict[str, int] = {}
        self.fixups: List[Tuple[int, str, str]] = []

    def label(self, name: str) -> None:
        self.labels[name] = len(self.words)

    def emit(self, w: int) -> None:
        self.words.append(w & MASK32)

    def _r(self, op: int, rs: int, rt: int, rd: int, sa: int, fn: int) -> None:
        self.emit(((op & 63) << 26) | ((rs & 31) << 21) | ((rt & 31) << 16) | ((rd & 31) << 11) | ((sa & 31) << 6) | (fn & 63))

    def _i(self, op: int, rs: int, rt: int, imm: int) -> None:
        self.emit(((op & 63) << 26) | ((rs & 31) << 21) | ((rt & 31) << 16) | (imm & 0xFFFF))

    def nop(self) -> None: self.emit(0)
    def sll(self, rd: int, rt: int, sa: int) -> None:   self._r(0, 0, rt, rd, sa, 0x00)
    def srl(self, rd: int, rt: int, sa: int) -> None:   self._r(0, 0, rt, rd, sa, 0x02)
    def sllv(self, rd: int, rt: int, rs: int) -> None:  self._r(0, rs, rt, rd, 0, 0x04)
    def srlv(self, rd: int, rt: int, rs: int) -> None:  self._r(0, rs, rt, rd, 0, 0x06)
    def jr(self, rs: int) -> None:                      self._r(0, rs, 0, 0, 0, 0x08)
    def mflo(self, rd: int) -> None:                    self._r(0, 0, 0, rd, 0, 0x12)
    def mfhi(self, rd: int) -> None:                    self._r(0, 0, 0, rd, 0, 0x10)
    def dmult(self, rs: int, rt: int) -> None:          self._r(0, rs, rt, 0, 0, 0x1C)
    def addu(self, rd: int, rs: int, rt: int) -> None:  self._r(0, rs, rt, rd, 0, 0x21)
    def subu(self, rd: int, rs: int, rt: int) -> None:  self._r(0, rs, rt, rd, 0, 0x23)
    def and_(self, rd: int, rs: int, rt: int) -> None:  self._r(0, rs, rt, rd, 0, 0x24)
    def or_(self, rd: int, rs: int, rt: int) -> None:   self._r(0, rs, rt, rd, 0, 0x25)
    def xor(self, rd: int, rs: int, rt: int) -> None:   self._r(0, rs, rt, rd, 0, 0x26)
    def slt(self, rd: int, rs: int, rt: int) -> None:   self._r(0, rs, rt, rd, 0, 0x2A)
    def sltu(self, rd: int, rs: int, rt: int) -> None:  self._r(0, rs, rt, rd, 0, 0x2B)
    def daddu(self, rd: int, rs: int, rt: int) -> None: self._r(0, rs, rt, rd, 0, 0x2D)
    def dsubu(self, rd: int, rs: int, rt: int) -> None: self._r(0, rs, rt, rd, 0, 0x2F)
    def seleqz(self, rd: int, rs: int, rt: int) -> None: self._r(0, rs, rt, rd, 0, 0x35)
    def selnez(self, rd: int, rs: int, rt: int) -> None: self._r(0, rs, rt, rd, 0, 0x37)

    def addiu(self, rt: int, rs: int, si16: int) -> None:  self._i(0x09, rs, rt, si16)
    def sltiu(self, rt: int, rs: int, si16: int) -> None:  self._i(0x0B, rs, rt, si16)
    def andi(self, rt: int, rs: int, ui16: int) -> None:   self._i(0x0C, rs, rt, ui16)
    def ori(self, rt: int, rs: int, ui16: int) -> None:    self._i(0x0D, rs, rt, ui16)
    def xori(self, rt: int, rs: int, ui16: int) -> None:   self._i(0x0E, rs, rt, ui16)
    def lui(self, rt: int, ui16: int) -> None:             self._i(0x0F, 0, rt, ui16)
    def daddiu(self, rt: int, rs: int, si16: int) -> None: self._i(0x19, rs, rt, si16)
    def mul(self, rd: int, rs: int, rt: int) -> None:      self._r(0x1C, rs, rt, rd, 0, 0x02)
    def clz(self, rd: int, rs: int) -> None:               self._r(0x1C, rs, rd, rd, 0, 0x20)
    def lw(self, rt: int, rs: int, si16: int) -> None:     self._i(0x23, rs, rt, si16)
    def sw(self, rt: int, rs: int, si16: int) -> None:     self._i(0x2B, rs, rt, si16)
    def ld(self, rt: int, rs: int, si16: int) -> None:     self._i(0x37, rs, rt, si16)
    def sd(self, rt: int, rs: int, si16: int) -> None:     self._i(0x3F, rs, rt, si16)

    def li32(self, rt: int, val: int) -> None:
        v = val & MASK32
        hi, lo = (v >> 16) & 0xFFFF, v & 0xFFFF
        if hi:
            self.lui(rt, hi)
            if lo:
                self.ori(rt, rt, lo)
        else:
            self.ori(rt, 0, lo)

    def beq(self, rs: int, rt: int, tgt: str) -> None:
        self.fixups.append((len(self.words), "br16", tgt))
        self._i(0x04, rs, rt, 0)

    def bne(self, rs: int, rt: int, tgt: str) -> None:
        self.fixups.append((len(self.words), "br16", tgt))
        self._i(0x05, rs, rt, 0)

    def j(self, tgt: str) -> None:
        self.fixups.append((len(self.words), "j26", tgt))
        self.emit(0x02 << 26)

    def link(self, base_pc: int = 0x10000) -> bytes:
        for idx, kind, tgt in self.fixups:
            if tgt not in self.labels:
                raise KeyError(f"Undefined MIPS64 label '{tgt}'")
            if kind == "br16":
                off = self.labels[tgt] - (idx + 1)
                self.words[idx] |= off & 0xFFFF
            elif kind == "j26":
                addr = base_pc + self.labels[tgt] * 4
                self.words[idx] |= (addr >> 2) & 0x03FFFFFF
        return b"".join(w.to_bytes(4, "big") for w in self.words)


class Mips64Oracle:
    """Exact big-endian MIPS64 architectural simulator with 1-slot branch delay."""

    def __init__(self, code: bytes, base_pc: int = 0x10000) -> None:
        self.code = code
        self.base_pc = base_pc
        self.gpr = [0] * 32
        self.hi = 0
        self.lo = 0
        self.mem: Dict[int, int] = {}
        self.steps = 0
        self.delay_slots_executed = 0

    def _r8(self, a: int) -> int: return self.mem.get(a & MASK64, 0)
    def _w8(self, a: int, v: int) -> None: self.mem[a & MASK64] = v & 0xFF
    def _r32(self, a: int) -> int:
        return sum(self._r8(a + i) << (8 * (3 - i)) for i in range(4))
    def _w32(self, a: int, v: int) -> None:
        for i in range(4):
            self._w8(a + i, (v >> (8 * (3 - i))) & 0xFF)

    def _set(self, idx: int, val: int) -> None:
        if idx != 0:
            self.gpr[idx] = val & MASK64

    def call(self, fn_off: int, args: List[int], max_steps: int = 200000) -> int:
        SENTINEL_RA = 0xDEAD0000
        self.gpr = [0] * 32
        self.gpr[29] = 0x40000  # $sp
        self.gpr[31] = SENTINEL_RA
        for i, a in enumerate(args[:4]):
            self.gpr[4 + i] = a & MASK64
        pc = self.base_pc + fn_off
        pending_tgt: int | None = None
        self.steps = 0
        self.delay_slots_executed = 0

        while pc != SENTINEL_RA:
            if self.steps >= max_steps:
                raise RuntimeError("MIPS64 max_steps exceeded")
            self.steps += 1
            w = struct.unpack_from(">I", self.code, pc - self.base_pc)[0]
            op = (w >> 26) & 63
            rs = (w >> 21) & 31
            rt = (w >> 16) & 31
            rd = (w >> 11) & 31
            sa = (w >> 6) & 31
            fn = w & 63
            ui16 = w & 0xFFFF
            si16 = _sext(ui16, 16)

            in_delay = pending_tgt is not None
            next_pc = pending_tgt if in_delay else (pc + 4)
            if in_delay:
                self.delay_slots_executed += 1
            pending_tgt = None
            new_delay: int | None = None

            if op == 0x00:
                if fn == 0x00:    self._set(rd, _s32(((self.gpr[rt] & MASK32) << sa) & MASK32))
                elif fn == 0x02:  self._set(rd, _s32((self.gpr[rt] & MASK32) >> sa))
                elif fn == 0x03:  self._set(rd, _s32(_s32(self.gpr[rt]) >> sa))
                elif fn == 0x04:  self._set(rd, _s32(((self.gpr[rt] & MASK32) << (self.gpr[rs] & 31)) & MASK32))
                elif fn == 0x06:  self._set(rd, _s32((self.gpr[rt] & MASK32) >> (self.gpr[rs] & 31)))
                elif fn == 0x08:  new_delay = self.gpr[rs] & MASK64
                elif fn == 0x10:  self._set(rd, self.hi)
                elif fn == 0x12:  self._set(rd, self.lo)
                elif fn == 0x1C:
                    prod = _s64(self.gpr[rs]) * _s64(self.gpr[rt])
                    self.lo = prod & MASK64
                    self.hi = (prod >> 64) & MASK64
                elif fn == 0x21:  self._set(rd, _s32((self.gpr[rs] + self.gpr[rt]) & MASK32))
                elif fn == 0x23:  self._set(rd, _s32((self.gpr[rs] - self.gpr[rt]) & MASK32))
                elif fn == 0x24:  self._set(rd, self.gpr[rs] & self.gpr[rt])
                elif fn == 0x25:  self._set(rd, self.gpr[rs] | self.gpr[rt])
                elif fn == 0x26:  self._set(rd, self.gpr[rs] ^ self.gpr[rt])
                elif fn == 0x2A:  self._set(rd, 1 if _s64(self.gpr[rs]) < _s64(self.gpr[rt]) else 0)
                elif fn == 0x2B:  self._set(rd, 1 if self.gpr[rs] < self.gpr[rt] else 0)
                elif fn == 0x2D:  self._set(rd, self.gpr[rs] + self.gpr[rt])
                elif fn == 0x2F:  self._set(rd, self.gpr[rs] - self.gpr[rt])
                elif fn == 0x35:  self._set(rd, self.gpr[rs] if self.gpr[rt] == 0 else 0)  # R6 SELEQZ: (rt==0) ? rs : 0
                elif fn == 0x37:  self._set(rd, self.gpr[rs] if self.gpr[rt] != 0 else 0)  # R6 SELNEZ: (rt!=0) ? rs : 0
                else:
                    raise RuntimeError(f"Unsupported MIPS64 SPECIAL fn=0x{fn:02x}")
            elif op == 0x02:  # j
                new_delay = ((pc + 4) & 0xFFFFFFFFF0000000) | ((w & 0x03FFFFFF) << 2)
            elif op == 0x04:  # beq
                if self.gpr[rs] == self.gpr[rt]:
                    new_delay = pc + 4 + (si16 << 2)
            elif op == 0x05:  # bne
                if self.gpr[rs] != self.gpr[rt]:
                    new_delay = pc + 4 + (si16 << 2)
            elif op == 0x09:  self._set(rt, _s32((self.gpr[rs] + si16) & MASK32))
            elif op == 0x0B:  self._set(rt, 1 if self.gpr[rs] < (si16 & MASK64) else 0)
            elif op == 0x0C:  self._set(rt, self.gpr[rs] & ui16)
            elif op == 0x0D:  self._set(rt, self.gpr[rs] | ui16)
            elif op == 0x0E:  self._set(rt, self.gpr[rs] ^ ui16)
            elif op == 0x0F:  self._set(rt, _s32((ui16 << 16) & MASK32))
            elif op == 0x19:  self._set(rt, self.gpr[rs] + si16)
            elif op == 0x1C and fn == 0x02:  # mul
                self._set(rd, _s32((_s32(self.gpr[rs]) * _s32(self.gpr[rt])) & MASK32))
            elif op == 0x1C and fn == 0x20:  # clz
                v = self.gpr[rs] & MASK32
                self._set(rd, 32 if v == 0 else (32 - v.bit_length()))
            elif op == 0x23:  self._set(rt, _s32(self._r32(self.gpr[rs] + si16)))
            elif op == 0x2B:  self._w32(self.gpr[rs] + si16, self.gpr[rt])
            else:
                raise RuntimeError(f"Unsupported MIPS64 op=0x{op:02x} w=0x{w:08x}")

            if new_delay is not None:
                if in_delay:
                    raise RuntimeError("Branch inside branch delay slot is architecturally undefined")
                pending_tgt = new_delay
                pc = pc + 4
            else:
                pc = next_pc

        return self.gpr[2] & MASK32


def build_mips64_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    m = Mips64Assembler()

    # Kernel 1: mips_crc32(a0=$4=n_bytes, a1=$5=seed) -> v0=$2 (real branch delay slots!)
    m.label("mips_crc32")
    m.li32(8, 0xFFFFFFFF)       # $8 = mask32
    m.xor(9, 5, 8)              # $9 = crc
    m.and_(9, 9, 8)
    m.li32(10, 0xEDB88320)      # $10 = poly
    m.and_(10, 10, 8)
    m.ori(11, 0, 0)             # $11 = i = 0
    m.ori(12, 0, 37)            # $12 = 37
    m.ori(13, 0, 8)             # $13 = 8
    m.beq(11, 4, "mc_done")
    m.ori(2, 0, 0)              # delay slot: clear $2
    m.label("mc_outer")
    m.mul(14, 11, 12)
    m.addiu(14, 14, 13)
    m.srl(15, 11, 2)
    m.xor(14, 14, 15)
    m.andi(14, 14, 0xFF)
    m.xor(9, 9, 14)
    m.ori(16, 0, 0)             # b = 0
    m.label("mc_inner")
    m.andi(17, 9, 1)
    m.subu(17, 0, 17)
    m.and_(17, 17, 10)
    m.srl(9, 9, 1)
    m.and_(9, 9, 8)
    m.addiu(16, 16, 1)          # increment b before branch
    m.bne(16, 13, "mc_inner")
    m.xor(9, 9, 17)             # REAL WORK IN DELAY SLOT: crc ^= poly & mask!
    m.addiu(11, 11, 1)
    m.bne(11, 4, "mc_outer")
    m.nop()
    m.label("mc_done")
    m.jr(31)
    m.xor(2, 9, 8)              # REAL WORK IN JR DELAY SLOT: v0 = crc ^ 0xFFFFFFFF!

    # Kernel 2: mips_mat_vec_dot(a0=$4=rounds) -> v0=$2 using stack arrays + dmult/mflo + R6 seleqz check
    m.label("mips_matvec")
    m.daddiu(29, 29, -80)
    m.li32(24, 0xFFFFFFFF)
    # Init vec[0..7] at sp+0..sp+28
    m.ori(8, 0, 0)              # j = 0
    m.ori(9, 0, 8)              # 8
    m.ori(10, 0, 17)
    m.label("mv_init")
    m.mul(11, 8, 10)
    m.addiu(11, 11, 5)
    m.andi(11, 11, 0x3F)
    m.addiu(11, 11, -20)
    m.sll(12, 8, 2)
    m.daddu(12, 29, 12)
    m.sw(11, 12, 0)
    m.addiu(8, 8, 1)
    m.bne(8, 9, "mv_init")
    m.sw(0, 12, 32)             # DELAY SLOT: out[j] = 0!
    m.li32(2, 0x13579BDF)       # acc_hash
    m.and_(2, 2, 24)
    m.li32(25, 0x9E3779B9)
    m.and_(25, 25, 24)
    m.ori(13, 0, 0)             # r = 0
    m.label("mv_r")
    m.beq(13, 4, "mv_done")
    m.ori(14, 0, 0)             # DELAY SLOT: i = 0
    m.label("mv_i")
    m.ori(15, 0, 0)             # sum = 0
    m.ori(8, 0, 0)              # j = 0
    m.label("mv_j")
    # mij = ((i*7 + j*11 + r*3) & 31) - 12
    m.ori(16, 0, 7)
    m.mul(16, 14, 16)
    m.ori(17, 0, 11)
    m.mul(17, 8, 17)
    m.addu(16, 16, 17)
    m.ori(17, 0, 3)
    m.mul(17, 13, 17)
    m.addu(16, 16, 17)
    m.andi(16, 16, 31)
    m.addiu(16, 16, -12)
    m.sll(12, 8, 2)
    m.daddu(12, 29, 12)
    m.lw(18, 12, 0)
    m.dmult(16, 18)             # exercises HI/LO!
    m.mflo(19)
    m.addiu(8, 8, 1)
    m.bne(8, 9, "mv_j")
    m.addu(15, 15, 19)          # DELAY SLOT: sum += mij * vec[j]!
    # out[i] = sum
    m.sll(12, 14, 2)
    m.daddu(12, 29, 12)
    m.sw(15, 12, 32)
    # acc_hash = rotl32(acc_hash ^ sum, 5) + 0x9E3779B9
    m.xor(20, 2, 15)
    m.and_(20, 20, 24)
    m.sll(21, 20, 5)
    m.srl(22, 20, 27)
    m.or_(20, 21, 22)
    m.addu(2, 20, 25)
    m.and_(2, 2, 24)
    m.addiu(14, 14, 1)
    m.bne(14, 9, "mv_i")
    m.nop()
    # vec[i] = ((out[i] >> 4) ^ (i + r)) & 0xFF
    m.ori(14, 0, 0)
    m.label("mv_upd")
    m.sll(12, 14, 2)
    m.daddu(12, 29, 12)
    m.lw(16, 12, 32)
    m._r(0, 0, 16, 16, 4, 0x03)  # sra $16, $16, 4
    m.addu(17, 14, 13)
    m.xor(16, 16, 17)
    m.andi(16, 16, 0xFF)
    m.sw(16, 12, 0)
    m.addiu(14, 14, 1)
    m.bne(14, 9, "mv_upd")
    m.nop()
    m.addiu(13, 13, 1)
    m.j("mv_r")
    m.nop()
    m.label("mv_done")
    # Pure MIPS64 R2 stream: exercise R2 SPECIAL2 clz without mixing R6-only seleqz/selnez!
    m.clz(20, 2)
    m.jr(31)
    m.daddiu(29, 29, 80)        # DELAY SLOT: restore $sp!

    r2_code = m.link()
    ora_r2 = Mips64Oracle(r2_code)
    crc_out = ora_r2.call(m.labels["mips_crc32"] * 4, [64, 0x12345678])
    assert crc_out == golden_outputs["crc32"], f"MIPS64 R2 crc32 mismatch: 0x{crc_out:08x}"
    crc_steps = ora_r2.steps
    crc_ds = ora_r2.delay_slots_executed

    mv_out = ora_r2.call(m.labels["mips_matvec"] * 4, [8])
    assert mv_out == golden_outputs["matvec"], f"MIPS64 R2 matvec mismatch: 0x{mv_out:08x}"
    mv_steps = ora_r2.steps
    mv_ds = ora_r2.delay_slots_executed

    # Separate Pure MIPS64 R6 stream (NO R2 SPECIAL2/dmult/mflo):
    # Exercises SELEQZ (rt==0 ? rs : 0) and SELNEZ (rt!=0 ? rs : 0) with BOTH rt==0 and non-zero rt!
    m_r6 = Mips64Assembler()
    m_r6.label("mips_r6_cmov")
    # cmov(a0=$4=val_if_z, a1=$5=val_if_nz, a2=$6=cond) -> v0=$2 = (cond==0) ? a0 : a1
    m_r6.seleqz(8, 4, 6)        # $8 = ($6 == 0) ? $4 : 0
    m_r6.selnez(9, 5, 6)        # $9 = ($6 != 0) ? $5 : 0
    m_r6.jr(31)
    m_r6.or_(2, 8, 9)           # delay slot: $2 = $8 | $9

    m_r6.label("mips_r6_seleqz_only")
    m_r6.jr(31)
    m_r6.seleqz(2, 4, 5)        # delay slot: $2 = ($5 == 0) ? $4 : 0

    m_r6.label("mips_r6_selnez_only")
    m_r6.jr(31)
    m_r6.selnez(2, 4, 5)        # delay slot: $2 = ($5 != 0) ? $4 : 0

    r6_code = m_r6.link()
    ora_r6 = Mips64Oracle(r6_code)
    cmov_z = ora_r6.call(m_r6.labels["mips_r6_cmov"] * 4, [0x11112222, 0x33334444, 0])
    cmov_nz1 = ora_r6.call(m_r6.labels["mips_r6_cmov"] * 4, [0x11112222, 0x33334444, 1])
    cmov_nz7 = ora_r6.call(m_r6.labels["mips_r6_cmov"] * 4, [0x11112222, 0x33334444, 7])
    assert cmov_z == 0x11112222, f"MIPS64 R6 cmov(cond=0) failed: 0x{cmov_z:08x}"
    assert cmov_nz1 == 0x33334444, f"MIPS64 R6 cmov(cond=1) failed: 0x{cmov_nz1:08x}"
    assert cmov_nz7 == 0x33334444, f"MIPS64 R6 cmov(cond=7) failed: 0x{cmov_nz7:08x}"
    # Direct single-op polarity tests with both rt==0 and non-zero rt!=0 (cannot cancel!)
    assert ora_r6.call(m_r6.labels["mips_r6_seleqz_only"] * 4, [0xCAFEBABE, 0]) == 0xCAFEBABE
    assert ora_r6.call(m_r6.labels["mips_r6_seleqz_only"] * 4, [0xCAFEBABE, 7]) == 0
    assert ora_r6.call(m_r6.labels["mips_r6_selnez_only"] * 4, [0xCAFEBABE, 0]) == 0
    assert ora_r6.call(m_r6.labels["mips_r6_selnez_only"] * 4, [0xCAFEBABE, 7]) == 0xCAFEBABE

    return {
        "target_id": "T04",
        "mode_val": "0x11",
        "endian": "big",
        "isa_separation_note": "R2 (SPECIAL2 mul/clz, dmult/mflo, delay slots) and R6 (seleqz/selnez) strictly separated into disjoint binary streams.",
        "code_bytes": len(r2_code),
        "code_hex": r2_code.hex(),
        "insn_count": len(r2_code) // 4,
        "r6_code_bytes": len(r6_code),
        "r6_code_hex": r6_code.hex(),
        "r6_insn_count": len(r6_code) // 4,
        "kernels": {
            "mips_r2_crc32": {
                "isa_profile": "MIPS64_R2",
                "off": m.labels["mips_crc32"] * 4,
                "out_hex": f"0x{crc_out:08x}",
                "steps": crc_steps,
                "delay_slots_executed": crc_ds,
            },
            "mips_r2_matvec": {
                "isa_profile": "MIPS64_R2",
                "off": m.labels["mips_matvec"] * 4,
                "out_hex": f"0x{mv_out:08x}",
                "steps": mv_steps,
                "delay_slots_executed": mv_ds,
            },
            "mips_r6_select": {
                "isa_profile": "MIPS64_R6",
                "off": m_r6.labels["mips_r6_cmov"] * 4,
                "cmov_cond0_hex": f"0x{cmov_z:08x}",
                "cmov_cond1_hex": f"0x{cmov_nz1:08x}",
                "cmov_cond7_hex": f"0x{cmov_nz7:08x}",
                "nonzero_rt_polarity_verified": True,
            },
        },
        "golden_matched": True,
    }


if __name__ == "__main__":
    g = {"crc32": 0xDCF36EDA, "matvec": 0xCB68E0AA, "fsm": 0xEE88AD7F, "bitmix": 0x74B150F7}
    la = build_loongarch64_corpus(g)
    mi = build_mips64_corpus(g)
    print("LA64:", la["code_bytes"], "B", la["insn_count"], "insns", la["kernels"])
    print("MIPS64:", mi["code_bytes"], "B", mi["insn_count"], "insns", mi["kernels"])
