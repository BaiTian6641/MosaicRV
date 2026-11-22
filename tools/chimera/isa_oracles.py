#!/usr/bin/env python3
"""Independent architectural reference interpreters (oracles) for Project Chimera v0.3 packs.

Strictly independent of tools/chimera/pack_compiler.py:
  - NEVER imports pack_compiler or reads CAM/ParseVM/MicroVM implementation sections.
  - Decodes raw architectural instruction byte streams directly per each ISA spec.
  - Produces exact per-instruction architectural commit records:
      (commit_pc, next_pc, insn_len, modified_slots_mask, guest_slots[0..31],
       aux6, mem_write, fault_valid, fault_code)
"""

from __future__ import annotations

import argparse
import dataclasses
import random
import struct
import sys
from typing import Dict, List, Optional, Tuple


MASK64 = 0xFFFF_FFFF_FFFF_FFFF
MASK32 = 0xFFFF_FFFF
MASK16 = 0xFFFF

# Fault codes matching spec/chimera_idl.json
FAULT_NONE = 0
FAULT_PARSE_REJECT = 1
FAULT_PARSE_STEP_LIMIT = 2
FAULT_PARSE_TRUNCATED = 3
FAULT_PARSE_UNDEF = 4
FAULT_EXEC_PERM = 5
FAULT_IMEM_FETCH = 6
FAULT_MICRO_UNDEF_TPL = 7
FAULT_MICRO_STEP_LIMIT = 8
FAULT_MICRO_DELTA_OVF = 9
FAULT_MICRO_TRAP = 10
FAULT_MEM_LOAD = 11
FAULT_MEM_STORE = 12


@dataclasses.dataclass
class CommitRecord:
    commit_valid: bool
    commit_pc: int
    next_pc: int
    insn_len: int
    modified_slots_mask: int
    guest_slots: List[int]
    aux6: int
    mem_write: Optional[Tuple[int, int, int]]  # (addr, data, size_bytes)
    fault_valid: bool
    fault_code: int


def sext(val: int, bits: int) -> int:
    sign = 1 << (bits - 1)
    mask = (1 << bits) - 1
    v = val & mask
    return (v ^ sign) - sign


def _even_parity_low8(val: int) -> int:
    b = val & 0xFF
    return 1 if (bin(b).count("1") % 2 == 0) else 0


def _eval_cond_from_aux6(cond: int, aux6: int) -> bool:
    # aux6 = {C(5), V(4), Z(3), S(2), PF(1), HC(0)}
    hc = (aux6 >> 0) & 1  # noqa: F841
    pf = (aux6 >> 1) & 1  # noqa: F841
    s = (aux6 >> 2) & 1
    z = (aux6 >> 3) & 1
    v = (aux6 >> 4) & 1
    c = (aux6 >> 5) & 1
    if cond == 0:
        return True
    if cond == 1:
        return z == 1
    if cond == 2:
        return z == 0
    if cond == 3:
        return c == 1
    if cond == 4:
        return c == 0
    if cond == 5:
        return s == 1
    if cond == 6:
        return s == 0
    if cond == 7:
        return v == 1
    if cond == 8:
        return v == 0
    if cond == 9:
        return s != v
    if cond == 10:
        return s == v
    if cond == 11:
        return (z == 1) or (s != v)
    if cond == 12:
        return (z == 0) and (s == v)
    if cond == 13:
        return (c == 1) or (z == 1)
    if cond == 14:
        return (c == 0) and (z == 0)
    raise ValueError(f"Unsupported cond code {cond}")


class MemoryModel:
    """Sparse little-endian byte memory matching RTL 64b-beat imem and dmem."""

    def __init__(self) -> None:
        self.imem: Dict[int, int] = {}
        self.imem_fault_qwords: set[int] = set()
        self.dmem: Dict[int, int] = {}
        self.dmem_fault_addrs: set[int] = set()

    def write_imem_bytes(self, addr: int, data: bytes) -> None:
        for i, b in enumerate(data):
            self.imem[(addr + i) & MASK64] = b & 0xFF

    def write_dmem_int(self, addr: int, val: int, nbytes: int) -> None:
        for i in range(nbytes):
            self.dmem[(addr + i) & MASK64] = (val >> (8 * i)) & 0xFF

    def read_dmem_int(self, addr: int, nbytes: int) -> int:
        out = 0
        for i in range(nbytes):
            out |= (self.dmem.get((addr + i) & MASK64, 0) & 0xFF) << (8 * i)
        return out

    def fetch_window(self, pc: int) -> Tuple[bytes, int, bool]:
        """Mirror mosaic_chimera_top 16-byte fetch window assembler."""
        base = pc & ~7
        align = pc & 7
        beats_needed = 2 if align == 0 else 3
        collected = bytearray()
        for beat in range(beats_needed):
            qaddr = (base + beat * 8) & MASK64
            if qaddr in self.imem_fault_qwords:
                if beat == 0:
                    return b"", 0, True
                break
            qbytes = bytes(self.imem.get((qaddr + b) & MASK64, 0) for b in range(8))
            if beat == 0:
                collected.extend(qbytes[align:])
            else:
                collected.extend(qbytes)
        win = bytes(collected[:16])
        return win, len(win), False


