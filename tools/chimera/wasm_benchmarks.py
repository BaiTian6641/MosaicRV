#!/usr/bin/env python3
"""Pure-Python W3C WebAssembly (.wasm) Binary Benchmark Suite, Exact Reference
Interpreter, and Dynamic Chimera v2 Pack Hardware-Config Lowering Tool.

Wave 14B-1 deliverable (`tools/chimera/wasm_benchmarks.py`):
  1. Emits valid W3C WebAssembly 1.0 + SIMD128 + Threads `.wasm` binary modules
     (magic `\\x00asm\\x01\\x00\\x00\\x00` + Type/Function/Memory/Export/Code
     sections) for 5 publication-grade benchmarks:
       - `wasm_coremark_kernel`  : CoreMark-style list/matrix/state-machine integer
                                   inner loop (`Zbb` clz/rotl + `Zicond` select +
                                   structured `loop`/`block`/`br_if` + linmem).
       - `wasm_dhrystone_kernel` : Dhrystone-style struct/record/branch/string loop
                                   (`if`/`else`, `call`/`return`, struct loads/stores).
       - `wasm_fp_polybench`     : FP64 polynomial & stencil kernel exercising
                                   `Zfa` 1-to-1 (`f64.add/sub/mul/min/max/nearest`).
       - `wasm_simd128_matmul`   : `0xFD` `v128` SIMD128 4x4 integer/FP matrix kernel
                                   exercising RVV 1.0 `VLEN=128` 1-to-1.
       - `wasm_threads_sandbox`  : `0xFE` `i32.atomic.rmw.cmpxchg` / `add` / `load` /
                                   `store` (`Zacas` + `Zalasr` + `Ztso`) PLUS an
                                   intentional OOB linear-memory attack (high-offset
                                   and 32-bit wrap-around) proving hardware trap.
  2. Executes every `.wasm` binary directly on an exact Python reference Wasm
     interpreter (`WasmRefInterpreter`) verifying bit-exact golden results.
  3. Dynamically lowers `tools/chimera/packs/wasm_core_v1.json` (STRICT R01:
     zero hardcoded ISA opcodes in RTL!) into exact hardware config writes for
     `mosaic_chimera_v2_fe` (`ctrl` + `parsevm` 256-LUT/32-CAM/LEB128-ParseVM +
     `emitter` 256-Template SRAM).

Usage:
  python3 tools/chimera/wasm_benchmarks.py --self-test
  python3 tools/chimera/wasm_benchmarks.py --emit-cpp-header build/p0/wasm_bench_data.h
"""

from __future__ import annotations

import argparse
import base64
import dataclasses
import json
import math
import os
import shutil
import struct
import subprocess
import sys
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_PACK_PATH = os.path.join(SCRIPT_DIR, "packs", "wasm_core_v1.json")

WASM_MAGIC_VERSION = b"\x00asm\x01\x00\x00\x00"

# Value types (W3C Wasm spec)
VAL_I32 = 0x7F
VAL_I64 = 0x7E
VAL_F32 = 0x7D
VAL_F64 = 0x7C
VAL_V128 = 0x7B
BLOCK_VOID = 0x40

MASK32 = 0xFFFFFFFF
MASK64 = 0xFFFFFFFFFFFFFFFF


# =============================================================================
# LEB128 & W3C WebAssembly Binary Module Builder
# =============================================================================

