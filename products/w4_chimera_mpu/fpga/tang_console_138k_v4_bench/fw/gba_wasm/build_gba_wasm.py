#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compile, link, validate, V8-verify, and package gba_emu.wasm for Chimera-Nano.

Builds a standalone W3C WebAssembly 1.0 (MVP integer-only) Game Boy Advance
emulator from `gba_emu.c` using Apple `/usr/bin/clang --target=wasm32 -mcpu=mvp -O2`
and a pure-Python Wasm object linker, enforces all Chimera-Nano hardware limits,
verifies unmodified vendored `jsmolka/gba-tests` ROMs (`thumb.gba`, `hello.gba`)
in Node.js V8, prints an ASCII preview of the rendered 128x142 RGB565 framebuffers,
and emits `gba_payloads.h`.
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

GBA_DIR = pathlib.Path(__file__).resolve().parent
SRC_C = GBA_DIR / "gba_emu.c"
OUT_WASM = GBA_DIR / "gba_emu.wasm"
OUT_HDR = GBA_DIR / "gba_payloads.h"
ROM_THUMB = GBA_DIR / "roms" / "thumb" / "thumb.gba"
ROM_HELLO = GBA_DIR / "roms" / "ppu" / "hello.gba"

CLANG = os.environ.get("WASM_CLANG", "/usr/bin/clang")
NODE = os.environ.get("NODE_BIN", "node")

# Fixed 4-page (256 KiB) Chimera-Nano Linear Memory Map
LINEAR_MEM_PAGES = 4
LINEAR_MEM_BYTES = LINEAR_MEM_PAGES * 65536  # 0x40000
STACK_TOP = 0x04000
TELEM_OFF = 0x04000
DATA_START = 0x04040
DATA_LIMIT = 0x08000  # GBA IWRAM starts at 0x08000
ROM_OFF = 0x30000
FB_OFF = 0x34000
FB_W = 128
FB_H = 142
FB_LEN = FB_W * FB_H * 2  # 36,352 bytes (0x8E00)

# Chimera-Nano Hardware Constraints
MAX_WASM_BYTES = 24 * 1024  # 24 KiB BootROM budget
MAX_FUNCS = 64
MAX_LOCALS_PER_FUNC = 31
MAX_GLOBALS = 8
MAX_CALL_DEPTH = 14
MAX_TABLE_ENTRIES = 64

# Strict Chimera-Nano MVP Integer-Only Opcode Allowlist (no floats, no 0xFC/0xFD/0xFE)
ALLOWED_OPCODES = (
    {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x1A, 0x1B}
    | set(range(0x20, 0x25))
    | {0x28, 0x29, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35,
       0x36, 0x37, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E}
    | {0x3F, 0x40, 0x41, 0x42}
    | set(range(0x45, 0x5B))
    | set(range(0x67, 0x79))
    | set(range(0x7C, 0x89))
    | {0xA7, 0xAC, 0xAD, 0xC0, 0xC1}
)

# LLVM WebAssembly Object File constants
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
    assert 0 <= v < (1 << 32)
    out = bytearray(5)
    for i in range(4):
        out[i] = ((v >> (7 * i)) & 0x7F) | 0x80
    out[4] = (v >> 28) & 0x0F
    return bytes(out)


def write_sleb5(v: int) -> bytes:
    assert -(1 << 31) <= v < (1 << 31)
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
    index: int = -1
    seg_idx: int = -1
    seg_off: int = 0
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
    code_bodies: list[tuple[int, int]]
    data_payload: bytearray
    data_segs: list[tuple[int, int]]
    seg_info: list[tuple[str, int, int]]
    symbols: list[ObjSymbol]
    reloc_code: list[tuple[int, int, int, int]]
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

        if sid == 1:
            n = sr.read_uleb()
            for _ in range(n):
                assert sr.read_u8() == 0x60
                np = sr.read_uleb()
                params = tuple(sr.read_u8() for _ in range(np))
                nr = sr.read_uleb()
                results = tuple(sr.read_u8() for _ in range(nr))
                types.append((params, results))

        elif sid == 2:
            n = sr.read_uleb()
            for _ in range(n):
                mod = sr.read_str()
                name = sr.read_str()
                kind = sr.read_u8()
                if kind == 0:
                    imp_funcs.append((mod, name, sr.read_uleb()))
                elif kind == 1:
                    _etype = sr.read_u8()
                    flags = sr.read_uleb()
                    _mn = sr.read_uleb()
                    if flags & 1:
                        _mx = sr.read_uleb()
                    imp_tables.append((mod, name))
                elif kind == 2:
                    flags = sr.read_uleb()
                    _mn = sr.read_uleb()
                    if flags & 1:
                        _mx = sr.read_uleb()
                elif kind == 3:
                    vtype = sr.read_u8()
                    mut = sr.read_u8()
                    imp_globals.append((mod, name, vtype, mut))
                else:
                    raise RuntimeError(f"{path}: unsupported import kind {kind}")

        elif sid == 3:
            n = sr.read_uleb()
            def_func_types = [sr.read_uleb() for _ in range(n)]

        elif sid == 10:
            code_payload = bytearray(payload)
            n = sr.read_uleb()
            for _ in range(n):
                blen = sr.read_uleb()
                bstart = sr.pos
                bend = bstart + blen
                code_bodies.append((bstart, bend))
                sr.pos = bend

        elif sid == 11:
            data_payload = bytearray(payload)
            n = sr.read_uleb()
            for _ in range(n):
                flags = sr.read_uleb()
                if flags != 0:
                    raise RuntimeError(f"{path}: unsupported data seg flags {flags}")
                while True:
                    op = sr.read_u8()
                    if op == 0x41:
                        _ = sr.read_sleb()
                    elif op == 0x0B:
                        break
                    else:
                        raise RuntimeError(f"{path}: unexpected data init op {op:#x}")
                dlen = sr.read_uleb()
                dstart = sr.pos
                dend = dstart + dlen
                data_segs.append((dstart, dend))
                sr.pos = dend

        elif sid == 0:
            cname = sr.read_str()
            if cname == "linking":
                ver = sr.read_uleb()
                assert ver == 2, f"Expected linking v2, got {ver}"
                while sr.remaining() > 0:
                    sub_id = sr.read_u8()
                    sub_len = sr.read_uleb()
                    sub_r = Reader(sr.read_bytes(sub_len))
                    if sub_id == 5:
                        cnt = sub_r.read_uleb()
                        for _ in range(cnt):
                            sname = sub_r.read_str()
                            align_log2 = sub_r.read_uleb()
                            sflags = sub_r.read_uleb()
                            seg_info.append((sname, align_log2, sflags))
                    elif sub_id == 8:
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