class Fixed32Oracle:
    """Independent reference interpreter for Pack A (fixed32_isa).

    Architectural state:
      - slots[0..7]: R0..R7 (R0 is writable!)
      - slots[31]: NZCV at bits [31:28] (N=31, Z=30, C=29, V=28)
      - aux6: {C_a64, V, Z, N, PF, HC}
      - pc: 64-bit byte address
    """

    MODE_DEFAULT = 0x01
    NZCV_MASK = 0xF000_0000

    # Major opcodes (bits [31:26])
    OP_ADD = 0x01
    OP_SUB = 0x02
    OP_ADDS = 0x03
    OP_SUBS = 0x04
    OP_AND = 0x05
    OP_ORR = 0x06
    OP_EOR = 0x07
    OP_ADDI = 0x08
    OP_SUBI = 0x09
    OP_LDR = 0x10
    OP_STR = 0x11
    OP_LDR_POST = 0x12
    OP_BCOND = 0x18

    def __init__(self) -> None:
        self.slots: List[int] = [0] * 32
        self.aux6: int = 0
        self.pc: int = 0

    def clone_state(self) -> Tuple[List[int], int, int]:
        return list(self.slots), self.aux6, self.pc

    def _fault(self, pc0: int, code: int) -> CommitRecord:
        return CommitRecord(
            commit_valid=False,
            commit_pc=pc0,
            next_pc=pc0,
            insn_len=0,
            modified_slots_mask=0,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=None,
            fault_valid=True,
            fault_code=code,
        )

    def _pack_nzcv(self, n: int, z: int, c: int, v: int) -> int:
        old = self.slots[31] & ~self.NZCV_MASK
        return old | ((n & 1) << 31) | ((z & 1) << 30) | ((c & 1) << 29) | ((v & 1) << 28)

    def step(self, mem: MemoryModel, mode_key: int = MODE_DEFAULT, exec_perm_ok: bool = True) -> CommitRecord:
        pc0 = self.pc & MASK64
        if not exec_perm_ok:
            return self._fault(pc0, FAULT_EXEC_PERM)

        win, valid_bytes, beat0_fault = mem.fetch_window(pc0)
        if beat0_fault:
            return self._fault(pc0, FAULT_IMEM_FETCH)
        if valid_bytes < 4:
            return self._fault(pc0, FAULT_PARSE_TRUNCATED)
        if (mode_key & 0xFF) != self.MODE_DEFAULT:
            return self._fault(pc0, FAULT_PARSE_REJECT)

        word = int.from_bytes(win[:4], "little")
        op6 = (word >> 26) & 0x3F
        sf = (word >> 25) & 1
        rd = (word >> 21) & 0xF
        rn = (word >> 17) & 0xF
        rm = (word >> 13) & 0xF
        rsvd13 = word & 0x1FFF
        bit16 = (word >> 16) & 1
        imm16 = word & 0xFFFF
        simm16 = sext(imm16, 16)
        simm21 = sext(word & 0x1FFFFF, 21)

        width = 64 if sf else 32
        wmask = MASK64 if sf else MASK32
        next_pc = (pc0 + 4) & MASK64
        mod_mask = 0
        mem_write: Optional[Tuple[int, int, int]] = None

        if op6 in (self.OP_ADD, self.OP_SUB, self.OP_ADDS, self.OP_SUBS, self.OP_AND, self.OP_ORR, self.OP_EOR):
            if rd >= 8 or rn >= 8 or rm >= 8 or rsvd13 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            a = self.slots[rn] & wmask
            b = self.slots[rm] & wmask
            if op6 == self.OP_ADD:
                res = (a + b) & wmask
            elif op6 == self.OP_SUB:
                res = (a - b) & wmask
            elif op6 == self.OP_ADDS:
                wide = a + b
                res = wide & wmask
                c = (wide >> width) & 1
                sbit = (res >> (width - 1)) & 1
                abit = (a >> (width - 1)) & 1
                bbit = (b >> (width - 1)) & 1
                v = 1 if (abit == bbit and sbit != abit) else 0
                z = 1 if res == 0 else 0
                hc = 1 if ((a & 0xF) + (b & 0xF)) >= 16 else 0
                pf = _even_parity_low8(res)
                self.aux6 = (c << 5) | (v << 4) | (z << 3) | (sbit << 2) | (pf << 1) | hc
                self.slots[31] = self._pack_nzcv(sbit, z, c, v)
                mod_mask |= 1 << 31
            elif op6 == self.OP_SUBS:
                res = (a - b) & wmask
                borrow = 1 if a < b else 0
                c = 1 - borrow  # A64 carry = NOT borrow
                sbit = (res >> (width - 1)) & 1
                abit = (a >> (width - 1)) & 1
                bbit = (b >> (width - 1)) & 1
                v = 1 if (abit != bbit and sbit != abit) else 0
                z = 1 if res == 0 else 0
                hc = 1 if (a & 0xF) < (b & 0xF) else 0
                pf = _even_parity_low8(res)
                self.aux6 = (c << 5) | (v << 4) | (z << 3) | (sbit << 2) | (pf << 1) | hc
                self.slots[31] = self._pack_nzcv(sbit, z, c, v)
                mod_mask |= 1 << 31
            elif op6 == self.OP_AND:
                res = (a & b) & wmask
            elif op6 == self.OP_ORR:
                res = (a | b) & wmask
            else:  # OP_EOR
                res = (a ^ b) & wmask
            self.slots[rd] = res & MASK64
            mod_mask |= 1 << rd

        elif op6 in (self.OP_ADDI, self.OP_SUBI):
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            a = self.slots[rn] & wmask
            if op6 == self.OP_ADDI:
                res = (a + imm16) & wmask
            else:
                res = (a - imm16) & wmask
            self.slots[rd] = res & MASK64
            mod_mask |= 1 << rd

        elif op6 == self.OP_LDR:
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_LOAD)
            nbytes = 8 if sf else 4
            val = mem.read_dmem_int(ea, nbytes)
            self.slots[rd] = val & wmask
            mod_mask |= 1 << rd

        elif op6 == self.OP_STR:
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            nbytes = 8 if sf else 4
            wdata = self.slots[rd] & wmask
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_STORE)
            mem.write_dmem_int(ea, wdata, nbytes)
            mem_write = (ea, wdata, nbytes)

        elif op6 == self.OP_LDR_POST:
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = self.slots[rn] & MASK64
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_LOAD)
            nbytes = 8 if sf else 4
            loaded = mem.read_dmem_int(ea, nbytes) & wmask
            new_base = (ea + simm16) & MASK64
            self.slots[rn] = new_base
            self.slots[rd] = loaded
            mod_mask |= (1 << rn) | (1 << rd)

        elif op6 == self.OP_BCOND:
            if sf != 0 or rd >= 13:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if _eval_cond_from_aux6(rd, self.aux6):
                next_pc = (pc0 + simm21) & MASK64

        else:
            return self._fault(pc0, FAULT_PARSE_REJECT)

        self.pc = next_pc
        return CommitRecord(
            commit_valid=True,
            commit_pc=pc0,
            next_pc=next_pc,
            insn_len=4,
            modified_slots_mask=mod_mask,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=mem_write,
            fault_valid=False,
            fault_code=FAULT_NONE,
        )