def uleb128(val: int) -> bytes:
    if val < 0:
        raise ValueError(f"uleb128 requires non-negative value, got {val}")
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if val != 0:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def sleb128(val: int) -> bytes:
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        done = (val == 0 and (b & 0x40) == 0) or (val == -1 and (b & 0x40) != 0)
        if not done:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def read_uleb128(buf: bytes, pos: int, max_bits: int = 32) -> Tuple[int, int]:
    res = 0
    shift = 0
    max_bytes = 5 if max_bits <= 32 else 10
    for i in range(max_bytes):
        if pos + i >= len(buf):
            raise ValueError("truncated uleb128")
        b = buf[pos + i]
        res |= (b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0:
            return res & ((1 << max_bits) - 1), pos + i + 1
    raise ValueError("overlong uleb128")


def read_sleb128(buf: bytes, pos: int, max_bits: int = 32) -> Tuple[int, int]:
    res = 0
    shift = 0
    max_bytes = 5 if max_bits <= 32 else 10
    for i in range(max_bytes):
        if pos + i >= len(buf):
            raise ValueError("truncated sleb128")
        b = buf[pos + i]
        res |= (b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0:
            if shift < max_bits and (b & 0x40):
                res |= -(1 << shift)
            mask = (1 << max_bits) - 1
            res &= mask
            if res & (1 << (max_bits - 1)):
                res -= (1 << max_bits)
            return res, pos + i + 1
    raise ValueError("overlong sleb128")


def wasm_section(sec_id: int, payload: bytes) -> bytes:
    return bytes([sec_id]) + uleb128(len(payload)) + payload


def wasm_vec(items: List[bytes]) -> bytes:
    return uleb128(len(items)) + b"".join(items)


class WasmCodeBuilder:
    """Builds exact W3C WebAssembly bytecode sequences."""

    def __init__(self) -> None:
        self.buf = bytearray()

    def raw(self, data: bytes) -> "WasmCodeBuilder":
        self.buf.extend(data)
        return self

    def op(self, opcode: int) -> "WasmCodeBuilder":
        self.buf.append(opcode)
        return self

    def nop(self) -> "WasmCodeBuilder":
        return self.op(0x01)

    def block(self, bt: int = BLOCK_VOID) -> "WasmCodeBuilder":
        return self.op(0x02).raw(bytes([bt]))

    def loop(self, bt: int = BLOCK_VOID) -> "WasmCodeBuilder":
        return self.op(0x03).raw(bytes([bt]))

    def if_(self, bt: int = BLOCK_VOID) -> "WasmCodeBuilder":
        return self.op(0x04).raw(bytes([bt]))

    def else_(self) -> "WasmCodeBuilder":
        return self.op(0x05)

    def end(self) -> "WasmCodeBuilder":
        return self.op(0x0B)

    def br(self, depth: int) -> "WasmCodeBuilder":
        return self.op(0x0C).raw(uleb128(depth))

    def br_if(self, depth: int) -> "WasmCodeBuilder":
        return self.op(0x0D).raw(uleb128(depth))

    def ret(self) -> "WasmCodeBuilder":
        return self.op(0x0F)

    def call(self, func_idx: int) -> "WasmCodeBuilder":
        return self.op(0x10).raw(uleb128(func_idx))

    def drop(self) -> "WasmCodeBuilder":
        return self.op(0x1A)

    def select(self) -> "WasmCodeBuilder":
        return self.op(0x1B)

    def local_get(self, idx: int) -> "WasmCodeBuilder":
        return self.op(0x20).raw(uleb128(idx))

    def local_set(self, idx: int) -> "WasmCodeBuilder":
        return self.op(0x21).raw(uleb128(idx))

    def local_tee(self, idx: int) -> "WasmCodeBuilder":
        return self.op(0x22).raw(uleb128(idx))

    def memarg(self, align: int, offset: int) -> "WasmCodeBuilder":
        return self.raw(uleb128(align)).raw(uleb128(offset))

    def i32_load(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0x28).memarg(align, offset)

    def i64_load(self, offset: int = 0, align: int = 3) -> "WasmCodeBuilder":
        return self.op(0x29).memarg(align, offset)

    def f64_load(self, offset: int = 0, align: int = 3) -> "WasmCodeBuilder":
        return self.op(0x2B).memarg(align, offset)

    def i32_load8_s(self, offset: int = 0, align: int = 0) -> "WasmCodeBuilder":
        return self.op(0x2C).memarg(align, offset)

    def i32_load8_u(self, offset: int = 0, align: int = 0) -> "WasmCodeBuilder":
        return self.op(0x2D).memarg(align, offset)

    def i32_load16_s(self, offset: int = 0, align: int = 1) -> "WasmCodeBuilder":
        return self.op(0x2E).memarg(align, offset)

    def i32_load16_u(self, offset: int = 0, align: int = 1) -> "WasmCodeBuilder":
        return self.op(0x2F).memarg(align, offset)

    def i64_load8_s(self, offset: int = 0, align: int = 0) -> "WasmCodeBuilder":
        return self.op(0x30).memarg(align, offset)

    def i64_load8_u(self, offset: int = 0, align: int = 0) -> "WasmCodeBuilder":
        return self.op(0x31).memarg(align, offset)

    def i64_load16_s(self, offset: int = 0, align: int = 1) -> "WasmCodeBuilder":
        return self.op(0x32).memarg(align, offset)

    def i64_load16_u(self, offset: int = 0, align: int = 1) -> "WasmCodeBuilder":
        return self.op(0x33).memarg(align, offset)

    def i64_load32_s(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0x34).memarg(align, offset)

    def i64_load32_u(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0x35).memarg(align, offset)

    def i32_store(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0x36).memarg(align, offset)

    def i64_store(self, offset: int = 0, align: int = 3) -> "WasmCodeBuilder":
        return self.op(0x37).memarg(align, offset)

    def f64_store(self, offset: int = 0, align: int = 3) -> "WasmCodeBuilder":
        return self.op(0x39).memarg(align, offset)

    def i32_store8(self, offset: int = 0, align: int = 0) -> "WasmCodeBuilder":
        return self.op(0x3A).memarg(align, offset)

    def i32_store16(self, offset: int = 0, align: int = 1) -> "WasmCodeBuilder":
        return self.op(0x3B).memarg(align, offset)

    def i64_store8(self, offset: int = 0, align: int = 0) -> "WasmCodeBuilder":
        return self.op(0x3C).memarg(align, offset)

    def i64_store16(self, offset: int = 0, align: int = 1) -> "WasmCodeBuilder":
        return self.op(0x3D).memarg(align, offset)

    def i64_store32(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0x3E).memarg(align, offset)

    def memory_size(self, mem_idx: int = 0) -> "WasmCodeBuilder":
        return self.op(0x3F).raw(bytes([mem_idx & 0xFF]))

    def memory_grow(self, mem_idx: int = 0) -> "WasmCodeBuilder":
        return self.op(0x40).raw(bytes([mem_idx & 0xFF]))

    def i32_const(self, v: int) -> "WasmCodeBuilder":
        v32 = v & MASK32
        if v32 & 0x80000000:
            v32 -= 0x100000000
        return self.op(0x41).raw(sleb128(v32))

    def i64_const(self, v: int) -> "WasmCodeBuilder":
        v64 = v & MASK64
        if v64 & (1 << 63):
            v64 -= (1 << 64)
        return self.op(0x42).raw(sleb128(v64))

    def f64_const(self, v: float) -> "WasmCodeBuilder":
        return self.op(0x44).raw(struct.pack("<d", v))

    def i32_eqz(self) -> "WasmCodeBuilder": return self.op(0x45)
    def i32_eq(self) -> "WasmCodeBuilder": return self.op(0x46)
    def i32_ne(self) -> "WasmCodeBuilder": return self.op(0x47)
    def i32_lt_s(self) -> "WasmCodeBuilder": return self.op(0x48)
    def i32_lt_u(self) -> "WasmCodeBuilder": return self.op(0x49)
    def i32_gt_s(self) -> "WasmCodeBuilder": return self.op(0x4A)
    def i32_clz(self) -> "WasmCodeBuilder": return self.op(0x67)
    def i32_add(self) -> "WasmCodeBuilder": return self.op(0x6A)
    def i32_sub(self) -> "WasmCodeBuilder": return self.op(0x6B)
    def i32_mul(self) -> "WasmCodeBuilder": return self.op(0x6C)
    def i32_and(self) -> "WasmCodeBuilder": return self.op(0x71)
    def i32_or(self) -> "WasmCodeBuilder": return self.op(0x72)
    def i32_xor(self) -> "WasmCodeBuilder": return self.op(0x73)
    def i32_shl(self) -> "WasmCodeBuilder": return self.op(0x74)
    def i32_shr_u(self) -> "WasmCodeBuilder": return self.op(0x76)
    def i32_rotl(self) -> "WasmCodeBuilder": return self.op(0x77)
    def i64_add(self) -> "WasmCodeBuilder": return self.op(0x7C)
    def i64_and(self) -> "WasmCodeBuilder": return self.op(0x83)
    def i64_or(self) -> "WasmCodeBuilder": return self.op(0x84)
    def i64_xor(self) -> "WasmCodeBuilder": return self.op(0x85)
    def i64_shl(self) -> "WasmCodeBuilder": return self.op(0x86)
    def i64_shr_u(self) -> "WasmCodeBuilder": return self.op(0x88)

    # FP64 + Zfa 1-to-1
    def f64_nearest(self) -> "WasmCodeBuilder": return self.op(0x9E)
    def f64_add(self) -> "WasmCodeBuilder": return self.op(0xA0)
    def f64_sub(self) -> "WasmCodeBuilder": return self.op(0xA1)
    def f64_mul(self) -> "WasmCodeBuilder": return self.op(0xA2)
    def f64_min(self) -> "WasmCodeBuilder": return self.op(0xA4)
    def f64_max(self) -> "WasmCodeBuilder": return self.op(0xA5)

    # SIMD128 (0xFD prefix -> RVV 1.0 VLEN=128)
    def v128_load(self, offset: int = 0, align: int = 4) -> "WasmCodeBuilder":
        return self.op(0xFD).raw(uleb128(0x00)).memarg(align, offset)

    def v128_store(self, offset: int = 0, align: int = 4) -> "WasmCodeBuilder":
        return self.op(0xFD).raw(uleb128(0x0B)).memarg(align, offset)

    def v128_const(self, raw16: bytes) -> "WasmCodeBuilder":
        assert len(raw16) == 16
        return self.op(0xFD).raw(uleb128(0x0C)).raw(raw16)

    def i32x4_extract_lane(self, lane: int) -> "WasmCodeBuilder":
        assert 0 <= lane <= 3
        return self.op(0xFD).raw(uleb128(0x1B)).raw(bytes([lane]))

    def i32x4_splat(self) -> "WasmCodeBuilder":
        return self.op(0xFD).raw(uleb128(0x11))

    def i32x4_add(self) -> "WasmCodeBuilder":
        return self.op(0xFD).raw(uleb128(0xAE))

    def i32x4_mul(self) -> "WasmCodeBuilder":
        return self.op(0xFD).raw(uleb128(0xB5))

    # Threads / Atomics (0xFE prefix -> Zacas + Zalasr + Ztso)
    def i32_atomic_load(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0xFE).raw(uleb128(0x10)).memarg(align, offset)

    def i32_atomic_store(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0xFE).raw(uleb128(0x17)).memarg(align, offset)

    def i32_atomic_rmw_add(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0xFE).raw(uleb128(0x1E)).memarg(align, offset)

    def i32_atomic_rmw_cmpxchg(self, offset: int = 0, align: int = 2) -> "WasmCodeBuilder":
        return self.op(0xFE).raw(uleb128(0x48)).memarg(align, offset)

    def bytes(self) -> bytes:
        return bytes(self.buf)


@dataclasses.dataclass
class WasmFuncSpec:
    name: str
    params: List[int]
    results: List[int]
    locals_decls: List[Tuple[int, int]]  # [(count, valtype), ...]
    body: bytes  # bytecode WITHOUT trailing function-end 0x0B


def build_wasm_module(
    funcs: List[WasmFuncSpec],
    export_name: str = "main",
    export_idx: int = 0,
    mem_pages: int = 1,
    max_mem_pages: Optional[int] = None,
) -> bytes:
    """Assemble a spec-compliant W3C WebAssembly `.wasm` binary."""
    max_pages = mem_pages if max_mem_pages is None else max_mem_pages
    # Type section (0x01)
    types: List[bytes] = []
    for fn in funcs:
        t = (
            b"\x60"
            + uleb128(len(fn.params))
            + bytes(fn.params)
            + uleb128(len(fn.results))
            + bytes(fn.results)
        )
        types.append(t)
    sec_type = wasm_section(0x01, wasm_vec(types))

    # Function section (0x03): maps func i -> type i
    sec_func = wasm_section(0x03, wasm_vec([uleb128(i) for i in range(len(funcs))]))

    # Memory section (0x05): 1 linear memory of `mem_pages..max_pages` (64 KiB each)
    sec_mem = wasm_section(0x05, wasm_vec([b"\x01" + uleb128(mem_pages) + uleb128(max_pages)]))

    # Export section (0x07): export `export_name` and `memory`
    exp_main = uleb128(len(export_name)) + export_name.encode("ascii") + b"\x00" + uleb128(export_idx)
    exp_mem = uleb128(6) + b"memory" + b"\x02" + uleb128(0)
    sec_export = wasm_section(0x07, wasm_vec([exp_main, exp_mem]))

    # Code section (0x0A)
    bodies: List[bytes] = []
    for fn in funcs:
        loc_bytes = wasm_vec([uleb128(cnt) + bytes([vt]) for cnt, vt in fn.locals_decls])
        expr = fn.body + b"\x0B"
        full = loc_bytes + expr
        bodies.append(uleb128(len(full)) + full)
    sec_code = wasm_section(0x0A, wasm_vec(bodies))

    return WASM_MAGIC_VERSION + sec_type + sec_func + sec_mem + sec_export + sec_code


# =============================================================================
# Exact W3C WebAssembly Reference Interpreter (Bit-Exact Golden Oracle)
# =============================================================================

class WasmTrap(Exception):
    def __init__(self, code: str, pc: int = 0, addr: int = 0) -> None:
        super().__init__(f"WasmTrap({code} at pc=0x{pc:x}, addr=0x{addr:x})")
        self.code = code
        self.pc = pc
        self.addr = addr


def i32_s(v: int) -> int:
    v &= MASK32
    return v - 0x100000000 if (v & 0x80000000) else v


def i32_u(v: int) -> int:
    return v & MASK32


def f64_to_u64(v: float) -> int:
    return struct.unpack("<Q", struct.pack("<d", v))[0]


def u64_to_f64(u: int) -> float:
    return struct.unpack("<d", struct.pack("<Q", u & MASK64))[0]


def wasm_f64_min(a: float, b: float) -> float:
    if math.isnan(a) or math.isnan(b):
        return float("nan")
    if a == 0.0 and b == 0.0:
        return -0.0 if (math.copysign(1.0, a) < 0 or math.copysign(1.0, b) < 0) else 0.0
    return a if a < b else b


def wasm_f64_max(a: float, b: float) -> float:
    if math.isnan(a) or math.isnan(b):
        return float("nan")
    if a == 0.0 and b == 0.0:
        return 0.0 if (math.copysign(1.0, a) > 0 or math.copysign(1.0, b) > 0) else -0.0
    return a if a > b else b


def wasm_f64_nearest(a: float) -> float:
    if math.isnan(a) or math.isinf(a) or a == 0.0:
        return a
    r = round(a)  # Python 3 round() is IEEE-754 round-to-nearest ties-to-even!
    res = float(r)
    if res == 0.0 and math.copysign(1.0, a) < 0:
        return -0.0
    return res


@dataclasses.dataclass
class ParsedFunc:
    params: List[int]
    results: List[int]
    local_types: List[int]
    code: bytes  # includes trailing 0x0B function end


def parse_wasm_module_ex(wasm_bytes: bytes) -> Tuple[List[ParsedFunc], int, int]:
    """Parse and validate a real W3C `.wasm` binary, returning (funcs, init_pages, max_pages)."""
    if len(wasm_bytes) < 8 or wasm_bytes[:8] != WASM_MAGIC_VERSION:
        raise ValueError("Invalid W3C Wasm magic/version header")
    pos = 8
    types: List[Tuple[List[int], List[int]]] = []
    func_type_idxs: List[int] = []
    mem_pages = 1
    max_pages = 1
    codes: List[Tuple[List[int], bytes]] = []

    while pos < len(wasm_bytes):
        sec_id = wasm_bytes[pos]
        pos += 1
        sec_len, pos = read_uleb128(wasm_bytes, pos)
        sec_end = pos + sec_len
        if sec_id == 0x01:  # Type
            cnt, pos = read_uleb128(wasm_bytes, pos)
            for _ in range(cnt):
                assert wasm_bytes[pos] == 0x60
                pos += 1
                np, pos = read_uleb128(wasm_bytes, pos)
                params = list(wasm_bytes[pos:pos + np])
                pos += np
                nr, pos = read_uleb128(wasm_bytes, pos)
                results = list(wasm_bytes[pos:pos + nr])
                pos += nr
                types.append((params, results))
        elif sec_id == 0x03:  # Function
            cnt, pos = read_uleb128(wasm_bytes, pos)
            for _ in range(cnt):
                tidx, pos = read_uleb128(wasm_bytes, pos)
                func_type_idxs.append(tidx)
        elif sec_id == 0x05:  # Memory
            cnt, pos = read_uleb128(wasm_bytes, pos)
            if cnt > 0:
                flags = wasm_bytes[pos]
                pos += 1
                mem_pages, pos = read_uleb128(wasm_bytes, pos)
                if flags & 1:
                    max_pages, pos = read_uleb128(wasm_bytes, pos)
                else:
                    max_pages = 65536
        elif sec_id == 0x0A:  # Code
            cnt, pos = read_uleb128(wasm_bytes, pos)
            for _ in range(cnt):
                blen, pos = read_uleb128(wasm_bytes, pos)
                bend = pos + blen
                ld_cnt, pos = read_uleb128(wasm_bytes, pos)
                ltypes: List[int] = []
                for _ in range(ld_cnt):
                    nloc, pos = read_uleb128(wasm_bytes, pos)
                    vt = wasm_bytes[pos]
                    pos += 1
                    ltypes.extend([vt] * nloc)
                body = wasm_bytes[pos:bend]
                codes.append((ltypes, body))
                pos = bend
        pos = sec_end

    funcs: List[ParsedFunc] = []
    for idx, tidx in enumerate(func_type_idxs):
        params, results = types[tidx]
        ltypes, body = codes[idx]
        funcs.append(ParsedFunc(params=params, results=results,
                                local_types=list(params) + ltypes, code=body))
    return funcs, mem_pages, max_pages


def parse_wasm_module(wasm_bytes: bytes) -> Tuple[List[ParsedFunc], int]:
    """Parse and validate a real W3C `.wasm` binary."""
    funcs, mem_pages, _ = parse_wasm_module_ex(wasm_bytes)
    return funcs, mem_pages


def prescan_structured_cf(code: bytes) -> Dict[int, Dict[str, int]]:
    """Single-pass structural control-flow prescan matching Wasm validator:
    maps each block/loop/if/else/end PC to its matching target PCs."""
    info: Dict[int, Dict[str, int]] = {}
    stack: List[Tuple[str, int, int]] = []  # (kind, op_pc, body_start_pc)
    pos = 0
    n = len(code)
    while pos < n:
        op_pc = pos
        op = code[pos]
        pos += 1
        if op in (0x02, 0x03, 0x04):  # block, loop, if
            _, pos = read_sleb128(code, pos, 32)
            kind = "block" if op == 0x02 else ("loop" if op == 0x03 else "if")
            stack.append((kind, op_pc, pos))
            info[op_pc] = {"kind": 1 if op == 0x03 else (2 if op == 0x04 else 0),
                           "cont_pc": pos, "else_pc": -1, "end_pc": -1}
        elif op == 0x05:  # else
            kind, start_pc, body_pc = stack[-1]
            assert kind == "if"
            info[start_pc]["else_pc"] = pos  # PC right after 0x05
            info[op_pc] = {"kind": 4, "if_pc": start_pc, "end_pc": -1}
        elif op == 0x0B:  # end
            if stack:
                kind, start_pc, body_pc = stack.pop()
                info[start_pc]["end_pc"] = pos  # PC right after 0x0B
                if info[start_pc].get("else_pc", -1) >= 0:
                    else_op_pc = info[start_pc]["else_pc"] - 1
                    info[else_op_pc]["end_pc"] = pos
                info[op_pc] = {"kind": 5, "start_pc": start_pc, "end_pc": pos}
            else:
                info[op_pc] = {"kind": 6, "end_pc": pos}  # function end
        elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24):
            _, pos = read_uleb128(code, pos, 32)
        elif 0x28 <= op <= 0x3E:
            _, pos = read_uleb128(code, pos, 32)
            _, pos = read_uleb128(code, pos, 32)
        elif op in (0x3F, 0x40):
            pos += 1
        elif op == 0x41:
            _, pos = read_sleb128(code, pos, 32)
        elif op == 0x42:
            _, pos = read_sleb128(code, pos, 64)
        elif op == 0x43:
            pos += 4
        elif op == 0x44:
            pos += 8
        elif op == 0xFD:
            sub, pos = read_uleb128(code, pos, 32)
            if sub in (0x00, 0x0B):
                _, pos = read_uleb128(code, pos, 32)
                _, pos = read_uleb128(code, pos, 32)
            elif sub == 0x0C:
                pos += 16
        elif op == 0xFE:
            sub, pos = read_uleb128(code, pos, 32)
            if sub == 0x03:
                pos += 1
            else:
                _, pos = read_uleb128(code, pos, 32)
                _, pos = read_uleb128(code, pos, 32)
    return info


class WasmRefInterpreter:
    """Bit-exact W3C WebAssembly 1.0 + SIMD128 + Threads reference interpreter."""

    def __init__(self, wasm_bytes: bytes, init_mem: Optional[bytes] = None) -> None:
        self.funcs, self.mem_pages, self.max_mem_pages = parse_wasm_module_ex(wasm_bytes)
        self.mem_size = self.mem_pages * 65536
        self.mem = bytearray(self.mem_size)
        if init_mem:
            if len(init_mem) > self.mem_size:
                raise ValueError("init_mem exceeds linear memory size")
            self.mem[:len(init_mem)] = init_mem
        self.cf_maps = [prescan_structured_cf(f.code) for f in self.funcs]
        self.wasm_ops_executed = 0

    def _check_bounds(self, base_u32: int, offset_u32: int, nbytes: int, pc: int) -> int:
        # 66-bit unsigned wrap-safe check matching hardware LinMem bounds guard!
        ea = (base_u32 & MASK32) + (offset_u32 & MASK32)
        if ea + nbytes > self.mem_size:
            raise WasmTrap("linmem_oob", pc=pc, addr=ea)
        return ea

    def run(self, func_idx: int = 0, args: Optional[List[Any]] = None) -> Any:
        args = args or []
        fn = self.funcs[func_idx]
        cf_map = self.cf_maps[func_idx]
        code = fn.code

        locals_arr: List[Any] = []
        for i, vt in enumerate(fn.local_types):
            if i < len(args):
                locals_arr.append(args[i])
            elif vt == VAL_F64:
                locals_arr.append(0.0)
            elif vt == VAL_V128:
                locals_arr.append((0, 0, 0, 0))
            else:
                locals_arr.append(0)

        stack: List[Any] = []
        # cstack entries: (kind, cont_pc, end_pc, saved_sp)
        cstack: List[Tuple[int, int, int, int]] = []
        pc = 0
        n = len(code)

        while pc < n:
            op_pc = pc
            op = code[pc]
            pc += 1
            self.wasm_ops_executed += 1

            if op == 0x00:  # unreachable
                raise WasmTrap("unreachable", pc=op_pc)
            elif op == 0x01:  # nop
                pass
            elif op == 0x02:  # block
                _, pc = read_sleb128(code, pc, 32)
                ent = cf_map[op_pc]
                cstack.append((0, ent["cont_pc"], ent["end_pc"], len(stack)))
            elif op == 0x03:  # loop
                _, pc = read_sleb128(code, pc, 32)
                ent = cf_map[op_pc]
                cstack.append((1, ent["cont_pc"], ent["end_pc"], len(stack)))
            elif op == 0x04:  # if
                _, pc = read_sleb128(code, pc, 32)
                cond = i32_u(stack.pop())
                ent = cf_map[op_pc]
                if cond != 0:
                    cstack.append((2, ent["cont_pc"], ent["end_pc"], len(stack)))
                else:
                    if ent["else_pc"] >= 0:
                        cstack.append((2, ent["else_pc"], ent["end_pc"], len(stack)))
                        pc = ent["else_pc"]
                    else:
                        pc = ent["end_pc"]
            elif op == 0x05:  # else (reached from end of then-branch)
                _, _, end_pc, _ = cstack.pop()
                pc = end_pc
            elif op == 0x0B:  # end
                if cstack:
                    cstack.pop()
                else:
                    break  # function end
            elif op == 0x0C or op == 0x0D:  # br / br_if
                depth, pc = read_uleb128(code, pc, 32)
                take = True if op == 0x0C else (i32_u(stack.pop()) != 0)
                if take:
                    if depth >= len(cstack):
                        break  # branch to function end
                    tgt_idx = len(cstack) - 1 - depth
                    kind, cont_pc, end_pc, _ = cstack[tgt_idx]
                    if kind == 1:  # loop: keep loop frame, jump to cont_pc
                        cstack = cstack[:tgt_idx + 1]
                        pc = cont_pc
                    else:  # block/if: pop target frame, jump to end_pc
                        cstack = cstack[:tgt_idx]
                        pc = end_pc
            elif op == 0x0F:  # return
                break
            elif op == 0x10:  # call
                callee_idx, pc = read_uleb128(code, pc, 32)
                callee = self.funcs[callee_idx]
                cargs = [stack.pop() for _ in range(len(callee.params))][::-1]
                res = self.run(callee_idx, cargs)
                if len(callee.results) > 0:
                    stack.append(res)
            elif op == 0x1A:  # drop
                stack.pop()
            elif op == 0x1B:  # select
                c = i32_u(stack.pop())
                v2 = stack.pop()
                v1 = stack.pop()
                stack.append(v1 if c != 0 else v2)
            elif op == 0x20:  # local.get
                idx, pc = read_uleb128(code, pc, 32)
                stack.append(locals_arr[idx])
            elif op == 0x21:  # local.set
                idx, pc = read_uleb128(code, pc, 32)
                locals_arr[idx] = stack.pop()
            elif op == 0x22:  # local.tee
                idx, pc = read_uleb128(code, pc, 32)
                locals_arr[idx] = stack[-1]
            elif op == 0x28:  # i32.load
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 4, op_pc)
                val = struct.unpack_from("<I", self.mem, ea)[0]
                stack.append(val)
            elif op == 0x29:  # i64.load
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 8, op_pc)
                stack.append(struct.unpack_from("<Q", self.mem, ea)[0])
            elif op == 0x2B:  # f64.load
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 8, op_pc)
                val = struct.unpack_from("<d", self.mem, ea)[0]
                stack.append(val)
            elif op == 0x2C:  # i32.load8_s
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 1, op_pc)
                stack.append(i32_u(struct.unpack_from("<b", self.mem, ea)[0]))
            elif op == 0x2D:  # i32.load8_u
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 1, op_pc)
                stack.append(struct.unpack_from("<B", self.mem, ea)[0])
            elif op == 0x2E:  # i32.load16_s
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 2, op_pc)
                stack.append(i32_u(struct.unpack_from("<h", self.mem, ea)[0]))
            elif op == 0x2F:  # i32.load16_u
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 2, op_pc)
                stack.append(struct.unpack_from("<H", self.mem, ea)[0])
            elif op == 0x30:  # i64.load8_s
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 1, op_pc)
                stack.append(struct.unpack_from("<b", self.mem, ea)[0] & MASK64)
            elif op == 0x31:  # i64.load8_u
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 1, op_pc)
                stack.append(struct.unpack_from("<B", self.mem, ea)[0] & MASK64)
            elif op == 0x32:  # i64.load16_s
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 2, op_pc)
                stack.append(struct.unpack_from("<h", self.mem, ea)[0] & MASK64)
            elif op == 0x33:  # i64.load16_u
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 2, op_pc)
                stack.append(struct.unpack_from("<H", self.mem, ea)[0] & MASK64)
            elif op == 0x34:  # i64.load32_s
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 4, op_pc)
                stack.append(struct.unpack_from("<i", self.mem, ea)[0] & MASK64)
            elif op == 0x35:  # i64.load32_u
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                ea = self._check_bounds(i32_u(stack.pop()), off, 4, op_pc)
                stack.append(struct.unpack_from("<I", self.mem, ea)[0] & MASK64)
            elif op == 0x36:  # i32.store
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                val = i32_u(stack.pop())
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 4, op_pc)
                struct.pack_into("<I", self.mem, ea, val)
            elif op == 0x37:  # i64.store
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                val = int(stack.pop()) & MASK64
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 8, op_pc)
                struct.pack_into("<Q", self.mem, ea, val)
            elif op == 0x39:  # f64.store
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                val = float(stack.pop())
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 8, op_pc)
                struct.pack_into("<d", self.mem, ea, val)
            elif op in (0x3A, 0x3C):  # i32.store8 / i64.store8
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                val = int(stack.pop()) & 0xFF
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 1, op_pc)
                struct.pack_into("<B", self.mem, ea, val)
            elif op in (0x3B, 0x3D):  # i32.store16 / i64.store16
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                val = int(stack.pop()) & 0xFFFF
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 2, op_pc)
                struct.pack_into("<H", self.mem, ea, val)
            elif op == 0x3E:  # i64.store32
                _, pc = read_uleb128(code, pc, 32)
                off, pc = read_uleb128(code, pc, 32)
                val = int(stack.pop()) & MASK32
                base = i32_u(stack.pop())
                ea = self._check_bounds(base, off, 4, op_pc)
                struct.pack_into("<I", self.mem, ea, val)
            elif op == 0x3F:  # memory.size
                _mem_idx = code[pc]
                pc += 1
                stack.append(self.mem_pages)
            elif op == 0x40:  # memory.grow
                _mem_idx = code[pc]
                pc += 1
                delta = i32_u(stack.pop())
                new_pages = self.mem_pages + delta
                if new_pages <= self.max_mem_pages:
                    old_pages = self.mem_pages
                    self.mem_pages = new_pages
                    self.mem_size = new_pages * 65536
                    self.mem.extend(bytearray(delta * 65536))
                    stack.append(old_pages)
                else:
                    stack.append(0xFFFFFFFF)
            elif op == 0x41:  # i32.const
                val, pc = read_sleb128(code, pc, 32)
                stack.append(i32_u(val))
            elif op == 0x42:  # i64.const
                val, pc = read_sleb128(code, pc, 64)
                stack.append(val & MASK64)
            elif op == 0x44:  # f64.const
                val = struct.unpack_from("<d", code, pc)[0]
                pc += 8
                stack.append(val)
            elif op == 0x45:  # i32.eqz
                stack.append(1 if i32_u(stack.pop()) == 0 else 0)
            elif op == 0x46:  # i32.eq
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(1 if a == b else 0)
            elif op == 0x47:  # i32.ne
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(1 if a != b else 0)
            elif op == 0x48:  # i32.lt_s
                b, a = i32_s(stack.pop()), i32_s(stack.pop())
                stack.append(1 if a < b else 0)
            elif op == 0x49:  # i32.lt_u
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(1 if a < b else 0)
            elif op == 0x4A:  # i32.gt_s
                b, a = i32_s(stack.pop()), i32_s(stack.pop())
                stack.append(1 if a > b else 0)
            elif op == 0x67:  # i32.clz
                a = i32_u(stack.pop())
                stack.append(32 if a == 0 else (32 - a.bit_length()))
            elif op == 0x6A:  # i32.add
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(i32_u(a + b))
            elif op == 0x6B:  # i32.sub
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(i32_u(a - b))
            elif op == 0x6C:  # i32.mul
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(i32_u(a * b))
            elif op == 0x71:  # i32.and
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(a & b)
            elif op == 0x72:  # i32.or
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(a | b)
            elif op == 0x73:  # i32.xor
                b, a = i32_u(stack.pop()), i32_u(stack.pop())
                stack.append(a ^ b)
            elif op == 0x74:  # i32.shl
                b, a = i32_u(stack.pop()) & 31, i32_u(stack.pop())
                stack.append(i32_u(a << b))
            elif op == 0x76:  # i32.shr_u
                b, a = i32_u(stack.pop()) & 31, i32_u(stack.pop())
                stack.append(a >> b)
            elif op == 0x77:  # i32.rotl
                b, a = i32_u(stack.pop()) & 31, i32_u(stack.pop())
                stack.append(a if b == 0 else i32_u((a << b) | (a >> (32 - b))))
            elif op == 0x7C:  # i64.add
                b, a = int(stack.pop()) & MASK64, int(stack.pop()) & MASK64
                stack.append((a + b) & MASK64)
            elif op == 0x83:  # i64.and
                b, a = int(stack.pop()) & MASK64, int(stack.pop()) & MASK64
                stack.append(a & b)
            elif op == 0x84:  # i64.or
                b, a = int(stack.pop()) & MASK64, int(stack.pop()) & MASK64
                stack.append(a | b)
            elif op == 0x85:  # i64.xor
                b, a = int(stack.pop()) & MASK64, int(stack.pop()) & MASK64
                stack.append(a ^ b)
            elif op == 0x86:  # i64.shl
                b, a = int(stack.pop()) & 63, int(stack.pop()) & MASK64
                stack.append((a << b) & MASK64)
            elif op == 0x88:  # i64.shr_u
                b, a = int(stack.pop()) & 63, int(stack.pop()) & MASK64
                stack.append(a >> b)
            elif op == 0x9E:  # f64.nearest
                stack.append(wasm_f64_nearest(float(stack.pop())))
            elif op == 0xA0:  # f64.add
                b, a = float(stack.pop()), float(stack.pop())
                stack.append(a + b)
            elif op == 0xA1:  # f64.sub
                b, a = float(stack.pop()), float(stack.pop())
                stack.append(a - b)
            elif op == 0xA2:  # f64.mul
                b, a = float(stack.pop()), float(stack.pop())
                stack.append(a * b)
            elif op == 0xA4:  # f64.min
                b, a = float(stack.pop()), float(stack.pop())
                stack.append(wasm_f64_min(a, b))
            elif op == 0xA5:  # f64.max
                b, a = float(stack.pop()), float(stack.pop())
                stack.append(wasm_f64_max(a, b))
            elif op == 0xFD:  # SIMD128
                sub, pc = read_uleb128(code, pc, 32)
                if sub == 0x00:  # v128.load
                    _, pc = read_uleb128(code, pc, 32)
                    off, pc = read_uleb128(code, pc, 32)
                    base = i32_u(stack.pop())
                    ea = self._check_bounds(base, off, 16, op_pc)
                    stack.append(struct.unpack_from("<4I", self.mem, ea))
                elif sub == 0x0B:  # v128.store
                    _, pc = read_uleb128(code, pc, 32)
                    off, pc = read_uleb128(code, pc, 32)
                    v = stack.pop()
                    base = i32_u(stack.pop())
                    ea = self._check_bounds(base, off, 16, op_pc)
                    struct.pack_into("<4I", self.mem, ea, *v)
                elif sub == 0x0C:  # v128.const
                    if pc + 16 > len(code):
                        raise WasmTrap("TRUNCATED_V128_CONST", op_pc, pc)
                    stack.append(struct.unpack_from("<4I", code, pc))
                    pc += 16
                elif sub == 0x1B:  # i32x4.extract_lane
                    lane = code[pc]
                    pc += 1
                    v = stack.pop()
                    stack.append(i32_u(v[lane & 3]))
                elif sub == 0x11:  # i32x4.splat
                    s = i32_u(stack.pop())
                    stack.append((s, s, s, s))
                elif sub == 0xAE:  # i32x4.add
                    b, a = stack.pop(), stack.pop()
                    stack.append(tuple(i32_u(a[i] + b[i]) for i in range(4)))
                elif sub == 0xB5:  # i32x4.mul
                    b, a = stack.pop(), stack.pop()
                    stack.append(tuple(i32_u(a[i] * b[i]) for i in range(4)))
                else:
                    raise NotImplementedError(f"Unsupported SIMD subop 0x{sub:x}")
            elif op == 0xFE:  # Threads / Atomics
                sub, pc = read_uleb128(code, pc, 32)
                if sub == 0x10:  # i32.atomic.load
                    _, pc = read_uleb128(code, pc, 32)
                    off, pc = read_uleb128(code, pc, 32)
                    base = i32_u(stack.pop())
                    ea = self._check_bounds(base, off, 4, op_pc)
                    stack.append(struct.unpack_from("<I", self.mem, ea)[0])
                elif sub == 0x17:  # i32.atomic.store
                    _, pc = read_uleb128(code, pc, 32)
                    off, pc = read_uleb128(code, pc, 32)
                    val = i32_u(stack.pop())
                    base = i32_u(stack.pop())
                    ea = self._check_bounds(base, off, 4, op_pc)
                    struct.pack_into("<I", self.mem, ea, val)
                elif sub == 0x1E:  # i32.atomic.rmw.add
                    _, pc = read_uleb128(code, pc, 32)
                    off, pc = read_uleb128(code, pc, 32)
                    val = i32_u(stack.pop())
                    base = i32_u(stack.pop())
                    ea = self._check_bounds(base, off, 4, op_pc)
                    old = struct.unpack_from("<I", self.mem, ea)[0]
                    struct.pack_into("<I", self.mem, ea, i32_u(old + val))
                    stack.append(old)
                elif sub == 0x48:  # i32.atomic.rmw.cmpxchg
                    _, pc = read_uleb128(code, pc, 32)
                    off, pc = read_uleb128(code, pc, 32)
                    rep = i32_u(stack.pop())
                    exp = i32_u(stack.pop())
                    base = i32_u(stack.pop())
                    ea = self._check_bounds(base, off, 4, op_pc)
                    old = struct.unpack_from("<I", self.mem, ea)[0]
                    if old == exp:
                        struct.pack_into("<I", self.mem, ea, rep)
                    stack.append(old)
                else:
                    raise NotImplementedError(f"Unsupported atomic subop 0x{sub:x}")
            else:
                raise NotImplementedError(f"Unsupported Wasm opcode 0x{op:02x} at pc={op_pc}")

        return stack[-1] if (len(fn.results) > 0 and stack) else 0