def canonicalize_code_body(body: bytes) -> bytes:
    """Rewrite overlong LLVM 5-byte reloc LEB128 immediates to minimal canonical LEB128.

    Critical for Chimera-Nano hardware (`mcu_chimera_guest_pipe.sv`):
      - `global.get`/`global.set` (0x23/0x24) use fixed 2-byte decode (`glen=2`)
      - `call` (0x10), loads/stores (0x28..0x3E), `i32.const` (0x41) shrink by ~1.3 KiB
    Safe because Wasm branches use structured block depths, never byte offsets.
    """
    r = Reader(body)
    out = bytearray()

    # Copy local declarations verbatim (canonicalizing ULEB counts)
    nloc_decl = r.read_uleb()
    out += write_uleb(nloc_decl)
    for _ in range(nloc_decl):
        cnt = r.read_uleb()
        vtype = r.read_u8()
        out += write_uleb(cnt)
        out.append(vtype)

    while r.remaining() > 0:
        op = r.read_u8()
        out.append(op)
        if op in (0x02, 0x03, 0x04):
            out.append(r.read_u8())
        elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24):
            out += write_uleb(r.read_uleb())
        elif op == 0x0E:
            nt = r.read_uleb()
            out += write_uleb(nt)
            for _ in range(nt + 1):
                out += write_uleb(r.read_uleb())
        elif op == 0x11:
            out += write_uleb(r.read_uleb())
            out += write_uleb(r.read_uleb())
        elif 0x28 <= op <= 0x3E:
            out += write_uleb(r.read_uleb())  # align
            out += write_uleb(r.read_uleb())  # offset
        elif op in (0x3F, 0x40):
            out.append(r.read_u8())
        elif op in (0x41, 0x42):
            out += write_sleb(r.read_sleb())
        elif op == 0x43:
            out += r.read_bytes(4)
        elif op == 0x44:
            out += r.read_bytes(8)
        elif op in (0xFC, 0xFD, 0xFE):
            sub = r.read_uleb()
            out += write_uleb(sub)
            if op == 0xFC and sub in (10, 11):
                out.append(r.read_u8())
                if sub == 10:
                    out.append(r.read_u8())

    return bytes(out)


