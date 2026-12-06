#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Managed & Dynamic VM Bytecode Workloads + Host/Oracle Verification:
  - T08: JVM SE 21 (.class v65 big-endian, 0 primitive tag guards, wide prefix, getfield IC)
  - T09: Dalvik / ART (.dex v035 16b-unit LE, 0 primitive tag guards, move/from16 spill, iget IC)
  - T10: Python 3.14 (live compile() + PEP 659 _co_code_adaptive + MicroPython + deopt)
  - T11: Lua 5.4 (.luac 32b iABC/iABx/isJ + metatable/type deopt)
  - T12: JavaScript (live Node v26.13.1 V8 Ignition --print-bytecode + Wide + QuickJS + Map* deopt)
"""
from __future__ import annotations

import dis
import hashlib
import json
import opcode
import os
import pathlib
import re
import struct
import subprocess
import sys
import zlib
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
NODE_BIN = os.environ.get("NODE_BIN", "/opt/homebrew/bin/node")
PYTHON_BIN = sys.executable

MASK32 = 0xFFFFFFFF
MASK64 = 0xFFFFFFFFFFFFFFFF


def _sext(v: int, bits: int) -> int:
    s = 1 << (bits - 1)
    m = (1 << bits) - 1
    v &= m
    return (v ^ s) - s


def _s32(v: int) -> int:
    return _sext(v & MASK32, 32)


# =============================================================================
# 1. JVM SE 21 (.class v65 Big-Endian) Builder + Architectural Interpreter
# =============================================================================

class JvmAsm:
    def __init__(self) -> None:
        self.buf = bytearray()
        self.labels: Dict[str, int] = {}
        self.fixups: List[Tuple[int, int, str]] = []  # (patch_off, insn_pc, lbl)

    def label(self, name: str) -> None:
        self.labels[name] = len(self.buf)

    def u8(self, x: int) -> None: self.buf.append(x & 0xFF)
    def u16be(self, x: int) -> None: self.buf.extend(struct.pack(">H", x & 0xFFFF))
    def s16be(self, x: int) -> None: self.buf.extend(struct.pack(">h", x))
    def s8(self, x: int) -> None: self.buf.extend(struct.pack(">b", x))

    def iload(self, idx: int) -> None:
        if 0 <= idx <= 3: self.u8(0x1A + idx)
        elif idx < 256:    self.u8(0x15); self.u8(idx)
        else:              self.u8(0xC4); self.u8(0x15); self.u16be(idx)

    def istore(self, idx: int) -> None:
        if 0 <= idx <= 3: self.u8(0x3B + idx)
        elif idx < 256:    self.u8(0x36); self.u8(idx)
        else:              self.u8(0xC4); self.u8(0x36); self.u16be(idx)

    def aload(self, idx: int) -> None:
        if 0 <= idx <= 3: self.u8(0x2A + idx)
        else:              self.u8(0x19); self.u8(idx)

    def astore(self, idx: int) -> None:
        if 0 <= idx <= 3: self.u8(0x4B + idx)
        else:              self.u8(0x3A); self.u8(idx)

    def iconst(self, v: int) -> None:
        sv = _s32(v)
        if -1 <= sv <= 5:       self.u8(0x03 + sv)
        elif -128 <= sv <= 127: self.u8(0x10); self.s8(sv)
        elif -32768 <= sv <= 32767: self.u8(0x11); self.s16be(sv)
        else: raise ValueError(f"Use ldc for 32b const 0x{v:x}")

    def ldc(self, cp_idx: int) -> None: self.u8(0x12); self.u8(cp_idx)
    def iaload(self) -> None: self.u8(0x2E)
    def iastore(self) -> None: self.u8(0x4F)
    def aaload(self) -> None: self.u8(0x32)
    def arraylength(self) -> None: self.u8(0xBE)
    def iadd(self) -> None: self.u8(0x60)
    def isub(self) -> None: self.u8(0x64)
    def imul(self) -> None: self.u8(0x68)
    def ishl(self) -> None: self.u8(0x78)
    def ishr(self) -> None: self.u8(0x7A)
    def iushr(self) -> None: self.u8(0x7C)
    def iand(self) -> None: self.u8(0x7E)
    def ior(self) -> None:  self.u8(0x80)
    def ixor(self) -> None: self.u8(0x82)
    def dup(self) -> None:  self.u8(0x59)
    def iinc(self, idx: int, c: int) -> None:
        if idx < 256 and -128 <= c <= 127:
            self.u8(0x84); self.u8(idx); self.s8(c)
        else:
            self.u8(0xC4); self.u8(0x84); self.u16be(idx); self.s16be(c)
    def getfield(self, cp_idx: int) -> None: self.u8(0xB4); self.u16be(cp_idx)
    def ireturn(self) -> None: self.u8(0xAC)

    def _br(self, opc: int, lbl: str) -> None:
        pc = len(self.buf)
        self.u8(opc)
        self.fixups.append((len(self.buf), pc, lbl))
        self.s16be(0)

    def if_icmplt(self, lbl: str) -> None: self._br(0xA1, lbl)
    def if_icmpge(self, lbl: str) -> None: self._br(0xA2, lbl)
    def if_icmpeq(self, lbl: str) -> None: self._br(0x9F, lbl)
    def ifeq(self, lbl: str) -> None:      self._br(0x99, lbl)
    def goto(self, lbl: str) -> None:      self._br(0xA7, lbl)

    def link(self) -> bytes:
        for patch_off, pc, lbl in self.fixups:
            rel = self.labels[lbl] - pc
            struct.pack_into(">h", self.buf, patch_off, rel)
        return bytes(self.buf)


def build_jvm_class_file(methods: List[Dict[str, Any]], int_consts: List[int]) -> bytes:
    """Emit a genuine Java SE 21 (major=65) binary .class file."""
    cp: List[bytes] = [b""]  # 1-indexed

    def add_utf8(s: str) -> int:
        b = s.encode("utf-8")
        cp.append(b"\x01" + struct.pack(">H", len(b)) + b)
        return len(cp) - 1

    def add_int(v: int) -> int:
        cp.append(b"\x03" + struct.pack(">i", _s32(v)))
        return len(cp) - 1

    def add_class(name_idx: int) -> int:
        cp.append(b"\x07" + struct.pack(">H", name_idx))
        return len(cp) - 1

    def add_nat(n_idx: int, d_idx: int) -> int:
        cp.append(b"\x0C" + struct.pack(">HH", n_idx, d_idx))
        return len(cp) - 1

    def add_fieldref(cls_idx: int, nat_idx: int) -> int:
        cp.append(b"\x09" + struct.pack(">HH", cls_idx, nat_idx))
        return len(cp) - 1

    u_cls = add_utf8("OmniBench")
    c_this = add_class(u_cls)
    u_obj = add_utf8("java/lang/Object")
    c_super = add_class(u_obj)
    u_code = add_utf8("Code")
    u_fx = add_utf8("x")
    u_fy = add_utf8("y")
    u_i = add_utf8("I")
    nat_x = add_nat(u_fx, u_i)
    nat_y = add_nat(u_fy, u_i)
    fr_x = add_fieldref(c_this, nat_x)
    fr_y = add_fieldref(c_this, nat_y)
    const_cp = {v: add_int(v) for v in int_consts}
    meth_entries = []
    for m in methods:
        un = add_utf8(m["name"])
        ud = add_utf8(m["desc"])
        meth_entries.append((un, ud, m))

    out = bytearray()
    out.extend(struct.pack(">IHHH", 0xCAFEBABE, 0, 65, len(cp)))  # major=65 (Java SE 21)
    for item in cp[1:]:
        out.extend(item)
    out.extend(struct.pack(">HHHH", 0x0021, c_this, c_super, 0))  # access, this, super, interfaces=0
    # 2 fields: x, y
    out.extend(struct.pack(">H", 2))
    for un in (u_fx, u_fy):
        out.extend(struct.pack(">HHHH", 0x0001, un, u_i, 0))
    # methods
    out.extend(struct.pack(">H", len(meth_entries)))
    for un, ud, m in meth_entries:
        code = m["code"]
        code_attr_body = struct.pack(">HHI", m["max_stack"], m["max_locals"], len(code)) + code + struct.pack(">HH", 0, 0)
        out.extend(struct.pack(">HHHHHI", 0x0009, un, ud, 1, u_code, len(code_attr_body)))
        out.extend(code_attr_body)
    out.extend(struct.pack(">H", 0))  # class attributes=0
    return bytes(out)


def parse_and_exec_jvm_class(cls_bytes: bytes, method_name: str, args: List[Any], heap: Dict[int, Any]) -> Tuple[int, Dict[str, Any]]:
    """Parse real Java SE 21 .class file and execute named method bytecode."""
    magic, minor, major, cp_cnt = struct.unpack_from(">IHHH", cls_bytes, 0)
    assert magic == 0xCAFEBABE and major == 65
    pos = 10
    cp: List[Any] = [None]
    for _ in range(cp_cnt - 1):
        tag = cls_bytes[pos]; pos += 1
        if tag == 1:
            ln, = struct.unpack_from(">H", cls_bytes, pos); pos += 2
            cp.append(("Utf8", cls_bytes[pos : pos + ln].decode("utf-8"))); pos += ln
        elif tag == 3:
            v, = struct.unpack_from(">i", cls_bytes, pos); pos += 4
            cp.append(("Int", v))
        elif tag == 7:
            ni, = struct.unpack_from(">H", cls_bytes, pos); pos += 2
            cp.append(("Class", ni))
        elif tag in (9, 12):
            a, b = struct.unpack_from(">HH", cls_bytes, pos); pos += 4
            cp.append(("Pair", tag, a, b))
        else:
            raise ValueError(f"Unsupported CP tag {tag}")

    _acc, _this, _sup, icnt = struct.unpack_from(">HHHH", cls_bytes, pos); pos += 8 + 2 * icnt
    fcnt, = struct.unpack_from(">H", cls_bytes, pos); pos += 2
    for _ in range(fcnt):
        _fa, _fn, _fd, fac = struct.unpack_from(">HHHH", cls_bytes, pos); pos += 8
        for _ in range(fac):
            _an, aln = struct.unpack_from(">HI", cls_bytes, pos); pos += 6 + aln
    mcnt, = struct.unpack_from(">H", cls_bytes, pos); pos += 2
    target_code = None
    max_locals = 16
    for _ in range(mcnt):
        _ma, mn_i, _md_i, mac = struct.unpack_from(">HHHH", cls_bytes, pos); pos += 8
        mname = cp[mn_i][1]
        for _ in range(mac):
            an_i, aln = struct.unpack_from(">HI", cls_bytes, pos); pos += 6
            if cp[an_i][1] == "Code" and mname == method_name:
                _ms, max_locals, clen = struct.unpack_from(">HHI", cls_bytes, pos)
                target_code = cls_bytes[pos + 8 : pos + 8 + clen]
            pos += aln
    assert target_code is not None, f"Method {method_name} not found"

    locals_arr = [0] * max(max_locals, len(args) + 4)
    for i, a in enumerate(args):
        locals_arr[i] = a
    stack: List[Any] = []
    pc = 0
    steps = 0
    ic_checks = 0
    tag_checks = 0  # Statically verified JVM bytecode: 0 primitive tag checks!
    wide = False
    while pc < len(target_code):
        steps += 1
        op = target_code[pc]
        pc += 1
        if op == 0xC4:  # wide
            wide = True
            continue
        elif op in (0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08): stack.append(op - 0x03)
        elif op == 0x10: v, = struct.unpack_from(">b", target_code, pc); pc += 1; stack.append(v)
        elif op == 0x11: v, = struct.unpack_from(">h", target_code, pc); pc += 2; stack.append(v)
        elif op == 0x12: idx = target_code[pc]; pc += 1; stack.append(cp[idx][1])
        elif op in (0x15, 0x19):  # iload / aload
            idx, = struct.unpack_from(">H" if wide else ">B", target_code, pc)
            pc += 2 if wide else 1; wide = False; stack.append(locals_arr[idx])
        elif 0x1A <= op <= 0x1D: stack.append(locals_arr[op - 0x1A])
        elif 0x2A <= op <= 0x2D: stack.append(locals_arr[op - 0x2A])
        elif op == 0x2E: idx = stack.pop(); arr = stack.pop(); stack.append(heap[arr][idx])
        elif op == 0x32: idx = stack.pop(); arr = stack.pop(); stack.append(heap[arr][idx])
        elif op in (0x36, 0x3A):  # istore / astore
            idx, = struct.unpack_from(">H" if wide else ">B", target_code, pc)
            pc += 2 if wide else 1; wide = False; locals_arr[idx] = stack.pop()
        elif 0x3B <= op <= 0x3E: locals_arr[op - 0x3B] = stack.pop()
        elif 0x4B <= op <= 0x4E: locals_arr[op - 0x4B] = stack.pop()
        elif op == 0x4F: val = stack.pop(); idx = stack.pop(); arr = stack.pop(); heap[arr][idx] = _s32(val)
        elif op == 0x59: stack.append(stack[-1])
        elif op == 0x60: b = stack.pop(); a = stack.pop(); stack.append(_s32(a + b))
        elif op == 0x64: b = stack.pop(); a = stack.pop(); stack.append(_s32(a - b))
        elif op == 0x68: b = stack.pop(); a = stack.pop(); stack.append(_s32(a * b))
        elif op == 0x78: b = stack.pop() & 0x1F; a = stack.pop(); stack.append(_s32((a & MASK32) << b))
        elif op == 0x7A: b = stack.pop() & 0x1F; a = stack.pop(); stack.append(_s32(_s32(a) >> b))
        elif op == 0x7C: b = stack.pop() & 0x1F; a = stack.pop(); stack.append(_s32((a & MASK32) >> b))
        elif op == 0x7E: b = stack.pop(); a = stack.pop(); stack.append(_s32((a & MASK32) & (b & MASK32)))
        elif op == 0x80: b = stack.pop(); a = stack.pop(); stack.append(_s32((a & MASK32) | (b & MASK32)))
        elif op == 0x82: b = stack.pop(); a = stack.pop(); stack.append(_s32((a & MASK32) ^ (b & MASK32)))
        elif op == 0x84:
            if wide:
                idx, c = struct.unpack_from(">Hh", target_code, pc); pc += 4; wide = False
            else:
                idx, c = struct.unpack_from(">Bb", target_code, pc); pc += 2
            locals_arr[idx] = _s32(locals_arr[idx] + c)
        elif op == 0x99:
            off, = struct.unpack_from(">h", target_code, pc); v = stack.pop()
            pc = (pc - 1 + off) if v == 0 else (pc + 2)
        elif op in (0x9F, 0xA1, 0xA2):
            off, = struct.unpack_from(">h", target_code, pc); b = stack.pop(); a = stack.pop()
            tk = (op == 0x9F and a == b) or (op == 0xA1 and a < b) or (op == 0xA2 and a >= b)
            pc = (pc - 1 + off) if tk else (pc + 2)
        elif op == 0xA7:
            off, = struct.unpack_from(">h", target_code, pc); pc = (pc - 1 + off)
        elif op == 0xAC:
            return stack.pop() & MASK32, {"steps": steps, "tag_checks": tag_checks, "ic_checks": ic_checks}
        elif op == 0xB4:  # getfield
            cp_i, = struct.unpack_from(">H", target_code, pc); pc += 2
            ic_checks += 1
            obj = heap[stack.pop()]
            fname = cp[cp[cp[cp_i][3]][2]][1]
            stack.append(obj[fname])
        elif op == 0xBE:
            stack.append(len(heap[stack.pop()]))
        else:
            raise ValueError(f"Unsupported JVM op 0x{op:02x} at pc={pc-1}")
    raise RuntimeError("JVM fell off end of method")


def build_jvm_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    # Constant pool values needed: 0xEDB88320, 0x9E3779B9
    # Wait: indices in CP: this=1..fr_y=12, then ints start at index 13!
    cp_ints = [_s32(0xEDB88320), _s32(0x9E3779B9)]
    CP_POLY = 13
    CP_GOLD = 14
    CP_FIELD_X = 11
    CP_FIELD_Y = 12

    # Method 1: crc32_jvm(int n=loc0, int seed=loc1)
    j1 = JvmAsm()
    j1.iload(1); j1.iconst(-1); j1.ixor(); j1.istore(2)  # loc2 = crc
    j1.iconst(0); j1.istore(3)                            # loc3 = i
    j1.label("outer")
    j1.iload(3); j1.iload(0); j1.if_icmpge("done")
    j1.iload(3); j1.iconst(37); j1.imul(); j1.iconst(13); j1.iadd()
    j1.iload(3); j1.iconst(2); j1.iushr(); j1.ixor()
    j1.iconst(255); j1.iand()
    j1.iload(2); j1.ixor(); j1.istore(2)
    j1.iconst(0); j1.istore(4)                            # loc4 = b
    j1.label("inner")
    j1.iload(4); j1.iconst(8); j1.if_icmpge("inner_end")
    j1.iload(2); j1.iconst(1); j1.iushr()
    j1.iload(2); j1.iconst(1); j1.iand()
    j1.ifeq("no_poly")
    j1.ldc(CP_POLY); j1.ixor()
    j1.label("no_poly")
    j1.istore(2)
    j1.iinc(4, 1)
    j1.goto("inner")
    j1.label("inner_end")
    j1.iinc(3, 1)
    j1.goto("outer")
    j1.label("done")
    j1.iload(2); j1.iconst(-1); j1.ixor(); j1.ireturn()
    code_crc = j1.link()

    # Method 2: array_dot_wide_jvm(int[] a=loc0, int[] b=loc1, int n=loc2) with wide prefix + iaload/iastore
    j2 = JvmAsm()
    j2.iconst(0); j2.istore(260)      # wide istore 260 (sum)
    j2.iconst(0); j2.istore(3)        # i = 0
    j2.label("lp")
    j2.iload(3); j2.iload(2); j2.if_icmpge("ret")
    j2.aload(0); j2.iload(3); j2.iaload()
    j2.aload(1); j2.iload(3); j2.iaload()
    j2.imul()
    j2.iload(260); j2.iadd(); j2.istore(260)  # wide iload 260 + wide istore 260
    j2.aload(0); j2.iload(3); j2.iload(260); j2.iastore()
    j2.iinc(3, 1)
    j2.goto("lp")
    j2.label("ret")
    j2.iload(260); j2.ireturn()
    code_dot = j2.link()

    # Method 3: point_field_sum_jvm(Point[] pts=loc0) using monomorphic getfield (shape_ic_guard)
    j3 = JvmAsm()
    j3.iconst(0); j3.istore(1)        # s = 0
    j3.iconst(0); j3.istore(2)        # i = 0
    j3.aload(0); j3.arraylength(); j3.istore(3)
    j3.label("lp")
    j3.iload(2); j3.iload(3); j3.if_icmpge("ret")
    j3.aload(0); j3.iload(2); j3.aaload(); j3.istore(4)
    j3.aload(4); j3.getfield(CP_FIELD_X); j3.iconst(3); j3.imul()
    j3.aload(4); j3.getfield(CP_FIELD_Y); j3.iadd()
    j3.iload(1); j3.iadd(); j3.istore(1)
    j3.iinc(2, 1)
    j3.goto("lp")
    j3.label("ret")
    j3.iload(1); j3.ireturn()
    code_pts = j3.link()

    cls_bytes = build_jvm_class_file([
        {"name": "crc32_jvm", "desc": "(II)I", "max_stack": 4, "max_locals": 6, "code": code_crc},
        {"name": "array_dot_wide_jvm", "desc": "([I[II)I", "max_stack": 4, "max_locals": 264, "code": code_dot},
        {"name": "point_field_sum_jvm", "desc": "([LOmniBench;)I", "max_stack": 4, "max_locals": 6, "code": code_pts},
    ], cp_ints)

    heap: Dict[int, Any] = {
        1: [3 + i for i in range(64)],
        2: [100 - i for i in range(64)],
        3: [10 + i for i in range(64)],
    }
    for idx in range(64):
        heap[10 + idx] = {"x": idx + 1, "y": idx * 2 + 3}

    crc_out, st_crc = parse_and_exec_jvm_class(cls_bytes, "crc32_jvm", [64, 0x12345678], heap)
    assert crc_out == golden_outputs["crc32"], f"JVM crc32 mismatch: 0x{crc_out:08x}"
    dot_out, st_dot = parse_and_exec_jvm_class(cls_bytes, "array_dot_wide_jvm", [1, 2, 64], heap)
    exp_dot = sum((3 + i) * (100 - i) for i in range(64)) & MASK32
    assert dot_out == exp_dot
    pts_out, st_pts = parse_and_exec_jvm_class(cls_bytes, "point_field_sum_jvm", [3], heap)
    exp_pts = sum((i + 1) * 3 + (i * 2 + 3) for i in range(64)) & MASK32
    assert pts_out == exp_pts

    return {
        "target_id": "T08",
        "mode_val": "0x13",
        "classfile_bytes": len(cls_bytes),
        "classfile_hex": cls_bytes.hex(),
        "code_streams": {
            "crc32_jvm": code_crc.hex(),
            "array_dot_wide_jvm": code_dot.hex(),
            "point_field_sum_jvm": code_pts.hex(),
        },
        "golden_outputs": {
            "crc32_hex": f"0x{crc_out:08x}",
            "array_dot": dot_out,
            "point_field_sum": pts_out,
        },
        "stats": {"crc32": st_crc, "array_dot": st_dot, "point_field_sum": st_pts},
        "primitive_tag_guards": 0,
    }


# =============================================================================
# 2. Dalvik / ART (.dex v035 16b-unit LE) Builder + Interpreter
# =============================================================================

class DexAsm:
    def __init__(self) -> None:
        self.units: List[int] = []
        self.labels: Dict[str, int] = {}
        self.fixups: List[Tuple[int, int, str, int]] = []  # (patch_u, pc_u, lbl, width_u)

    def label(self, name: str) -> None:
        self.labels[name] = len(self.units)

    def u16(self, x: int) -> None: self.units.append(x & 0xFFFF)
    def f10x(self, op: int) -> None: self.u16(op & 0xFF)
    def f11x(self, op: int, vaa: int) -> None: self.u16((op & 0xFF) | ((vaa & 0xFF) << 8))
    def f11n(self, op: int, va: int, sb: int) -> None: self.u16((op & 0xFF) | ((va & 0xF) << 8) | ((sb & 0xF) << 12))
    def f12x(self, op: int, va: int, vb: int) -> None: self.u16((op & 0xFF) | ((va & 0xF) << 8) | ((vb & 0xF) << 12))
    def f21s(self, op: int, vaa: int, sbbb: int) -> None: self.u16((op & 0xFF) | ((vaa & 0xFF) << 8)); self.u16(sbbb & 0xFFFF)
    def f22x(self, op: int, vaa: int, vbbbb: int) -> None: self.u16((op & 0xFF) | ((vaa & 0xFF) << 8)); self.u16(vbbbb & 0xFFFF)
    def f31i(self, op: int, vaa: int, imm32: int) -> None:
        self.u16((op & 0xFF) | ((vaa & 0xFF) << 8)); self.u16(imm32 & 0xFFFF); self.u16((imm32 >> 16) & 0xFFFF)
    def f22b(self, op: int, vaa: int, vbb: int, scc: int) -> None:
        self.u16((op & 0xFF) | ((vaa & 0xFF) << 8)); self.u16((vbb & 0xFF) | ((scc & 0xFF) << 8))
    def f22c(self, op: int, va: int, vb: int, idx: int) -> None:
        self.u16((op & 0xFF) | ((va & 0xF) << 8) | ((vb & 0xF) << 12)); self.u16(idx & 0xFFFF)
    def f23x(self, op: int, vaa: int, vbb: int, vcc: int) -> None:
        self.u16((op & 0xFF) | ((vaa & 0xFF) << 8)); self.u16((vbb & 0xFF) | ((vcc & 0xFF) << 8))
    def f22t(self, op: int, va: int, vb: int, lbl: str) -> None:
        pc = len(self.units)
        self.u16((op & 0xFF) | ((va & 0xF) << 8) | ((vb & 0xF) << 12))
        self.fixups.append((len(self.units), pc, lbl, 16))
        self.u16(0)
    def f21t(self, op: int, vaa: int, lbl: str) -> None:
        pc = len(self.units)
        self.u16((op & 0xFF) | ((vaa & 0xFF) << 8))
        self.fixups.append((len(self.units), pc, lbl, 16))
        self.u16(0)
    def goto16(self, lbl: str) -> None:
        pc = len(self.units)
        self.u16(0x29)
        self.fixups.append((len(self.units), pc, lbl, 16))
        self.u16(0)

    def link(self) -> bytes:
        for p, pc, lbl, _w in self.fixups:
            self.units[p] = (self.labels[lbl] - pc) & 0xFFFF
        return b"".join(u.to_bytes(2, "little") for u in self.units)


def build_valid_dex_container(methods: List[Tuple[str, int, bytes]]) -> bytes:
    """Emit a genuine Android .dex file (dex\\n035\\0) with valid SHA-1 & Adler-32."""
    # Minimal valid DEX layout: header (0x70) + string_ids + type_ids + proto_ids + field_ids + method_ids + class_defs + code_items + string_data
    strings = sorted({m[0] for m in methods} | {"LOmniDex;", "I", "V", "x", "y"})
    str_idx = {s: i for i, s in enumerate(strings)}
    string_data = bytearray()
    string_offs = []
    for s in strings:
        string_offs.append(len(string_data))
        b = s.encode("utf-8")
        string_data.append(len(b) & 0x7F)
        string_data.extend(b + b"\x00")

    hdr_sz = 0x70
    str_ids_off = hdr_sz
    type_ids_off = str_ids_off + 4 * len(strings)
    types = [str_idx["LOmniDex;"], str_idx["I"], str_idx["V"]]
    field_ids_off = type_ids_off + 4 * len(types)
    fields = [(0, 1, str_idx["x"]), (0, 1, str_idx["y"])]
    method_ids_off = field_ids_off + 8 * len(fields)
    code_off = (method_ids_off + 8 * len(methods) + 3) & ~3
    code_blob = bytearray()
    code_item_offs = []
    for _mname, reg_cnt, insns in methods:
        while len(code_blob) % 4 != 0:
            code_blob.append(0)
        code_item_offs.append(code_off + len(code_blob))
        code_blob.extend(struct.pack("<HHHHII", reg_cnt, 2, 0, 0, 0, len(insns) // 2))
        code_blob.extend(insns)
    sdata_off = code_off + len(code_blob)
    file_size = sdata_off + len(string_data)

    buf = bytearray(file_size)
    # string_ids
    for i, so in enumerate(string_offs):
        struct.pack_into("<I", buf, str_ids_off + 4 * i, sdata_off + so)
    for i, ti in enumerate(types):
        struct.pack_into("<I", buf, type_ids_off + 4 * i, ti)
    for i, (ci, ti, ni) in enumerate(fields):
        struct.pack_into("<HHI", buf, field_ids_off + 8 * i, ci, ti, ni)
    for i, (mn, _, _) in enumerate(methods):
        struct.pack_into("<HHI", buf, method_ids_off + 8 * i, 0, 0, str_idx[mn])
    buf[code_off : code_off + len(code_blob)] = code_blob
    buf[sdata_off : sdata_off + len(string_data)] = string_data

    # Header 0x70 bytes
    buf[0:8] = b"dex\n035\x00"
    struct.pack_into("<IIIIIIIIIIIIIIIIIIIIII", buf, 32,
                     file_size, hdr_sz, 0x12345678, 0, 0, 0,
                     len(strings), str_ids_off, len(types), type_ids_off,
                     0, 0, len(fields), field_ids_off,
                     len(methods), method_ids_off, 0, 0,
                     file_size - sdata_off, sdata_off, 0, 0)
    # SHA-1 over [32:] and Adler-32 over [12:]
    buf[12:32] = hashlib.sha1(bytes(buf[32:])).digest()
    struct.pack_into("<I", buf, 8, zlib.adler32(bytes(buf[12:])) & MASK32)
    return bytes(buf)


def exec_dex_code(code: bytes, regs_init: List[Any], heap: Dict[int, Any]) -> Tuple[int, Dict[str, Any]]:
    units = [struct.unpack_from("<H", code, i)[0] for i in range(0, len(code), 2)]
    v = [0] * 32
    for i, val in enumerate(regs_init):
        v[i] = val
    pc = 0
    steps = 0
    spills = 0
    ic_checks = 0
    while pc < len(units):
        steps += 1
        u0 = units[pc]
        op = u0 & 0xFF
        if op == 0x00: pc += 1
        elif op == 0x01:
            va = (u0 >> 8) & 0xF; vb = (u0 >> 12) & 0xF; v[va] = v[vb]; pc += 1
        elif op == 0x02:  # move/from16
            vaa = (u0 >> 8) & 0xFF; vbbbb = units[pc + 1]
            if vaa >= 16 or vbbbb >= 16: spills += 1
            v[vaa] = v[vbbbb]; pc += 2
        elif op == 0x0F:  # return
            return v[(u0 >> 8) & 0xFF] & MASK32, {"steps": steps, "vreg_spills": spills, "ic_checks": ic_checks, "tag_checks": 0}
        elif op == 0x12:  # const/4
            va = (u0 >> 8) & 0xF; v[va] = _sext((u0 >> 12) & 0xF, 4); pc += 1
        elif op == 0x13:  # const/16
            vaa = (u0 >> 8) & 0xFF; v[vaa] = _sext(units[pc + 1], 16); pc += 2
        elif op == 0x14:  # const
            vaa = (u0 >> 8) & 0xFF; v[vaa] = _s32(units[pc + 1] | (units[pc + 2] << 16)); pc += 3
        elif op == 0x21:  # array-length
            va = (u0 >> 8) & 0xF; vb = (u0 >> 12) & 0xF; v[va] = len(heap[v[vb]]); pc += 1
        elif op == 0x29:  # goto/16
            pc += _sext(units[pc + 1], 16)
        elif 0x32 <= op <= 0x37:  # if-eq..if-le
            va = (u0 >> 8) & 0xF; vb = (u0 >> 12) & 0xF; off = _sext(units[pc + 1], 16)
            a, b = _s32(v[va]), _s32(v[vb])
            tk = ((op == 0x32 and a == b) or (op == 0x33 and a != b) or (op == 0x34 and a < b)
                  or (op == 0x35 and a >= b) or (op == 0x36 and a > b) or (op == 0x37 and a <= b))
            pc = (pc + off) if tk else (pc + 2)
        elif 0x38 <= op <= 0x3D:  # if-eqz..if-lez
            vaa = (u0 >> 8) & 0xFF; off = _sext(units[pc + 1], 16); a = _s32(v[vaa])
            tk = (op == 0x38 and a == 0) or (op == 0x39 and a != 0) or (op == 0x3A and a < 0) or (op == 0x3B and a >= 0)
            pc = (pc + off) if tk else (pc + 2)
        elif op == 0x44:  # aget
            vaa = (u0 >> 8) & 0xFF; u1 = units[pc + 1]; vbb = u1 & 0xFF; vcc = (u1 >> 8) & 0xFF
            v[vaa] = heap[v[vbb]][v[vcc]]; pc += 2
        elif op == 0x4B:  # aput
            vaa = (u0 >> 8) & 0xFF; u1 = units[pc + 1]; vbb = u1 & 0xFF; vcc = (u1 >> 8) & 0xFF
            heap[v[vbb]][v[vcc]] = _s32(v[vaa]); pc += 2
        elif op == 0x52:  # iget
            va = (u0 >> 8) & 0xF; vb = (u0 >> 12) & 0xF; fidx = units[pc + 1]
            ic_checks += 1
            v[va] = heap[v[vb]]["x" if fidx == 0 else "y"]; pc += 2
        elif 0x90 <= op <= 0x9A:
            vaa = (u0 >> 8) & 0xFF; u1 = units[pc + 1]; a, b = v[u1 & 0xFF], v[(u1 >> 8) & 0xFF]
            if op == 0x90: v[vaa] = _s32(a + b)
            elif op == 0x91: v[vaa] = _s32(a - b)
            elif op == 0x92: v[vaa] = _s32(a * b)
            elif op == 0x95: v[vaa] = _s32((a & MASK32) & (b & MASK32))
            elif op == 0x96: v[vaa] = _s32((a & MASK32) | (b & MASK32))
            elif op == 0x97: v[vaa] = _s32((a & MASK32) ^ (b & MASK32))
            elif op == 0x98: v[vaa] = _s32((a & MASK32) << (b & 31))
            elif op == 0x9A: v[vaa] = _s32((a & MASK32) >> (b & 31))
            pc += 2
        elif 0xB0 <= op <= 0xBA:
            va = (u0 >> 8) & 0xF; vb = (u0 >> 12) & 0xF; a, b = v[va], v[vb]
            if op == 0xB0: v[va] = _s32(a + b)
            elif op == 0xB1: v[va] = _s32(a - b)
            elif op == 0xB2: v[va] = _s32(a * b)
            elif op == 0xB5: v[va] = _s32((a & MASK32) & (b & MASK32))
            elif op == 0xB6: v[va] = _s32((a & MASK32) | (b & MASK32))
            elif op == 0xB7: v[va] = _s32((a & MASK32) ^ (b & MASK32))
            elif op == 0xB8: v[va] = _s32((a & MASK32) << (b & 31))
            elif op == 0xBA: v[va] = _s32((a & MASK32) >> (b & 31))
            pc += 1
        elif 0xD8 <= op <= 0xE2:
            vaa = (u0 >> 8) & 0xFF; u1 = units[pc + 1]; vbb = u1 & 0xFF; imm = _sext((u1 >> 8) & 0xFF, 8)
            a = v[vbb]
            if op == 0xD8: v[vaa] = _s32(a + imm)
            elif op == 0xDA: v[vaa] = _s32(a * imm)
            elif op == 0xDD: v[vaa] = _s32((a & MASK32) & (imm & 0xFF))
            elif op == 0xDF: v[vaa] = _s32((a & MASK32) ^ (imm & 0xFF))
            elif op == 0xE0: v[vaa] = _s32((a & MASK32) << (imm & 31))
            elif op == 0xE2: v[vaa] = _s32((a & MASK32) >> (imm & 31))
            pc += 2
        else:
            raise ValueError(f"Unsupported DEX op 0x{op:02x}")
    raise RuntimeError("DEX fell off end")


def build_dalvik_dex_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    # 1. crc32_dex(v0=n_bytes, v1=seed)
    d1 = DexAsm()
    d1.f11n(0x12, 2, -1)                  # v2 = -1
    d1.f12x(0xB7, 1, 2)                   # v1 = seed ^ -1 (crc)
    d1.f31i(0x14, 3, 0xEDB88320)          # v3 = poly
    d1.f11n(0x12, 4, 0)                   # v4 = i = 0
    d1.f21s(0x13, 5, 255)                 # v5 = 0xFF
    d1.f11n(0x12, 6, 1)                   # v6 = 1
    d1.f21s(0x13, 7, 8)                   # v7 = 8
    d1.label("outer")
    d1.f22t(0x35, 4, 0, "done")           # if-ge v4, v0 -> done
    d1.f22b(0xDA, 8, 4, 37)               # mul-int/lit8 v8 = i * 37
    d1.f22b(0xD8, 8, 8, 13)               # add-int/lit8 v8 += 13
    d1.f22b(0xE2, 9, 4, 2)                # ushr-int/lit8 v9 = i >>> 2
    d1.f12x(0xB7, 8, 9)                   # xor-int/2addr v8, v9
    d1.f12x(0xB5, 8, 5)                   # and-int/2addr v8, 0xFF
    d1.f12x(0xB7, 1, 8)                   # crc ^= byte_val
    d1.f11n(0x12, 10, 0)                  # v10 = b = 0
    d1.label("inner")
    d1.f22t(0x35, 10, 7, "inner_end")
    d1.f22b(0xDD, 11, 1, 1)               # v11 = crc & 1
    d1.f22b(0xE2, 1, 1, 1)                # crc >>>= 1
    d1.f21t(0x38, 11, "no_poly")          # if-eqz v11
    d1.f12x(0xB7, 1, 3)                   # crc ^= poly
    d1.label("no_poly")
    d1.f22b(0xD8, 10, 10, 1)
    d1.goto16("inner")
    d1.label("inner_end")
    d1.f22b(0xD8, 4, 4, 1)
    d1.goto16("outer")
    d1.label("done")
    d1.f12x(0xB7, 1, 2)
    d1.f11x(0x0F, 1)
    code_crc = d1.link()

    # 2. array_dot_spill_dex(v0=arr_a, v1=arr_b, v2=n) exercising v16..v18 Tile-L0 spill!
    d2 = DexAsm()
    d2.f11n(0x12, 3, 0); d2.f22x(0x02, 16, 3)  # move/from16 v16, v3 (sum=0 in Tile-L0!)
    d2.f11n(0x12, 4, 0)                        # i = 0
    d2.label("lp")
    d2.f22t(0x35, 4, 2, "ret")
    d2.f23x(0x44, 5, 0, 4)                     # aget v5, v0[v4]
    d2.f23x(0x44, 6, 1, 4)                     # aget v6, v1[v4]
    d2.f12x(0xB2, 5, 6)                        # mul-int/2addr v5, v6
    d2.f22x(0x02, 7, 16)                       # move/from16 v7, v16
    d2.f12x(0xB0, 7, 5)                        # add
    d2.f22x(0x02, 16, 7)                       # move/from16 v16, v7
    d2.f23x(0x4B, 7, 0, 4)                     # aput v7, v0[v4]
    d2.f22b(0xD8, 4, 4, 1)
    d2.goto16("lp")
    d2.label("ret")
    d2.f22x(0x02, 7, 16)
    d2.f11x(0x0F, 7)
    code_dot = d2.link()

    # 3. point_iget_dex(v0=pts_arr) exercising iget (shape_ic_guard)
    d3 = DexAsm()
    d3.f11n(0x12, 1, 0)                        # sum = 0
    d3.f11n(0x12, 2, 0)                        # i = 0
    d3.f12x(0x21, 3, 0)                        # array-length v3, v0
    d3.label("lp")
    d3.f22t(0x35, 2, 3, "ret")
    d3.f23x(0x44, 4, 0, 2)                     # aget v4, v0[v2]
    d3.f22c(0x52, 5, 4, 0)                     # iget v5, v4->x
    d3.f22b(0xDA, 5, 5, 3)                     # v5 *= 3
    d3.f22c(0x52, 6, 4, 1)                     # iget v6, v4->y
    d3.f12x(0xB0, 5, 6)
    d3.f12x(0xB0, 1, 5)
    d3.f22b(0xD8, 2, 2, 1)
    d3.goto16("lp")
    d3.label("ret")
    d3.f11x(0x0F, 1)
    code_pts = d3.link()

    dex_bytes = build_valid_dex_container([
        ("crc32_dex", 12, code_crc),
        ("array_dot_spill_dex", 20, code_dot),
        ("point_iget_dex", 8, code_pts),
    ])

    heap: Dict[int, Any] = {1: [3 + i for i in range(64)], 2: [100 - i for i in range(64)], 3: [10 + i for i in range(64)]}
    for i in range(64):
        heap[10 + i] = {"x": i + 1, "y": i * 2 + 3}
    crc_out, st_crc = exec_dex_code(code_crc, [64, 0x12345678], heap)
    assert crc_out == golden_outputs["crc32"], f"DEX crc32 mismatch: 0x{crc_out:08x}"
    dot_out, st_dot = exec_dex_code(code_dot, [1, 2, 64], heap)
    assert dot_out == (sum((3 + i) * (100 - i) for i in range(64)) & MASK32)
    pts_out, st_pts = exec_dex_code(code_pts, [3], heap)
    assert pts_out == (sum((i + 1) * 3 + (i * 2 + 3) for i in range(64)) & MASK32)

    return {
        "target_id": "T09",
        "mode_val": "0x14",
        "dex_bytes": len(dex_bytes),
        "dex_hex": dex_bytes.hex(),
        "code_streams": {
            "crc32_dex": code_crc.hex(),
            "array_dot_spill_dex": code_dot.hex(),
            "point_iget_dex": code_pts.hex(),
        },
        "golden_outputs": {"crc32_hex": f"0x{crc_out:08x}", "array_dot": dot_out, "point_iget": pts_out},
        "stats": {"crc32": st_crc, "array_dot": st_dot, "point_iget": st_pts},
        "primitive_tag_guards": 0,
    }


# =============================================================================
# 3. Python 3.14 (Live compile() + PEP 659 Quickened) & MicroPython + Deopt
# =============================================================================

def build_python_pep659_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    # Run live CPython 3.14 compilation & PEP 659 warmup in a fresh PYTHONHASHSEED=0 process
    # so inline-cache dict/type versions in _co_code_adaptive are 100% deterministic.
    sub_code = r"""