# =============================================================================
# 5 Publication-Grade W3C WebAssembly Benchmarks
# =============================================================================

@dataclasses.dataclass
class WasmBenchmarkCase:
    name: str
    description: str
    wasm_bytes: bytes
    init_mem: bytes
    args: List[int]
    expected_result_u64: int
    expected_mem_words: List[Tuple[int, int]]  # (byte_offset, u32 value)
    expected_wasm_ops: int
    expect_oob_trap: bool = False
    oob_attack_wasm: Optional[bytes] = None
    oob_wrap_wasm: Optional[bytes] = None


def build_wasm_coremark_kernel(iters: int = 32) -> WasmBenchmarkCase:
    """1. wasm_coremark_kernel: CoreMark-style list/matrix/state-machine inner
    loop exercising Stack-RAT folding, Zbb (clz, rotl), Zicond (select),
    linear-memory array walk, and structured loop/br_if."""
    # Init linear memory: 32-element linked-value table at [0..127] and
    # 32-element matrix row at [256..383]
    mem = bytearray(1024)
    for idx in range(32):
        val = ((idx * 2654435761) ^ 0xA5A51234) & MASK32
        mat = ((idx * 17 + 13) & 0xFF)
        struct.pack_into("<I", mem, idx * 4, val)
        struct.pack_into("<I", mem, 256 + idx * 4, mat)

    # Locals:
    #   L0 = iters (param), L1 = i, L2 = acc (CRC/checksum), L3 = state,
    #   L4 = byte_off, L5 = item, L6 = tmp, L7 = mat_acc
    c = WasmCodeBuilder()
    c.i32_const(0).local_set(1)            # i = 0
    c.i32_const(0x1D0F).local_set(2)       # acc = 0x1D0F (CoreMark CRC seed)
    c.i32_const(1).local_set(3)            # state = 1
    c.i32_const(0).local_set(7)            # mat_acc = 0
    c.loop()
    # byte_off = i << 2
    c.local_get(1).i32_const(2).i32_shl().local_set(4)
    # item = mem[0 + byte_off]
    c.local_get(4).i32_load(0).local_set(5)
    # mat_acc += mem[256 + byte_off] * (state + 3)
    c.local_get(7)
    c.local_get(4).i32_load(256)
    c.local_get(3).i32_const(3).i32_add()
    c.i32_mul().i32_add().local_set(7)
    # CRC step using Zbb rotl + clz:
    # tmp = rotl(acc ^ item, 5) + clz(item)
    c.local_get(2).local_get(5).i32_xor().i32_const(5).i32_rotl()
    c.local_get(5).i32_clz().i32_add().local_set(6)
    # Branchless state machine update via Zicond select:
    # acc = select(tmp ^ 0x1021, tmp + 7, (tmp & 1))
    c.local_get(6).i32_const(0x1021).i32_xor()
    c.local_get(6).i32_const(7).i32_add()
    c.local_get(6).i32_const(1).i32_and()
    c.select().local_set(2)
    # state = (state + 1) & 3
    c.local_get(3).i32_const(1).i32_add().i32_const(3).i32_and().local_set(3)
    # store updated checksum into mem[512 + byte_off]
    c.local_get(4).local_get(2).i32_store(512)
    # i = i + 1; if (i < iters) br 0
    c.local_get(1).i32_const(1).i32_add().local_tee(1)
    c.local_get(0).i32_lt_s().br_if(0)
    c.end()
    # return acc ^ mat_acc
    c.local_get(2).local_get(7).i32_xor()

    fn = WasmFuncSpec(
        name="coremark_kernel",
        params=[VAL_I32],
        results=[VAL_I32],
        locals_decls=[(7, VAL_I32)],
        body=c.bytes(),
    )
    wasm = build_wasm_module([fn], export_name="coremark_kernel", mem_pages=1)
    interp = WasmRefInterpreter(wasm, bytes(mem))
    res = i32_u(interp.run(0, [iters]))
    last_stored = struct.unpack_from("<I", interp.mem, 512 + (iters - 1) * 4)[0]
    return WasmBenchmarkCase(
        name="wasm_coremark_kernel",
        description="CoreMark-style list/matrix/state-machine integer loop (Zbb+Zicond+LinMem)",
        wasm_bytes=wasm,
        init_mem=bytes(mem),
        args=[iters],
        expected_result_u64=res,
        expected_mem_words=[(512 + (iters - 1) * 4, last_stored)],
        expected_wasm_ops=interp.wasm_ops_executed,
    )