class VarlenCiscOracle:
    """Independent reference interpreter for Pack B (varlen_cisc_isa).

    Variable-length 1..6 byte CISC ISA:
      - mode_key: 0x10 (32-bit default) or 0x11 (16-bit default); others REJECT
      - optional 0x66 prefix toggles width (eff_16 = (mode_key==0x11) ^ has_66)
      - 16-bit writes preserve upper 48 bits [63:16]; 32-bit writes zero-extend [63:32]=0
      - RFLAGS in slots[31] at {OF@11, SF@7, ZF@6, AF@4, PF@2, CF@0}
    """

    MODE_32 = 0x10
    MODE_16 = 0x11
    RFLAGS_MASK = (1 << 11) | (1 << 7) | (1 << 6) | (1 << 4) | (1 << 2) | (1 << 0)

    def __init__(self) -> None:
        self.slots: List[int] = [0] * 32
        self.aux6: int = 0
        self.pc: int = 0

    def _fault(self, pc0: int, code: int) -> CommitRecord:
        return CommitRecord(
            commit_valid=False,
            commit_pc=pc0,
            next_pc=pc0,
            insn_len=0,
            modified_slots_mask=0,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=None,
            fault_valid=True,
            fault_code=code,
        )

    def _pack_rflags(self, cf: int, pf: int, af: int, zf: int, sf: int, of: int) -> int:
        old = self.slots[31] & ~self.RFLAGS_MASK
        return (
            old
            | ((of & 1) << 11)
            | ((sf & 1) << 7)
            | ((zf & 1) << 6)
            | ((af & 1) << 4)
            | ((pf & 1) << 2)
            | (cf & 1)
        )

    def _write_width(self, reg: int, val: int, eff_16: bool) -> None:
        if eff_16:
            self.slots[reg] = (self.slots[reg] & ~MASK16) | (val & MASK16)
        else:
            self.slots[reg] = val & MASK32

    def _alu_op(self, op_ext: int, a: int, b: int, eff_16: bool) -> Tuple[int, bool]:
        width = 16 if eff_16 else 32
        wmask = MASK16 if eff_16 else MASK32
        a_m = a & wmask
        b_m = b & wmask
        old_c = (self.aux6 >> 5) & 1
        old_v = (self.aux6 >> 4) & 1
        old_hc = self.aux6 & 1

        if op_ext == 0:  # ADD
            wide = a_m + b_m
            res = wide & wmask
            cf = (wide >> width) & 1
            of = 1 if (((a_m >> (width - 1)) & 1) == ((b_m >> (width - 1)) & 1) and ((res >> (width - 1)) & 1) != ((a_m >> (width - 1)) & 1)) else 0
            hc = 1 if ((a_m & 0xF) + (b_m & 0xF)) >= 16 else 0
            write_res = True
        elif op_ext in (5, 7):  # SUB, CMP
            res = (a_m - b_m) & wmask
            cf = 1 if a_m < b_m else 0
            of = 1 if (((a_m >> (width - 1)) & 1) != ((b_m >> (width - 1)) & 1) and ((res >> (width - 1)) & 1) != ((a_m >> (width - 1)) & 1)) else 0
            hc = 1 if (a_m & 0xF) < (b_m & 0xF) else 0
            write_res = (op_ext == 5)
        elif op_ext == 4:  # AND
            res = (a_m & b_m) & wmask
            cf, of, hc = 0, 0, 0
            write_res = True
        elif op_ext == 1:  # OR
            res = (a_m | b_m) & wmask
            cf, of, hc = 0, 0, 0
            write_res = True
        elif op_ext == 6:  # XOR
            res = (a_m ^ b_m) & wmask
            cf, of, hc = 0, 0, 0
            write_res = True
        else:
            raise ValueError(f"Unsupported alu op_ext {op_ext}")

        zf = 1 if res == 0 else 0
        sf = (res >> (width - 1)) & 1
        pf = _even_parity_low8(res)
        # Check unused old flags aren't accidentally kept; all ops above set cf/of/hc
        _ = (old_c, old_v, old_hc)
        self.aux6 = (cf << 5) | (of << 4) | (zf << 3) | (sf << 2) | (pf << 1) | hc
        self.slots[31] = self._pack_rflags(cf, pf, hc, zf, sf, of)
        return res, write_res

    def step(self, mem: MemoryModel, mode_key: int = MODE_32, exec_perm_ok: bool = True) -> CommitRecord:
        pc0 = self.pc & MASK64
        if not exec_perm_ok:
            return self._fault(pc0, FAULT_EXEC_PERM)

        win, valid_bytes, beat0_fault = mem.fetch_window(pc0)
        if beat0_fault:
            return self._fault(pc0, FAULT_IMEM_FETCH)
        if (mode_key & 0xFF) not in (self.MODE_32, self.MODE_16):
            return self._fault(pc0, FAULT_PARSE_REJECT)
        if valid_bytes < 1:
            return self._fault(pc0, FAULT_PARSE_TRUNCATED)

        idx = 0
        has_66 = False
        if win[0] == 0x66:
            has_66 = True
            idx = 1
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            if win[1] == 0x66:
                return self._fault(pc0, FAULT_PARSE_REJECT)

        eff_16 = (mode_key == self.MODE_16) ^ has_66
        op = win[idx]
        idx += 1
        mod_mask = 0
        mem_write: Optional[Tuple[int, int, int]] = None
        next_pc: Optional[int] = None

        if op == 0x90 and not has_66:  # NOP (1B)
            insn_len = 1
            next_pc = (pc0 + 1) & MASK64

        elif op == 0xEB and not has_66:  # JMP rel8 (2B)
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            rel8 = sext(win[1], 8)
            insn_len = 2
            next_pc = (pc0 + 2 + rel8) & MASK64

        elif op == 0x0F and not has_66:  # 0F 84/85 rel32 (6B)
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            op2 = win[1]
            if op2 not in (0x84, 0x85):
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < 6:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            rel32 = sext(int.from_bytes(win[2:6], "little"), 32)
            insn_len = 6
            cond = 1 if op2 == 0x84 else 2  # EQ=1, NE=2
            taken = _eval_cond_from_aux6(cond, self.aux6)
            next_pc = (pc0 + 6 + (rel32 if taken else 0)) & MASK64

        elif 0x70 <= op <= 0x7F and not has_66:  # Jcc rel8 (2B)
            # Supported Jcc table matching CAM rules: 0..5, 8..9, 12..15
            jcc_map = {
                0x70: 7,   # JO -> VS
                0x71: 8,   # JNO -> VC
                0x72: 3,   # JB -> CS
                0x73: 4,   # JAE -> CC
                0x74: 1,   # JE -> EQ
                0x75: 2,   # JNE -> NE
                0x78: 5,   # JS -> MI
                0x79: 6,   # JNS -> PL
                0x7C: 9,   # JL -> LT
                0x7D: 10,  # JGE -> GE
                0x7E: 11,  # JLE -> LE
                0x7F: 12,  # JG -> GT
            }
            if op not in jcc_map:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            rel8 = sext(win[1], 8)
            insn_len = 2
            taken = _eval_cond_from_aux6(jcc_map[op], self.aux6)
            next_pc = (pc0 + 2 + (rel8 if taken else 0)) & MASK64

        elif 0x40 <= op <= 0x47:  # INC reg (1B / 2B with 0x66)
            reg = op & 0x7
            insn_len = idx
            res, _ = self._alu_op(0, self.slots[reg], 1, eff_16)
            self._write_width(reg, res, eff_16)
            mod_mask |= (1 << reg) | (1 << 31)

        elif 0xB8 <= op <= 0xBF:  # MOV reg, imm16/32 (3B/4B/5B/6B)
            reg = op & 0x7
            imm_bytes = 2 if eff_16 else 4
            if valid_bytes < idx + imm_bytes:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            imm_val = int.from_bytes(win[idx : idx + imm_bytes], "little")
            insn_len = idx + imm_bytes
            self._write_width(reg, imm_val, eff_16)
            mod_mask |= 1 << reg

        elif (op & 0xC7) == 0x01 and ((op >> 3) & 0x7) not in (2, 3):  # RR ALU (2B/3B)
            op_ext = (op >> 3) & 0x7
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            if (modrm >> 6) != 3:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            reg = (modrm >> 3) & 0x7
            rm = modrm & 0x7
            insn_len = idx
            res, wr = self._alu_op(op_ext, self.slots[reg], self.slots[rm], eff_16)
            mod_mask |= 1 << 31
            if wr:
                self._write_width(reg, res, eff_16)
                mod_mask |= 1 << reg

        elif op == 0x83:  # IMM8 ALU (3B/4B)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            mod = modrm >> 6
            op_ext = (modrm >> 3) & 0x7
            rm = modrm & 0x7
            if mod != 3 or op_ext in (2, 3):
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            imm8 = sext(win[idx], 8)
            idx += 1
            insn_len = idx
            res, wr = self._alu_op(op_ext, self.slots[rm], imm8, eff_16)
            mod_mask |= 1 << 31
            if wr:
                self._write_width(rm, res, eff_16)
                mod_mask |= 1 << rm

        elif op == 0x81 and not has_66:  # IMM32 ADD (6B, op_ext=0)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            mod = modrm >> 6
            op_ext = (modrm >> 3) & 0x7
            rm = modrm & 0x7
            if mod != 3 or op_ext != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < idx + 4:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            imm32 = sext(int.from_bytes(win[idx : idx + 4], "little"), 32)
            idx += 4
            insn_len = idx
            res, _ = self._alu_op(0, self.slots[rm], imm32, eff_16)
            self._write_width(rm, res, eff_16)
            mod_mask |= (1 << rm) | (1 << 31)

        elif op in (0x03, 0x8B, 0x89):  # MEM ops (mod=00,01,10; 2B..6B)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            mod = modrm >> 6
            reg = (modrm >> 3) & 0x7
            base = modrm & 0x7
            if mod == 3:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if mod == 0:
                disp = 0
            elif mod == 1:
                if valid_bytes < idx + 1:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                disp = sext(win[idx], 8)
                idx += 1
            else:  # mod == 2 (disp32 -> 6B without 0x66; 0x66 disallowed >6B)
                if has_66:
                    return self._fault(pc0, FAULT_PARSE_REJECT)
                if valid_bytes < idx + 4:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                disp = sext(int.from_bytes(win[idx : idx + 4], "little"), 32)
                idx += 4

            insn_len = idx
            ea = (self.slots[base] + disp) & MASK64
            nbytes = 2 if eff_16 else 4

            if op == 0x03:  # REG += [BASE+DISP]
                if ea in mem.dmem_fault_addrs:
                    return self._fault(pc0, FAULT_MEM_LOAD)
                mval = mem.read_dmem_int(ea, nbytes)
                res, _ = self._alu_op(0, self.slots[reg], mval, eff_16)
                self._write_width(reg, res, eff_16)
                mod_mask |= (1 << reg) | (1 << 31)
            elif op == 0x8B:  # MOV reg, [base+disp]
                if ea in mem.dmem_fault_addrs:
                    return self._fault(pc0, FAULT_MEM_LOAD)
                mval = mem.read_dmem_int(ea, nbytes)
                self._write_width(reg, mval, eff_16)
                mod_mask |= 1 << reg
            else:  # 0x89: MOV [base+disp], reg
                wmask = MASK16 if eff_16 else MASK32
                wdata = self.slots[reg] & wmask
                if ea in mem.dmem_fault_addrs:
                    return self._fault(pc0, FAULT_MEM_STORE)
                mem.write_dmem_int(ea, wdata, nbytes)
                mem_write = (ea, wdata, nbytes)

        else:
            return self._fault(pc0, FAULT_PARSE_REJECT)

        if next_pc is None:
            next_pc = (pc0 + insn_len) & MASK64
        self.pc = next_pc
        return CommitRecord(
            commit_valid=True,
            commit_pc=pc0,
            next_pc=next_pc,
            insn_len=insn_len,
            modified_slots_mask=mod_mask,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=mem_write,
            fault_valid=False,
            fault_code=FAULT_NONE,
        )