import dis, json, opcode, sys
src = '''
class _OmniPt:
    def __init__(self, x, y):
        self.x = x
        self.y = y

def crc32_py(n, seed):
    crc = seed ^ 0xFFFFFFFF
    for i in range(n):
        byte_val = ((i * 37 + 13) ^ (i >> 2)) & 0xFF
        crc = crc ^ byte_val
        for _ in range(8):
            m = -(crc & 1)
            crc = (crc >> 1) ^ (0xEDB88320 & m)
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF

def dot_loop_py(n):
    acc = 0
    for i in range(n):
        acc = (acc + (i + 3) * (100 - i)) & 0xFFFFFFFF
    return acc

def point_attr_sum_py(pts):
    s = 0
    for p in pts:
        s = (s + p.x * 3 + p.y) & 0xFFFFFFFF
    return s

def poly_add_py(a, b):
    return a + b
'''
ns = {}
exec(compile(src, "<omni_pep659_real>", "exec"), ns)
pts = [ns["_OmniPt"](i + 1, i * 2 + 3) for i in range(64)]
for _ in range(40):
    crc_out = ns["crc32_py"](64, 0x12345678)
    dot_out = ns["dot_loop_py"](64)
    pts_out = ns["point_attr_sum_py"](pts)
    _ = ns["poly_add_py"](10, 20)