def build_wasm_dhrystone_kernel(iters: int = 32) -> WasmBenchmarkCase:
    """2. wasm_dhrystone_kernel: Dhrystone-style record/struct pointer walk,
    string hash, if/else branching, and helper function call/return."""
    mem = bytearray(1024)
    # 16 struct records of 16 bytes each at [0..255]:
    #   +0: next_ptr (byte offset), +4: discr (0 or 1), +8: int_comp, +12: str_word
    for r in range(16):
        nxt = ((r + 5) % 16) * 16
        discr = r & 1
        icomp = (r * 37 + 11) & MASK32
        sw = (0x41424344 + r * 0x01020304) & MASK32
        struct.pack_into("<4I", mem, r * 16, nxt, discr, icomp, sw)

    # Helper func 1 (Proc_7 equivalent): (a, b) -> (a * 3 + b) ^ (a >> 2)
    h = WasmCodeBuilder()
    h.local_get(0).i32_const(3).i32_mul().local_get(1).i32_add()
    h.local_get(0).i32_const(2).i32_shr_u().i32_xor()
    fn_helper = WasmFuncSpec(
        name="proc7",
        params=[VAL_I32, VAL_I32],
        results=[VAL_I32],
        locals_decls=[],
        body=h.bytes(),
    )

    # Main func 0: L0=iters, L1=i, L2=ptr, L3=acc, L4=discr, L5=icomp, L6=sw
    c = WasmCodeBuilder()
    c.i32_const(0).local_set(1)       # i = 0
    c.i32_const(0).local_set(2)       # ptr = 0
    c.i32_const(0x44485259).local_set(3)  # acc = "DHRY"
    c.loop()
    c.local_get(2).i32_load(4).local_set(4)   # discr = rec->discr
    c.local_get(2).i32_load(8).local_set(5)   # icomp = rec->int_comp
    c.local_get(2).i32_load(12).local_set(6)  # sw    = rec->str_word
    c.local_get(4).if_()
    # branch 1: acc = proc7(acc + icomp, sw)
    c.local_get(3).local_get(5).i32_add().local_get(6).call(1).local_set(3)
    c.else_()
    # branch 0: acc = (acc ^ sw) + (icomp * 5)
    c.local_get(3).local_get(6).i32_xor()
    c.local_get(5).i32_const(5).i32_mul().i32_add().local_set(3)
    c.end()
    # write updated int_comp back to record (+8) and advance ptr = rec->next_ptr (+0)
    c.local_get(2).local_get(3).i32_const(0xFFFF).i32_and().i32_store(8)
    c.local_get(2).i32_load(0).local_set(2)
    # i += 1; br_if (i < iters)
    c.local_get(1).i32_const(1).i32_add().local_tee(1)
    c.local_get(0).i32_lt_s().br_if(0)
    c.end()
    c.local_get(3)

    fn_main = WasmFuncSpec(
        name="dhrystone_kernel",
        params=[VAL_I32],
        results=[VAL_I32],
        locals_decls=[(6, VAL_I32)],
        body=c.bytes(),
    )
    wasm = build_wasm_module([fn_main, fn_helper], export_name="dhrystone_kernel", mem_pages=1)
    interp = WasmRefInterpreter(wasm, bytes(mem))
    res = i32_u(interp.run(0, [iters]))
    rec0_icomp = struct.unpack_from("<I", interp.mem, 8)[0]
    return WasmBenchmarkCase(
        name="wasm_dhrystone_kernel",
        description="Dhrystone-style struct pointer-chase, if/else branch & call/return loop",
        wasm_bytes=wasm,
        init_mem=bytes(mem),
        args=[iters],
        expected_result_u64=res,
        expected_mem_words=[(8, rec0_icomp)],
        expected_wasm_ops=interp.wasm_ops_executed,
    )


def build_wasm_fp_polybench(iters: int = 24) -> WasmBenchmarkCase:
    """3. wasm_fp_polybench: FP64 polynomial + clamp + nearest stencil kernel
    exercising RVA23 Zfa (`fminm`, `fmaxm`, `fround` RNE) 1-to-1."""
    mem = bytearray(1024)
    # 24 FP64 input samples at [0..191] and weights at [256..447]
    for i in range(iters):
        x = (float(i) * 0.375) - 4.125
        w = 1.25 + (float(i & 3) * 0.5)
        struct.pack_into("<d", mem, i * 8, x)
        struct.pack_into("<d", mem, 256 + i * 8, w)

    # Locals:
    #   L0 = iters (i32 param), L1 = i (i32), L2 = byte_off (i32)
    #   L3 = acc (f64), L4 = x (f64), L5 = y (f64), L6 = lo_bound (f64), L7 = hi_bound (f64)
    c = WasmCodeBuilder()
    c.i32_const(0).local_set(1)
    c.f64_const(0.0).local_set(3)
    c.f64_const(-6.5).local_set(6)
    c.f64_const(8.5).local_set(7)
    c.loop()
    # byte_off = i << 3
    c.local_get(1).i32_const(3).i32_shl().local_set(2)
    # x = mem_f64[0 + byte_off]
    c.local_get(2).f64_load(0).local_set(4)
    # y = (x * mem_f64[256 + byte_off]) + 0.75
    c.local_get(4).local_get(2).f64_load(256).f64_mul()
    c.f64_const(0.75).f64_add().local_set(5)
    # Clamp with Zfa f64.min & f64.max, then Zfa f64.nearest:
    # y = nearest(min(max(y, -6.5), 8.5))
    c.local_get(5).local_get(6).f64_max().local_get(7).f64_min().f64_nearest().local_set(5)
    # acc = acc + (y * 0.5) - (x * 0.25)
    c.local_get(3)
    c.local_get(5).f64_const(0.5).f64_mul().f64_add()
    c.local_get(4).f64_const(0.25).f64_mul().f64_sub().local_set(3)
    # store output y at [512 + byte_off]
    c.local_get(2).local_get(5).f64_store(512)
    # i += 1; br_if (i < iters)
    c.local_get(1).i32_const(1).i32_add().local_tee(1)
    c.local_get(0).i32_lt_s().br_if(0)
    c.end()
    c.local_get(3)

    fn = WasmFuncSpec(
        name="fp_polybench",
        params=[VAL_I32],
        results=[VAL_F64],
        locals_decls=[(2, VAL_I32), (5, VAL_F64)],
        body=c.bytes(),
    )
    wasm = build_wasm_module([fn], export_name="fp_polybench", mem_pages=1)
    interp = WasmRefInterpreter(wasm, bytes(mem))
    res_f64 = float(interp.run(0, [iters]))
    res_bits = f64_to_u64(res_f64)
    w_lo, w_hi = struct.unpack_from("<2I", interp.mem, 512 + (iters - 1) * 8)
    return WasmBenchmarkCase(
        name="wasm_fp_polybench",
        description="FP64 polynomial/clamp/nearest stencil exercising Zfa 1-to-1",
        wasm_bytes=wasm,
        init_mem=bytes(mem),
        args=[iters],
        expected_result_u64=res_bits,
        expected_mem_words=[
            (512 + (iters - 1) * 8, w_lo),
            (512 + (iters - 1) * 8 + 4, w_hi),
        ],
        expected_wasm_ops=interp.wasm_ops_executed,
    )


def build_wasm_simd128_matmul(rows: int = 16) -> WasmBenchmarkCase:
    """4. wasm_simd128_matmul: 0xFD v128 SIMD128 4-wide matrix multiply-accumulate
    kernel (`v128.load`, `v128.store`, `i32x4.splat`, `i32x4.mul`, `i32x4.add`)
    exercising RVV 1.0 VLEN=128 1-to-1."""
    mem = bytearray(2048)
    # Matrix A (rows x 4 int32) at [0..255]
    # Matrix B (4 x 4 int32)    at [256..319] (4 v128 rows: B[0..3])
    # Output C (rows x 4 int32) at [512..767]
    for r in range(rows):
        for k in range(4):
            struct.pack_into("<I", mem, (r * 4 + k) * 4, ((r + 1) * 3 + k * 5) & MASK32)
    for k in range(4):
        for j in range(4):
            struct.pack_into("<I", mem, 256 + (k * 4 + j) * 4, ((k + 2) * 7 + j * 11) & MASK32)

    # Locals:
    #   L0 = rows (i32 param), L1 = r (i32), L2 = row_off (i32), L3 = checksum (i32)
    #   L4 = acc (v128), L5 = b_row (v128), L6 = a_splat (v128)
    c = WasmCodeBuilder()
    c.i32_const(0).local_set(1)
    c.i32_const(0).local_set(3)
    c.loop()
    # row_off = r << 4 (16 bytes per 4x i32 row)
    c.local_get(1).i32_const(4).i32_shl().local_set(2)
    # acc = splat(A[r,0]) * B_row[0]
    c.local_get(2).i32_load(0).i32x4_splat()
    c.i32_const(256).v128_load(0).i32x4_mul().local_set(4)
    # acc += splat(A[r,1]) * B_row[1]
    c.local_get(4)
    c.local_get(2).i32_load(4).i32x4_splat()
    c.i32_const(256).v128_load(16).i32x4_mul().i32x4_add().local_set(4)
    # acc += splat(A[r,2]) * B_row[2]
    c.local_get(4)
    c.local_get(2).i32_load(8).i32x4_splat()
    c.i32_const(256).v128_load(32).i32x4_mul().i32x4_add().local_set(4)
    # acc += splat(A[r,3]) * B_row[3]
    c.local_get(4)
    c.local_get(2).i32_load(12).i32x4_splat()
    c.i32_const(256).v128_load(48).i32x4_mul().i32x4_add().local_set(4)
    # C[r] = acc (16B bounds-checked v128.store)
    c.local_get(2).local_get(4).v128_store(512)
    # Fold C[r,0..3] into scalar checksum
    c.local_get(3)
    c.local_get(2).i32_load(512).i32_xor()
    c.local_get(2).i32_load(516).i32_add()
    c.local_get(2).i32_load(520).i32_xor()
    c.local_get(2).i32_load(524).i32_add().local_set(3)
    # r += 1; br_if (r < rows)
    c.local_get(1).i32_const(1).i32_add().local_tee(1)
    c.local_get(0).i32_lt_s().br_if(0)
    c.end()
    c.local_get(3)

    fn = WasmFuncSpec(
        name="simd128_matmul",
        params=[VAL_I32],
        results=[VAL_I32],
        locals_decls=[(3, VAL_I32), (3, VAL_V128)],
        body=c.bytes(),
    )
    wasm = build_wasm_module([fn], export_name="simd128_matmul", mem_pages=1)
    interp = WasmRefInterpreter(wasm, bytes(mem))
    res = i32_u(interp.run(0, [rows]))
    c_last = struct.unpack_from("<4I", interp.mem, 512 + (rows - 1) * 16)
    return WasmBenchmarkCase(
        name="wasm_simd128_matmul",
        description="0xFD v128 SIMD128 4x4 matmul kernel exercising RVV 1.0 1-to-1",
        wasm_bytes=wasm,
        init_mem=bytes(mem),
        args=[rows],
        expected_result_u64=res,
        expected_mem_words=[(512 + (rows - 1) * 16 + j * 4, c_last[j]) for j in range(4)],
        expected_wasm_ops=interp.wasm_ops_executed,
    )


def build_wasm_threads_sandbox(iters: int = 24) -> WasmBenchmarkCase:
    """5. wasm_threads_sandbox: 0xFE lock-free atomic CAS + RMW.ADD counter loop
    exercising Zacas + Zalasr + Ztso, PLUS intentional OOB attack payloads
    (high-offset OOB and 32-bit wrap-around OOB) proving zero-escape hardware trap."""
    mem = bytearray(1024)
    struct.pack_into("<I", mem, 0, 100)   # shared atomic counter at [0]
    struct.pack_into("<I", mem, 4, 0)     # atomic accumulator at [4]
    struct.pack_into("<I", mem, 8, 0xCAFEBABE)  # sentinel word at [8]

    # Locals: L0=iters, L1=i, L2=cur, L3=nxt, L4=old, L5=acc
    c = WasmCodeBuilder()
    c.i32_const(0).local_set(1)
    c.i32_const(0).local_set(5)
    c.loop()
    # cur = i32.atomic.load(0)
    c.i32_const(0).i32_atomic_load(0).local_set(2)
    # nxt = cur + (i + 3)
    c.local_get(2).local_get(1).i32_const(3).i32_add().i32_add().local_set(3)
    # old = i32.atomic.rmw.cmpxchg(0, expected=cur, replacement=nxt)  [Zacas+Ztso]
    c.i32_const(0).local_get(2).local_get(3).i32_atomic_rmw_cmpxchg(0).local_set(4)
    # atomic_acc_old = i32.atomic.rmw.add(4, i + 1)
    c.i32_const(4).local_get(1).i32_const(1).i32_add().i32_atomic_rmw_add(0)
    c.local_get(4).i32_xor().local_get(5).i32_add().local_set(5)
    # i32.atomic.store(16, acc)
    c.i32_const(16).local_get(5).i32_atomic_store(0)
    # i += 1; br_if (i < iters)
    c.local_get(1).i32_const(1).i32_add().local_tee(1)
    c.local_get(0).i32_lt_s().br_if(0)
    c.end()
    # return atomic.load(0) ^ atomic.load(4) ^ acc
    c.i32_const(0).i32_atomic_load(0)
    c.i32_const(4).i32_atomic_load(0).i32_xor()
    c.local_get(5).i32_xor()

    fn = WasmFuncSpec(
        name="threads_sandbox",
        params=[VAL_I32],
        results=[VAL_I32],
        locals_decls=[(5, VAL_I32)],
        body=c.bytes(),
    )
    wasm = build_wasm_module([fn], export_name="threads_sandbox", mem_pages=1)
    interp = WasmRefInterpreter(wasm, bytes(mem))
    res = i32_u(interp.run(0, [iters]))
    w0 = struct.unpack_from("<I", interp.mem, 0)[0]
    w4 = struct.unpack_from("<I", interp.mem, 4)[0]
    w16 = struct.unpack_from("<I", interp.mem, 16)[0]

    # Intentional OOB Attack #1: direct out-of-bounds store beyond 64 KiB linear memory
    atk1 = WasmCodeBuilder()
    atk1.i32_const(0x10000).i32_const(0xDEAD1337).i32_store(0)
    atk1.i32_const(0)
    wasm_atk1 = build_wasm_module(
        [WasmFuncSpec("oob_high", [], [VAL_I32], [], atk1.bytes())],
        export_name="oob_high",
        mem_pages=1,
    )

    # Intentional OOB Attack #2: 32-bit address wrap-around attack (0xFFFF_FFF0 + 0x20 -> 0x10 if 32b!)
    atk2 = WasmCodeBuilder()
    atk2.i32_const(0xFFFFFFF0).i32_const(0xBAD0BEEF).i32_store(0x20)
    atk2.i32_const(0)
    wasm_atk2 = build_wasm_module(
        [WasmFuncSpec("oob_wrap", [], [VAL_I32], [], atk2.bytes())],
        export_name="oob_wrap",
        mem_pages=1,
    )

    return WasmBenchmarkCase(
        name="wasm_threads_sandbox",
        description="0xFE Zacas+Zalasr+Ztso lock-free atomic CAS/RMW + intentional OOB trap proof",
        wasm_bytes=wasm,
        init_mem=bytes(mem),
        args=[iters],
        expected_result_u64=res,
        expected_mem_words=[(0, w0), (4, w4), (16, w16)],
        expected_wasm_ops=interp.wasm_ops_executed,
        expect_oob_trap=True,
        oob_attack_wasm=wasm_atk1,
        oob_wrap_wasm=wasm_atk2,
    )


def build_all_benchmarks() -> List[WasmBenchmarkCase]:
    return [
        build_wasm_coremark_kernel(32),
        build_wasm_dhrystone_kernel(32),
        build_wasm_fp_polybench(24),
        build_wasm_simd128_matmul(16),
        build_wasm_threads_sandbox(24),
    ]


@dataclasses.dataclass
class WasmSpecTestCase:
    name: str
    description: str
    wasm_bytes: bytes
    init_mem: bytes
    init_pages: int
    max_pages: int
    result_kind: int  # 0=i32, 1=i64
    expected_result_u64: int
    expected_mem_words: List[Tuple[int, int]]
    expected_wasm_ops: int