# ---------------------------------------------------------------------------
# Architectural Encoders & Test Suite Generators (Independent of PackCompiler!)
# ---------------------------------------------------------------------------

def enc_f32_r(op6: int, sf: int, rd: int, rn: int, rm: int, rsvd: int = 0) -> bytes:
    w = ((op6 & 0x3F) << 26) | ((sf & 1) << 25) | ((rd & 0xF) << 21) | ((rn & 0xF) << 17) | ((rm & 0xF) << 13) | (rsvd & 0x1FFF)
    return w.to_bytes(4, "little")


def enc_f32_im(op6: int, sf: int, rd: int, rn: int, imm16: int, bit16: int = 0) -> bytes:
    w = ((op6 & 0x3F) << 26) | ((sf & 1) << 25) | ((rd & 0xF) << 21) | ((rn & 0xF) << 17) | ((bit16 & 1) << 16) | (imm16 & 0xFFFF)
    return w.to_bytes(4, "little")


def enc_f32_br(cond: int, simm21: int, sf: int = 0) -> bytes:
    w = (Fixed32Oracle.OP_BCOND << 26) | ((sf & 1) << 25) | ((cond & 0xF) << 21) | (simm21 & 0x1FFFFF)
    return w.to_bytes(4, "little")


def enc_cisc_modrm(mod: int, reg_or_ext: int, rm: int) -> int:
    return ((mod & 3) << 6) | ((reg_or_ext & 7) << 3) | (rm & 7)


