#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build and validate standard W3C WebAssembly (.wasm) CoreMark 1.0 & Dhrystone 2.2
binaries from the EXACT unmodified vendor C sources used by MosaicRV native RV64
benchmarks, using Apple/LLVM `clang --target=wasm32 -mcpu=mvp -O2` and a
self-contained pure-Python WebAssembly multi-object linker.

Verifies:
  1) SHA-256 of every unmodified vendor C/H file against tests/benchmarks/vendor/*/source.json
  2) Live Node.js V8 WebAssembly.validate() & exact bit-for-bit match against
     tests/benchmarks/golden_spike.json:
       * CoreMark 1.0 (ITERATIONS=1, 2000B static, seeds 0,0,0x66): 0xe9f5e7141fd78e3a
       * Dhrystone 2.2 (NUMBER_OF_RUNS=200, 22 checks):             0x6b705f33111484ff
  3) Emits tests/benchmarks/wasm/{coremark_w3c.wasm, dhrystone_w3c.wasm, manifest.json}.
"""
from __future__ import annotations

import dataclasses
import hashlib
import json
import os
import pathlib
import struct
import subprocess
import sys
import tempfile
from collections import Counter

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
VENDOR_DIR = REPO_ROOT / "tests" / "benchmarks" / "vendor"
WASM_DIR = REPO_ROOT / "tests" / "benchmarks" / "wasm"
WASM_PORT_DIR = WASM_DIR / "port"
CLANG = os.environ.get("WASM_CLANG", "/usr/bin/clang")
NODE = os.environ.get("NODE_BIN", "node")

STACK_TOP = 0x4000       # 16 KiB C shadow stack: [0x0000 .. 0x3FFF]
DATA_START = 0x4040      # [0x4000 .. 0x403F] reserved for timing marker word
LINEAR_MEM_PAGES = 1     # 64 KiB linear memory (fits both CoreMark & Dhrystone)
LINEAR_MEM_BYTES = LINEAR_MEM_PAGES * 65536

EXPECTED_COREMARK_SIG = 0xE9F5E7141FD78E3A
EXPECTED_DHRYSTONE_SIG = 0x6B705F33111484FF

# LLVM WebAssembly Object File constants (tool-conventions/Linking.md)
WASM_SYM_BINDING_LOCAL = 0x02
WASM_SYM_UNDEFINED = 0x10
WASM_SYM_EXPLICIT_NAME = 0x40

SYMTAB_FUNCTION = 0
SYMTAB_DATA = 1
SYMTAB_GLOBAL = 2
SYMTAB_SECTION = 3
SYMTAB_EVENT = 4
SYMTAB_TABLE = 5

R_WASM_FUNCTION_INDEX_LEB = 0
R_WASM_TABLE_INDEX_SLEB = 1
R_WASM_TABLE_INDEX_I32 = 2
R_WASM_MEMORY_ADDR_LEB = 3
R_WASM_MEMORY_ADDR_SLEB = 4
R_WASM_MEMORY_ADDR_I32 = 5
R_WASM_TYPE_INDEX_LEB = 6
R_WASM_GLOBAL_INDEX_LEB = 7
R_WASM_FUNCTION_OFFSET_I32 = 8
R_WASM_SECTION_OFFSET_I32 = 9
R_WASM_EVENT_INDEX_LEB = 10
R_WASM_MEMORY_ADDR_REL_SLEB = 12
R_WASM_TABLE_INDEX_REL_SLEB = 13
R_WASM_GLOBAL_INDEX_I32 = 13
R_WASM_MEMORY_ADDR_LEB64 = 14
R_WASM_TABLE_NUMBER_LEB = 20

RELOC_HAS_ADDEND = {
    R_WASM_MEMORY_ADDR_LEB,
    R_WASM_MEMORY_ADDR_SLEB,
    R_WASM_MEMORY_ADDR_I32,
    R_WASM_FUNCTION_OFFSET_I32,
    R_WASM_SECTION_OFFSET_I32,
    R_WASM_MEMORY_ADDR_REL_SLEB,
    R_WASM_MEMORY_ADDR_LEB64,
    15, 16, 17, 22, 23, 24,
}


def sha256_bytes(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def sha256_file(p: pathlib.Path) -> str:
    return sha256_bytes(p.read_bytes())


class Reader:
    def __init__(self, data: bytes, pos: int = 0):
        self.data = data
        self.pos = pos

    def remaining(self) -> int:
        return len(self.data) - self.pos

    def read_u8(self) -> int:
        b = self.data[self.pos]
        self.pos += 1
        return b

    def read_bytes(self, n: int) -> bytes:
        out = self.data[self.pos : self.pos + n]
        self.pos += n
        return out

    def read_uleb(self) -> int:
        val = 0
        shift = 0
        while True:
            b = self.read_u8()
            val |= (b & 0x7F) << shift
            if not (b & 0x80):
                return val
            shift += 7

    def read_sleb(self) -> int:
        val = 0
        shift = 0
        while True:
            b = self.read_u8()
            val |= (b & 0x7F) << shift
            shift += 7
            if not (b & 0x80):
                if b & 0x40:
                    val -= 1 << shift
                return val

    def read_str(self) -> str:
        n = self.read_uleb()
        return self.read_bytes(n).decode("utf-8")


def write_uleb(v: int) -> bytes:
    assert v >= 0
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def write_sleb(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0):
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def write_uleb5(v: int) -> bytes:
    assert 0 <= v < (1 << 32), f"uleb5 out of range: {v}"
    out = bytearray(5)
    for i in range(4):
        out[i] = ((v >> (7 * i)) & 0x7F) | 0x80
    out[4] = (v >> 28) & 0x0F
    return bytes(out)


def write_sleb5(v: int) -> bytes:
    assert -(1 << 31) <= v < (1 << 31), f"sleb5 out of range: {v}"
    u = v & 0xFFFFFFFF
    out = bytearray(5)
    for i in range(4):
        out[i] = ((u >> (7 * i)) & 0x7F) | 0x80
    top = (u >> 28) & 0x0F
    if v < 0:
        top |= 0x70
    out[4] = top
    return bytes(out)


def make_section(sec_id: int, payload: bytes) -> bytes:
    return bytes([sec_id]) + write_uleb(len(payload)) + payload


@dataclasses.dataclass
class ObjSymbol:
    kind: int
    flags: int
    name: str
    index: int = -1       # func/global/table/section index
    seg_idx: int = -1     # data segment index
    seg_off: int = 0      # offset inside data segment
    size: int = 0


@dataclasses.dataclass
class WasmObject:
    path: str
    types: list[tuple[tuple[int, ...], tuple[int, ...]]]
    imp_funcs: list[tuple[str, str, int]]
    imp_globals: list[tuple[str, str, int, int]]
    imp_tables: list[tuple[str, str]]
    def_func_types: list[int]
    code_payload: bytearray
    code_bodies: list[tuple[int, int]]     # (start, end) in code_payload
    data_payload: bytearray
    data_segs: list[tuple[int, int]]       # (start, end) of raw bytes in data_payload
    seg_info: list[tuple[str, int, int]]   # (name, align_log2, flags)
    symbols: list[ObjSymbol]
    reloc_code: list[tuple[int, int, int, int]]  # (rtype, offset, sym_idx, addend)
    reloc_data: list[tuple[int, int, int, int]]


def parse_wasm_object(path: pathlib.Path) -> WasmObject:
    raw = path.read_bytes()
    if raw[:8] != b"\x00asm\x01\x00\x00\x00":
        raise RuntimeError(f"{path}: invalid wasm magic")
    r = Reader(raw, 8)

    types: list[tuple[tuple[int, ...], tuple[int, ...]]] = []
    imp_funcs: list[tuple[str, str, int]] = []
    imp_globals: list[tuple[str, str, int, int]] = []
    imp_tables: list[tuple[str, str]] = []
    def_func_types: list[int] = []
    code_payload = bytearray()
    code_bodies: list[tuple[int, int]] = []
    data_payload = bytearray()
    data_segs: list[tuple[int, int]] = []
    seg_info: list[tuple[str, int, int]] = []
    symbols: list[ObjSymbol] = []
    reloc_code: list[tuple[int, int, int, int]] = []
    reloc_data: list[tuple[int, int, int, int]] = []

    while r.remaining() > 0:
        sid = r.read_u8()
        slen = r.read_uleb()
        payload = r.read_bytes(slen)
        sr = Reader(payload)

        if sid == 1:  # Type
            n = sr.read_uleb()
            for _ in range(n):
                form = sr.read_u8()
                assert form == 0x60
                np = sr.read_uleb()
                params = tuple(sr.read_u8() for _ in range(np))
                nr = sr.read_uleb()
                results = tuple(sr.read_u8() for _ in range(nr))
                types.append((params, results))

        elif sid == 2:  # Import
            n = sr.read_uleb()
            for _ in range(n):
                mod = sr.read_str()
                name = sr.read_str()
                kind = sr.read_u8()
                if kind == 0:  # func
                    tidx = sr.read_uleb()
                    imp_funcs.append((mod, name, tidx))
                elif kind == 1:  # table
                    _etype = sr.read_u8()
                    flags = sr.read_uleb()
                    _mn = sr.read_uleb()
                    if flags & 1:
                        _mx = sr.read_uleb()
                    imp_tables.append((mod, name))
                elif kind == 2:  # memory
                    flags = sr.read_uleb()
                    _mn = sr.read_uleb()
                    if flags & 1:
                        _mx = sr.read_uleb()
                elif kind == 3:  # global
                    vtype = sr.read_u8()
                    mut = sr.read_u8()
                    imp_globals.append((mod, name, vtype, mut))
                else:
                    raise RuntimeError(f"{path}: unsupported import kind {kind}")

        elif sid == 3:  # Function
            n = sr.read_uleb()
            def_func_types = [sr.read_uleb() for _ in range(n)]

        elif sid == 10:  # Code
            code_payload = bytearray(payload)
            n = sr.read_uleb()
            for _ in range(n):
                blen = sr.read_uleb()
                bstart = sr.pos
                bend = bstart + blen
                code_bodies.append((bstart, bend))
                sr.pos = bend

        elif sid == 11:  # Data
            data_payload = bytearray(payload)
            n = sr.read_uleb()
            for _ in range(n):
                flags = sr.read_uleb()
                if flags == 0:
                    # init expr (usually i32.const offset; end)
                    while True:
                        op = sr.read_u8()
                        if op == 0x41:
                            _ = sr.read_sleb()
                        elif op == 0x0B:
                            break
                        else:
                            raise RuntimeError(f"{path}: unexpected data init op {op:#x}")
                else:
                    raise RuntimeError(f"{path}: unsupported data seg flags {flags}")
                dlen = sr.read_uleb()
                dstart = sr.pos
                dend = dstart + dlen
                data_segs.append((dstart, dend))
                sr.pos = dend

        elif sid == 0:  # Custom
            cname = sr.read_str()
            if cname == "linking":
                ver = sr.read_uleb()
                assert ver == 2, f"Expected linking v2, got {ver}"
                while sr.remaining() > 0:
                    sub_id = sr.read_u8()
                    sub_len = sr.read_uleb()
                    sub_r = Reader(sr.read_bytes(sub_len))
                    if sub_id == 5:  # WASM_SEGMENT_INFO
                        cnt = sub_r.read_uleb()
                        for _ in range(cnt):
                            sname = sub_r.read_str()
                            align_log2 = sub_r.read_uleb()
                            sflags = sub_r.read_uleb()
                            seg_info.append((sname, align_log2, sflags))
                    elif sub_id == 8:  # WASM_SYMBOL_TABLE
                        cnt = sub_r.read_uleb()
                        for _ in range(cnt):
                            kind = sub_r.read_u8()
                            flags = sub_r.read_uleb()
                            is_undef = bool(flags & WASM_SYM_UNDEFINED)
                            has_exp_name = bool(flags & WASM_SYM_EXPLICIT_NAME)
                            if kind in (SYMTAB_FUNCTION, SYMTAB_GLOBAL, SYMTAB_EVENT, SYMTAB_TABLE):
                                idx = sub_r.read_uleb()
                                if (not is_undef) or has_exp_name:
                                    sname = sub_r.read_str()
                                else:
                                    if kind == SYMTAB_FUNCTION:
                                        sname = imp_funcs[idx][1]
                                    elif kind == SYMTAB_GLOBAL:
                                        sname = imp_globals[idx][1]
                                    elif kind == SYMTAB_TABLE:
                                        sname = imp_tables[idx][1]
                                    else:
                                        sname = ""
                                symbols.append(ObjSymbol(kind=kind, flags=flags, name=sname, index=idx))
                            elif kind == SYMTAB_DATA:
                                sname = sub_r.read_str()
                                if not is_undef:
                                    sidx = sub_r.read_uleb()
                                    soff = sub_r.read_uleb()
                                    ssize = sub_r.read_uleb()
                                    symbols.append(ObjSymbol(kind=kind, flags=flags, name=sname,
                                                             seg_idx=sidx, seg_off=soff, size=ssize))
                                else:
                                    symbols.append(ObjSymbol(kind=kind, flags=flags, name=sname))
                            elif kind == SYMTAB_SECTION:
                                sec_idx = sub_r.read_uleb()
                                symbols.append(ObjSymbol(kind=kind, flags=flags, name="", index=sec_idx))
                            else:
                                raise RuntimeError(f"{path}: unsupported sym kind {kind}")
            elif cname in ("reloc.CODE", "reloc.DATA"):
                _target_sec = sr.read_uleb()
                rcnt = sr.read_uleb()
                target = reloc_code if cname == "reloc.CODE" else reloc_data
                for _ in range(rcnt):
                    rtype = sr.read_u8()
                    roff = sr.read_uleb()
                    rsym = sr.read_uleb()
                    addend = sr.read_sleb() if rtype in RELOC_HAS_ADDEND else 0
                    target.append((rtype, roff, rsym, addend))

    return WasmObject(
        path=str(path),
        types=types,
        imp_funcs=imp_funcs,
        imp_globals=imp_globals,
        imp_tables=imp_tables,
        def_func_types=def_func_types,
        code_payload=code_payload,
        code_bodies=code_bodies,
        data_payload=data_payload,
        data_segs=data_segs,
        seg_info=seg_info,
        symbols=symbols,
        reloc_code=reloc_code,
        reloc_data=reloc_data,
    )


def link_wasm_objects(obj_paths: list[pathlib.Path], exports: list[str]) -> bytes:
    objs = [parse_wasm_object(p) for p in obj_paths]

    # 1. Deduplicate types globally
    global_types: list[tuple[tuple[int, ...], tuple[int, ...]]] = []
    type_to_idx: dict[tuple[tuple[int, ...], tuple[int, ...]], int] = {}
    obj_type_maps: list[list[int]] = []
    for o in objs:
        tmap = []
        for t in o.types:
            if t not in type_to_idx:
                type_to_idx[t] = len(global_types)
                global_types.append(t)
            tmap.append(type_to_idx[t])
        obj_type_maps.append(tmap)

    # 2. Assign global function indices to all defined functions
    #    and global linear-memory addresses to all data segments
    func_type_indices: list[int] = []
    obj_def_func_base: list[int] = []
    global_func_defs: dict[str, int] = {}
    global_data_defs: dict[str, int] = {}
    obj_seg_addrs: list[list[int]] = []

    mem_cursor = DATA_START
    for oi, o in enumerate(objs):
        base = len(func_type_indices)
        obj_def_func_base.append(base)
        for lt in o.def_func_types:
            func_type_indices.append(obj_type_maps[oi][lt])

        saddrs: list[int] = []
        for si, (dstart, dend) in enumerate(o.data_segs):
            dlen = dend - dstart
            align_log2 = o.seg_info[si][1] if si < len(o.seg_info) else 0
            align = 1 << align_log2
            mem_cursor = (mem_cursor + align - 1) & ~(align - 1)
            saddrs.append(mem_cursor)
            mem_cursor += dlen
        obj_seg_addrs.append(saddrs)

        n_imp_fn = len(o.imp_funcs)
        for sym in o.symbols:
            is_undef = bool(sym.flags & WASM_SYM_UNDEFINED)
            is_local = bool(sym.flags & WASM_SYM_BINDING_LOCAL)
            if is_undef:
                continue
            if sym.kind == SYMTAB_FUNCTION:
                gidx = base + (sym.index - n_imp_fn)
                if not is_local:
                    if sym.name in global_func_defs:
                        raise RuntimeError(f"Duplicate global func symbol: {sym.name}")
                    global_func_defs[sym.name] = gidx
            elif sym.kind == SYMTAB_DATA:
                addr = saddrs[sym.seg_idx] + sym.seg_off
                if not is_local:
                    if sym.name in global_data_defs:
                        raise RuntimeError(f"Duplicate global data symbol: {sym.name}")
                    global_data_defs[sym.name] = addr

    if mem_cursor > LINEAR_MEM_BYTES:
        raise RuntimeError(
            f"Static data exceeds 1 Wasm page ({LINEAR_MEM_BYTES} B): end=0x{mem_cursor:x}"
        )

    # 3. Indirect function table slots (slot 0 = null sentinel; slots 1..M = target funcs)
    table_funcs: list[int] = []
    func_to_table_slot: dict[int, int] = {}

    def get_table_slot(gfunc_idx: int) -> int:
        if gfunc_idx not in func_to_table_slot:
            slot = len(table_funcs) + 1
            table_funcs.append(gfunc_idx)
            func_to_table_slot[gfunc_idx] = slot
        return func_to_table_slot[gfunc_idx]

    def resolve_func_sym(oi: int, sym: ObjSymbol) -> int:
        o = objs[oi]
        if not (sym.flags & WASM_SYM_UNDEFINED):
            return obj_def_func_base[oi] + (sym.index - len(o.imp_funcs))
        if sym.name not in global_func_defs:
            raise RuntimeError(f"{o.path}: unresolved function symbol '{sym.name}'")
        return global_func_defs[sym.name]

    def resolve_data_sym(oi: int, sym: ObjSymbol) -> int:
        if not (sym.flags & WASM_SYM_UNDEFINED):
            return obj_seg_addrs[oi][sym.seg_idx] + sym.seg_off
        if sym.name not in global_data_defs:
            raise RuntimeError(f"{objs[oi].path}: unresolved data symbol '{sym.name}'")
        return global_data_defs[sym.name]

    def apply_relocs(oi: int, buf: bytearray, relocs: list[tuple[int, int, int, int]]) -> None:
        o = objs[oi]
        for rtype, roff, rsym, addend in relocs:
            if rtype == R_WASM_TYPE_INDEX_LEB:
                gtype = obj_type_maps[oi][rsym]
                buf[roff : roff + 5] = write_uleb5(gtype)
                continue
            sym = o.symbols[rsym]
            if rtype == R_WASM_FUNCTION_INDEX_LEB:
                gfunc = resolve_func_sym(oi, sym)
                buf[roff : roff + 5] = write_uleb5(gfunc)
            elif rtype == R_WASM_TABLE_INDEX_SLEB:
                gfunc = resolve_func_sym(oi, sym)
                slot = get_table_slot(gfunc)
                buf[roff : roff + 5] = write_sleb5(slot)
            elif rtype == R_WASM_TABLE_INDEX_I32:
                gfunc = resolve_func_sym(oi, sym)
                slot = get_table_slot(gfunc)
                buf[roff : roff + 4] = struct.pack("<I", slot)
            elif rtype == R_WASM_MEMORY_ADDR_LEB:
                addr = resolve_data_sym(oi, sym) + addend
                buf[roff : roff + 5] = write_uleb5(addr)
            elif rtype == R_WASM_MEMORY_ADDR_SLEB:
                addr = resolve_data_sym(oi, sym) + addend
                buf[roff : roff + 5] = write_sleb5(addr)
            elif rtype == R_WASM_MEMORY_ADDR_I32:
                addr = (resolve_data_sym(oi, sym) + addend) & 0xFFFFFFFF
                buf[roff : roff + 4] = struct.pack("<I", addr)
            elif rtype == R_WASM_GLOBAL_INDEX_LEB:
                if sym.name != "__stack_pointer":
                    raise RuntimeError(f"{o.path}: unsupported global symbol '{sym.name}'")
                buf[roff : roff + 5] = write_uleb5(0)
            elif rtype == R_WASM_TABLE_NUMBER_LEB:
                buf[roff : roff + 5] = write_uleb5(0)
            else:
                raise RuntimeError(
                    f"{o.path}: unsupported reloc type {rtype} at offset {roff} sym={sym}"
                )

    for oi, o in enumerate(objs):
        apply_relocs(oi, o.code_payload, o.reloc_code)
        apply_relocs(oi, o.data_payload, o.reloc_data)

    # 4. Emit clean standard W3C WebAssembly binary
    out = bytearray(b"\x00asm\x01\x00\x00\x00")

    # Section 1: Type
    sec1 = bytearray(write_uleb(len(global_types)))
    for params, results in global_types:
        sec1.append(0x60)
        sec1 += write_uleb(len(params)) + bytes(params)
        sec1 += write_uleb(len(results)) + bytes(results)
    out += make_section(1, bytes(sec1))

    # Section 3: Function
    sec3 = bytearray(write_uleb(len(func_type_indices)))
    for tidx in func_type_indices:
        sec3 += write_uleb(tidx)
    out += make_section(3, bytes(sec3))

    # Section 4: Table (emit if any object imports __indirect_function_table or populates slots)
    needs_table = bool(table_funcs) or any(bool(o.imp_tables) for o in objs)
    if needs_table:
        tbl_size = len(table_funcs) + 1
        sec4 = bytearray(write_uleb(1))
        sec4.append(0x70)  # funcref
        sec4.append(0x01)  # has max
        sec4 += write_uleb(tbl_size) + write_uleb(tbl_size)
        out += make_section(4, bytes(sec4))

    # Section 5: Memory (1 page = 64 KiB, fixed)
    sec5 = write_uleb(1) + bytes([0x01]) + write_uleb(LINEAR_MEM_PAGES) + write_uleb(LINEAR_MEM_PAGES)
    out += make_section(5, sec5)

    # Section 6: Global (global 0: mutable i32 __stack_pointer = STACK_TOP)
    sec6 = (
        write_uleb(1)
        + bytes([0x7F, 0x01, 0x41])
        + write_sleb(STACK_TOP)
        + bytes([0x0B])
    )
    out += make_section(6, sec6)

    # Section 7: Export ("memory" + requested function exports)
    exp_entries: list[tuple[str, int, int]] = [("memory", 2, 0)]
    for ename in exports:
        if ename not in global_func_defs:
            raise RuntimeError(f"Requested export '{ename}' not found in linked objects")
        exp_entries.append((ename, 0, global_func_defs[ename]))
    sec7 = bytearray(write_uleb(len(exp_entries)))
    for ename, ekind, eidx in exp_entries:
        eb = ename.encode("utf-8")
        sec7 += write_uleb(len(eb)) + eb + bytes([ekind]) + write_uleb(eidx)
    out += make_section(7, bytes(sec7))

    # Section 9: Element (populate indirect table slots 1..M)
    if table_funcs:
        sec9 = bytearray(write_uleb(1))
        sec9 += write_uleb(0)  # active, table 0
        sec9 += bytes([0x41]) + write_sleb(1) + bytes([0x0B])  # offset = 1
        sec9 += write_uleb(len(table_funcs))
        for gf in table_funcs:
            sec9 += write_uleb(gf)
        out += make_section(9, bytes(sec9))

    # Section 10: Code
    all_bodies: list[bytes] = []
    for o in objs:
        for bstart, bend in o.code_bodies:
            all_bodies.append(bytes(o.code_payload[bstart:bend]))
    sec10 = bytearray(write_uleb(len(all_bodies)))
    for body in all_bodies:
        sec10 += write_uleb(len(body)) + body
    out += make_section(10, bytes(sec10))

    # Section 11: Data (emit non-empty active data segments; omit all-zero .bss)
    active_segs: list[tuple[int, bytes]] = []
    for oi, o in enumerate(objs):
        for si, (dstart, dend) in enumerate(o.data_segs):
            chunk = bytes(o.data_payload[dstart:dend])
            if chunk and any(b != 0 for b in chunk):
                active_segs.append((obj_seg_addrs[oi][si], chunk))
    if active_segs:
        sec11 = bytearray(write_uleb(len(active_segs)))
        for addr, chunk in active_segs:
            sec11 += write_uleb(0)  # active, mem 0
            sec11 += bytes([0x41]) + write_sleb(addr) + bytes([0x0B])
            sec11 += write_uleb(len(chunk)) + chunk
        out += make_section(11, bytes(sec11))

    return bytes(out)


def analyze_wasm_opcodes(wasm_bytes: bytes) -> dict:
    """Parse a standalone MVP .wasm binary and return static function/opcode metrics."""
    r = Reader(wasm_bytes, 8)
    n_funcs = 0
    total_code_bytes = 0
    total_data_bytes = 0
    table_entries = 0
    op_hist: Counter[int] = Counter()

    while r.remaining() > 0:
        sid = r.read_u8()
        slen = r.read_uleb()
        payload = r.read_bytes(slen)
        sr = Reader(payload)
        if sid == 3:
            n_funcs = sr.read_uleb()
        elif sid == 9:
            cnt = sr.read_uleb()
            for _ in range(cnt):
                _ = sr.read_uleb()
                while sr.read_u8() != 0x0B:
                    pass
                nf = sr.read_uleb()
                table_entries += nf
                for _ in range(nf):
                    _ = sr.read_uleb()
        elif sid == 11:
            cnt = sr.read_uleb()
            for _ in range(cnt):
                _ = sr.read_uleb()
                while True:
                    op = sr.read_u8()
                    if op == 0x41:
                        _ = sr.read_sleb()
                    elif op == 0x0B:
                        break
                dlen = sr.read_uleb()
                total_data_bytes += dlen
                sr.pos += dlen
        elif sid == 10:
            nf = sr.read_uleb()
            for _ in range(nf):
                blen = sr.read_uleb()
                total_code_bytes += blen
                br = Reader(sr.read_bytes(blen))
                nloc_decl = br.read_uleb()
                for _ in range(nloc_decl):
                    _ = br.read_uleb()
                    _ = br.read_u8()
                while br.remaining() > 0:
                    op = br.read_u8()
                    op_hist[op] += 1
                    if op in (0x02, 0x03, 0x04):
                        _ = br.read_sleb()
                    elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24):
                        _ = br.read_uleb()
                    elif op == 0x0E:
                        nt = br.read_uleb()
                        for _ in range(nt + 1):
                            _ = br.read_uleb()
                    elif op == 0x11:
                        _ = br.read_uleb()
                        _ = br.read_uleb()
                    elif 0x28 <= op <= 0x3E:
                        _ = br.read_uleb()
                        _ = br.read_uleb()
                    elif op in (0x3F, 0x40):
                        _ = br.read_u8()
                    elif op in (0x41, 0x42):
                        _ = br.read_sleb()
                    elif op == 0x43:
                        br.pos += 4
                    elif op == 0x44:
                        br.pos += 8
                    elif op in (0xFC, 0xFD, 0xFE):
                        sub = br.read_uleb()
                        op_hist[(op << 16) | sub] += 1

    return {
        "wasm_bytes": len(wasm_bytes),
        "n_functions": n_funcs,
        "table_entries": table_entries,
        "code_bytes": total_code_bytes,
        "active_data_bytes": total_data_bytes,
        "static_op_count": sum(op_hist.values()),
        "distinct_opcodes": len(op_hist),
        "opcodes_hex": sorted(f"0x{k:02x}" for k in op_hist.keys()),
    }


def verify_vendors() -> dict[str, dict[str, str]]:
    verified: dict[str, dict[str, str]] = {}
    for suite in ("coremark", "dhrystone"):
        sdir = VENDOR_DIR / suite
        meta = json.loads((sdir / "source.json").read_text(encoding="utf-8"))
        unmod = meta["unmodified_files"]
        verified[suite] = {}
        for rel, exp in sorted(unmod.items()):
            act = sha256_file(sdir / rel)
            if act != exp:
                raise RuntimeError(f"Vendor SHA-256 mismatch: {sdir / rel}")
            verified[suite][rel] = act
    return verified


def verify_node_v8(coremark_wasm: pathlib.Path, dhrystone_wasm: pathlib.Path) -> dict:
    js = r"""
const fs = require('fs');
const { performance } = require('perf_hooks');

const cmBytes = fs.readFileSync(process.argv[1]);
const dhBytes = fs.readFileSync(process.argv[2]);

if (!WebAssembly.validate(cmBytes)) throw new Error('CoreMark W3C validate failed');
if (!WebAssembly.validate(dhBytes)) throw new Error('Dhrystone W3C validate failed');

// Cold instantiation + run timing
const t0 = performance.now();
const cmMod = new WebAssembly.Module(cmBytes);
const cmInst = new WebAssembly.Instance(cmMod);
const t1 = performance.now();
const cmFull = BigInt.asUintN(64, cmInst.exports.run_coremark());
const t2 = performance.now();
const seedcrc = cmInst.exports.coremark_setup() >>> 0;
const t3 = performance.now();
const cmTimed = BigInt.asUintN(64, cmInst.exports.coremark_timed());
const t4 = performance.now();

// Warm average (200 iterations of CoreMark timed kernel)
const WARM_CM = 200;
const t5 = performance.now();
for (let i = 0; i < WARM_CM; i++) {
  const s = BigInt.asUintN(64, cmInst.exports.coremark_timed());
  if (s !== cmTimed) throw new Error('Warm CoreMark mismatch');
}
const t6 = performance.now();

const d0 = performance.now();
const dhMod = new WebAssembly.Module(dhBytes);
const dhInst = new WebAssembly.Instance(dhMod);
const d1 = performance.now();
const dhOne = BigInt.asUintN(64, dhInst.exports.run_dhrystone_n(1));
const dhFull = BigInt.asUintN(64, dhInst.exports.run_dhrystone());
const d2 = performance.now();

// Warm average (200 calls of 200-run Dhrystone = 40,000 runs)
const WARM_DH = 200;
const d3 = performance.now();
for (let i = 0; i < WARM_DH; i++) {
  const h = BigInt.asUintN(64, dhInst.exports.run_dhrystone());
  if (h !== dhFull) throw new Error('Warm Dhrystone mismatch');
}
const d4 = performance.now();

console.log(JSON.stringify({
  node_version: process.version,
  v8_version: process.versions.v8,
  coremark: {
    valid_w3c: true,
    full_sig_hex: '0x' + cmFull.toString(16).padStart(16, '0'),
    seedcrc_hex: '0x' + seedcrc.toString(16).padStart(4, '0'),
    timed_sig_hex: '0x' + cmTimed.toString(16).padStart(16, '0'),
    cold_instantiate_ms: +(t1 - t0).toFixed(4),
    cold_full_ms: +(t2 - t1).toFixed(4),
    cold_timed_ms: +(t4 - t3).toFixed(4),
    warm_timed_us: +(((t6 - t5) * 1000.0) / WARM_CM).toFixed(3),
  },
  dhrystone: {
    valid_w3c: true,
    one_run_sig_hex: '0x' + dhOne.toString(16).padStart(16, '0'),
    full_sig_hex: '0x' + dhFull.toString(16).padStart(16, '0'),
    cold_instantiate_ms: +(d1 - d0).toFixed(4),
    cold_full_ms: +(d2 - d1).toFixed(4),
    warm_200runs_us: +(((d4 - d3) * 1000.0) / WARM_DH).toFixed(3),
  }
}, null, 2));
"""
    proc = subprocess.run(
        [NODE, "-e", js, str(coremark_wasm), str(dhrystone_wasm)],
        capture_output=True,
        text=True,
        check=True,
    )
    res = json.loads(proc.stdout)
    cm_sig = int(res["coremark"]["full_sig_hex"], 16)
    cm_tsig = int(res["coremark"]["timed_sig_hex"], 16)
    dh_sig = int(res["dhrystone"]["full_sig_hex"], 16)
    if cm_sig != EXPECTED_COREMARK_SIG or cm_tsig != EXPECTED_COREMARK_SIG:
        raise RuntimeError(f"CoreMark V8 signature mismatch: {res['coremark']}")
    if dh_sig != EXPECTED_DHRYSTONE_SIG or int(res["dhrystone"]["one_run_sig_hex"], 16) == 0:
        raise RuntimeError(f"Dhrystone V8 signature mismatch: {res['dhrystone']}")
    return res


def main() -> int:
    verified_vendor = verify_vendors()
    clang_ver = subprocess.run(
        [CLANG, "--version"], capture_output=True, text=True, check=True
    ).stdout.splitlines()[0].strip()

    WASM_DIR.mkdir(parents=True, exist_ok=True)
    cm_vendor = VENDOR_DIR / "coremark"
    dh_vendor = VENDOR_DIR / "dhrystone"

    common_flags = [
        "--target=wasm32",
        "-mcpu=mvp",
        "-O2",
        "-ffreestanding",
        "-fno-builtin",
        "-nostdlib",
        "-Wall",
    ]

    with tempfile.TemporaryDirectory(prefix="mosaic_wasm_std_") as td:
        tdir = pathlib.Path(td)

        # 1) Compile & link CoreMark 1.0 (unmodified vendor C + Wasm port)
        cm_units = [
            (WASM_PORT_DIR / "core_portme_wasm.c", ["-DITERATIONS=1"]),
            (cm_vendor / "core_list_join.c", ["-DITERATIONS=1"]),
            (cm_vendor / "core_main.c", ["-DITERATIONS=1", "-Dmain=coremark_orig_main"]),
            (cm_vendor / "core_matrix.c", ["-DITERATIONS=1"]),
            (cm_vendor / "core_state.c", ["-DITERATIONS=1"]),
            (cm_vendor / "core_util.c", ["-DITERATIONS=1"]),
        ]
        cm_objs: list[pathlib.Path] = []
        for idx, (src, extra) in enumerate(cm_units):
            obj = tdir / f"cm_{idx:02d}_{src.stem}.o"
            cmd = (
                [CLANG]
                + common_flags
                + [f"-I{WASM_PORT_DIR}", f"-I{cm_vendor}", "-Wno-macro-redefined"]
                + extra
                + ["-c", str(src), "-o", str(obj)]
            )
            subprocess.run(cmd, check=True)
            cm_objs.append(obj)

        cm_wasm_bytes = link_wasm_objects(
            cm_objs,
            exports=["run_coremark", "coremark_setup", "coremark_timed", "get_coremark_crcs"],
        )
        cm_wasm_path = WASM_DIR / "coremark_w3c.wasm"
        cm_wasm_path.write_bytes(cm_wasm_bytes)

        # 2) Compile & link Dhrystone 2.2 (unmodified vendor C + Wasm port)
        # Note: -fno-inline matches dhrystone.c's `#pragma GCC optimize ("no-inline")`
        # so Clang obeys Dhrystone's no-procedure-merging ground rule identically to GCC.
        dh_warn_quiet = [
            "-Wno-unknown-pragmas",
            "-Wno-deprecated-non-prototype",
            "-Wno-return-type",
            "-Wno-implicit-int",
            "-Wno-implicit-function-declaration",
            "-Wno-return-mismatch",
            "-fno-inline",
        ]
        dh_units = [
            (WASM_PORT_DIR / "dhry_port_wasm.c", ["-DTIME"]),
            (dh_vendor / "dhrystone.c", ["-std=gnu89", "-DTIME"] + dh_warn_quiet),
            (
                dh_vendor / "dhrystone_main.c",
                ["-std=gnu89", "-DTIME", "-Dmain=dhrystone_main"] + dh_warn_quiet,
            ),
        ]
        dh_objs: list[pathlib.Path] = []
        for idx, (src, extra) in enumerate(dh_units):
            obj = tdir / f"dh_{idx:02d}_{src.stem}.o"
            cmd = (
                [CLANG]
                + common_flags
                + [f"-I{WASM_PORT_DIR}", f"-I{dh_vendor}"]
                + extra
                + ["-c", str(src), "-o", str(obj)]
            )
            subprocess.run(cmd, check=True)
            dh_objs.append(obj)

        dh_wasm_bytes = link_wasm_objects(
            dh_objs,
            exports=["run_dhrystone", "run_dhrystone_n"],
        )
        dh_wasm_path = WASM_DIR / "dhrystone_w3c.wasm"
        dh_wasm_path.write_bytes(dh_wasm_bytes)

    # 3) Live Node.js V8 golden validation & opcode analysis
    v8_res = verify_node_v8(cm_wasm_path, dh_wasm_path)
    cm_stats = analyze_wasm_opcodes(cm_wasm_bytes)
    dh_stats = analyze_wasm_opcodes(dh_wasm_bytes)

    manifest = {
        "schema_version": 1,
        "compiler": clang_ver,
        "flags": common_flags,
        "linear_memory_pages": LINEAR_MEM_PAGES,
        "stack_top": f"0x{STACK_TOP:04x}",
        "marker_addr": "0x4000",
        "vendor_sha256": verified_vendor,
        "binaries": {
            "coremark_w3c": {
                "path": "tests/benchmarks/wasm/coremark_w3c.wasm",
                "sha256": sha256_bytes(cm_wasm_bytes),
                "expected_spike_matched_sig": f"0x{EXPECTED_COREMARK_SIG:016x}",
                "stats": cm_stats,
                "node_v8": v8_res["coremark"],
            },
            "dhrystone_w3c": {
                "path": "tests/benchmarks/wasm/dhrystone_w3c.wasm",
                "sha256": sha256_bytes(dh_wasm_bytes),
                "expected_spike_matched_sig": f"0x{EXPECTED_DHRYSTONE_SIG:016x}",
                "stats": dh_stats,
                "node_v8": v8_res["dhrystone"],
            },
        },
        "node_v8_runtime": {
            "node_version": v8_res["node_version"],
            "v8_version": v8_res["v8_version"],
        },
    }
    manifest_path = WASM_DIR / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    print("=== Standard W3C WebAssembly Benchmarks Built & Node.js V8 Golden Verified ===")
    print(f"Compiler : {clang_ver}")
    print(f"Oracle   : Node.js {v8_res['node_version']} (V8 {v8_res['v8_version']})")
    print(
        f"CoreMark : {cm_wasm_path.relative_to(REPO_ROOT)} ({len(cm_wasm_bytes)} B, "
        f"{cm_stats['n_functions']} funcs, {cm_stats['distinct_opcodes']} distinct ops, "
        f"table={cm_stats['table_entries']}, sig={v8_res['coremark']['timed_sig_hex']} PASS, "
        f"V8 warm={v8_res['coremark']['warm_timed_us']} us)"
    )
    print(
        f"Dhrystone: {dh_wasm_path.relative_to(REPO_ROOT)} ({len(dh_wasm_bytes)} B, "
        f"{dh_stats['n_functions']} funcs, {dh_stats['distinct_opcodes']} distinct ops, "
        f"table={dh_stats['table_entries']}, sig={v8_res['dhrystone']['full_sig_hex']} PASS, "
        f"V8 warm={v8_res['dhrystone']['warm_200runs_us']} us)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