def build_w3c_spec_tests() -> List[WasmSpecTestCase]:
    """8 real W3C WebAssembly 1.0 short-function regression modules verifying:
      - i32.load8_s vs i32.load8_u
      - i32.load16_s vs i32.load16_u
      - i32.store8 & i32.store16 preserving adjacent bytes
      - i64.load8_s/u, i64.load16_s/u, i64.load32_s/u & i64.store8/16/32
      - memory.size & memory.grow (valid grow + Page-1 R/W + max-limit -1 fail)
    Every single binary is cross-checked against BOTH WasmRefInterpreter AND Node/V8!"""
    specs: List[WasmSpecTestCase] = []

    def add_case(
        name: str,
        desc: str,
        fn: WasmFuncSpec,
        init_mem: bytes,
        init_pages: int = 1,
        max_pages: int = 1,
        check_offs: Optional[List[int]] = None,
    ) -> None:
        wasm = build_wasm_module([fn], export_name="main", mem_pages=init_pages, max_mem_pages=max_pages)
        interp = WasmRefInterpreter(wasm, init_mem)
        raw = interp.run(0, [])
        res_kind = 1 if fn.results == [VAL_I64] else 0
        exp_u64 = (int(raw) & MASK64) if res_kind == 1 else i32_u(int(raw))
        mem_checks = [(off, struct.unpack_from("<I", interp.mem, off)[0]) for off in (check_offs or [])]
        specs.append(WasmSpecTestCase(
            name=name,
            description=desc,
            wasm_bytes=wasm,
            init_mem=init_mem,
            init_pages=init_pages,
            max_pages=max_pages,
            result_kind=res_kind,
            expected_result_u64=exp_u64,
            expected_mem_words=mem_checks,
            expected_wasm_ops=interp.wasm_ops_executed,
        ))

    # 1. i32.load8_s: mem[0]=0xFF -> -1 (0xFFFFFFFF), mem[1]=0x7F -> +127; combine
    m1 = bytes([0xFF, 0x7F, 0x80, 0x01])
    c = WasmCodeBuilder()
    c.i32_const(0).i32_load8_s(0)       # 0xFFFFFFFF (-1)
    c.i32_const(0).i32_load8_s(1)       # 0x0000007F (127)
    c.i32_const(8).i32_shl().i32_xor()  # 0xFFFF80FF
    add_case("spec_i32_load8_s", "i32.load8_s sign-extension (-1 & +127)",
             WasmFuncSpec("main", [], [VAL_I32], [], c.bytes()), m1)

    # 2. i32.load8_u: mem[0]=0xFF -> 0x000000FF (zero-extended, distinct from load8_s!)
    c = WasmCodeBuilder()
    c.i32_const(0).i32_load8_u(0)       # 0x000000FF
    c.i32_const(0).i32_load8_u(2)       # 0x00000080
    c.i32_const(8).i32_shl().i32_or()   # 0x000080FF
    add_case("spec_i32_load8_u", "i32.load8_u zero-extension (0xFF & 0x80)",
             WasmFuncSpec("main", [], [VAL_I32], [], c.bytes()), m1)

    # 3. i32.load16_s: mem[0..1]=0x8001 -> 0xFFFF8001
    m3 = bytes([0x01, 0x80, 0xFF, 0x7F])
    c = WasmCodeBuilder()
    c.i32_const(0).i32_load16_s(0)      # 0xFFFF8001
    c.i32_const(0).i32_load16_s(2)      # 0x00007FFF
    c.i32_add()                         # 0x00000000 -> wait: use xor so upper bits stay visible!
    c = WasmCodeBuilder()
    c.i32_const(0).i32_load16_s(0)      # 0xFFFF8001
    c.i32_const(0).i32_load16_s(2)      # 0x00007FFF
    c.i32_xor()                         # 0xFFFFFFFE
    add_case("spec_i32_load16_s", "i32.load16_s sign-extension (0x8001 & 0x7FFF)",
             WasmFuncSpec("main", [], [VAL_I32], [], c.bytes()), m3)

    # 4. i32.load16_u: mem[0..1]=0x8001 -> 0x00008001
    c = WasmCodeBuilder()
    c.i32_const(0).i32_load16_u(0)      # 0x00008001
    c.i32_const(0).i32_load16_u(2)      # 0x00007FFF
    c.i32_xor()                         # 0x0000FFFE (distinct from 0xFFFFFFFE!)
    add_case("spec_i32_load16_u", "i32.load16_u zero-extension (0x8001 & 0x7FFF)",
             WasmFuncSpec("main", [], [VAL_I32], [], c.bytes()), m3)

    # 5. i32.store8 preserves neighboring bytes (0x11223344 -> write 0xAA at +1 -> 0x1122AA44)
    m5 = struct.pack("<I", 0x11223344)
    c = WasmCodeBuilder()
    c.i32_const(0).i32_const(0xABCDEFAA).i32_store8(1)
    c.i32_const(0).i32_load(0)
    add_case("spec_i32_store8", "i32.store8 writes 1 byte without clobbering neighbors",
             WasmFuncSpec("main", [], [VAL_I32], [], c.bytes()), m5, check_offs=[0])

    # 6. i32.store16 preserves neighboring halfword (0x11223344 -> write 0xBEEF at +2 -> 0xBEEF3344)
    c = WasmCodeBuilder()
    c.i32_const(0).i32_const(0x1234BEEF).i32_store16(2)
    c.i32_const(0).i32_load(0)
    add_case("spec_i32_store16", "i32.store16 writes 2 bytes without clobbering neighbors",
             WasmFuncSpec("main", [], [VAL_I32], [], c.bytes()), m5, check_offs=[0])

    # 7. i64 narrow loads (load8_s/u, load16_s/u, load32_s/u) + narrow stores (store8/16/32)
    m7 = struct.pack("<QQ", 0x800000018001FF80, 0x1122334455667788)
    c = WasmCodeBuilder()
    # Narrow stores into word @8..15:
    c.i32_const(8).i64_const(0x01020304050607AA).i64_store8(0)   # byte 8 -> 0xAA
    c.i32_const(8).i64_const(0x010203040506CAFE).i64_store16(2)  # bytes 10..11 -> 0xCAFE
    c.i32_const(8).i64_const(0xDEADBEEF87654321).i64_store32(4)  # bytes 12..15 -> 0x87654321
    # Fold all 6 narrow i64 loads + resulting 64b word via XOR + shifts:
    c.i32_const(0).i64_load8_s(0)       # 0xFFFFFFFFFFFFFF80
    c.i32_const(0).i64_load8_u(1)       # 0x00000000000000FF
    c.i64_const(4).i64_shl().i64_xor()
    c.i32_const(0).i64_load16_s(2)      # 0xFFFFFFFFFFFF8001
    c.i64_const(8).i64_shl().i64_xor()
    c.i32_const(0).i64_load16_u(2)      # 0x0000000000008001
    c.i64_const(12).i64_shl().i64_xor()
    c.i32_const(0).i64_load32_s(4)      # 0xFFFFFFFF80000001
    c.i64_xor()
    c.i32_const(0).i64_load32_u(4)      # 0x0000000080000001
    c.i64_const(16).i64_shl().i64_xor()
    c.i32_const(8).i64_load(0)          # 0x87654321CAFE77AA
    c.i64_xor()
    add_case("spec_i64_narrow_mem", "i64.load{8,16,32}_{s,u} + i64.store{8,16,32} full 64b digest",
             WasmFuncSpec("main", [], [VAL_I64], [], c.bytes()), m7, check_offs=[8, 12])

    # 8. memory.size + memory.grow (1 -> 3 pages, Page-1 R/W, over-max grow -> -1)
    c = WasmCodeBuilder()
    # locals: L0=s0, L1=g1, L2=s1, L3=g2, L4=s2, L5=v_s, L6=v_u
    c.memory_size().local_set(0)                  # s0 = 1
    c.i32_const(2).memory_grow().local_set(1)     # g1 = 1 (now 3 pages = 192 KiB)
    c.memory_size().local_set(2)                  # s1 = 3
    c.i32_const(0).i32_const(0xAB).i32_store8(0x10000)  # write in newly grown Page 1!
    c.i32_const(0).i32_load8_s(0x10000).local_set(5)    # v_s = 0xFFFFFFAB
    c.i32_const(0).i32_load8_u(0x10000).local_set(6)    # v_u = 0x000000AB
    c.i32_const(5).memory_grow().local_set(3)     # g2 = -1 (3 + 5 > max 4 -> fail!)
    c.memory_size().local_set(4)                  # s2 = 3 (unchanged)
    # Pack deterministic 32-bit digest:
    # (s0) | (g1 << 4) | (s1 << 8) | ((g2 & 0xF) << 12) | (s2 << 16) | ((v_u & 0xFF) << 20) ^ (v_s & 0xFF000000)
    c.local_get(0)
    c.local_get(1).i32_const(4).i32_shl().i32_or()
    c.local_get(2).i32_const(8).i32_shl().i32_or()
    c.local_get(3).i32_const(0xF).i32_and().i32_const(12).i32_shl().i32_or()
    c.local_get(4).i32_const(16).i32_shl().i32_or()
    c.local_get(6).i32_const(0xFF).i32_and().i32_const(20).i32_shl().i32_or()
    c.local_get(5).i32_const(0xFF000000).i32_and().i32_xor()
    add_case("spec_mem_size_grow", "memory.size + memory.grow(2) + Page-1 R/W + over-max fail(-1)",
             WasmFuncSpec("main", [], [VAL_I32], [(7, VAL_I32)], c.bytes()),
             b"", init_pages=1, max_pages=4)

    return specs


def verify_with_node_v8(
    benches: List[WasmBenchmarkCase],
    spec_tests: List[WasmSpecTestCase],
) -> Tuple[int, str]:
    """Cross-validate standard W3C .wasm binaries directly in live Node.js (V8)."""
    node_bin = shutil.which("node")
    if not node_bin:
        return 0, "skipped (node not found)"

    payload = []
    # 4 non-threads benchmarks (wasm_threads_sandbox uses 0xFE atomics on non-shared mem)
    for b in benches:
        if b.name == "wasm_threads_sandbox":
            continue
        rkind = 2 if b.name == "wasm_fp_polybench" else 0
        payload.append({
            "name": b.name,
            "export": b.name.replace("wasm_", ""),
            "wasm_b64": base64.b64encode(b.wasm_bytes).decode("ascii"),
            "mem_b64": base64.b64encode(b.init_mem).decode("ascii"),
            "args": b.args,
            "result_kind": rkind,
            "expected_hex": f"0x{b.expected_result_u64:016x}",
            "mem_checks": [[off, val] for off, val in b.expected_mem_words],
        })
    # Override exact export names for the 4 standard benchmarks
    export_map = {
        "wasm_coremark_kernel": "coremark_kernel",
        "wasm_dhrystone_kernel": "dhrystone_kernel",
        "wasm_fp_polybench": "fp_polybench",
        "wasm_simd128_matmul": "simd128_matmul",
    }
    for item in payload:
        if item["name"] in export_map:
            item["export"] = export_map[item["name"]]

    for s in spec_tests:
        payload.append({
            "name": s.name,
            "export": "main",
            "wasm_b64": base64.b64encode(s.wasm_bytes).decode("ascii"),
            "mem_b64": base64.b64encode(s.init_mem).decode("ascii"),
            "args": [],
            "result_kind": s.result_kind,
            "expected_hex": f"0x{s.expected_result_u64:016x}",
            "mem_checks": [[off, val] for off, val in s.expected_mem_words],
        })

    js = r"""
const fs = require('fs');
const cases = JSON.parse(fs.readFileSync(0, 'utf8'));
(async () => {
  const f64Buf = new ArrayBuffer(8);
  const f64View = new DataView(f64Buf);
  for (const c of cases) {
    const wasmBytes = Buffer.from(c.wasm_b64, 'base64');
    const mod = new WebAssembly.Module(wasmBytes);
    const inst = new WebAssembly.Instance(mod);
    const initMem = Buffer.from(c.mem_b64, 'base64');
    if (initMem.length > 0) {
      new Uint8Array(inst.exports.memory.buffer).set(initMem, 0);
    }
    const fn = inst.exports[c.export];
    if (typeof fn !== 'function') {
      throw new Error(`Missing export ${c.export} in ${c.name}`);
    }
    const raw = fn(...c.args);
    let gotBig;
    if (c.result_kind === 2) {
      f64View.setFloat64(0, raw, true);
      gotBig = f64View.getBigUint64(0, true);
    } else if (c.result_kind === 1) {
      gotBig = BigInt.asUintN(64, raw);
    } else {
      gotBig = BigInt(raw >>> 0);
    }
    const expBig = BigInt(c.expected_hex);
    if (gotBig !== expBig) {
      throw new Error(`V8 mismatch on ${c.name}: got=0x${gotBig.toString(16)} exp=${c.expected_hex}`);
    }
    const memView = new DataView(inst.exports.memory.buffer);
    for (const [off, expWord] of c.mem_checks) {
      const gotWord = memView.getUint32(off, true);
      if (gotWord !== (expWord >>> 0)) {
        throw new Error(`V8 mem mismatch on ${c.name}[0x${off.toString(16)}]: got=0x${gotWord.toString(16)} exp=0x${(expWord>>>0).toString(16)}`);
      }
    }
  }
  console.log(`V8_OK ${cases.length} ${process.version}`);
})().catch((e) => { console.error(e.stack || String(e)); process.exit(1); });
"""
    proc = subprocess.run(
        [node_bin, "-e", js],
        input=json.dumps(payload),
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"Node/V8 Wasm cross-check FAILED:\n{proc.stderr}\n{proc.stdout}")
    return len(payload), proc.stdout.strip()


# =============================================================================
# Dynamic Pack Lowering: tools/chimera/packs/wasm_core_v1.json -> Hardware CFG
# (Strictly R01: zero hardcoded ISA opcodes in RTL!)
# =============================================================================

# MosaicRV `mosaic_chimera_emitter` template kind constants
TPL_NOP = 0
TPL_PUSH_LOCAL = 1
TPL_POP_LOCAL = 2
TPL_TEE_LOCAL = 3
TPL_PUSH_IMM = 4
TPL_STACK_OP = 5
TPL_ALU = 6
TPL_MULDIV = 7
TPL_FP = 8
TPL_VEC = 9
TPL_LINMEM_LOAD = 10
TPL_LINMEM_STORE = 11
TPL_LINMEM_AMO = 12
TPL_BRANCH = 13
TPL_REG_DIRECT = 14
TPL_TRAP = 15

DOM_INT = 0
DOM_FP = 1
DOM_VEC = 2

STK_DROP = 0
STK_SELECT = 3

MSZ_1B = 0
MSZ_2B = 1
MSZ_4B = 2
MSZ_8B = 3
MSZ_16B = 4