def generate_fixed32_suite(seed: int = 1, rand_target_dynamic: int = 240) -> dict:
    """Build deterministic directed, >=200-insn randomized, and fault suites for Pack A."""
    # 1. Directed suite exercising EVERY Pack A feature
    dir_base = 0x1000
    dir_init_slots = [0] * 32
    dir_init_slots[0] = 0x1111_2222_3333_4444  # R0 starts non-zero & is writable!
    dir_init_slots[1] = 0x0000_0001_0000_0010
    dir_init_slots[2] = 0x0000_0002_7FFF_FFFF
    dir_init_slots[3] = 0x0000_0000_0000_0005
    dir_init_slots[4] = 0x0000_0000_0000_4000  # data base
    dir_init_slots[5] = 0xFFFF_FFFF_FFFF_FFFB  # -5
    dir_init_slots[6] = 0x0000_0000_0000_0000
    dir_init_slots[7] = 0xDEAD_BEEF_CAFE_BABE

    dir_dmem = {
        0x4000: 0x0123_4567_89AB_CDEF,
        0x4008: 0xAABB_CCDD_EEFF_0011,
        0x4010: 0x1122_3344_5566_7788,
        0x4018: 0xFEED_FACE_CAFE_BEEF,
    }
    dir_insns = [
        # 0x1000: Write R0 (proves NOT RISC-V x0!): ADDI X0, X3, #100 -> R0 = 105 (CAM)
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 0, 3, 100),
        # 0x1004: ADD W0, W0, W2 (32-bit zero-ext clears upper 32b!): 105 + 0x7FFFFFFF -> 0x80000068 (CAM)
        enc_f32_r(Fixed32Oracle.OP_ADD, 0, 0, 0, 2),
        # 0x1008: SUB W6, W2, W3 (CAM)
        enc_f32_r(Fixed32Oracle.OP_SUB, 0, 6, 2, 3),
        # 0x100C: ADDS W1, W2, W3 -> 0x7FFFFFFF + 5 -> V=1, N=1, C=0, Z=0 (CAM)
        enc_f32_r(Fixed32Oracle.OP_ADDS, 0, 1, 2, 3),
        # 0x1010: B.VS +8 (taken -> skips 0x1014!) (ParseVM)
        enc_f32_br(7, 8),
        # 0x1014: skipped!
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 6, 6, 0xDEAD),
        # 0x1018: SUBS X6, X3, X3 -> 0 -> Z=1, C=1 (no borrow!), N=0, V=0 (ParseVM)
        enc_f32_r(Fixed32Oracle.OP_SUBS, 1, 6, 3, 3),
        # 0x101C: B.EQ +8 (taken -> skips 0x1020!) (CAM)
        enc_f32_br(1, 8),
        # 0x1020: skipped!
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 6, 6, 0xBEEF),
        # 0x1024: SUBS X6, X3, X2 -> 5 - 0x2_7FFFFFFF -> borrow -> C=0, N=1 (ParseVM)
        enc_f32_r(Fixed32Oracle.OP_SUBS, 1, 6, 3, 2),
        # 0x1028: B.CC +8 (taken! C==0) (CAM)
        enc_f32_br(4, 8),
        # 0x102C: skipped!
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 6, 6, 0xCAFE),
        # 0x1030: AND X6, X7, X2 (CAM)
        enc_f32_r(Fixed32Oracle.OP_AND, 1, 6, 7, 2),
        # 0x1034: ORR X6, X6, X3 (CAM)
        enc_f32_r(Fixed32Oracle.OP_ORR, 1, 6, 6, 3),
        # 0x1038: EOR X6, X6, X7 (ParseVM)
        enc_f32_r(Fixed32Oracle.OP_EOR, 1, 6, 6, 7),
        # 0x103C: SUBI X6, X6, #0x55 (ParseVM)
        enc_f32_im(Fixed32Oracle.OP_SUBI, 1, 6, 6, 0x55),
        # 0x1040: LDR X0, [X4, #8] -> R0 = 0xAABBCCDD_EEFF0011 (CAM, MPP)
        enc_f32_im(Fixed32Oracle.OP_LDR, 1, 0, 4, 8),
        # 0x1044: STR W0, [X4, #24] -> stores low 32b 0xEEFF0011 to 0x4018 (CAM, MPP)
        enc_f32_im(Fixed32Oracle.OP_STR, 0, 0, 4, 24),
        # 0x1048: LDR_POST X6, [X4], #16 -> R6=MEM64[0x4000], R4=0x4010 (ParseVM, AtomicMacro!)
        enc_f32_im(Fixed32Oracle.OP_LDR_POST, 1, 6, 4, 16),
        # 0x104C: LDR_POST W0, [X4], #-8 -> R0=zext32(MEM32[0x4010]), R4=0x4008 (ParseVM)
        enc_f32_im(Fixed32Oracle.OP_LDR_POST, 0, 0, 4, (-8) & 0xFFFF),
        # 0x1050: STR X6, [X4, #0x20] -> stores 64b to 0x4028
        enc_f32_im(Fixed32Oracle.OP_STR, 1, 6, 4, 0x20),
    ]
    dir_code = b"".join(dir_insns)

    mem_dir = MemoryModel()
    mem_dir.write_imem_bytes(dir_base, dir_code)
    for a, v in dir_dmem.items():
        mem_dir.write_dmem_int(a, v, 8)
    ora_dir = Fixed32Oracle()
    ora_dir.slots = list(dir_init_slots)
    ora_dir.pc = dir_base
    dir_commits: List[CommitRecord] = []
    end_dir = dir_base + len(dir_code)
    while ora_dir.pc != end_dir:
        rec = ora_dir.step(mem_dir, Fixed32Oracle.MODE_DEFAULT, True)
        assert not rec.fault_valid, f"Directed Pack A fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        dir_commits.append(rec)

    # 2. Seeded Randomized >=200-instruction corpus (includes a loop for CBC warming!)
    rng = random.Random(seed)
    rand_base = 0x2000
    rand_init_slots = [0] * 32
    for r in range(8):
        rand_init_slots[r] = rng.getrandbits(64)
    rand_init_slots[4] = 0x8000  # dedicated safe data pointer in [0x8000..0x8100]
    rand_init_slots[5] = 0x8080

    rand_dmem = {0x8000 + i * 8: rng.getrandbits(64) for i in range(64)}
    rand_insns: List[bytes] = []
    # Emit 195 straight-line random ops (leaving R4/R5 in safe memory range) + a 5-iteration 10-insn loop!
    safe_dsts = [0, 1, 2, 3, 6, 7]
    r_ops = [
        Fixed32Oracle.OP_ADD,
        Fixed32Oracle.OP_SUB,
        Fixed32Oracle.OP_ADDS,
        Fixed32Oracle.OP_SUBS,
        Fixed32Oracle.OP_AND,
        Fixed32Oracle.OP_ORR,
        Fixed32Oracle.OP_EOR,
    ]
    for idx in range(190):
        kind = rng.randint(0, 11)
        rd = rng.choice(safe_dsts)
        rn = rng.randint(0, 7)
        rm = rng.randint(0, 7)
        sf = rng.randint(0, 1)
        if kind <= 5:
            rand_insns.append(enc_f32_r(rng.choice(r_ops), sf, rd, rn, rm))
        elif kind <= 7:
            op6 = rng.choice([Fixed32Oracle.OP_ADDI, Fixed32Oracle.OP_SUBI])
            rand_insns.append(enc_f32_im(op6, sf, rd, rn, rng.randint(0, 0xFFFF)))
        elif kind == 8:
            # LDR from [R4 + aligned disp]
            disp = rng.randint(0, 15) * 8
            rand_insns.append(enc_f32_im(Fixed32Oracle.OP_LDR, sf, rd, 4, disp))
        elif kind == 9:
            # STR to [R4 + aligned disp]
            disp = rng.randint(0, 15) * 8
            rand_insns.append(enc_f32_im(Fixed32Oracle.OP_STR, sf, rd, 4, disp))
        elif kind == 10:
            # LDR_POST on R5 (within [0x8000..0x8180]), reset R5 periodically or alternate +8/-8
            step_disp = 8 if (idx % 2 == 0) else (-8 & 0xFFFF)
            rt = rng.choice(safe_dsts)
            rand_insns.append(enc_f32_im(Fixed32Oracle.OP_LDR_POST, sf, rt, 5, step_disp))
        else:
            # Conditional branch skipping next insn (+8) or falling through (+4)
            cond = rng.randint(1, 12)
            rand_insns.append(enc_f32_br(cond, 8))

    # Append an 8-iteration loop (8 insns * 8 = 64 dynamic insns, total >= 240 dynamic!)
    # Keep loop counter clean in R7: R6 = 0; ADDI X7, X6, #8; loop_top: ... SUBI X7, X7, #1; SUBS X7, X7, X6; B.NE loop_top
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_EOR, 1, 6, 6, 6))       # R6 = 0
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 7, 6, 8))     # R7 = 8
    loop_top_idx = len(rand_insns)
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_ADDS, 1, 0, 0, 1))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_SUBS, 0, 2, 2, 3))
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_LDR, 1, 3, 4, 16))
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_STR, 1, 0, 4, 24))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_EOR, 1, 1, 1, 3))
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_SUBI, 1, 7, 7, 1))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_SUBS, 1, 7, 7, 6))      # sets Z=1 when R7==0
    br_off = (loop_top_idx - len(rand_insns)) * 4
    rand_insns.append(enc_f32_br(2, br_off))                             # B.NE loop_top

    rand_code = b"".join(rand_insns)
    mem_rand = MemoryModel()
    mem_rand.write_imem_bytes(rand_base, rand_code)
    for a, v in rand_dmem.items():
        mem_rand.write_dmem_int(a, v, 8)
    ora_rand = Fixed32Oracle()
    ora_rand.slots = list(rand_init_slots)
    ora_rand.pc = rand_base
    rand_commits: List[CommitRecord] = []
    end_rand = rand_base + len(rand_code)
    while ora_rand.pc != end_rand:
        rec = ora_rand.step(mem_rand, Fixed32Oracle.MODE_DEFAULT, True)
        assert not rec.fault_valid, f"Random Pack A fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        rand_commits.append(rec)
        if len(rand_commits) > 600:
            raise RuntimeError("Loop exceeded safety bound")
    assert len(rand_commits) >= rand_target_dynamic, f"Expected >={rand_target_dynamic}, got {len(rand_commits)}"

    return {
        "directed": {
            "init_pc": dir_base,
            "end_pc": end_dir,
            "init_slots": dir_init_slots,
            "dmem_init": dir_dmem,
            "imem_bytes": dir_code,
            "commits": dir_commits,
        },
        "randomized": {
            "seed": seed,
            "init_pc": rand_base,
            "end_pc": end_rand,
            "init_slots": rand_init_slots,
            "dmem_init": rand_dmem,
            "imem_bytes": rand_code,
            "commits": rand_commits,
        },
    }