def link_wasm_objects(obj_paths: list[pathlib.Path], exports: list[str]) -> tuple[bytes, dict[int, str], int]:
    objs = [parse_wasm_object(p) for p in obj_paths]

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

    func_type_indices: list[int] = []
    obj_def_func_base: list[int] = []
    global_func_defs: dict[str, int] = {}
    func_names: dict[int, str] = {}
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
                func_names[gidx] = sym.name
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

    if mem_cursor > DATA_LIMIT:
        raise RuntimeError(
            f"Static .data/.bss exceeds 0x{DATA_LIMIT:x} (GBA IWRAM boundary): end=0x{mem_cursor:x}"
        )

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
                buf[roff : roff + 5] = write_uleb5(resolve_func_sym(oi, sym))
            elif rtype == R_WASM_TABLE_INDEX_SLEB:
                buf[roff : roff + 5] = write_sleb5(get_table_slot(resolve_func_sym(oi, sym)))
            elif rtype == R_WASM_TABLE_INDEX_I32:
                buf[roff : roff + 4] = struct.pack("<I", get_table_slot(resolve_func_sym(oi, sym)))
            elif rtype == R_WASM_MEMORY_ADDR_LEB:
                buf[roff : roff + 5] = write_uleb5(resolve_data_sym(oi, sym) + addend)
            elif rtype == R_WASM_MEMORY_ADDR_SLEB:
                buf[roff : roff + 5] = write_sleb5(resolve_data_sym(oi, sym) + addend)
            elif rtype == R_WASM_MEMORY_ADDR_I32:
                buf[roff : roff + 4] = struct.pack("<I", (resolve_data_sym(oi, sym) + addend) & 0xFFFFFFFF)
            elif rtype == R_WASM_GLOBAL_INDEX_LEB:
                if sym.name != "__stack_pointer":
                    raise RuntimeError(f"{o.path}: unsupported global symbol '{sym.name}'")
                buf[roff : roff + 5] = write_uleb5(0)
            elif rtype == R_WASM_TABLE_NUMBER_LEB:
                buf[roff : roff + 5] = write_uleb5(0)
            else:
                raise RuntimeError(f"{o.path}: unsupported reloc type {rtype} at {roff} sym={sym}")

    for oi, o in enumerate(objs):
        apply_relocs(oi, o.code_payload, o.reloc_code)
        apply_relocs(oi, o.data_payload, o.reloc_data)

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

    # Section 4: Table (only if needed)
    if table_funcs:
        tbl_size = len(table_funcs) + 1
        sec4 = bytearray(write_uleb(1))
        sec4 += bytes([0x70, 0x01]) + write_uleb(tbl_size) + write_uleb(tbl_size)
        out += make_section(4, bytes(sec4))

    # Section 5: Memory (4 pages = 256 KiB fixed)
    sec5 = write_uleb(1) + bytes([0x01]) + write_uleb(LINEAR_MEM_PAGES) + write_uleb(LINEAR_MEM_PAGES)
    out += make_section(5, sec5)

    # Section 6: Global (global 0: mutable i32 __stack_pointer = 0x4000)
    sec6 = write_uleb(1) + bytes([0x7F, 0x01, 0x41]) + write_sleb(STACK_TOP) + bytes([0x0B])
    out += make_section(6, sec6)

    # Section 7: Export
    exp_entries: list[tuple[str, int, int]] = [("memory", 2, 0)]
    for ename in exports:
        if ename not in global_func_defs:
            raise RuntimeError(f"Requested export '{ename}' not found")
        exp_entries.append((ename, 0, global_func_defs[ename]))
    sec7 = bytearray(write_uleb(len(exp_entries)))
    for ename, ekind, eidx in exp_entries:
        eb = ename.encode("utf-8")
        sec7 += write_uleb(len(eb)) + eb + bytes([ekind]) + write_uleb(eidx)
    out += make_section(7, bytes(sec7))

    # Section 9: Element
    if table_funcs:
        sec9 = bytearray(write_uleb(1))
        sec9 += write_uleb(0) + bytes([0x41]) + write_sleb(1) + bytes([0x0B])
        sec9 += write_uleb(len(table_funcs))
        for gf in table_funcs:
            sec9 += write_uleb(gf)
        out += make_section(9, bytes(sec9))

    # Section 10: Code (canonicalize minimal LEB128 immediates for Chimera-Nano HW)
    all_bodies: list[bytes] = []
    for o in objs:
        for bstart, bend in o.code_bodies:
            all_bodies.append(canonicalize_code_body(bytes(o.code_payload[bstart:bend])))
    sec10 = bytearray(write_uleb(len(all_bodies)))
    for body in all_bodies:
        sec10 += write_uleb(len(body)) + body
    out += make_section(10, bytes(sec10))

    # Section 11: Data (omit all-zero .bss)
    active_segs: list[tuple[int, bytes]] = []
    for oi, o in enumerate(objs):
        for si, (dstart, dend) in enumerate(o.data_segs):
            chunk = bytes(o.data_payload[dstart:dend])
            if chunk and any(b != 0 for b in chunk):
                active_segs.append((obj_seg_addrs[oi][si], chunk))
    if active_segs:
        sec11 = bytearray(write_uleb(len(active_segs)))
        for addr, chunk in active_segs:
            sec11 += write_uleb(0) + bytes([0x41]) + write_sleb(addr) + bytes([0x0B])
            sec11 += write_uleb(len(chunk)) + chunk
        out += make_section(11, bytes(sec11))

    return bytes(out), func_names, mem_cursor