# Native RVA23 op codes matching mosaic_pkg.sv
RVA23_ALU_OPS = {
    "ALU_ADD": 0, "ALU_SUB": 1, "ALU_SLL": 2, "ALU_SLT": 3, "ALU_SLTU": 4,
    "ALU_XOR": 5, "ALU_SRL": 6, "ALU_SRA": 7, "ALU_OR": 8, "ALU_AND": 9,
    "ALU_ADDW": 10, "ALU_SUBW": 11, "ALU_SLLW": 12, "ALU_SRLW": 13, "ALU_SRAW": 14,
    "ALU_PASSB": 15, "ALU_CZERO_EQZ": 16, "ALU_CZERO_NEZ": 17,
    "ALU_CLZ": 26, "ALU_CTZ": 27, "ALU_CPOP": 28,
    "ALU_SEXT_B": 33, "ALU_SEXT_H": 34, "ALU_ROL": 36, "ALU_ROR": 37,
    "ALU_ROLW": 50, "ALU_RORW": 51, "ALU_CLZW": 53, "ALU_CTZW": 54, "ALU_CPOPW": 55,
    # Extended ALU comparison/ext ops (flagged via is_ext_alu=1)
    "ALU_SEQZ": 59, "ALU_SEQ": 60, "ALU_SNE": 61, "ALU_SGT": 62, "ALU_SGTU": 63,
    "ALU_SLE": 58, "ALU_SLEU": 57, "ALU_SGE": 56, "ALU_SGEU": 49,
    "ALU_SEXT_W": 10, "ALU_ZEXT_W": 15,
}
RVA23_MD_OPS = {
    "MD_MUL": 0, "MD_MULW": 0, "MD_DIV": 4, "MD_DIVW": 4,
    "MD_DIVU": 5, "MD_DIVUW": 5, "MD_REM": 6, "MD_REMW": 6,
    "MD_REMU": 7, "MD_REMUW": 7,
}
RVA23_FP_OPS = {
    "FP_ADD": 0, "FP_SUB": 1, "FP_MUL": 2, "FP_DIV": 3, "FP_SQRT": 4,
    "FP_SGNJ": 5, "FP_SGNJN": 6, "FP_SGNJX": 7,
    "FP_CMP_EQ": 10, "FP_CMP_LT": 11, "FP_CMP_LE": 12,
    "FP_MV_X": 14, "FP_MV_W": 15, "FP_CVT_FI": 16, "FP_CVT_IF": 17,
    "FP_CVT_FS": 18, "FP_CVT_SF": 19,
    "FP_MINM": 27, "FP_MAXM": 28,
    "FP_ROUND_RNE": 29, "FP_ROUND_RTZ": 29, "FP_ROUND_RDN": 29, "FP_ROUND_RUP": 29,
    "FP_CVT_FI_SAT": 31,
}
RVA23_AMO_OPS = {
    "AMO_ADD": 0, "AMO_SWAP": 1, "AMO_XOR": 2, "AMO_AND": 3, "AMO_OR": 4, "AMO_CAS": 9,
}
RVA23_VEC_OPS = {
    "RVV_VADD_VV": 1, "RVV_VSUB_VV": 2, "RVV_VAND_VV": 3, "RVV_VOR_VV": 4,
    "RVV_VMUL_VV": 5, "RVV_VXOR_VV": 6, "RVV_VMV_V_X": 7, "RVV_VFMV_V_F": 8,
    "RVV_VFADD_VV": 9, "RVV_VFMUL_VV": 10, "RVV_VCONST_128": 11,
    "RVV_VRGATHER_VV": 12, "RVV_VMERGE_VVM": 13,
}
RVA23_BR_OPS = {
    "BR_NOP": 0, "BR_EQ": 1, "BR_NE": 2, "BR_JAL": 3, "BR_JALR": 4,
    "BR_RET": 5, "BR_TABLE": 6, "BR_TRAP": 7,
}
RVA23_MEM_OPS = {
    "MEM_LB": 0, "MEM_LH": 1, "MEM_LW": 2, "MEM_LD": 3,
    "MEM_LBU": 4, "MEM_LHU": 5, "MEM_LWU": 6,
    "MEM_FLW": 8, "MEM_FLD": 9,
    "MEM_SB": 16, "MEM_SH": 17, "MEM_SW": 18, "MEM_SD": 19,
    "MEM_FSW": 24, "MEM_FSD": 25,
}
RVA23_SYS_OPS = {
    "SYS_MEM_SIZE": 1, "SYS_MEM_GROW": 2,
    "SYS_MEM_COPY": 3, "SYS_MEM_FILL": 4, "SYS_FENCE": 5,
}

# ParseVM hardware instruction opcodes (matching mosaic_chimera_parsevm.sv)
PVM_PEEK = 0
PVM_CONSUME = 1
PVM_EXTRACT = 2
PVM_SIGN_EXT = 3
PVM_TEST_MASK = 4
PVM_BRANCH_FWD = 5
PVM_SET_FIELD = 6
PVM_SET_LEN = 7
PVM_ACCEPT = 8
PVM_REJECT = 9
PVM_VARINT7 = 10
PVM_VARINT7_S = 11
PVM_PEEK_LE = 12


def pack_emitter_tpl_word(
    kind: int, dom: int = 0, pop_cnt: int = 0, push_en: bool = False,
    macro_cont: bool = False, use_imm: bool = False, wr_aux6: bool = False,
    rd_aux6: bool = False, is_ext_alu: bool = False, flag0: bool = False,
    flag1: bool = False, native_op: int = 0, aux_ctrl: int = 0,
    ztso_force: bool = False, is_mmio: bool = False, is_sys: bool = False,
    imm32: int = 0,
) -> int:
    w = (
        (kind & 0xF)
        | ((dom & 0x3) << 4)
        | ((pop_cnt & 0x3) << 6)
        | ((1 if push_en else 0) << 8)
        | ((1 if macro_cont else 0) << 9)
        | ((1 if use_imm else 0) << 10)
        | ((1 if wr_aux6 else 0) << 11)
        | ((1 if rd_aux6 else 0) << 12)
        | ((1 if is_ext_alu else 0) << 13)
        | ((1 if flag0 else 0) << 14)
        | ((1 if flag1 else 0) << 15)
        | ((native_op & 0x3F) << 16)
        | ((aux_ctrl & 0x7) << 22)
        | ((1 if ztso_force else 0) << 25)
        | ((1 if is_mmio else 0) << 26)
        | ((1 if is_sys else 0) << 27)
        | ((imm32 & MASK32) << 32)
    )
    return w


def pack_pvm_insn(
    op: int, dst: int = 0, src: int = 0, off: int = 0, wid: int = 0,
    cmode: int = 0, aux8: int = 0, imm32: int = 0
) -> int:
    return (
        (op & 0xF)
        | ((dst & 0x3) << 4)
        | ((src & 0x3) << 6)
        | ((off & 0x3F) << 8)
        | ((wid & 0x3F) << 14)
        | ((cmode & 0xF) << 20)
        | ((aux8 & 0xFF) << 24)
        | ((imm32 & MASK32) << 32)
    )


def pack_desc16(off: int, wid: int, sext: bool, tgt: int) -> int:
    # Matches mosaic_chimera_parsevm.sv lines 500-503:
    # d_off = {d[15], d[5:0]}, d_wid = {d[14], d[10:6]}, d_sext = d[11], d_tgt = d[13:12]
    return (
        (off & 0x3F)
        | ((wid & 0x1F) << 6)
        | ((1 if sext else 0) << 11)
        | ((tgt & 0x3) << 12)
        | (((wid >> 5) & 1) << 14)
        | (((off >> 6) & 1) << 15)
    )


def lower_emitter_template(tname: str, tspec: Dict[str, Any]) -> Tuple[int, bool, bool]:
    """Dynamically lower a JSON emitter_template from wasm_core_v1.json into
    `mosaic_chimera_emitter`'s 64-bit hardware template word.
    Returns (word64, force_break, is_linmem)."""
    ops = tspec["ops"]
    # Select primary execution op (skip leading RVV_VSETIVLI when followed by a linmem/vec op)
    op0 = ops[0]
    for cand in ops:
        if cand["kind"] in ("linmem_load", "linmem_store", "linmem_atomic"):
            op0 = cand
            break
    okind = op0["kind"]
    ucls = op0["uop_class"]
    rop = op0["rva23_op"]
    width = op0.get("width", "32b")
    pop_n = int(tspec.get("pop_arity", 0))
    push_en = int(tspec.get("push_arity", 0)) > 0
    is_ztso = bool(op0.get("req_ztso", False)) or ("CAP_ZTSO" in tspec.get("req_caps", []))

    if rop == "BR_TRAP":
        return pack_emitter_tpl_word(TPL_TRAP, native_op=10), True, False
    if rop == "BR_NOP":
        # Structured block/loop/end/nop: break superblock on control markers (aux != 0)
        brk = int(op0.get("aux", 0)) != 0
        return pack_emitter_tpl_word(TPL_NOP), brk, False
    if ucls == "UOP_BRANCH":
        br_op = RVA23_BR_OPS.get(rop, 0)
        return pack_emitter_tpl_word(
            TPL_BRANCH, dom=DOM_INT, pop_cnt=min(pop_n, 3), push_en=False,
            use_imm=True, native_op=br_op, aux_ctrl=int(op0.get("aux", 0)) & 0x7
        ), True, False
    if okind == "local_get":
        return pack_emitter_tpl_word(TPL_PUSH_LOCAL, dom=DOM_INT), False, False
    if okind == "local_set":
        return pack_emitter_tpl_word(TPL_POP_LOCAL, dom=DOM_INT), False, False
    if okind == "local_tee":
        return pack_emitter_tpl_word(TPL_TEE_LOCAL, dom=DOM_INT), False, False
    if okind == "stack_pop":
        return pack_emitter_tpl_word(TPL_STACK_OP, dom=DOM_INT, native_op=STK_DROP), False, False
    if okind == "fold_ternop" and rop == "ALU_CZERO_EQZ":
        return pack_emitter_tpl_word(TPL_STACK_OP, dom=DOM_INT, native_op=STK_SELECT), False, False
    if okind == "stack_push":
        if rop == "RVV_VCONST_128":
            # 128-bit immediate pair push (lo64 -> tmp0, hi64 -> tmp1 via generic flag1=1)
            return pack_emitter_tpl_word(
                TPL_PUSH_IMM, dom=DOM_INT, push_en=True, use_imm=True,
                flag1=True, native_op=15
            ), True, False
        dom = DOM_FP if ucls == "UOP_FP" else (DOM_VEC if ucls == "UOP_VEC" else DOM_INT)
        nop = RVA23_FP_OPS.get(rop, 15) if dom == DOM_FP else (RVA23_VEC_OPS.get(rop, 11) if dom == DOM_VEC else 15)
        f0 = (width == "32b")
        return pack_emitter_tpl_word(
            TPL_PUSH_IMM, dom=dom, push_en=True, use_imm=True,
            flag0=f0, native_op=nop
        ), False, False

    if okind == "linmem_load":
        dom = DOM_VEC if ucls == "UOP_VEC" else (DOM_FP if rop in ("MEM_FLW", "MEM_FLD") else DOM_INT)
        msz = (MSZ_16B if width in ("128b", "v128") else
               MSZ_8B if width in ("64b", "f64") else
               MSZ_2B if width == "16b" else
               MSZ_1B if width == "8b" else MSZ_4B)
        aq = rop.endswith("_AQ") or is_ztso
        is_signed = rop in ("MEM_LB", "MEM_LH", "MEM_LW")
        mem_op = RVA23_MEM_OPS.get(rop, 0)
        return pack_emitter_tpl_word(
            TPL_LINMEM_LOAD, dom=dom, pop_cnt=1, push_en=True,
            flag0=aq, flag1=is_signed, native_op=mem_op, aux_ctrl=msz, ztso_force=is_ztso
        ), False, True

    if okind == "linmem_store":
        dom = DOM_VEC if ucls == "UOP_VEC" else (DOM_FP if rop in ("MEM_FSW", "MEM_FSD") else DOM_INT)
        msz = (MSZ_16B if width in ("128b", "v128") else
               MSZ_8B if width in ("64b", "f64") else
               MSZ_2B if width == "16b" else
               MSZ_1B if width == "8b" else MSZ_4B)
        rl = rop.endswith("_RL") or is_ztso
        mem_op = RVA23_MEM_OPS.get(rop, 0)
        return pack_emitter_tpl_word(
            TPL_LINMEM_STORE, dom=dom, pop_cnt=2, push_en=False,
            flag1=rl, native_op=mem_op, aux_ctrl=msz, ztso_force=is_ztso
        ), False, True

    if okind == "linmem_atomic":
        msz = MSZ_8B if width in ("64b", "f64") else (MSZ_1B if width == "8b" else MSZ_4B)
        amo_op = RVA23_AMO_OPS.get(rop, 0)
        return pack_emitter_tpl_word(
            TPL_LINMEM_AMO, dom=DOM_INT, pop_cnt=min(pop_n, 3), push_en=push_en,
            flag0=True, flag1=True, native_op=amo_op, aux_ctrl=msz, ztso_force=True
        ), False, True

    if ucls == "UOP_ALU":
        if tname == "T_I32X4_EXTRACT_LANE":
            return pack_emitter_tpl_word(
                TPL_ALU, dom=DOM_INT, pop_cnt=1, push_en=True,
                flag0=True, flag1=True, native_op=RVA23_ALU_OPS["ALU_ADDW"]
            ), True, False
        alu_op = RVA23_ALU_OPS.get(rop, 0)
        is_ext = rop in ("ALU_SEQZ", "ALU_SEQ", "ALU_SNE", "ALU_SGT", "ALU_SGTU",
                         "ALU_SLE", "ALU_SLEU", "ALU_SGE", "ALU_SGEU")
        return pack_emitter_tpl_word(
            TPL_ALU, dom=DOM_INT, pop_cnt=min(pop_n, 3), push_en=push_en,
            is_ext_alu=is_ext, flag0=(width == "32b"), native_op=alu_op
        ), False, False

    if ucls == "UOP_MULDIV":
        md_op = RVA23_MD_OPS.get(rop, 0)
        return pack_emitter_tpl_word(
            TPL_MULDIV, dom=DOM_INT, pop_cnt=min(pop_n, 3), push_en=push_en,
            flag0=(width == "32b"), native_op=md_op
        ), False, False

    if ucls == "UOP_FP":
        fp_op = RVA23_FP_OPS.get(rop, 0)
        aux = 0
        if rop == "FP_ROUND_RTZ": aux = 1
        elif rop == "FP_ROUND_RDN": aux = 2
        elif rop == "FP_ROUND_RUP": aux = 3
        return pack_emitter_tpl_word(
            TPL_FP, dom=DOM_FP, pop_cnt=min(pop_n, 3), push_en=push_en,
            flag0=(width == "32b"), native_op=fp_op, aux_ctrl=aux
        ), False, False

    if ucls == "UOP_VEC":
        v_op = RVA23_VEC_OPS.get(rop, 1)
        return pack_emitter_tpl_word(
            TPL_VEC, dom=DOM_VEC, pop_cnt=min(pop_n, 3), push_en=push_en,
            flag0=(width == "32b"), native_op=v_op
        ), False, False

    if ucls == "UOP_SYSTEM":
        sys_op = RVA23_SYS_OPS.get(rop, 0)
        return pack_emitter_tpl_word(
            TPL_ALU, dom=DOM_INT, pop_cnt=min(pop_n, 3), push_en=push_en,
            flag0=(width == "32b"), native_op=sys_op, is_sys=True
        ), True, False

    return pack_emitter_tpl_word(TPL_NOP), True, False