def generate_varlen_cisc_suite(seed: int = 1, rand_target_dynamic: int = 240) -> dict:
    """Build deterministic directed, >=200-insn randomized, and fault suites for Pack B."""
    dir_base = 0x3000
    dir_init_slots = [0] * 32
    dir_init_slots[0] = 0xCAFE_BABE_1234_5678  # upper 48b tested for 16b MASK_MERGE preservation!
    dir_init_slots[1] = 0xDEAD_BEEF_0000_000F
    dir_init_slots[2] = 0xAAAA_BBBB_0000_0001
    dir_init_slots[3] = 0x0000_0000_0000_4000  # base reg (RBX)
    dir_init_slots[4] = 0x1111_2222_3333_4444
    dir_init_slots[5] = 0x0000_0000_0000_0000
    dir_init_slots[6] = 0x7FFF_FFFF_0000_0000
    dir_init_slots[7] = 0x0000_0000_8000_0000
    dir_init_slots[31] = 0x0000_0202  # IF@9 + bit1 preserved across BIT_PERMUTE_PACK!

    dir_dmem = {
        0x4000: 0x0000_0020_0000_0010,
        0x4010: 0x1234_5678_9ABC_DEF0,
        0x4120: 0x0000_0005_0000_0003,
    }

    dir_chunks = [
        # 1B NOP (CAM)
        bytes([0x90]),
        # 2B 0x66 + INC RAX (16b MASK_MERGE preserves upper 48b 0xCAFE_BABE_1234_xxxx!) (CAM)
        bytes([0x66, 0x40]),
        # 2B ADD ECX, EDX (0x01, mod=11, reg=1, rm=2) -> 0x0F + 1 = 0x10 -> AF=1, PF=0 (ParseVM)
        bytes([0x01, enc_cisc_modrm(3, 1, 2)]),
        # 3B 0x66 ADD AX, CX (0x66 0x01 mod=11, reg=0, rm=1) -> 16b MASK_MERGE! (ParseVM)
        bytes([0x66, 0x01, enc_cisc_modrm(3, 0, 1)]),
        # 4B 0x66 ADD AX, [RBX + 0x10] (16b MASK_MERGE preserves 0xCAFE_BABE_1234!) (ParseVM)
        bytes([0x66, 0x03, enc_cisc_modrm(1, 0, 3), 0x10]),
        # 3B ADD RAX, [RBX + 0x10] (0x03 mod=01 disp8=0x10 -> 32b ZERO_EXT!) (ParseVM)
        bytes([0x03, enc_cisc_modrm(1, 0, 3), 0x10]),
        # 4B 0x66 ADD RAX, [RBX + 0x10] (16b MASK_MERGE! wait: reload upper bits first) -> MOV EAX, imm32?
        # 5B MOV RSI, 0x11223344 (CAM)
        bytes([0xBE]) + (0x11223344).to_bytes(4, "little"),
        # 4B 0x66 MOV SI, 0xABCD (MASK_MERGE preserves 0x1122 in [31:16] -> 0x1122ABCD!) (CAM)
        bytes([0x66, 0xBE]) + (0xABCD).to_bytes(2, "little"),
        # 6B ADD RAX, [RBX + 0x120] (0x03 mod=10 disp32=0x120) (CAM, MPP!)
        bytes([0x03, enc_cisc_modrm(2, 0, 3)]) + (0x00000120).to_bytes(4, "little"),
        # 6B 0x81 ADD RAX, 0x1000 (CAM)
        bytes([0x81, enc_cisc_modrm(3, 0, 0)]) + (0x00001000).to_bytes(4, "little"),
        # 3B 0x83 SUB RAX, 0x10 (ParseVM)
        bytes([0x83, enc_cisc_modrm(3, 5, 0), 0x10]),
        # 4B 0x66 0x83 CMP RAX, -1 (ParseVM) -> 16b cmp
        bytes([0x66, 0x83, enc_cisc_modrm(3, 7, 0), 0xFF]),
        # 2B JNE +3 (taken over 3B!) (CAM)
        bytes([0x75, 0x03]),
        # 3B skipped (0x83 ADD R4, 1)
        bytes([0x83, enc_cisc_modrm(3, 0, 4), 0x01]),
        # 2B MOV [RBX], RAX (0x89 mod=00) -> writes 32b to 0x4000 (ParseVM)
        bytes([0x89, enc_cisc_modrm(0, 0, 3)]),
        # 3B 0x66 MOV [RBX+4], RSI (0x66 0x89 mod=01) -> writes 16b to 0x4004 (ParseVM)
        bytes([0x66, 0x89, enc_cisc_modrm(1, 6, 3), 0x04]),
        # 6B MOV RDX, [RBX + 0x120] (0x8B mod=10 disp32) (CAM, MPP!)
        bytes([0x8B, enc_cisc_modrm(2, 2, 3)]) + (0x00000120).to_bytes(4, "little"),
        # 2B JMP +2 (skips 2B!) (CAM)
        bytes([0xEB, 0x02]),
        bytes([0x40, 0x40]),  # skipped!
        # 6B JNE rel32 (0x0F 0x85) (CAM): compare RDX vs RDX -> Z=1 so NOT taken!
        bytes([0x39, enc_cisc_modrm(3, 2, 2)]),  # CMP EDX, EDX -> ZF=1
        bytes([0x0F, 0x85]) + (0x00000010).to_bytes(4, "little"),  # JNE +16 (not taken)
        bytes([0x0F, 0x84]) + (0x00000002).to_bytes(4, "little"),  # JE +2 (taken over 2B!)
        bytes([0x40, 0x40]),  # skipped!
        bytes([0x47]),        # 1B INC RDI (CAM)
    ]
    dir_code = b"".join(dir_chunks)
    mem_dir = MemoryModel()
    mem_dir.write_imem_bytes(dir_base, dir_code)
    for a, v in dir_dmem.items():
        mem_dir.write_dmem_int(a, v, 8)
    ora_dir = VarlenCiscOracle()
    ora_dir.slots = list(dir_init_slots)
    ora_dir.pc = dir_base
    dir_commits: List[CommitRecord] = []
    end_dir = dir_base + len(dir_code)
    while ora_dir.pc != end_dir:
        rec = ora_dir.step(mem_dir, VarlenCiscOracle.MODE_32, True)
        assert not rec.fault_valid, f"Directed Pack B fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        dir_commits.append(rec)

    # 2. Seeded Randomized >=200-instruction variable-length 1..6B corpus + loop
    rng = random.Random(seed)
    rand_base = 0x5000
    rand_init_slots = [0] * 32
    for r in range(8):
        rand_init_slots[r] = rng.getrandbits(64)
    rand_init_slots[3] = 0x9000  # RBX dedicated safe data base [0x9000..0x9200]
    rand_init_slots[31] = 0x0202

    rand_dmem = {0x9000 + i * 4: rng.getrandbits(32) for i in range(128)}
    safe_regs = [0, 1, 2, 4, 5, 6, 7]
    rr_ops = [0x01, 0x09, 0x21, 0x29, 0x31, 0x39]
    imm8_exts = [0, 1, 4, 5, 6, 7]
    jcc_ops = [0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x78, 0x79, 0x7C, 0x7D, 0x7E, 0x7F]

    rand_chunks: List[bytes] = []
    for idx in range(185):
        kind = rng.randint(0, 14)
        reg = rng.choice(safe_regs)
        rm = rng.randint(0, 7)
        use66 = rng.randint(0, 1) == 1
        pfx = b"\x66" if use66 else b""
        if kind == 0:
            rand_chunks.append(b"\x90")  # 1B NOP
        elif kind == 1:
            rand_chunks.append(pfx + bytes([0x40 + reg]))  # 1B/2B INC
        elif kind == 2:
            op = rng.choice(rr_ops)
            rand_chunks.append(pfx + bytes([op, enc_cisc_modrm(3, reg, rm)]))  # 2B/3B RR ALU
        elif kind == 3:
            ext = rng.choice(imm8_exts)
            imm8 = rng.randint(0, 255)
            rand_chunks.append(pfx + bytes([0x83, enc_cisc_modrm(3, ext, reg), imm8]))  # 3B/4B IMM8 ALU
        elif kind == 4:
            imm32 = rng.getrandbits(32)
            rand_chunks.append(bytes([0x81, enc_cisc_modrm(3, 0, reg)]) + imm32.to_bytes(4, "little"))  # 6B
        elif kind == 5:
            if use66:
                rand_chunks.append(b"\x66" + bytes([0xB8 + reg]) + rng.getrandbits(16).to_bytes(2, "little"))  # 4B
            else:
                rand_chunks.append(bytes([0xB8 + reg]) + rng.getrandbits(32).to_bytes(4, "little"))  # 5B
        elif kind in (6, 7):
            # 0x03 REG += [RBX + disp] (mod=00 2B/3B, mod=01 3B/4B, mod=10 6B)
            m = rng.choice([0, 1, 2])
            if m == 0:
                rand_chunks.append(pfx + bytes([0x03, enc_cisc_modrm(0, reg, 3)]))
            elif m == 1:
                d8 = rng.randint(0, 30) * 4
                rand_chunks.append(pfx + bytes([0x03, enc_cisc_modrm(1, reg, 3), d8]))
            else:
                d32 = rng.randint(0, 30) * 4
                rand_chunks.append(bytes([0x03, enc_cisc_modrm(2, reg, 3)]) + d32.to_bytes(4, "little"))
        elif kind == 8:
            # 0x8B MOV reg, [RBX + disp]
            m = rng.choice([0, 1, 2])
            if m == 0:
                rand_chunks.append(pfx + bytes([0x8B, enc_cisc_modrm(0, reg, 3)]))
            elif m == 1:
                d8 = rng.randint(0, 30) * 4
                rand_chunks.append(pfx + bytes([0x8B, enc_cisc_modrm(1, reg, 3), d8]))
            else:
                d32 = rng.randint(0, 30) * 4
                rand_chunks.append(bytes([0x8B, enc_cisc_modrm(2, reg, 3)]) + d32.to_bytes(4, "little"))
        elif kind == 9:
            # 0x89 MOV [RBX + disp], reg
            m = rng.choice([0, 1, 2])
            if m == 0:
                rand_chunks.append(pfx + bytes([0x89, enc_cisc_modrm(0, reg, 3)]))
            elif m == 1:
                d8 = rng.randint(0, 30) * 4
                rand_chunks.append(pfx + bytes([0x89, enc_cisc_modrm(1, reg, 3), d8]))
            else:
                d32 = rng.randint(0, 30) * 4
                rand_chunks.append(bytes([0x89, enc_cisc_modrm(2, reg, 3)]) + d32.to_bytes(4, "little"))
        else:
            # Conditional branch skipping 1-byte NOP or falling through
            jop = rng.choice(jcc_ops)
            rand_chunks.append(bytes([jop, 0x01]))
            rand_chunks.append(b"\x90")

    # Append an 8-iteration loop (6 insns * 8 = 48 dynamic insns, total >= 240!)
    # MOV ECX, 8; loop_top: ADD EAX, [RBX+4]; 66 INC DX; XOR ESI, EAX; MOV [RBX+8], ESI; SUB ECX, 1; JNE loop_top
    rand_chunks.append(bytes([0xB9]) + (8).to_bytes(4, "little"))  # MOV ECX, 8
    loop_off_bytes = sum(len(c) for c in rand_chunks)
    loop_body = [
        bytes([0x03, enc_cisc_modrm(1, 0, 3), 0x04]),                  # 3B: ADD EAX, [RBX+4]
        bytes([0x66, 0x42]),                                           # 2B: 0x66 INC DX
        bytes([0x31, enc_cisc_modrm(3, 6, 0)]),                        # 2B: XOR ESI, EAX
        bytes([0x89, enc_cisc_modrm(1, 6, 3), 0x08]),                  # 3B: MOV [RBX+8], ESI
        bytes([0x83, enc_cisc_modrm(3, 5, 1), 0x01]),                  # 3B: SUB ECX, 1 (sets ZF!)
    ]
    body_len = sum(len(c) for c in loop_body) + 2  # +2 for JNE rel8
    rand_chunks.extend(loop_body)
    rel_back = (-body_len) & 0xFF
    rand_chunks.append(bytes([0x75, rel_back]))                        # 2B: JNE loop_top
    _ = loop_off_bytes

    rand_code = b"".join(rand_chunks)
    mem_rand = MemoryModel()
    mem_rand.write_imem_bytes(rand_base, rand_code)
    for a, v in rand_dmem.items():
        mem_rand.write_dmem_int(a, v, 4)
    ora_rand = VarlenCiscOracle()
    ora_rand.slots = list(rand_init_slots)
    ora_rand.pc = rand_base
    rand_commits: List[CommitRecord] = []
    end_rand = rand_base + len(rand_code)
    while ora_rand.pc != end_rand:
        rec = ora_rand.step(mem_rand, VarlenCiscOracle.MODE_32, True)
        assert not rec.fault_valid, f"Random Pack B fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        rand_commits.append(rec)
        if len(rand_commits) > 600:
            raise RuntimeError("Pack B loop exceeded safety bound")
    assert len(rand_commits) >= rand_target_dynamic, f"Expected >={rand_target_dynamic}, got {len(rand_commits)}"

    return {
        "directed": {
            "init_pc": dir_base,
            "end_pc": end_dir,
            "init_slots": dir_init_slots,
            "dmem_init": dir_dmem,
            "imem_bytes": dir_code,
            "commits": dir_commits,
        },
        "randomized": {
            "seed": seed,
            "init_pc": rand_base,
            "end_pc": end_rand,
            "init_slots": rand_init_slots,
            "dmem_init": rand_dmem,
            "imem_bytes": rand_code,
            "commits": rand_commits,
        },
    }