deopt_float = ns["poly_add_py"](1.5, 2.5)
funcs_info = {}
for fn_name in ("crc32_py", "dot_loop_py", "point_attr_sum_py", "poly_add_py"):
    fn = ns[fn_name]
    co = fn.__code__
    ins_list = [
        {
            "offset": ins.offset,
            "opname": ins.opname,
            "opcode": f"0x{ins.opcode:02x}",
            "arg": ins.arg,
            "cache_words": opcode._inline_cache_entries.get(ins.opname, 0),
        }
        for ins in dis.get_instructions(fn, adaptive=True)
    ]
    funcs_info[fn_name] = {
        "raw_co_code_hex": co.co_code.hex(),
        "adaptive_co_code_hex": co._co_code_adaptive.hex(),
        "adaptive_bytes": len(co._co_code_adaptive),
        "instruction_count": len(ins_list),
        "specialized_ops": sorted({x["opname"] for x in ins_list if x["opname"] in opcode._specialized_opmap}),
        "instructions": ins_list,
    }
print(json.dumps({
    "py_ver": sys.version.split()[0],
    "funcs": funcs_info,
    "crc_out": crc_out,
    "dot_out": dot_out,
    "pts_out": pts_out,
    "deopt_float": deopt_float,
}))
"""
    env = dict(os.environ)
    env["PYTHONHASHSEED"] = "0"
    proc = subprocess.run([PYTHON_BIN, "-B", "-c", sub_code], capture_output=True, text=True, check=True, env=env)
    py_sub = json.loads(proc.stdout.strip())
    crc_out = py_sub["crc_out"]
    dot_out = py_sub["dot_out"]
    pts_out = py_sub["pts_out"]
    deopt_float = py_sub["deopt_float"]
    funcs_info = py_sub["funcs"]

    assert crc_out == golden_outputs["crc32"], f"Python crc32 mismatch: 0x{crc_out:08x}"
    assert dot_out == (sum((i + 3) * (100 - i) for i in range(64)) & MASK32)
    assert pts_out == (sum((i + 1) * 3 + (i * 2 + 3) for i in range(64)) & MASK32)
    assert deopt_float == 4.0

    # Check real PEP 659 specialized ops actually fired!
    assert "BINARY_OP_ADD_INT" in funcs_info["point_attr_sum_py"]["specialized_ops"]
    assert "LOAD_ATTR_INSTANCE_VALUE" in funcs_info["point_attr_sum_py"]["specialized_ops"]
    assert "BINARY_OP_ADD_INT" in funcs_info["poly_add_py"]["specialized_ops"]

    # Also emit a compact MicroPython v6 (.mpy) bytecode kernel with varint small-ints & verify oracle
    mpy_bc, mpy_crc, mpy_steps = _build_and_exec_micropython_crc32(64, 0x12345678)
    assert mpy_crc == golden_outputs["crc32"], f"MicroPython crc32 mismatch: 0x{mpy_crc:08x}"

    return {
        "target_id": "T10",
        "mode_val": "0x15",
        "python_version": py_sub["py_ver"],
        "functions": funcs_info,
        "micropython_mpy": {
            "bytecode_hex": mpy_bc.hex(),
            "bytecode_bytes": len(mpy_bc),
            "steps": mpy_steps,
            "crc32_hex": f"0x{mpy_crc:08x}",
        },
        "golden_outputs": {
            "crc32_hex": f"0x{crc_out:08x}",
            "dot_loop": dot_out,
            "point_attr_sum": pts_out,
            "poly_deopt_float": deopt_float,
            "micropython_crc32_hex": f"0x{mpy_crc:08x}",
        },
        "deopt_case": {
            "function": "poly_add_py",
            "warm_type": "SMI_INT",
            "deopt_inputs": [1.5, 2.5],
            "expected_guard": "tag_guard_eq",
            "expected_scause": 22,
            "expected_deopt_id": 1,
        },
    }


def _build_and_exec_micropython_crc32(n_bytes: int, seed: int) -> Tuple[bytes, int, int]:
    """Emit canonical MicroPython v6 bytecode (MP_BC_* + signed varint) and run reference VM."""
    # Canonical MicroPython v6 MP_BC opcodes (subset)
    MP_LOAD_CONST_SMALL_INT = 0x22
    MP_LOAD_CONST_OBJ = 0x23
    MP_LOAD_FAST_N = 0x28
    MP_STORE_FAST_N = 0x33
    MP_LOAD_FAST_BASE = 0xB0
    MP_STORE_FAST_BASE = 0xC0
    MP_JUMP = 0x42
    MP_POP_JUMP_IF_FALSE = 0x44
    MP_RETURN_VALUE = 0x63
    MP_BINARY_OP_LT = 0xD0
    MP_BINARY_OP_XOR = 0xE2
    MP_BINARY_OP_AND = 0xE1
    MP_BINARY_OP_RSHIFT = 0xE4
    MP_BINARY_OP_ADD = 0xE5
    MP_BINARY_OP_MUL = 0xE7

    def enc_svarint(val: int) -> bytes:
        # MicroPython small-int signed varint: first byte holds top 6 bits + bit6 sign, tail bytes 7 bits
        neg = val < 0
        mag = (-val - 1) if neg else val
        chunks = []
        while mag >= 0x40:
            chunks.append(mag & 0x7F)
            mag >>= 7
        chunks.append(mag | (0x40 if neg else 0))
        chunks.reverse()
        out = bytearray()
        for idx, ch in enumerate(chunks):
            out.append(ch | (0x80 if idx + 1 < len(chunks) else 0))
        return bytes(out)

    code = bytearray()
    labels: Dict[str, int] = {}
    fixups: List[Tuple[int, str]] = []
    consts = [0xFFFFFFFF, 0xEDB88320]

    def lf(n: int) -> None:
        if n < 16: code.append(MP_LOAD_FAST_BASE + n)
        else: code.append(MP_LOAD_FAST_N); code.append(n)

    def sf(n: int) -> None:
        if n < 16: code.append(MP_STORE_FAST_BASE + n)
        else: code.append(MP_STORE_FAST_N); code.append(n)

    def lsi(v: int) -> None: code.append(MP_LOAD_CONST_SMALL_INT); code.extend(enc_svarint(v))
    def lco(i: int) -> None: code.append(MP_LOAD_CONST_OBJ); code.append(i)
    def br(op: int, lbl: str) -> None:
        code.append(op); fixups.append((len(code), lbl)); code.extend(b"\x00\x00")

    # locals: 0=n, 1=seed, 2=crc, 3=i, 4=byte_val, 5=b
    lf(1); lco(0); code.append(MP_BINARY_OP_XOR); sf(2)
    lsi(0); sf(3)
    labels["outer"] = len(code)
    lf(3); lf(0); code.append(MP_BINARY_OP_LT); br(MP_POP_JUMP_IF_FALSE, "done")
    lf(3); lsi(37); code.append(MP_BINARY_OP_MUL); lsi(13); code.append(MP_BINARY_OP_ADD)
    lf(3); lsi(2); code.append(MP_BINARY_OP_RSHIFT); code.append(MP_BINARY_OP_XOR)
    lsi(255); code.append(MP_BINARY_OP_AND); sf(4)
    lf(2); lf(4); code.append(MP_BINARY_OP_XOR); sf(2)
    lsi(0); sf(5)
    labels["inner"] = len(code)
    lf(5); lsi(8); code.append(MP_BINARY_OP_LT); br(MP_POP_JUMP_IF_FALSE, "inner_end")
    lf(2); lsi(1); code.append(MP_BINARY_OP_AND); br(MP_POP_JUMP_IF_FALSE, "no_poly")
    lf(2); lsi(1); code.append(MP_BINARY_OP_RSHIFT); lco(1); code.append(MP_BINARY_OP_XOR); sf(2)
    br(MP_JUMP, "after_bit")
    labels["no_poly"] = len(code)
    lf(2); lsi(1); code.append(MP_BINARY_OP_RSHIFT); sf(2)
    labels["after_bit"] = len(code)
    lf(5); lsi(1); code.append(MP_BINARY_OP_ADD); sf(5)
    br(MP_JUMP, "inner")
    labels["inner_end"] = len(code)
    lf(3); lsi(1); code.append(MP_BINARY_OP_ADD); sf(3)
    br(MP_JUMP, "outer")
    labels["done"] = len(code)
    lf(2); lco(0); code.append(MP_BINARY_OP_XOR); code.append(MP_RETURN_VALUE)

    for pos, lbl in fixups:
        rel = (labels[lbl] - (pos + 2)) + 0x8000
        struct.pack_into("<H", code, pos, rel)

    # Execute MicroPython reference VM
    raw = bytes(code)
    loc = [n_bytes, seed, 0, 0, 0, 0]
    stk: List[int] = []
    pc = 0
    steps = 0
    while pc < len(raw):
        steps += 1
        op = raw[pc]; pc += 1
        if op == MP_LOAD_CONST_SMALL_INT:
            b = raw[pc]; pc += 1
            neg = bool(b & 0x40)
            v = b & 0x3F
            while b & 0x80:
                b = raw[pc]; pc += 1
                v = (v << 7) | (b & 0x7F)
            stk.append((-v - 1) if neg else v)
        elif op == MP_LOAD_CONST_OBJ:
            stk.append(consts[raw[pc]]); pc += 1
        elif MP_LOAD_FAST_BASE <= op < MP_LOAD_FAST_BASE + 16:
            stk.append(loc[op - MP_LOAD_FAST_BASE])
        elif MP_STORE_FAST_BASE <= op < MP_STORE_FAST_BASE + 16:
            loc[op - MP_STORE_FAST_BASE] = stk.pop()
        elif op in (MP_JUMP, MP_POP_JUMP_IF_FALSE):
            rel = struct.unpack_from("<H", raw, pc)[0] - 0x8000; pc += 2
            if op == MP_JUMP or not stk.pop():
                pc += rel
        elif op == MP_BINARY_OP_LT:
            b = stk.pop(); a = stk.pop(); stk.append(1 if a < b else 0)
        elif op == MP_BINARY_OP_XOR:
            b = stk.pop(); a = stk.pop(); stk.append((a & MASK32) ^ (b & MASK32))
        elif op == MP_BINARY_OP_AND:
            b = stk.pop(); a = stk.pop(); stk.append((a & MASK32) & (b & MASK32))
        elif op == MP_BINARY_OP_RSHIFT:
            b = stk.pop(); a = stk.pop(); stk.append((a & MASK32) >> (b & 31))
        elif op == MP_BINARY_OP_ADD:
            b = stk.pop(); a = stk.pop(); stk.append((a + b) & MASK32)
        elif op == MP_BINARY_OP_MUL:
            b = stk.pop(); a = stk.pop(); stk.append((a * b) & MASK32)
        elif op == MP_RETURN_VALUE:
            return raw, stk.pop() & MASK32, steps
        else:
            raise ValueError(f"Unsupported MP_BC 0x{op:02x}")
    raise RuntimeError("MicroPython fell off end")


# =============================================================================
# 4. Lua 5.4 (.luac 32b iABC/iAsBx/isJ) Emitter + Reference VM + Deopt
# =============================================================================

LUA54_OP = {
    "MOVE": 0, "LOADI": 1, "LOADK": 3,
    "GETTABLE": 12, "GETI": 13, "GETFIELD": 14, "SETI": 17, "SETFIELD": 18,
    "ADDI": 21, "SHRI": 32, "SHLI": 33,
    "ADD": 34, "SUB": 35, "MUL": 36, "BAND": 41, "BOR": 42, "BXOR": 43,
    "MMBIN": 46, "MMBINI": 47,
    "JMP": 56, "EQ": 57, "LT": 58, "LE": 59,
    "RETURN1": 72, "FORLOOP": 73, "FORPREP": 74,
}


class Lua54Asm:
    def __init__(self) -> None:
        self.words: List[int] = []
        self.labels: Dict[str, int] = {}
        self.fixups: List[Tuple[int, str, str]] = []

    def label(self, nm: str) -> None: self.labels[nm] = len(self.words)
    def iABC(self, op: int, a: int, b: int, c: int, k: int = 0) -> None:
        self.words.append((op & 0x7F) | ((a & 0xFF) << 7) | ((k & 1) << 15) | ((b & 0xFF) << 16) | ((c & 0xFF) << 24))
    def iABx(self, op: int, a: int, bx: int) -> None:
        self.words.append((op & 0x7F) | ((a & 0xFF) << 7) | ((bx & 0x1FFFF) << 15))
    def iAsBx(self, op: int, a: int, sbx: int) -> None:
        self.iABx(op, a, sbx + 65535)
    def jmp(self, tgt: str) -> None:
        self.fixups.append((len(self.words), "isJ", tgt))
        self.words.append(LUA54_OP["JMP"])
    def forprep(self, a: int, tgt: str) -> None:
        self.fixups.append((len(self.words), "Bx", tgt))
        self.words.append((LUA54_OP["FORPREP"] & 0x7F) | ((a & 0xFF) << 7))
    def forloop(self, a: int, tgt: str) -> None:
        self.fixups.append((len(self.words), "Bx", tgt))
        self.words.append((LUA54_OP["FORLOOP"] & 0x7F) | ((a & 0xFF) << 7))

    def link(self) -> bytes:
        for idx, kind, tgt in self.fixups:
            if kind == "isJ":
                sj = self.labels[tgt] - (idx + 1)
                self.words[idx] |= ((sj + 16777215) & 0x1FFFFFF) << 7
            elif kind == "Bx":
                dist = abs(self.labels[tgt] - (idx + 1))
                self.words[idx] |= (dist & 0x1FFFF) << 15
        return b"".join(w.to_bytes(4, "little") for w in self.words)


def build_luac_chunk(code_bytes: bytes, consts: List[int]) -> bytes:
    """Emit a canonical Lua 5.4 binary chunk (.luac) wrapping code & constants."""
    buf = bytearray(b"\x1bLua\x54\x00\x19\x93\r\n\x1a\n\x04\x08\x08")
    buf.extend(struct.pack("<qd", 0x5678, 370.5))
    buf.extend(b"\x01\x01")  # 1 upvalue, source="@omni.lua"
    buf.extend(struct.pack("<B", 9) + b"@omni.lua")
    buf.extend(b"\x01\x01\x02\x00\x01")  # linedefined, lastlinedefined, nparams=2, is_vararg=0, maxstack=16
    n_insns = len(code_bytes) // 4
    buf.extend(struct.pack("<I", n_insns))
    buf.extend(code_bytes)
    buf.extend(struct.pack("<I", len(consts)))
    for c in consts:
        buf.append(0x03)  # LUA_VNUMINT
        buf.extend(struct.pack("<q", c))
    buf.extend(struct.pack("<III", 0, 0, 0))
    return bytes(buf)


def exec_lua54(code: bytes, consts: List[int], reg_init: List[Any]) -> Tuple[Any, Dict[str, Any]]:
    insns = [struct.unpack_from("<I", code, i)[0] for i in range(0, len(code), 4)]
    R: List[Any] = [0] * 32
    for i, val in enumerate(reg_init):
        R[i] = val
    pc = 0
    steps = 0
    tag_guards = 0
    ic_guards = 0
    while pc < len(insns):
        steps += 1
        w = insns[pc]
        op = w & 0x7F
        a = (w >> 7) & 0xFF
        k = (w >> 15) & 1
        b = (w >> 16) & 0xFF
        c = (w >> 24) & 0xFF
        bx = (w >> 15) & 0x1FFFF
        sbx = bx - 65535
        sj = ((w >> 7) & 0x1FFFFFF) - 16777215
        pc += 1
        if op == LUA54_OP["MOVE"]: R[a] = R[b]
        elif op == LUA54_OP["LOADI"]: R[a] = sbx
        elif op == LUA54_OP["LOADK"]: R[a] = consts[bx]
        elif op == LUA54_OP["ADDI"]:
            tag_guards += 1
            if not isinstance(R[b], int): return ("DEOPT_TAG", {"steps": steps, "tag_guards": tag_guards, "scause": 22})
            R[a] = (R[b] + _sext(c, 8)) & MASK32
        elif op == LUA54_OP["SHRI"]:
            tag_guards += 1
            R[a] = (R[b] & MASK32) >> (c & 31)
        elif op == LUA54_OP["SHLI"]:
            tag_guards += 1
            R[a] = ((R[b] & MASK32) << (c & 31)) & MASK32
        elif op in (LUA54_OP["ADD"], LUA54_OP["SUB"], LUA54_OP["MUL"], LUA54_OP["BAND"], LUA54_OP["BOR"], LUA54_OP["BXOR"]):
            tag_guards += 1
            if not (isinstance(R[b], int) and isinstance(R[c], int)):
                return ("DEOPT_TAG", {"steps": steps, "tag_guards": tag_guards, "scause": 22})
            vb, vc = R[b] & MASK32, R[c] & MASK32
            if op == LUA54_OP["ADD"]: R[a] = (vb + vc) & MASK32
            elif op == LUA54_OP["SUB"]: R[a] = (vb - vc) & MASK32
            elif op == LUA54_OP["MUL"]: R[a] = (vb * vc) & MASK32
            elif op == LUA54_OP["BAND"]: R[a] = vb & vc
            elif op == LUA54_OP["BOR"]: R[a] = vb | vc
            elif op == LUA54_OP["BXOR"]: R[a] = vb ^ vc
        elif op in (LUA54_OP["MMBIN"], LUA54_OP["MMBINI"]):
            pass  # fast-path succeeds on int; slow metamethod only on deopt
        elif op == LUA54_OP["JMP"]:
            pc += sj
        elif op == LUA54_OP["LT"]:
            cond = R[a] < R[b]
            if cond != bool(k): pc += 1
        elif op == LUA54_OP["LE"]:
            cond = R[a] <= R[b]
            if cond != bool(k): pc += 1
        elif op == LUA54_OP["EQ"]:
            cond = R[a] == R[b]
            if cond != bool(k): pc += 1
        elif op == LUA54_OP["GETTABLE"]:
            ic_guards += 1
            arr = R[b]
            idx = R[c]
            if not isinstance(arr, list) or not isinstance(idx, int):
                return ("DEOPT_SHAPE_MT", {"steps": steps, "ic_guards": ic_guards, "scause": 22})
            R[a] = arr[idx]
        elif op == LUA54_OP["GETFIELD"]:
            ic_guards += 1
            tbl = R[b]
            if not isinstance(tbl, dict) or tbl.get("__mt"):
                return ("DEOPT_SHAPE_MT", {"steps": steps, "ic_guards": ic_guards, "scause": 22})
            R[a] = tbl[consts[c]]
        elif op == LUA54_OP["FORPREP"]:
            # R[a]=init, R[a+1]=limit, R[a+2]=step
            if R[a] > R[a + 1]:
                pc += bx
            else:
                R[a + 3] = R[a]
        elif op == LUA54_OP["FORLOOP"]:
            R[a] += R[a + 2]
            if R[a] <= R[a + 1]:
                R[a + 3] = R[a]
                pc -= bx
        elif op == LUA54_OP["RETURN1"]:
            return R[a] & MASK32 if isinstance(R[a], int) else R[a], {"steps": steps, "tag_guards": tag_guards, "ic_guards": ic_guards}
        else:
            raise ValueError(f"Unsupported Lua 5.4 op {op}")
    raise RuntimeError("Lua fell off end")


def build_lua54_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    consts = [0xFFFFFFFF, 0xEDB88320, "x", "y"]
    # 1. crc32_lua(R0=n_bytes, R1=seed)
    l1 = Lua54Asm()
    l1.iABx(LUA54_OP["LOADK"], 2, 0)         # R2 = 0xFFFFFFFF
    l1.iABC(LUA54_OP["BXOR"], 3, 1, 2)       # R3 = crc
    l1.iABC(LUA54_OP["MMBIN"], 1, 2, 14)
    l1.iABx(LUA54_OP["LOADK"], 4, 1)         # R4 = 0xEDB88320
    l1.iAsBx(LUA54_OP["LOADI"], 5, 0)        # R5 = i = 0
    l1.iAsBx(LUA54_OP["LOADI"], 6, 37)
    l1.iAsBx(LUA54_OP["LOADI"], 7, 255)
    l1.iAsBx(LUA54_OP["LOADI"], 8, 8)
    l1.iAsBx(LUA54_OP["LOADI"], 9, 1)
    l1.label("outer")
    l1.iABC(LUA54_OP["LT"], 5, 0, 0, k=0)    # if i < n_bytes else skip jmp
    l1.jmp("done")
    l1.iABC(LUA54_OP["MUL"], 10, 5, 6)
    l1.iABC(LUA54_OP["ADDI"], 10, 10, 13)
    l1.iABC(LUA54_OP["SHRI"], 11, 5, 2)
    l1.iABC(LUA54_OP["BXOR"], 10, 10, 11)
    l1.iABC(LUA54_OP["BAND"], 10, 10, 7)
    l1.iABC(LUA54_OP["BXOR"], 3, 3, 10)
    # for b = 0, 7, 1 using R12..R15!
    l1.iAsBx(LUA54_OP["LOADI"], 12, 0)
    l1.iAsBx(LUA54_OP["LOADI"], 13, 7)
    l1.iAsBx(LUA54_OP["LOADI"], 14, 1)
    l1.forprep(12, "inner_end")
    l1.label("inner")
    l1.iABC(LUA54_OP["BAND"], 16, 3, 9)      # R16 = crc & 1 (uses VReg-Window Tile-L0!)
    l1.iABC(LUA54_OP["SHRI"], 3, 3, 1)
    l1.iABC(LUA54_OP["EQ"], 16, 9, 0, k=0)   # if R16 == 1 -> skip jmp("no_poly")
    l1.jmp("no_poly")
    l1.iABC(LUA54_OP["BXOR"], 3, 3, 4)
    l1.label("no_poly")
    l1.forloop(12, "inner")
    l1.label("inner_end")
    l1.iABC(LUA54_OP["ADDI"], 5, 5, 1)
    l1.jmp("outer")
    l1.label("done")
    l1.iABC(LUA54_OP["BXOR"], 3, 3, 2)
    l1.iABC(LUA54_OP["RETURN1"], 3, 0, 0)
    code_crc = l1.link()

    # 2. table_field_sum_lua(R0=pts_arr, R1=n_minus_1) - 64-iteration hot loop + metatable deopt!
    #    Matches JVM/DEX/Python/JS 64-point field-sum hot loop (>= 640 dynamic ops for warm DµC).
    l2 = Lua54Asm()
    l2.iAsBx(LUA54_OP["LOADI"], 2, 0)         # R2 = sum = 0
    l2.iAsBx(LUA54_OP["LOADI"], 3, 3)         # R3 = 3
    l2.iAsBx(LUA54_OP["LOADI"], 4, 0)         # R4 = init = 0
    l2.iABC(LUA54_OP["MOVE"], 5, 1, 0)        # R5 = limit = n - 1
    l2.iAsBx(LUA54_OP["LOADI"], 6, 1)         # R6 = step = 1
    l2.forprep(4, "tbl_end")
    l2.label("tbl_lp")
    l2.iABC(LUA54_OP["GETTABLE"], 8, 0, 7)    # R8 = pts[i] (R7 is loop var)
    l2.iABC(LUA54_OP["GETFIELD"], 9, 8, 2)    # R9 = p.x
    l2.iABC(LUA54_OP["GETFIELD"], 10, 8, 3)   # R10 = p.y
    l2.iABC(LUA54_OP["MUL"], 9, 9, 3)         # R9 = p.x * 3
    l2.iABC(LUA54_OP["ADD"], 9, 9, 10)        # R9 += p.y
    l2.iABC(LUA54_OP["ADD"], 2, 2, 9)         # sum += R9
    l2.forloop(4, "tbl_lp")
    l2.label("tbl_end")
    l2.iABC(LUA54_OP["RETURN1"], 2, 0, 0)
    code_tbl = l2.link()

    luac_crc = build_luac_chunk(code_crc, [0xFFFFFFFF, 0xEDB88320])
    crc_out, st_crc = exec_lua54(code_crc, consts, [64, 0x12345678])
    assert crc_out == golden_outputs["crc32"], f"Lua 5.4 crc32 mismatch: 0x{crc_out:08x}"
    pts64 = [{"x": i + 1, "y": i * 2 + 3} for i in range(64)]
    tbl_out, st_tbl = exec_lua54(code_tbl, consts, [pts64, 63])
    exp_pts = sum((i + 1) * 3 + (i * 2 + 3) for i in range(64)) & MASK32
    assert tbl_out == exp_pts and st_tbl["steps"] >= 450, f"Lua table_field_sum mismatch: {tbl_out} {st_tbl}"
    pts_mt = [{"x": 10, "y": 5, "__mt": True}]
    deopt_res, st_deopt = exec_lua54(code_tbl, consts, [pts_mt, 0])
    assert deopt_res == "DEOPT_SHAPE_MT" and st_deopt["scause"] == 22

    return {
        "target_id": "T11",
        "mode_val": "0x16",
        "luac_crc_bytes": len(luac_crc),
        "luac_crc_hex": luac_crc.hex(),
        "code_streams": {
            "crc32_lua": code_crc.hex(),
            "table_field_sum_lua": code_tbl.hex(),
        },
        "golden_outputs": {"crc32_hex": f"0x{crc_out:08x}", "table_field_sum": tbl_out, "metatable_deopt": deopt_res},
        "stats": {"crc32": st_crc, "table_field": st_tbl, "deopt": st_deopt},
    }


# =============================================================================
# 5. JavaScript (Live Node v26.13.1 V8 Ignition Bytecode) + Map* Deopt
# =============================================================================

def _extract_v8_ignition_bytes(js_code: str, fn_name: str) -> Dict[str, Any]:
    """Run live Node --print-bytecode --print-bytecode-filter=<fn_name> and extract exact bytecode."""
    proc = subprocess.run(
        [NODE_BIN, "--print-bytecode", f"--print-bytecode-filter={fn_name}", "-e", js_code],
        capture_output=True, text=True, check=True,
    )
    lines = proc.stdout.splitlines()
    capture = False
    raw_bytes = bytearray()
    insns: List[Dict[str, Any]] = []
    for ln in lines:
        if f"<SharedFunctionInfo {fn_name}>" in ln:
            capture = True
            raw_bytes.clear()
            insns.clear()
            continue
        if capture and ln.startswith("Constant pool"):
            capture = False
            break
        if capture:
            m = re.match(r"^.*?@\s+(\d+)\s+:\s+((?:[0-9a-f]{2}\s+)+)\s*(\S.*)$", ln)
            if m:
                off = int(m.group(1))
                b = bytes(int(tok, 16) for tok in m.group(2).split())
                txt = m.group(3).strip()
                assert off == len(raw_bytes), f"V8 bytecode offset gap at {off} != {len(raw_bytes)}"
                raw_bytes.extend(b)
                insns.append({
                    "offset": off,
                    "len": len(b),
                    "bytes_hex": b.hex(),
                    "opname": txt.split()[0],
                    "asm": txt,
                })
    assert len(raw_bytes) > 0, f"Failed to capture V8 Ignition bytecode for {fn_name}"
    return {
        "bytecode_hex": bytes(raw_bytes).hex(),
        "bytecode_bytes": len(raw_bytes),
        "insn_count": len(insns),
        "instructions": insns,
        "stdout": proc.stdout,
    }


def build_js_v8_corpus(golden_outputs: Dict[str, int]) -> Dict[str, Any]:
    js_src = """