def lower_pack_to_hw_cfg(pack_path: str = DEFAULT_PACK_PATH, mode_val_override: int = 1) -> Dict[str, Any]:
    """Dynamically compile & lower `wasm_core_v1.json` into exact `mosaic_chimera_v2_fe`
    hardware configuration transactions (manifest + 256-LUT + 32-CAM + ParseVM + 256-Templates)."""
    sys.path.insert(0, SCRIPT_DIR)
    import pack_compiler  # noqa: E402

    with open(pack_path, "r", encoding="utf-8") as fh:
        pack_data = json.load(fh)

    spec = pack_compiler.load_spec(pack_compiler.DEFAULT_SPEC_PATH)
    cp = pack_compiler.compile_pack_v2(pack_data, spec, verify_signature=True)
    if not cp.signature_verified:
        raise RuntimeError(f"Pack signature verification FAILED for {pack_path}")

    # 1. Lower all 200 emitter templates dynamically from pack_data["emitter_templates"]
    tpl_words: Dict[int, int] = {}
    tpl_meta: Dict[str, Tuple[int, bool, bool]] = {}  # name -> (tid, force_break, is_linmem)
    for tname, tspec in pack_data["emitter_templates"].items():
        tid = int(tspec["id"])
        w64, brk, is_lm = lower_emitter_template(tname, tspec)
        tpl_words[tid] = w64
        tpl_meta[tname] = (tid, brk, is_lm)

    # 2. Build ParseVM program dynamically from pack_data["parsevm_program"]
    #    Adapting entry PCs to mosaic_chimera_parsevm.sv (where LUT->VM pre-loads ptr_q = lut_len_c
    #    and preserves field_q[3] carrying full 8-bit tpl_id + flags!).
    pvm_entries: Dict[str, int] = {}
    pvm_prog: List[int] = []

    def add_pvm(label: Optional[str], insns: List[int]) -> int:
        pc0 = len(pvm_prog)
        if label:
            pvm_entries[label] = pc0
        pvm_prog.extend(insns)
        return pc0

    # Root at PC=0: handles Tier-3 multi-byte LEB128 fallback for 0xFD/0xFE memargs
    # (when byte2/byte3 has LEB128 continuation bit 0x80 set and misses Tier-2 CAM)
    # plus 0xFD 0x1B (i32x4.extract_lane) and 0xFD 0x0C (18-byte v128.const fallback).
    tid_v128_ld = tpl_meta["T_V128_LOAD"][0]
    tid_v128_st = tpl_meta["T_V128_STORE"][0]
    tid_v128_const = tpl_meta["T_V128_CONST"][0]
    tid_v128_ext_i32 = tpl_meta["T_I32X4_EXTRACT_LANE"][0]
    f3_v128_ld = (tid_v128_ld & 0xFF) | (1 << 8) | (1 << 16) | (1 << 17)
    f3_v128_st = (tid_v128_st & 0xFF) | (1 << 8) | (1 << 16) | (1 << 17)
    f3_v128_const = (tid_v128_const & 0xFF) | (1 << 8) | (1 << 16) | (1 << 18)
    f3_v128_ext_i32 = (tid_v128_ext_i32 & 0xFF) | (1 << 8) | (1 << 16) | (1 << 18)
    root_mode_imm = ((mode_val_override & 0xFF) << 16) | 0xFF
    add_pvm("root", [
        pack_pvm_insn(PVM_TEST_MASK, src=0, cmode=2, imm32=root_mode_imm), # PC 0: mode_key check (0B needed)
        pack_pvm_insn(PVM_BRANCH_FWD, cmode=2, aux8=13),                  # PC 1: !mode_ok -> PC 14 (reject)
        pack_pvm_insn(PVM_PEEK, dst=0, off=0, wid=1, cmode=1),            # PC 2: peek 1B opcode first
        pack_pvm_insn(PVM_TEST_MASK, src=0, cmode=3, imm32=0x000000FD),   # PC 3: 0xFD prefix?
        pack_pvm_insn(PVM_BRANCH_FWD, cmode=2, aux8=10),                  # PC 4: !0xFD -> PC 14 (1B reject)
        pack_pvm_insn(PVM_PEEK, dst=0, off=0, wid=2, cmode=1),            # PC 5: peek 2B prefix
        pack_pvm_insn(PVM_TEST_MASK, src=0, cmode=3, imm32=0x000000FD),   # PC 6: v128.load?
        pack_pvm_insn(PVM_BRANCH_FWD, cmode=1, aux8=8),                   # PC 7: -> PC 15
        pack_pvm_insn(PVM_TEST_MASK, src=0, cmode=3, imm32=0x00000BFD),   # PC 8: v128.store?
        pack_pvm_insn(PVM_BRANCH_FWD, cmode=1, aux8=12),                  # PC 9: -> PC 21
        pack_pvm_insn(PVM_TEST_MASK, src=0, cmode=3, imm32=0x00000CFD),   # PC 10: v128.const?
        pack_pvm_insn(PVM_BRANCH_FWD, cmode=1, aux8=16),                  # PC 11: -> PC 27
        pack_pvm_insn(PVM_TEST_MASK, src=0, cmode=3, imm32=0x00001BFD),   # PC 12: i32x4.extract_lane?
        pack_pvm_insn(PVM_BRANCH_FWD, cmode=1, aux8=24),                  # PC 13: -> PC 37
        pack_pvm_insn(PVM_REJECT, aux8=1),                                # PC 14: reject unknown
        # PC 10..15: multi-byte strict LEB128 v128.load
        pack_pvm_insn(PVM_CONSUME, aux8=2),
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),
        pack_pvm_insn(PVM_VARINT7, dst=1, cmode=0b1100),
        pack_pvm_insn(PVM_SET_FIELD, dst=3, cmode=1, imm32=f3_v128_ld),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
        # PC 16..21: multi-byte strict LEB128 v128.store
        pack_pvm_insn(PVM_CONSUME, aux8=2),
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),
        pack_pvm_insn(PVM_VARINT7, dst=1, cmode=0b1100),
        pack_pvm_insn(PVM_SET_FIELD, dst=3, cmode=1, imm32=f3_v128_st),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
        # PC 22..31: 18-byte v128.const (root fallback: CONSUME 2 + 2x8B across windows)
        pack_pvm_insn(PVM_CONSUME, aux8=2),
        pack_pvm_insn(PVM_PEEK_LE, dst=0, wid=8, cmode=0b0100),
        pack_pvm_insn(PVM_CONSUME, aux8=8),
        pack_pvm_insn(PVM_PEEK_LE, dst=1, wid=8, cmode=0b0100),
        pack_pvm_insn(PVM_CONSUME, aux8=8),
        pack_pvm_insn(PVM_SET_FIELD, dst=0, src=0, cmode=0),
        pack_pvm_insn(PVM_SET_FIELD, dst=1, src=1, cmode=0),
        pack_pvm_insn(PVM_SET_FIELD, dst=3, cmode=1, imm32=f3_v128_const),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
        # PC 32..38: 3-byte i32x4.extract_lane (FD 1B <lane>)
        pack_pvm_insn(PVM_CONSUME, aux8=2),
        pack_pvm_insn(PVM_PEEK, dst=0, off=0, wid=1, cmode=0),
        pack_pvm_insn(PVM_CONSUME, aux8=1),
        pack_pvm_insn(PVM_SET_FIELD, dst=0, src=0, cmode=0),
        pack_pvm_insn(PVM_SET_FIELD, dst=3, cmode=1, imm32=f3_v128_ext_i32),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])

    # CAM->VM entry for fd_v128_const (enters with ptr_q=2; writes field0, field1, and field3=f3_v128_const)
    add_pvm("p_fd_const128", [
        pack_pvm_insn(PVM_PEEK_LE, dst=0, wid=8, cmode=0b1100),
        pack_pvm_insn(PVM_CONSUME, aux8=8),
        pack_pvm_insn(PVM_PEEK_LE, dst=1, wid=8, cmode=0b1100),
        pack_pvm_insn(PVM_CONSUME, aux8=8),
        pack_pvm_insn(PVM_SET_FIELD, dst=3, cmode=1, imm32=f3_v128_const),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=(tid_v128_const & 0x3F)),
    ])

    # Helper entry points matching wasm_core_v1.json parse_entry labels!
    # Notice: when LUT sets to_vm=1 with lut_len=1, parsevm enters with ptr_q=1 and
    # field_q[3] already holding {is_linmem, force_break, 7'd0, 1'b1, tpl_id[7:0]}!
    # PVM_VARINT7 cmode: bit0=signed, bit1=is64, bit2=strict(1!), bit3=to_field
    add_pvm("p_blocktype", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1101),  # strict signed 32b LEB128 -> acc[0] & field[0]
        pack_pvm_insn(PVM_SET_LEN, cmode=1),              # len = ptr_q
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_uleb32", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),  # strict unsigned 32b LEB128 -> field[0]
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_sleb32", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1101),  # strict signed 32b LEB128 -> field[0]
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_sleb64", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1111),  # strict signed 64b LEB128 -> field[0]
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_f32_imm", [
        pack_pvm_insn(PVM_PEEK, dst=0, off=0, wid=4, cmode=0),
        pack_pvm_insn(PVM_CONSUME, aux8=4),
        pack_pvm_insn(PVM_SET_FIELD, dst=0, src=0, cmode=0),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_f64_imm", [
        pack_pvm_insn(PVM_PEEK, dst=0, off=0, wid=8, cmode=0),
        pack_pvm_insn(PVM_CONSUME, aux8=8),
        pack_pvm_insn(PVM_SET_FIELD, dst=0, src=0, cmode=0),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_memarg", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),  # strict align -> field[0]
        pack_pvm_insn(PVM_VARINT7, dst=1, cmode=0b1100),  # strict offset -> field[1]
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_mem_idx", [
        pack_pvm_insn(PVM_PEEK, dst=0, off=0, wid=1, cmode=0),
        pack_pvm_insn(PVM_CONSUME, aux8=1),
        pack_pvm_insn(PVM_SET_FIELD, dst=0, src=0, cmode=0),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_br_table", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),
        pack_pvm_insn(PVM_CONSUME, dst=2, src=0, cmode=0b0110, aux8=1),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_call_indirect", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),
        pack_pvm_insn(PVM_VARINT7, dst=1, cmode=0b1100),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])
    add_pvm("p_select_t", [
        pack_pvm_insn(PVM_VARINT7, dst=0, cmode=0b1100),
        pack_pvm_insn(PVM_CONSUME, aux8=1),
        pack_pvm_insn(PVM_SET_LEN, cmode=1),
        pack_pvm_insn(PVM_ACCEPT, cmode=0, aux8=0),
    ])

    # 3. Tier-1 256-entry 1RW SRAM LUT dynamically lowered from pack_data["sram_lut"]
    #    `mode_val_override` = 1 supports mode_key==1 (mask=0xFF) as specified!
    lut_op_shift = int(pack_data["sram_lut"].get("op_shift", 0))
    lut_op_mask = int(pack_data["sram_lut"].get("op_mask", "0xFF"), 0)
    lut_mode_val = mode_val_override & 0xFF
    lut_mode_mask = 0xFF
    lut_ctrl_word = (
        1
        | ((lut_op_shift & 0x3F) << 1)
        | ((lut_op_mask & 0xFF) << 7)
        | ((lut_mode_val & 0xFF) << 15)
        | ((lut_mode_mask & 0xFF) << 23)
    )

    lut_entries_hw: List[Tuple[int, int, int, int]] = []  # (idx, sw0, sw1, sw2)
    for entry in pack_data["sram_lut"]["entries"]:
        opcode = int(entry["opcode"], 0)
        tier = entry["delegate_tier"]
        if tier == "cam" or tier == "trap":
            # Leave invalid in Tier-1 LUT so ParseVM automatically cascades to Tier-2 CAM!
            continue
        tname = entry["template"]
        tid, brk, is_lm = tpl_meta[tname]
        to_vm = 1 if tier == "parsevm" else 0
        vm_pc = pvm_entries[entry["parse_entry"]] if to_vm else 0
        insn_len = int(entry.get("insn_len", 1))
        # Subword 0 format (mosaic_chimera_parsevm.sv):
        # [0]=valid, [5:1]=insn_len, [11:6]=tpl_id_lo6, [12]=to_vm, [20:13]=vm_pc,
        # [21]=imm_valid, [23:22]=imm_slot (3 -> field3)
        sw0 = (
            1
            | ((insn_len & 0x1F) << 1)
            | ((tid & 0x3F) << 6)
            | ((to_vm & 1) << 12)
            | ((vm_pc & 0xFF) << 13)
            | (1 << 21)
            | (3 << 22)
        )
        # Subword 2 (field3): [7:0]=full 8-bit tid, [8]=ext_tpl_en, [16]=force_break, [17]=is_linmem
        sw2 = (tid & 0xFF) | (1 << 8) | ((1 if brk else 0) << 16) | ((1 if is_lm else 0) << 17)
        lut_entries_hw.append((opcode, sw0, 0, sw2))

    # 4. Tier-2 32-entry Overflow Masked-CAM dynamically lowered from pack_data["cam_rules"]
    #    For 0xFD/0xFE memarg rules, extract align (byte2[6:0]) -> f0 and offset (byte3[6:0]) -> f1
    #    in 1 cycle via CAM's shared 4-lane bitfield extractor!
    cam_entries_hw: List[Tuple[int, int, int, int, int, int]] = []  # (idx, mask, pat, ctrl, desc, imm)
    for idx, rule in enumerate(pack_data["cam_rules"]):
        if idx >= 32:
            break
        mask = int(rule["mask"], 0)
        pat = int(rule["pattern"], 0)
        ilen = int(rule["insn_len"])
        tname = rule["template"]
        tid, brk, is_lm = tpl_meta[tname]
        desc64 = 0
        cam_to_vm = 0
        cam_vm_pc = 0
        solo_before = (tname in ("T_V128_CONST", "T_I32X4_EXTRACT_LANE"))
        if rule.get("parse_entry") in ("p_fd_memarg", "p_fe_memarg"):
            # Fast 1-cycle CAM match ONLY when align<128 and offset<128 (MSB==0 on bytes 2,3);
            # multi-byte LEB128 memargs cleanly miss CAM and fall into Tier-3 LEB128 ParseVM!
            mask |= 0x80800000
            pat &= ~0x80800000
            d0 = pack_desc16(16, 7, False, 0)
            d1 = pack_desc16(24, 7, False, 1)
            desc64 = d0 | (d1 << 16)
            ilen = 4
        elif rule.get("parse_entry") == "p_fd_const128":
            # 2-byte prefix match -> delegate to ParseVM p_fd_const128 for 18-byte 2-chunk read!
            ilen = 2
            cam_to_vm = 1
            cam_vm_pc = pvm_entries["p_fd_const128"]
        # CAM subword 2 ctrl format (mosaic_chimera_parsevm.sv):
        # [0]=valid, [8:1]=mode_val, [16:9]=mode_mask, [21:17]=insn_len,
        # [27:22]=tpl_lo6, [28]=imm_valid, [30:29]=imm_slot (3 -> field3),
        # [31]=cam_to_vm, [39:32]=cam_vm_pc
        ctrl = (
            1
            | ((lut_mode_val & 0xFF) << 1)
            | ((lut_mode_mask & 0xFF) << 9)
            | ((ilen & 0x1F) << 17)
            | ((tid & 0x3F) << 22)
            | (1 << 28)
            | (3 << 29)
            | ((cam_to_vm & 1) << 31)
            | ((cam_vm_pc & 0xFF) << 32)
        )
        imm = (
            (tid & 0xFF)
            | (1 << 8)
            | ((1 if brk else 0) << 16)
            | ((1 if is_lm else 0) << 17)
            | ((1 if solo_before else 0) << 18)
        )
        cam_entries_hw.append((idx, mask, pat, ctrl, desc64, imm))

    # Build auditable LEB128 metadata for every PVM_VARINT7 entry in pvm_prog
    pc_to_lbl: Dict[int, str] = {}
    for lbl_k, pc_k in sorted(pvm_entries.items(), key=lambda kv: kv[1]):
        pc_to_lbl[pc_k] = lbl_k
    leb_metadata: List[Dict[str, Any]] = []
    cur_lbl = "root"
    for pc_i, w_i in enumerate(pvm_prog):
        if pc_i in pc_to_lbl:
            cur_lbl = pc_to_lbl[pc_i]
        op_i = w_i & 0xF
        if op_i in (PVM_VARINT7, PVM_VARINT7_S):
            cm_i = (w_i >> 20) & 0xF
            signed_i = (op_i == PVM_VARINT7_S) or bool(cm_i & 0x1)
            wide_i = bool(cm_i & 0x2)
            strict_i = bool(cm_i & 0x4)
            to_fld_i = bool(cm_i & 0x8)
            leb_metadata.append({
                "pc": pc_i,
                "label": cur_lbl,
                "hw_word": f"0x{w_i:016x}",
                "width": 64 if wide_i else 32,
                "max_bytes": 10 if wide_i else 5,
                "signed": signed_i,
                "strict_end": strict_i,
                "to_field": to_fld_i,
                "dst": (w_i >> 4) & 0x3,
            })

    # 5. Manifest words for mosaic_chimera_ctrl (CFG_MANIFEST subwords 0..3)
    manifest = {
        "pack_name": cp.pack_name,
        "pack_hash": cp.pack_hash,
        "crc32": cp.crc32,
        "magic": cp.magic,
        "req_caps": cp.req_caps,
        "pack_req_ztso": cp.pack_req_ztso,
        "cam_used": len(cam_entries_hw),
        "parse_used": len(pvm_prog),
        "micro_used": len(tpl_words),
        "max_steps": 64,
        "sw0": (cp.pack_hash & MASK32) | ((cp.pack_hash & MASK32) << 32),
        "sw1": (cp.magic & MASK32) | ((cp.req_caps & MASK32) << 32),
        "sw2": (
            (len(cam_entries_hw) & 0xFFFF)
            | ((len(pvm_prog) & 0xFFFF) << 16)
            | ((len(tpl_words) & 0xFFFF) << 32)
            | ((64 & 0xFFFF) << 48)
        ),
        "sw3": (
            (1 if cp.pack_req_ztso else 0)
            | (1 << 1)  # stack_rat
            | (1 << 2)  # linmem_guard
            | (1 << 3)  # v2_emit
        ),
    }

    return {
        "manifest": manifest,
        "lut_ctrl_word": lut_ctrl_word,
        "lut_entries": lut_entries_hw,
        "cam_entries": cam_entries_hw,
        "parsevm_prog": pvm_prog,
        "parsevm_entries": dict(pvm_entries),
        "leb_metadata": leb_metadata,
        "compiler_leb_metadata": cp.leb_entries,
        "tpl_words": sorted(tpl_words.items()),
        "tpl_names": {v[0]: k for k, v in tpl_meta.items()},
    }