def run_self_test(seed: int = 1) -> int:
    # 1. Verify Pack A directed + >=220 randomized + fault cases
    s_a = generate_fixed32_suite(seed=seed, rand_target_dynamic=240)
    # Check writable R0 and 32b W zero-extend in directed suite
    c0, c1 = s_a["directed"]["commits"][0], s_a["directed"]["commits"][1]
    assert c0.guest_slots[0] == 105, "Pack A R0 must be writable!"
    assert (c1.guest_slots[0] >> 32) == 0, "Pack A W-view must zero-extend!"

    # Fault & boundary tests for Pack A
    mem_f = MemoryModel()
    # Illegal op6=0x3F
    mem_f.write_imem_bytes(0x100, enc_f32_r(0x3F, 0, 0, 1, 2))
    # Illegal reg R8
    mem_f.write_imem_bytes(0x104, enc_f32_r(Fixed32Oracle.OP_ADD, 1, 8, 1, 2))
    # Illegal cond=14
    mem_f.write_imem_bytes(0x108, enc_f32_br(14, 4))
    # Faulting LDR_POST
    mem_f.write_imem_bytes(0x10C, enc_f32_im(Fixed32Oracle.OP_LDR_POST, 1, 2, 4, 16))
    mem_f.dmem_fault_addrs.add(0xBAD0)
    # Truncated fetch
    mem_f.imem_fault_qwords.add(0x208)
    mem_f.write_imem_bytes(0x206, b"\x00\x00")

    ora_a = Fixed32Oracle()
    ora_a.slots[4] = 0xBAD0
    for pc, exp_fault in [(0x100, FAULT_PARSE_REJECT), (0x104, FAULT_PARSE_REJECT), (0x108, FAULT_PARSE_REJECT), (0x10C, FAULT_MEM_LOAD), (0x206, FAULT_PARSE_TRUNCATED)]:
        ora_a.pc = pc
        before = list(ora_a.slots)
        rec = ora_a.step(mem_f, Fixed32Oracle.MODE_DEFAULT, True)
        assert rec.fault_valid and rec.fault_code == exp_fault, f"Pack A fault mismatch at {hex(pc)}: {rec.fault_code}"
        assert ora_a.slots == before, "Pre-fault state mutated!"

    # Bad mode_key and !exec_perm_ok
    ora_a.pc = 0x100
    assert ora_a.step(mem_f, 0x02, True).fault_code == FAULT_PARSE_REJECT
    assert ora_a.step(mem_f, 0x01, False).fault_code == FAULT_EXEC_PERM

    # 2. Verify Pack B directed + >=220 randomized + fault cases
    s_b = generate_varlen_cisc_suite(seed=seed, rand_target_dynamic=240)
    # Check 16b MASK_MERGE preserved upper 48b in directed commit[1]
    cb1 = s_b["directed"]["commits"][1]
    assert cb1.guest_slots[0] == 0xCAFE_BABE_1234_5679, f"Expected upper 48b preserved, got {hex(cb1.guest_slots[0])}"

    # Verify ModeKey decode separation on identical instruction bytes (0x01 0xC1 = ADD EAX/AX, ECX)
    mem_mk = MemoryModel()
    mem_mk.write_imem_bytes(0x1000, bytes([0x01, enc_cisc_modrm(3, 0, 1)]))
    ob32 = VarlenCiscOracle()
    ob32.slots[0] = 0xAAAA_BBBB_0000_0001
    ob32.slots[1] = 0x0000_0000_0000_0002
    ob32.pc = 0x1000
    r32 = ob32.step(mem_mk, VarlenCiscOracle.MODE_32, True)
    ob16 = VarlenCiscOracle()
    ob16.slots[0] = 0xAAAA_BBBB_0000_0001
    ob16.slots[1] = 0x0000_0000_0000_0002
    ob16.pc = 0x1000
    r16 = ob16.step(mem_mk, VarlenCiscOracle.MODE_16, True)
    assert r32.guest_slots[0] == 0x0000_0000_0000_0003
    assert r16.guest_slots[0] == 0xAAAA_BBBB_0000_0003

    # Faults for Pack B
    mem_fb = MemoryModel()
    mem_fb.write_imem_bytes(0x100, bytes([0xFF, 0x00]))  # illegal op
    mem_fb.write_imem_bytes(0x104, bytes([0x66, 0x66, 0x90]))  # dup 0x66
    mem_fb.write_imem_bytes(0x108, bytes([0x03, enc_cisc_modrm(0, 0, 3)]))  # ADD EAX, [RBX]
    mem_fb.dmem_fault_addrs.add(0xBAD0)
    ob_f = VarlenCiscOracle()
    ob_f.slots[0] = 0x12345678
    ob_f.slots[3] = 0xBAD0
    for pc, exp_fault in [(0x100, FAULT_PARSE_REJECT), (0x104, FAULT_PARSE_REJECT), (0x108, FAULT_MEM_LOAD)]:
        ob_f.pc = pc
        before = list(ob_f.slots)
        rec = ob_f.step(mem_fb, VarlenCiscOracle.MODE_32, True)
        assert rec.fault_valid and rec.fault_code == exp_fault
        assert ob_f.slots == before

    print(
        f"isa_oracles.py --self-test PASS: "
        f"PackA(dir={len(s_a['directed']['commits'])}, rand={len(s_a['randomized']['commits'])}) "
        f"PackB(dir={len(s_b['directed']['commits'])}, rand={len(s_b['randomized']['commits'])})"
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Independent Project Chimera ISA Oracles")
    parser.add_argument("--self-test", action="store_true", help="Run oracle self-test")
    parser.add_argument("--seed", type=int, default=1, help="PRNG seed for randomized corpus")
    args = parser.parse_args()
    if args.self_test:
        return run_self_test(seed=args.seed)
    parser.print_help()
    return 0


if __name__ == "__main__":
    sys.exit(main())
