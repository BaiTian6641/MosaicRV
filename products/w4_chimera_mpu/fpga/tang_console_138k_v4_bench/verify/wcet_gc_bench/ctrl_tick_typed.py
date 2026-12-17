#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Python 3 statically-typed periodic MCU control-loop tick (`ctrl_tick`).

Executes UNMODIFIED on host Python 3 (`python3 ctrl_tick_typed.py`) AND compiles
directly via Python stdlib `ast` (`py2chimera`) into:
  - `chimera_py_ast_wasm_hw`: W3C WebAssembly 1.0 `.wasm` (verified on Node.js V8)
  - `chimera_py_mpy_pack_hw`: Direct `mpy_nano_v1` (`MP_BC_*`) non-Wasm module
"""
from __future__ import annotations

import struct

i32 = int
u32 = int
u64 = int

# ============================================================================
# Host Python 3 Linear-Memory Shim (compiled to Chimera-Nano HW ops by AOT)
# ============================================================================
MEM = bytearray(65536)

STATE_BASE: i32 = 0x0400
OFF_LCG: i32    = 0x0400
OFF_RIDX: i32   = 0x0404
OFF_INTEG: i32  = 0x0408
OFF_PERR: i32   = 0x040C
OFF_HLO: i32    = 0x0410
OFF_HHI: i32    = 0x0414
RING_BASE: i32  = 0x0420
COEFF_BASE: i32 = 0x0440
FRAME_BASE: i32 = 0x0460

STATIC_DATA: dict[int, bytes] = {
    0x0400: (
        b"\x78\x56\x34\x12"
        b"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
        b"\x25\x23\x22\x84\xe4\x9c\xf2\xcb"
    ),
    0x0440: (
        b"\x01\x00\x00\x00\x03\x00\x00\x00\x06\x00\x00\x00\x08\x00\x00\x00"
        b"\x08\x00\x00\x00\x06\x00\x00\x00\x03\x00\x00\x00\x01\x00\x00\x00"
    ),
}


def _host_init_mem() -> None:
    MEM[:] = b"\x00" * 65536
    for addr, blob in STATIC_DATA.items():
        MEM[addr : addr + len(blob)] = blob


def load_u8(addr: i32) -> i32:
    return MEM[addr]


def store_u8(addr: i32, val: i32) -> None:
    MEM[addr] = val & 0xFF


def load_i32(addr: i32) -> i32:
    return struct.unpack_from("<i", MEM, addr)[0]


def store_i32(addr: i32, val: i32) -> None:
    struct.pack_into("<i", MEM, addr, ((val + 0x80000000) & 0xFFFFFFFF) - 0x80000000)


def u32_shr(a: i32, s: i32) -> i32:
    return ((a & 0xFFFFFFFF) >> (s & 31)) & 0xFFFFFFFF


def u64_from_u32(x: i32) -> u64:
    return x & 0xFFFFFFFF


def u64_shl(a: u64, s: u64) -> u64:
    return ((a & 0xFFFFFFFFFFFFFFFF) << (s & 63)) & 0xFFFFFFFFFFFFFFFF


def u64_or(a: u64, b: u64) -> u64:
    return (a | b) & 0xFFFFFFFFFFFFFFFF


# ============================================================================
# Canonical Periodic Control-Loop Tick (`ctrl_tick`, <= 24 locals)
# ============================================================================
def ctrl_tick(tick_idx: i32) -> u64:
    s: i32 = load_i32(OFF_LCG)
    ridx: i32 = load_i32(OFF_RIDX)

    k: i32 = 0
    while k < 8:
        s = ((s * 1664525) + 1013904223) & 0xFFFFFFFF
        sample: i32 = u32_shr(s, 20) & 4095
        store_i32(RING_BASE + (ridx << 2), sample)
        ridx = (ridx + 1) & 7
        k = k + 1

    store_i32(OFF_LCG, s)
    store_i32(OFF_RIDX, ridx)

    acc: i32 = 0
    j: i32 = 0
    while j < 8:
        idx: i32 = (ridx + j) & 7
        acc = acc + (load_i32(RING_BASE + (idx << 2)) * load_i32(COEFF_BASE + (j << 2)))
        j = j + 1

    fir_out: i32 = ((acc * 910) + 16384) >> 15

    setpoint: i32 = 2048 + (((tick_idx & 15) - 8) * 16)
    err: i32 = setpoint - fir_out
    integ: i32 = load_i32(OFF_INTEG) + (err * 8)
    flags: i32 = 0
    if integ > 65536:
        integ = 65536
        flags = flags | 1
    else:
        if integ < -65536:
            integ = -65536
            flags = flags | 1
    store_i32(OFF_INTEG, integ)

    deriv: i32 = err - load_i32(OFF_PERR)
    store_i32(OFF_PERR, err)

    p_term: i32 = (err * 242483) >> 16
    i_term: i32 = (integ * 19661) >> 16
    d_term: i32 = (deriv * 117965) >> 16
    pid_out: i32 = p_term + i_term + d_term
    if pid_out > 32767:
        pid_out = 32767
        flags = flags | 2
    else:
        if pid_out < -32768:
            pid_out = -32768
            flags = flags | 2
    if fir_out > 2048:
        flags = flags | 4

    store_u8(FRAME_BASE + 0, tick_idx & 255)
    store_u8(FRAME_BASE + 1, (tick_idx >> 8) & 255)
    store_u8(FRAME_BASE + 2, fir_out & 255)
    store_u8(FRAME_BASE + 3, (fir_out >> 8) & 255)
    store_u8(FRAME_BASE + 4, pid_out & 255)
    store_u8(FRAME_BASE + 5, (pid_out >> 8) & 255)
    store_u8(FRAME_BASE + 6, flags & 255)
    store_u8(FRAME_BASE + 7, tick_idx & 255)

    crc: i32 = 65535
    i: i32 = 0
    while i < 8:
        crc = crc ^ (load_u8(FRAME_BASE + i) << 8)
        b: i32 = 0
        while b < 8:
            if (crc & 32768) != 0:
                crc = ((crc << 1) ^ 4129) & 65535
            else:
                crc = (crc << 1) & 65535
            b = b + 1
        i = i + 1

    w0: i32 = ((fir_out & 65535) << 16) | (crc & 65535)
    w1: i32 = ((pid_out & 65535) << 16) | ((flags & 255) << 8) | (tick_idx & 255)

    h_lo: i32 = load_i32(OFF_HLO)
    h_hi: i32 = load_i32(OFF_HHI)
    h_lo = ((h_lo ^ w0) * 16777619) & 0xFFFFFFFF
    rot: i32 = (u32_shr(h_lo, 16) | ((h_lo << 16) & 0xFFFFFFFF)) & 0xFFFFFFFF
    h_hi = ((h_hi ^ w1 ^ rot) * 16777619) & 0xFFFFFFFF
    h_lo = ((h_lo ^ u32_shr(h_hi, 13)) + 0x9E3779B9) & 0xFFFFFFFF
    store_i32(OFF_HLO, h_lo)
    store_i32(OFF_HHI, h_hi)

    return u64_or(u64_shl(u64_from_u32(h_hi), 32), u64_from_u32(h_lo))


if __name__ == "__main__":
    _host_init_mem()
    digest = 0
    for t in range(200):
        digest = ctrl_tick(t)
    print(f"ctrl_tick_typed.py N=200 digest=0x{digest:016X}")