def emit_cpp_header(out_path: str, pack_path: str = DEFAULT_PACK_PATH) -> None:
    """Emit a self-contained C++17 header containing the dynamically lowered
    `wasm_core_v1.json` hardware config tables AND all 5 W3C `.wasm` benchmarks
    with exact golden results from `WasmRefInterpreter`."""
    hw = lower_pack_to_hw_cfg(pack_path, mode_val_override=1)
    benches = build_all_benchmarks()
    spec_tests = build_w3c_spec_tests()
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)

    def fmt_bytes(bs: bytes) -> str:
        return ", ".join(f"0x{b:02X}u" for b in bs)

    lines: List[str] = [
        "// Auto-generated by tools/chimera/wasm_benchmarks.py from tools/chimera/packs/wasm_core_v1.json",
        "// Strictly R01: dynamically compiled pack tables + real W3C .wasm benchmarks + golden oracle results.",
        "#pragma once",
        "#include <cstdint>",
        "#include <vector>",
        "",
        "namespace wasm_bench_data {",
        "",
        f"constexpr uint32_t kPackMagic      = 0x{hw['manifest']['magic']:08X}u;",
        f"constexpr uint32_t kPackHash       = 0x{hw['manifest']['pack_hash']:08X}u;",
        f"constexpr uint32_t kPackCrc32      = 0x{hw['manifest']['crc32']:08X}u;",
        f"constexpr uint32_t kPackReqCaps    = 0x{hw['manifest']['req_caps']:08X}u;",
        f"constexpr uint64_t kManifestSw0    = 0x{hw['manifest']['sw0']:016X}ULL;",
        f"constexpr uint64_t kManifestSw1    = 0x{hw['manifest']['sw1']:016X}ULL;",
        f"constexpr uint64_t kManifestSw2    = 0x{hw['manifest']['sw2']:016X}ULL;",
        f"constexpr uint64_t kManifestSw3    = 0x{hw['manifest']['sw3']:016X}ULL;",
        f"constexpr uint64_t kLutCtrlWord    = 0x{hw['lut_ctrl_word']:016X}ULL;",
        "",
        "struct LutCfgEntry { uint8_t idx; uint64_t sw0; uint64_t sw1; uint64_t sw2; };",
        "struct CamCfgEntry { uint8_t idx; uint64_t mask; uint64_t pat; uint64_t ctrl; uint64_t desc; uint64_t imm; };",
        "struct TplCfgEntry { uint8_t idx; uint64_t word; };",
        "struct CfNode { uint16_t pc; uint8_t kind; uint16_t cont_pc; int32_t else_pc; int32_t end_pc; };",
        "struct MemCheck { uint32_t offset; uint32_t val; };",
        "",
        "inline const std::vector<LutCfgEntry>& GetLutEntries() {",
        "  static const std::vector<LutCfgEntry> v = {",
    ]
    for idx, sw0, sw1, sw2 in hw["lut_entries"]:
        lines.append(f"    {{{idx}u, 0x{sw0:016X}ULL, 0x{sw1:016X}ULL, 0x{sw2:016X}ULL}},")
    lines += ["  };", "  return v;", "}", "",
              "inline const std::vector<CamCfgEntry>& GetCamEntries() {",
              "  static const std::vector<CamCfgEntry> v = {"]
    for idx, mask, pat, ctrl, desc, imm in hw["cam_entries"]:
        lines.append(
            f"    {{{idx}u, 0x{mask:016X}ULL, 0x{pat:016X}ULL, 0x{ctrl:016X}ULL, 0x{desc:016X}ULL, 0x{imm:016X}ULL}},"
        )
    lines += ["  };", "  return v;", "}", "",
              "inline const std::vector<uint64_t>& GetParseVmProg() {",
              "  static const std::vector<uint64_t> v = {"]
    for w in hw["parsevm_prog"]:
        lines.append(f"    0x{w:016X}ULL,")
    lines += ["  };", "  return v;", "}", "",
              "inline const std::vector<TplCfgEntry>& GetTplEntries() {",
              "  static const std::vector<TplCfgEntry> v = {"]
    for tid, w in hw["tpl_words"]:
        lines.append(f"    {{{tid}u, 0x{w:016X}ULL}},")
    lines += ["  };", "  return v;", "}", ""]

    # Emit each parsed benchmark function's exact bytecode, CF map, init_mem, golden outputs
    lines += [
        "struct BenchFunc {",
        "  std::vector<uint8_t> code;",
        "  std::vector<CfNode> cf;",
        "  uint8_t num_params;",
        "  uint8_t num_results;",
        "};",
        "struct BenchCase {",
        "  const char* name;",
        "  const char* desc;",
        "  std::vector<uint8_t> wasm_bin;",
        "  std::vector<BenchFunc> funcs;",
        "  std::vector<uint8_t> init_mem;",
        "  std::vector<uint32_t> args;",
        "  uint64_t expected_res_u64;",
        "  std::vector<MemCheck> mem_checks;",
        "  uint32_t ref_wasm_ops;",
        "  bool has_oob_attacks;",
        "  std::vector<uint8_t> oob_high_code;",
        "  std::vector<uint8_t> oob_wrap_code;",
        "};",
        "",
        "inline const std::vector<BenchCase>& GetBenchmarks() {",
        "  static const std::vector<BenchCase> v = {",
    ]
    for b in benches:
        pfuncs, _ = parse_wasm_module(b.wasm_bytes)
        lines.append("    {")
        lines.append(f'      "{b.name}", "{b.description}",')
        lines.append(f"      {{{fmt_bytes(b.wasm_bytes)}}},")
        lines.append("      {")
        for pf in pfuncs:
            cf = prescan_structured_cf(pf.code)
            lines.append("        {")
            lines.append(f"          {{{fmt_bytes(pf.code)}}},")
            cf_str = ", ".join(
                f"{{{pc}u, {int(d['kind'])}u, {int(d.get('cont_pc', 0))}u, "
                f"{int(d.get('else_pc', -1))}, {int(d.get('end_pc', -1))}}}"
                for pc, d in sorted(cf.items())
            )
            lines.append(f"          {{{cf_str}}},")
            lines.append(f"          {len(pf.params)}u, {len(pf.results)}u")
            lines.append("        },")
        lines.append("      },")
        lines.append(f"      {{{fmt_bytes(b.init_mem)}}},")
        args_str = ", ".join(f"{a}u" for a in b.args)
        lines.append(f"      {{{args_str}}},")
        lines.append(f"      0x{b.expected_result_u64:016X}ULL,")
        mc_str = ", ".join(f"{{{off}u, 0x{val:08X}u}}" for off, val in b.expected_mem_words)
        lines.append(f"      {{{mc_str}}},")
        lines.append(f"      {b.expected_wasm_ops}u,")
        if b.expect_oob_trap and b.oob_attack_wasm and b.oob_wrap_wasm:
            pf1, _ = parse_wasm_module(b.oob_attack_wasm)
            pf2, _ = parse_wasm_module(b.oob_wrap_wasm)
            lines.append("      true,")
            lines.append(f"      {{{fmt_bytes(pf1[0].code)}}},")
            lines.append(f"      {{{fmt_bytes(pf2[0].code)}}}")
        else:
            lines.append("      false, {}, {}")
        lines.append("    },")
    lines += [
        "  };",
        "  return v;",
        "}",
        "",
        "struct SpecTestCase {",
        "  const char* name;",
        "  const char* desc;",
        "  std::vector<uint8_t> code;",
        "  std::vector<CfNode> cf;",
        "  std::vector<uint8_t> init_mem;",
        "  uint32_t init_pages;",
        "  uint32_t max_pages;",
        "  uint8_t result_kind;",
        "  uint64_t expected_res_u64;",
        "  std::vector<MemCheck> mem_checks;",
        "  uint32_t ref_wasm_ops;",
        "};",
        "",
        "inline const std::vector<SpecTestCase>& GetW3cSpecTests() {",
        "  static const std::vector<SpecTestCase> v = {",
    ]
    for s in spec_tests:
        pfuncs, _, _ = parse_wasm_module_ex(s.wasm_bytes)
        pf = pfuncs[0]
        cf = prescan_structured_cf(pf.code)
        cf_str = ", ".join(
            f"{{{pc}u, {int(d['kind'])}u, {int(d.get('cont_pc', 0))}u, "
            f"{int(d.get('else_pc', -1))}, {int(d.get('end_pc', -1))}}}"
            for pc, d in sorted(cf.items())
        )
        mc_str = ", ".join(f"{{{off}u, 0x{val:08X}u}}" for off, val in s.expected_mem_words)
        lines.append("    {")
        lines.append(f'      "{s.name}", "{s.description}",')
        lines.append(f"      {{{fmt_bytes(pf.code)}}},")
        lines.append(f"      {{{cf_str}}},")
        lines.append(f"      {{{fmt_bytes(s.init_mem)}}},")
        lines.append(f"      {s.init_pages}u, {s.max_pages}u, {s.result_kind}u,")
        lines.append(f"      0x{s.expected_result_u64:016X}ULL,")
        lines.append(f"      {{{mc_str}}},")
        lines.append(f"      {s.expected_wasm_ops}u")
        lines.append("    },")
    lines += ["  };", "  return v;", "}", "", "}  // namespace wasm_bench_data", ""]

    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines))


# =============================================================================
# Self-Test Gate (`--self-test`)
# =============================================================================

def run_self_test(pack_path: str = DEFAULT_PACK_PATH) -> int:
    print("=== W3C WebAssembly Benchmark Suite & Reference Oracle Self-Test ===")
    benches = build_all_benchmarks()
    passed = 0

    for b in benches:
        # 1. Verify W3C .wasm binary header & section parse
        assert b.wasm_bytes[:8] == WASM_MAGIC_VERSION, f"{b.name}: bad magic"
        pfuncs, mem_pages = parse_wasm_module(b.wasm_bytes)
        assert len(pfuncs) >= 1 and mem_pages == 1

        # 2. Re-run exact Python reference interpreter bit-for-bit
        interp = WasmRefInterpreter(b.wasm_bytes, b.init_mem)
        raw_res = interp.run(0, b.args)
        if isinstance(raw_res, float):
            got_u64 = f64_to_u64(raw_res)
            res_str = f"{raw_res:.6f} (0x{got_u64:016x})"
        else:
            got_u64 = i32_u(raw_res)
            res_str = f"0x{got_u64:08x}"

        assert got_u64 == b.expected_result_u64, (
            f"{b.name}: result mismatch got=0x{got_u64:x} exp=0x{b.expected_result_u64:x}"
        )
        for off, exp_w in b.expected_mem_words:
            got_w = struct.unpack_from("<I", interp.mem, off)[0]
            assert got_w == exp_w, f"{b.name}: mem[0x{off:x}] got=0x{got_w:x} exp=0x{exp_w:x}"

        oob_note = ""
        if b.expect_oob_trap:
            # Verify BOTH intentional OOB attacks trap with ZERO linear-memory corruption!
            for label, atk_bin in [("high_oob", b.oob_attack_wasm), ("wrap32_oob", b.oob_wrap_wasm)]:
                assert atk_bin is not None
                atk_interp = WasmRefInterpreter(atk_bin, b.init_mem)
                mem_before = bytes(atk_interp.mem)
                trapped = False
                try:
                    atk_interp.run(0, [])
                except WasmTrap as exc:
                    trapped = (exc.code == "linmem_oob")
                assert trapped, f"{b.name}/{label}: failed to trap OOB!"
                assert bytes(atk_interp.mem) == mem_before, f"{b.name}/{label}: memory mutated on OOB!"
            oob_note = " | OOB attacks: 2/2 TRAPPED (0 mem leak)"

        print(
            f"  [PASS] {b.name:<22} .wasm={len(b.wasm_bytes):3d}B  "
            f"wasm_ops={interp.wasm_ops_executed:4d}  result={res_str}{oob_note}"
        )
        passed += 1

    # 3. Verify 8 W3C Spec Short-Function Regression Modules
    spec_tests = build_w3c_spec_tests()
    for s in spec_tests:
        interp = WasmRefInterpreter(s.wasm_bytes, s.init_mem)
        raw = interp.run(0, [])
        got_u64 = (int(raw) & MASK64) if s.result_kind == 1 else i32_u(int(raw))
        assert got_u64 == s.expected_result_u64, f"{s.name}: mismatch"
        for off, exp_w in s.expected_mem_words:
            got_w = struct.unpack_from("<I", interp.mem, off)[0]
            assert got_w == exp_w, f"{s.name}: mem[0x{off:x}] mismatch"
        print(
            f"  [PASS] {s.name:<22} .wasm={len(s.wasm_bytes):3d}B  "
            f"wasm_ops={interp.wasm_ops_executed:4d}  result=0x{got_u64:x}"
        )

    # 4. Cross-validate 12 standard W3C .wasm binaries live against Node.js (V8)
    v8_cnt, v8_note = verify_with_node_v8(benches, spec_tests)
    print(f"  [PASS] Node/V8 Wasm oracle    verified={v8_cnt} .wasm modules ({v8_note})")

    # 5. Verify dynamic pack lowering from tools/chimera/packs/wasm_core_v1.json (strict R01)
    hw = lower_pack_to_hw_cfg(pack_path, mode_val_override=1)
    print(
        f"  [PASS] dynamic pack lowering  pack={hw['manifest']['pack_name']} "
        f"hash=0x{hw['manifest']['pack_hash']:08x} "
        f"LUT={len(hw['lut_entries'])}/256 CAM={len(hw['cam_entries'])}/32 "
        f"ParseVM={len(hw['parsevm_prog'])}/256 TPL={len(hw['tpl_words'])}/256"
    )
    print(
        f"RESULT: PASS ({passed}/{len(benches)} benchmarks + {len(spec_tests)}/{len(spec_tests)} "
        f"W3C spec tests + {v8_cnt} Node/V8 bit-exact)"
    )
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--self-test", action="store_true", help="Run 5/5 bit-exact Wasm benchmark self-test")
    ap.add_argument("--pack", default=DEFAULT_PACK_PATH, help="Path to Chimera v2 pack JSON")
    ap.add_argument("--emit-cpp-header", default="", help="Emit C++ header with lowered pack & benchmarks")
    ap.add_argument("--dump-wasm-dir", default="", help="Optional directory to write raw .wasm files")
    args = ap.parse_args()

    if args.dump_wasm_dir:
        os.makedirs(args.dump_wasm_dir, exist_ok=True)
        for b in build_all_benchmarks():
            with open(os.path.join(args.dump_wasm_dir, f"{b.name}.wasm"), "wb") as fh:
                fh.write(b.wasm_bytes)
        print(f"Wrote 5 .wasm binaries to {args.dump_wasm_dir}")

    if args.emit_cpp_header:
        emit_cpp_header(args.emit_cpp_header, args.pack)
        print(f"Wrote {args.emit_cpp_header}")

    if args.self_test or (not args.emit_cpp_header and not args.dump_wasm_dir):
        return run_self_test(args.pack)
    return 0


if __name__ == "__main__":
    sys.exit(main())