def verify_chimera_constraints(wasm_bytes: bytes, func_names: dict[int, str]) -> dict:
    """Strictly validate every Chimera-Nano hardware constraint on the linked .wasm."""
    assert wasm_bytes[:8] == b"\x00asm\x01\x00\x00\x00"
    r = Reader(wasm_bytes, 8)

    types: list[tuple[tuple[int, ...], tuple[int, ...]]] = []
    func_tidxs: list[int] = []
    n_globals = 0
    table_entries = 0
    mem_min = mem_max = 0
    op_hist: Counter[int] = Counter()
    bad_opcodes: set[int] = set()
    func_locals: list[tuple[int, str, int, int, int]] = []  # (idx, name, params, decl_locals, total)
    call_edges: dict[int, set[int]] = {}
    exports_map: dict[str, int] = {}

    while r.remaining() > 0:
        sid = r.read_u8()
        slen = r.read_uleb()
        sr = Reader(r.read_bytes(slen))
        if sid == 1:
            for _ in range(sr.read_uleb()):
                assert sr.read_u8() == 0x60
                params = tuple(sr.read_u8() for _ in range(sr.read_uleb()))
                results = tuple(sr.read_u8() for _ in range(sr.read_uleb()))
                types.append((params, results))
        elif sid == 2:
            if sr.read_uleb() != 0:
                raise RuntimeError("Standalone gba_emu.wasm must have zero imports")
        elif sid == 3:
            func_tidxs = [sr.read_uleb() for _ in range(sr.read_uleb())]
        elif sid == 4:
            for _ in range(sr.read_uleb()):
                _et = sr.read_u8()
                fl = sr.read_uleb()
                mn = sr.read_uleb()
                mx = sr.read_uleb() if (fl & 1) else mn
                table_entries = max(table_entries, mx)
        elif sid == 5:
            assert sr.read_uleb() == 1
            fl = sr.read_uleb()
            mem_min = sr.read_uleb()
            mem_max = sr.read_uleb() if (fl & 1) else mem_min
        elif sid == 6:
            n_globals = sr.read_uleb()
        elif sid == 7:
            for _ in range(sr.read_uleb()):
                ename = sr.read_str()
                ekind = sr.read_u8()
                eidx = sr.read_uleb()
                if ekind == 0:
                    exports_map[ename] = eidx
        elif sid == 9:
            for _ in range(sr.read_uleb()):
                _ = sr.read_uleb()
                while sr.read_u8() != 0x0B:
                    pass
                nf = sr.read_uleb()
                table_entries = max(table_entries, nf)
                for _ in range(nf):
                    _ = sr.read_uleb()
        elif sid == 10:
            nf = sr.read_uleb()
            for fi in range(nf):
                blen = sr.read_uleb()
                br = Reader(sr.read_bytes(blen))
                nloc_decl = br.read_uleb()
                decl_locals = 0
                for _ in range(nloc_decl):
                    cnt = br.read_uleb()
                    vtype = br.read_u8()
                    if vtype not in (0x7F, 0x7E):
                        raise RuntimeError(f"Non-integer local type 0x{vtype:02x} in func {fi}")
                    decl_locals += cnt
                n_params = len(types[func_tidxs[fi]][0])
                total_locals = n_params + decl_locals
                fname = func_names.get(fi, f"func_{fi}")
                func_locals.append((fi, fname, n_params, decl_locals, total_locals))
                edges: set[int] = set()
                while br.remaining() > 0:
                    op = br.read_u8()
                    op_hist[op] += 1
                    if op not in ALLOWED_OPCODES:
                        bad_opcodes.add(op)
                    if op in (0x02, 0x03, 0x04):
                        bt = br.read_u8()
                        if bt not in (0x40, 0x7F, 0x7E):
                            raise RuntimeError(f"Non-MVP blocktype 0x{bt:02x} in {fname}")
                    elif op in (0x0C, 0x0D, 0x20, 0x21, 0x22, 0x23, 0x24):
                        p0 = br.pos
                        _ = br.read_uleb()
                        if br.pos - p0 != 1:
                            raise RuntimeError(
                                f"Op 0x{op:02x} in {fname} has {br.pos - p0}-byte ULEB (Chimera-Nano expects 1 byte)"
                            )
                    elif op == 0x10:
                        p0 = br.pos
                        callee = br.read_uleb()
                        if br.pos - p0 != 1:
                            raise RuntimeError(
                                f"call (0x10) in {fname} has {br.pos - p0}-byte ULEB (expected 1 byte)"
                            )
                        edges.add(callee)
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
                        bad_opcodes.add((op << 16) | sub)
                        if op == 0xFC and sub in (10, 11):
                            _ = br.read_u8()
                            if sub == 10:
                                _ = br.read_u8()
                call_edges[fi] = edges

    # Compute exact max call depth via DFS (forbids cycles/recursion)
    memo_depth: dict[int, int] = {}

    def dfs_depth(fi: int, stack: set[int]) -> int:
        if fi in stack:
            raise RuntimeError(f"Recursive cycle detected involving func {fi} ({func_names.get(fi)})")
        if fi in memo_depth:
            return memo_depth[fi]
        stack.add(fi)
        best = 1
        for callee in call_edges.get(fi, ()):
            best = max(best, 1 + dfs_depth(callee, stack))
        stack.remove(fi)
        memo_depth[fi] = best
        return best

    max_call_depth = max((dfs_depth(fi, set()) for fi in range(len(func_tidxs))), default=0)
    max_loc_entry = max(func_locals, key=lambda x: x[4])

    # Print detailed per-function locals if any violate
    over_loc = [x for x in func_locals if x[4] > MAX_LOCALS_PER_FUNC]
    if over_loc:
        for fi, fname, np, dl, tot in sorted(over_loc, key=lambda x: -x[4]):
            print(f"  [OVER-LOCALS] func[{fi}] {fname}: params={np} + locals={dl} = {tot} > {MAX_LOCALS_PER_FUNC}", file=sys.stderr)
        raise RuntimeError(f"{len(over_loc)} function(s) exceed Chimera-Nano max locals ({MAX_LOCALS_PER_FUNC})")

    if bad_opcodes:
        hex_bad = ", ".join(f"0x{op:x}" for op in sorted(bad_opcodes))
        raise RuntimeError(f"Disallowed Wasm opcode(s) emitted: {hex_bad}")
    if len(wasm_bytes) > MAX_WASM_BYTES:
        raise RuntimeError(f"gba_emu.wasm too large: {len(wasm_bytes)} B > {MAX_WASM_BYTES} B")
    if len(func_tidxs) > MAX_FUNCS:
        raise RuntimeError(f"Too many functions: {len(func_tidxs)} > {MAX_FUNCS}")
    if n_globals > MAX_GLOBALS:
        raise RuntimeError(f"Too many globals: {n_globals} > {MAX_GLOBALS}")
    if max_call_depth > MAX_CALL_DEPTH:
        raise RuntimeError(f"Call depth too deep: {max_call_depth} > {MAX_CALL_DEPTH}")
    if table_entries > MAX_TABLE_ENTRIES:
        raise RuntimeError(f"Indirect table too large: {table_entries} > {MAX_TABLE_ENTRIES}")
    if mem_min != LINEAR_MEM_PAGES or mem_max != LINEAR_MEM_PAGES:
        raise RuntimeError(f"Memory pages mismatch: min={mem_min} max={mem_max} (expected {LINEAR_MEM_PAGES})")

    return {
        "wasm_bytes": len(wasm_bytes),
        "n_functions": len(func_tidxs),
        "max_locals": max_loc_entry[4],
        "max_locals_func": max_loc_entry[1],
        "n_globals": n_globals,
        "max_call_depth": max_call_depth,
        "table_entries": table_entries,
        "mem_pages": mem_min,
        "distinct_opcodes": len(op_hist),
        "static_ops": sum(op_hist.values()),
        "top_locals": sorted(func_locals, key=lambda x: -x[4])[:5],
    }