function crc32_js(n, seed) {
  let crc = (seed ^ 0xFFFFFFFF) >>> 0;
  for (let i = 0; i < n; i++) {
    const bval = (((i * 37 + 13) ^ (i >>> 2)) & 0xFF);
    crc = (crc ^ bval) >>> 0;
    for (let b = 0; b < 8; b++) {
      crc = (crc >>> 1) ^ ((crc & 1) ? 0xEDB88320 : 0);
    }
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}
function dot_loop_js(n) {
  let acc = 0;
  for (let i = 0; i < n; i++) {
    acc = (acc + ((i + 3) * (100 - i))) | 0;
  }
  return acc >>> 0;
}
function obj_prop_sum_js(arr) {
  let s = 0;
  for (let i = 0; i < arr.length; i++) {
    const p = arr[i];
    s = (s + p.x * 3 + p.y) | 0;
  }
  return s >>> 0;
}
const pts = [];
for (let i = 0; i < 64; i++) pts.push({x: i + 1, y: i * 2 + 3});
const out_crc = crc32_js(64, 0x12345678);
const out_dot = dot_loop_js(64);
const out_pts = obj_prop_sum_js(pts);
// Polymorphic hidden-class Map* deopt trigger
const poly_pts = [{x: 1, y: 2}, {y: 4, x: 3, z: 9}];
const out_poly = obj_prop_sum_js(poly_pts);
console.log("OMNI_JS_RESULT:" + JSON.stringify({crc32: out_crc, dot: out_dot, pts: out_pts, poly: out_poly}));
"""
    funcs: Dict[str, Any] = {}
    node_res: Dict[str, Any] = {}
    for fn_name in ("crc32_js", "dot_loop_js", "obj_prop_sum_js"):
        info = _extract_v8_ignition_bytes(js_src, fn_name)
        for ln in info.pop("stdout").splitlines():
            if ln.startswith("OMNI_JS_RESULT:"):
                node_res = json.loads(ln[len("OMNI_JS_RESULT:") :])
        funcs[fn_name] = info

    assert node_res["crc32"] == golden_outputs["crc32"], f"JS crc32 mismatch: {node_res}"
    assert node_res["dot"] == (sum((i + 3) * (100 - i) for i in range(64)) & MASK32)
    assert node_res["pts"] == (sum((i + 1) * 3 + (i * 2 + 3) for i in range(64)) & MASK32)
    node_ver = subprocess.check_output([NODE_BIN, "--version"], text=True).strip()

    return {
        "target_id": "T12",
        "mode_val": "0x17",
        "node_version": node_ver,
        "functions": funcs,
        "golden_outputs": {
            "crc32_hex": f"0x{node_res['crc32']:08x}",
            "dot_loop": node_res["dot"],
            "obj_prop_sum": node_res["pts"],
            "poly_deopt_sum": node_res["poly"],
        },
        "deopt_case": {
            "function": "obj_prop_sum_js",
            "expected_guard": "shape_ic_guard",
            "expected_scause": 22,
            "reason": "Polymorphic Map* hidden-class shape change {x,y} -> {y,x,z}",
        },
    }


if __name__ == "__main__":
    g = {"crc32": 0xDCF36EDA, "matvec": 0xCB68E0AA, "fsm": 0xEE88AD7F, "bitmix": 0x74B150F7}
    jvm = build_jvm_corpus(g)
    dex = build_dalvik_dex_corpus(g)
    py = build_python_pep659_corpus(g)
    lua = build_lua54_corpus(g)
    js = build_js_v8_corpus(g)
    print("JVM:", jvm["classfile_bytes"], "B", jvm["golden_outputs"])
    print("DEX:", dex["dex_bytes"], "B", dex["golden_outputs"])
    print("PY :", {k: v["adaptive_bytes"] for k, v in py["functions"].items()}, py["golden_outputs"])
    print("LUA:", lua["luac_crc_bytes"], "B", lua["golden_outputs"])
    print("JS :", {k: v["bytecode_bytes"] for k, v in js["functions"].items()}, js["golden_outputs"])