def verify_node_v8(wasm_path: pathlib.Path, thumb_path: pathlib.Path, hello_path: pathlib.Path) -> dict:
    js = r"""
const fs = require('fs');
const { performance } = require('perf_hooks');

const wasmBytes  = fs.readFileSync(process.argv[1]);
const thumbBytes = fs.readFileSync(process.argv[2]);
const helloBytes = fs.readFileSync(process.argv[3]);

if (!WebAssembly.validate(wasmBytes)) {
  throw new Error('WebAssembly.validate(gba_emu.wasm) FAILED');
}

const mod = new WebAssembly.Module(wasmBytes);
const inst = new WebAssembly.Instance(mod);
const { memory, gba_run_test, gba_init, gba_step_frame } = inst.exports;

if (memory.buffer.byteLength !== 4 * 65536) {
  throw new Error(`Expected 256 KiB linear memory, got ${memory.buffer.byteLength}`);
}

const ROM_OFF = 0x30000;
const FB_OFF = 0x34000;
const FB_W = 128;
const FB_H = 142;
const FB_LEN = FB_W * FB_H * 2;
const TELEM_OFF = 0x04000;

function crc32c(u8) {
  let c = 0xFFFFFFFF;
  for (let i = 0; i < u8.length; i++) {
    c ^= u8[i];
    for (let b = 0; b < 8; b++) {
      c = (c & 1) ? ((c >>> 1) ^ 0x82F63B78) : (c >>> 1);
    }
  }
  return (~c) >>> 0;
}

function runRom(name, romBytes, maxInsns) {
  const mem8 = new Uint8Array(memory.buffer);
  const mem32 = new Uint32Array(memory.buffer);
  mem8.fill(0, ROM_OFF, ROM_OFF + 0x4000);
  mem8.set(romBytes, ROM_OFF);

  const t0 = performance.now();
  const ret1 = BigInt.asUintN(64, gba_run_test(romBytes.length, maxInsns));
  const t1 = performance.now();

  const r7 = Number(ret1 >> 32n);
  const crcRet = Number(ret1 & 0xFFFFFFFFn);
  const insns = mem32[(TELEM_OFF + 0) >> 2];
  const pc = mem32[(TELEM_OFF + 4) >> 2];
  const r7Mem = mem32[(TELEM_OFF + 8) >> 2];
  const frames = mem32[(TELEM_OFF + 12) >> 2];

  const fbBytes = new Uint8Array(memory.buffer, FB_OFF, FB_LEN);
  const crcJs = crc32c(fbBytes);
  if (crcJs !== crcRet) {
    throw new Error(`${name}: CRC-32C mismatch wasm=0x${crcRet.toString(16)} js=0x${crcJs.toString(16)}`);
  }
  if (r7 !== r7Mem) {
    throw new Error(`${name}: r7 mismatch ret=${r7} telem=${r7Mem}`);
  }
  if (frames < 1) {
    throw new Error(`${name}: expected frames >= 1, got ${frames}`);
  }

  // Analyze RGB565 pixels & extract compact ASCII preview of active text rows
  const fb16 = new Uint16Array(memory.buffer, FB_OFF, FB_W * FB_H);
  const bg = fb16[0];
  let fgPixels = 0;
  let minY = FB_H, maxY = -1, minX = FB_W, maxX = -1;
  const distinct = new Set();
  for (let y = 0; y < FB_H; y++) {
    for (let x = 0; x < FB_W; x++) {
      const p = fb16[y * FB_W + x];
      distinct.add(p);
      if (p !== bg) {
        fgPixels++;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
      }
    }
  }
  if (fgPixels === 0 || distinct.size < 2) {
    throw new Error(`${name}: trivial/blank RGB565 framebuffer (bg=0x${bg.toString(16)}, fg=${fgPixels})`);
  }

  const ascii = [];
  const y0 = Math.max(0, minY - 1);
  const y1 = Math.min(FB_H - 1, maxY + 1);
  const x0 = Math.max(0, minX - 2);
  const x1 = Math.min(FB_W - 1, maxX + 2);
  for (let y = y0; y <= y1; y++) {
    let row = '';
    for (let x = x0; x <= x1; x++) {
      const p = fb16[y * FB_W + x];
      if (p === bg) row += ' ';
      else if (p === 0xFFFF || p === 0x0000) row += '#';
      else row += '+';
    }
    ascii.push(row);
  }

  // Determinism check: run a second time and verify bit-exact match
  mem8.fill(0, ROM_OFF, ROM_OFF + 0x4000);
  mem8.set(romBytes, ROM_OFF);
  const ret2 = BigInt.asUintN(64, gba_run_test(romBytes.length, maxInsns));
  if (ret2 !== ret1) {
    throw new Error(`${name}: non-deterministic execution!`);
  }

  return {
    r7,
    crc: crcRet,
    crc_hex: '0x' + crcRet.toString(16).padStart(8, '0').toUpperCase(),
    insns,
    pc_hex: '0x' + pc.toString(16).padStart(8, '0'),
    frames,
    bg_hex: '0x' + bg.toString(16).padStart(4, '0'),
    fg_pixels: fgPixels,
    distinct_colors: distinct.size,
    bbox: [minX, minY, maxX, maxY],
    v8_ms: +(t1 - t0).toFixed(3),
    ascii,
  };
}

const thumb = runRom('thumb.gba', thumbBytes, 200000);
if (thumb.r7 !== 0) {
  throw new Error(`thumb.gba FAILED test #${thumb.r7} (0x${thumb.r7.toString(16)})!`);
}
const hello = runRom('hello.gba', helloBytes, 200000);

// Also verify interactive gba_init + gba_step_frame API on both hello.gba and thumb.gba!
const mem8 = new Uint8Array(memory.buffer);
mem8.fill(0, ROM_OFF, ROM_OFF + 0x4000);
mem8.set(helloBytes, ROM_OFF);
if (gba_init(helloBytes.length) !== 0) throw new Error('gba_init(hello) failed');
const f1 = gba_step_frame(7296);
const f2 = gba_step_frame(7296);
const stepHelloCrc = crc32c(new Uint8Array(memory.buffer, FB_OFF, FB_LEN));
if (stepHelloCrc !== hello.crc) {
  throw new Error(`gba_step_frame(hello) CRC mismatch: got=0x${stepHelloCrc.toString(16)} exp=${hello.crc_hex}`);
}

mem8.fill(0, ROM_OFF, ROM_OFF + 0x4000);
mem8.set(thumbBytes, ROM_OFF);
if (gba_init(thumbBytes.length) !== 0) throw new Error('gba_init(thumb) failed');
gba_step_frame(7296);
gba_step_frame(7296);
const stepThumbCrc = crc32c(new Uint8Array(memory.buffer, FB_OFF, FB_LEN));
if (stepThumbCrc !== thumb.crc) {
  throw new Error(`gba_step_frame(thumb) CRC mismatch: got=0x${stepThumbCrc.toString(16)} exp=${thumb.crc_hex}`);
}

// Verify GBA Mode 3 (240x160 15bpp BGR555 -> 128x142 RGB565) with a minimal ARM ROM:
//   Sets DISPCNT=0x0403 (Mode 3 + BG2), paints 4-pixel-wide Red/Green/Blue/White bars
//   at row 0 (gx=0..3, 4..7, 8..11, 12..15), waits for VSync, then loops `b idle`.
const mode3Words = new Uint32Array([
  0xE3A00301, // mov r0, #0x04000000 (IO)
  0xE3A01003, // mov r1, #3
  0xE3811B01, // orr r1, r1, #0x0400 (Mode 3 + BG2)
  0xE1C010B0, // strh r1, [r0]
  0xE3A02406, // mov r2, #0x06000000 (VRAM)
  0xE3A0301F, // mov r3, #0x001F (BGR555 Red -> RGB565 0xF800)
  0xE1833803, // orr r3, r3, r3, lsl #16
  0xE4823004, // str r3, [r2], #4 (gx 0..1)
  0xE4823004, // str r3, [r2], #4 (gx 2..3)
  0xE3A03E3E, // mov r3, #0x03E0 (BGR555 Green -> RGB565 0x07E0)
  0xE1833803, // orr r3, r3, r3, lsl #16
  0xE4823004, // str r3, [r2], #4 (gx 4..5)
  0xE4823004, // str r3, [r2], #4 (gx 6..7)
  0xE3A03B1F, // mov r3, #0x7C00 (BGR555 Blue -> RGB565 0x001F)
  0xE1833803, // orr r3, r3, r3, lsl #16
  0xE4823004, // str r3, [r2], #4 (gx 8..9)
  0xE4823004, // str r3, [r2], #4 (gx 10..11)
  0xE3A030FF, // mov r3, #0x00FF
  0xE3833C7F, // orr r3, r3, #0x7F00 (BGR555 White 0x7FFF -> RGB565 0xFFFF)
  0xE1833803, // orr r3, r3, r3, lsl #16
  0xE4823004, // str r3, [r2], #4 (gx 12..13)
  0xE4823004, // str r3, [r2], #4 (gx 14..15)
  0xE5901004, // wait_vblank: ldr r1, [r0, #4]
  0xE3110001, // tst r1, #1
  0x0AFFFFFC, // beq wait_vblank
  0xEAFFFFFE, // idle: b idle
]);
const mode3Bytes = new Uint8Array(mode3Words.buffer);
mem8.fill(0, ROM_OFF, ROM_OFF + 0x4000);
mem8.set(mode3Bytes, ROM_OFF);
gba_run_test(mode3Bytes.length, 50000);
const m3fb = new Uint16Array(memory.buffer, FB_OFF, FB_W * FB_H);
// x=0 -> gx=0..1 (Red), x=3 -> gx=5..6 (Green), x=5 -> gx=9..10 (Blue), x=7 -> gx=13..14 (White)
const m3Colors = [m3fb[0], m3fb[3], m3fb[5], m3fb[7]];
if (m3fb[0] !== 0xF800 || m3fb[3] !== 0x07E0 || m3fb[5] !== 0x001F || m3fb[7] !== 0xFFFF) {
  throw new Error('Mode 3 RGB565 check failed: got ' + m3Colors.map(v => '0x' + v.toString(16)));
}

console.log(JSON.stringify({
  node_version: process.version,
  v8_version: process.versions.v8,
  thumb,
  hello,
  step_frame_frames: [f1, f2],
  step_frame_crc_match: true,
  mode3_rgb565_ok: true,
}, null, 2));
"""
    proc = subprocess.run(
        [NODE, "-e", js, str(wasm_path), str(thumb_path), str(hello_path)],
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        print("Node.js V8 stderr:\n" + proc.stderr, file=sys.stderr)
        print("Node.js V8 stdout:\n" + proc.stdout, file=sys.stderr)
        raise RuntimeError(f"Node.js V8 verification failed (rc={proc.returncode})")
    return json.loads(proc.stdout)


def format_c_byte_array(name: str, data: bytes) -> str:
    lines = [f"static const uint8_t {name}[{len(data)}U] = {{"]
    for i in range(0, len(data), 16):
        chunk = data[i : i + 16]
        hexs = ", ".join(f"0x{b:02X}U" for b in chunk)
        lines.append(f"    {hexs},")
    lines.append("};")
    return "\n".join(lines)


def emit_header(
    wasm_bytes: bytes,
    thumb_bytes: bytes,
    hello_bytes: bytes,
    stats: dict,
    v8: dict,
) -> None:
    wasm_sha = sha256_bytes(wasm_bytes)
    thumb_sha = sha256_bytes(thumb_bytes)
    hello_sha = sha256_bytes(hello_bytes)

    hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by fw/gba_wasm/build_gba_wasm.py — DO NOT EDIT MANUALLY.
// Verified bit-exact against Node.js {v8['node_version']} (V8 {v8['v8_version']})!
// ROMs: unmodified jsmolka/gba-tests (MIT commit a7113b67e63f83a9b321696ddd7042ccfad6c881)
#ifndef GBA_PAYLOADS_H_
#define GBA_PAYLOADS_H_

#include <stdint.h>

// W3C WebAssembly 1.0 GBA Emulator Module Metadata
#define GBA_EMU_WASM_LEN        {len(wasm_bytes)}U
#define GBA_EMU_WASM_FUNCS      {stats['n_functions']}U
#define GBA_EMU_WASM_MAX_LOCALS {stats['max_locals']}U
#define GBA_EMU_WASM_CALL_DEPTH {stats['max_call_depth']}U
#define GBA_EMU_WASM_SHA256     "{wasm_sha}"

// Fixed 4-Page (256 KiB) Chimera-Nano Linear Memory Offsets
#define GBA_MEM_PAGES           {LINEAR_MEM_PAGES}U
#define GBA_TELEM_OFF           0x{TELEM_OFF:05X}U
#define GBA_ROM_OFF             0x{ROM_OFF:05X}U
#define GBA_FB_OFF              0x{FB_OFF:05X}U
#define GBA_FB_W                {FB_W}U
#define GBA_FB_H                {FB_H}U
#define GBA_FB_LEN              {FB_LEN}U

// Vendored Unmodified GBA Test ROM Sizes & SHA-256 Digests
#define GBA_ROM_THUMB_LEN       {len(thumb_bytes)}U
#define GBA_ROM_HELLO_LEN       {len(hello_bytes)}U
#define GBA_ROM_THUMB_SHA256    "{thumb_sha}"
#define GBA_ROM_HELLO_SHA256    "{hello_sha}"

// Node.js V8 Bit-Exact Golden Verification References
#define GBA_V8_THUMB_R7         {v8['thumb']['r7']}U
#define GBA_V8_THUMB_FB_CRC     0x{v8['thumb']['crc']:08X}U
#define GBA_V8_THUMB_INSNS      {v8['thumb']['insns']}U
#define GBA_V8_HELLO_FB_CRC     0x{v8['hello']['crc']:08X}U
#define GBA_V8_HELLO_INSNS      {v8['hello']['insns']}U

{format_c_byte_array('g_gba_emu_wasm', wasm_bytes)}

{format_c_byte_array('g_gba_rom_thumb', thumb_bytes)}

{format_c_byte_array('g_gba_rom_hello', hello_bytes)}

#endif // GBA_PAYLOADS_H_
"""
    OUT_HDR.write_text(hdr, encoding="utf-8")


def main() -> int:
    clang_ver = subprocess.run(
        [CLANG, "--version"], capture_output=True, text=True, check=True
    ).stdout.splitlines()[0].strip()

    flags = [
        "--target=wasm32",
        "-mcpu=mvp",
        "-mno-bulk-memory",
        "-O2",
        "-ffreestanding",
        "-fno-builtin",
        "-fno-stack-protector",
        "-Wall",
        "-Wextra",
    ]

    with tempfile.TemporaryDirectory(prefix="gba_wasm_build_") as td:
        obj = pathlib.Path(td) / "gba_emu.o"
        cmd = [CLANG] + flags + ["-c", str(SRC_C), "-o", str(obj)]
        subprocess.run(cmd, check=True)
        wasm_bytes, func_names, data_end = link_wasm_objects(
            [obj],
            exports=["gba_run_test", "gba_init", "gba_step_frame"],
        )

    OUT_WASM.write_bytes(wasm_bytes)
    stats = verify_chimera_constraints(wasm_bytes, func_names)
    v8 = verify_node_v8(OUT_WASM, ROM_THUMB, ROM_HELLO)

    thumb_bytes = ROM_THUMB.read_bytes()
    hello_bytes = ROM_HELLO.read_bytes()
    emit_header(wasm_bytes, thumb_bytes, hello_bytes, stats, v8)

    print("=== W3C WebAssembly GBA Emulator Built & Node.js V8 Golden Verified ===")
    print(f"Compiler  : {clang_ver}")
    print(f"V8 Oracle : Node.js {v8['node_version']} (V8 {v8['v8_version']})")
    print(
        f"Binary    : gba_emu.wasm = {stats['wasm_bytes']} B (<= {MAX_WASM_BYTES} B), "
        f"funcs={stats['n_functions']}/{MAX_FUNCS}, "
        f"max_locals={stats['max_locals']}/{MAX_LOCALS_PER_FUNC} ({stats['max_locals_func']}), "
        f"globals={stats['n_globals']}/{MAX_GLOBALS}, "
        f"call_depth={stats['max_call_depth']}/{MAX_CALL_DEPTH}, "
        f"table={stats['table_entries']}/{MAX_TABLE_ENTRIES}, "
        f"data_end=0x{data_end:04x}, distinct_ops={stats['distinct_opcodes']}"
    )
    print(
        f"thumb.gba : r7={v8['thumb']['r7']} (ALL PASS), insns={v8['thumb']['insns']}, "
        f"pc={v8['thumb']['pc_hex']}, frames={v8['thumb']['frames']}, "
        f"fb_crc={v8['thumb']['crc_hex']}, fg_px={v8['thumb']['fg_pixels']}, "
        f"V8={v8['thumb']['v8_ms']} ms"
    )
    print("thumb.gba ASCII preview:")
    for row in v8["thumb"]["ascii"]:
        print("  |" + row + "|")
    print(
        f"hello.gba : insns={v8['hello']['insns']}, pc={v8['hello']['pc_hex']}, "
        f"frames={v8['hello']['frames']}, fb_crc={v8['hello']['crc_hex']}, "
        f"fg_px={v8['hello']['fg_pixels']}, V8={v8['hello']['v8_ms']} ms, "
        f"step_frame_crc_match={v8['step_frame_crc_match']}"
    )
    print("hello.gba ASCII preview:")
    for row in v8["hello"]["ascii"]:
        print("  |" + row + "|")
    print(f"Header    : {OUT_HDR.name} ({OUT_HDR.stat().st_size} B)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
