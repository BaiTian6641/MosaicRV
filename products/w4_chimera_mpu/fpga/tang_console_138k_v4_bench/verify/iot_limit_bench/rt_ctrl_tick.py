#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Zero-GC Hard-Real-Time PID + 16-Tap FIR + CRC-32 Control Tick (Typed Python).

Executes UNMODIFIED on host Python 3 (`python3 rt_ctrl_tick.py`) AND compiles
directly via Python stdlib `ast` (`py2chimera.py`) into BOTH:
  - `mpy_nano_v1` (`rt_ctrl_mpy.mpyn`, mode_key=0x22, MicroPython MP_BC_* opcodes)
  - `qjs_nano_v1` (`rt_ctrl_qjs.qjsn`, mode_key=0x21, QuickJS OP_* opcodes)
  - `wasm_core_v1` (`rt_ctrl.wasm`, verified live on Node.js V8 WebAssembly)

Linear-Memory Layout inside 64 KiB I08 Sandbox (0x0000..0x01FF, ZERO heap alloc!):
  0x0000 : tick_idx (i32)
  0x0004 : setpoint (i32, Q12 = 4096 -> 1.000)
  0x0008 : plant_y (i32, Q12 closed-loop plant output)
  0x000C : pid_integ (i32, Q12 anti-windup clamped integral)
  0x0010 : pid_prev_err (i32, Q12 previous error)
  0x0014 : actuator_u (i32, Q12 clamped control output)
  0x0018 : crc_acc (i32, rolling IEEE CRC-32 digest)
  0x001C : fir_idx (i32, circular ring index 0..15)
  0x0020 : prng_state (i32, deterministic sensor noise/disturbance)
  0x0024 : filtered_y (i32, latest 16-tap FIR output)
  0x0040..0x007F : fir_ring[16]  (i32 circular sample buffer)
  0x0080..0x00BF : fir_coeff[16] (i32 symmetric Q12 low-pass FIR taps, sum=4096)
  0x00C0..0x00DF : out_frame[8]  (i32 control telemetry frame for CRC-32)
"""
from __future__ import annotations

import struct

i32 = int
u32 = int
u64 = int

MEM = bytearray(65536)

# Symmetric 16-tap Q12 low-pass FIR coefficients (sum = 4096 exactly!):
# [48, 96, 160, 224, 304, 368, 416, 432, 432, 416, 368, 304, 224, 160, 96, 48]
# Initial state at 0x0000:
#   tick=0, setpoint=4096, plant_y=1024, integ=0, prev_err=0, u=0, crc=0xFFFFFFFF, fir_idx=0, prng=0x2468ACE1
STATIC_DATA: dict[int, bytes] = {
    0x0000: (
        b"\x00\x00\x00\x00"  # tick_idx = 0
        b"\x00\x10\x00\x00"  # setpoint = 4096
        b"\x00\x04\x00\x00"  # plant_y = 1024
        b"\x00\x00\x00\x00"  # pid_integ = 0
        b"\x00\x00\x00\x00"  # pid_prev_err = 0
        b"\x00\x00\x00\x00"  # actuator_u = 0
        b"\xff\xff\xff\xff"  # crc_acc = -1 (0xFFFFFFFF)
        b"\x00\x00\x00\x00"  # fir_idx = 0
        b"\xe1\xac\x68\x24"  # prng_state = 0x2468ACE1
    ),
    0x0080: (
        b"\x30\x00\x00\x00"  # 48
        b"\x60\x00\x00\x00"  # 96
        b"\xa0\x00\x00\x00"  # 160
        b"\xe0\x00\x00\x00"  # 224
        b"\x30\x01\x00\x00"  # 304
        b"\x70\x01\x00\x00"  # 368
        b"\xa0\x01\x00\x00"  # 416
        b"\xb0\x01\x00\x00"  # 432
        b"\xb0\x01\x00\x00"  # 432
        b"\xa0\x01\x00\x00"  # 416
        b"\x70\x01\x00\x00"  # 368
        b"\x30\x01\x00\x00"  # 304
        b"\xe0\x00\x00\x00"  # 224
        b"\xa0\x00\x00\x00"  # 160
        b"\x60\x00\x00\x00"  # 96
        b"\x30\x00\x00\x00"  # 48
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
    v = (a & 0xFFFFFFFF) >> (s & 31)
    return v - 0x100000000 if v >= 0x80000000 else v


def u64_from_u32(x: i32) -> u64:
    return x & 0xFFFFFFFF


def u64_shl(a: u64, s: u64) -> u64:
    return (a << (s & 63)) & 0xFFFFFFFFFFFFFFFF


def u64_or(a: u64, b: u64) -> u64:
    return (a | b) & 0xFFFFFFFFFFFFFFFF


# Constants
ADDR_TICK: i32 = 0x0000
ADDR_SETPOINT: i32 = 0x0004
ADDR_PLANT_Y: i32 = 0x0008
ADDR_INTEG: i32 = 0x000C
ADDR_PREV_ERR: i32 = 0x0010
ADDR_ACTUATOR: i32 = 0x0014
ADDR_CRC: i32 = 0x0018
ADDR_FIR_IDX: i32 = 0x001C
ADDR_PRNG: i32 = 0x0020
ADDR_FILT_Y: i32 = 0x0024
ADDR_FIR_RING: i32 = 0x0040
ADDR_FIR_COEFF: i32 = 0x0080
ADDR_OUT_FRAME: i32 = 0x00C0

KP_Q12: i32 = 3072
KI_Q12: i32 = 256
KD_Q12: i32 = 512
INTEG_MAX: i32 = 16384
ACT_MAX: i32 = 8192
CRC_POLY: i32 = 0xEDB88320
CRC_XOROUT: i32 = 0xFFFFFFFF


def crc32_byte_step(crc: i32, b: i32) -> i32:
    c: i32 = crc ^ (b & 255)
    bit: i32 = 0
    while bit < 8:
        if (c & 1) != 0:
            c = u32_shr(c, 1) ^ CRC_POLY
        else:
            c = u32_shr(c, 1)
        bit = bit + 1
    return c


def rt_ctrl_tick() -> u64:
    tick: i32 = load_i32(ADDR_TICK)
    setpoint: i32 = load_i32(ADDR_SETPOINT)
    plant_y: i32 = load_i32(ADDR_PLANT_Y)
    integ: i32 = load_i32(ADDR_INTEG)
    prev_err: i32 = load_i32(ADDR_PREV_ERR)
    crc: i32 = load_i32(ADDR_CRC)
    fir_idx: i32 = load_i32(ADDR_FIR_IDX)
    prng: i32 = load_i32(ADDR_PRNG)

    # 1. Deterministic sensor disturbance (xorshift32) + step setpoint profile
    prng = prng ^ (prng << 13)
    prng = prng ^ u32_shr(prng, 17)
    prng = prng ^ (prng << 5)
    store_i32(ADDR_PRNG, prng)
    noise: i32 = (prng & 127) - 64

    # Periodic setpoint modulation every 16 ticks
    if (tick & 15) == 0:
        if (tick & 16) != 0:
            setpoint = 5120
        else:
            setpoint = 3072
        store_i32(ADDR_SETPOINT, setpoint)

    # 2. Push raw sensor sample into 16-tap circular FIR ring buffer
    raw_sample: i32 = plant_y + noise
    store_i32(ADDR_FIR_RING + (fir_idx << 2), raw_sample)

    # 3. 16-tap Q12 symmetric low-pass FIR filter
    acc: i32 = 0
    k: i32 = 0
    ring_p: i32 = fir_idx
    while k < 16:
        s: i32 = load_i32(ADDR_FIR_RING + (ring_p << 2))
        c: i32 = load_i32(ADDR_FIR_COEFF + (k << 2))
        acc = acc + (s * c)
        ring_p = (ring_p - 1) & 15
        k = k + 1
    filt_y: i32 = acc >> 12
    store_i32(ADDR_FILT_Y, filt_y)
    store_i32(ADDR_FIR_IDX, (fir_idx + 1) & 15)

    # 4. Closed-loop PID controller with anti-windup clamping
    err: i32 = setpoint - filt_y
    integ = integ + err
    integ_lo: i32 = 0 - INTEG_MAX
    if integ > INTEG_MAX:
        integ = INTEG_MAX
    if integ < integ_lo:
        integ = integ_lo
    deriv: i32 = err - prev_err

    p_term: i32 = (KP_Q12 * err) >> 12
    i_term: i32 = (KI_Q12 * integ) >> 12
    d_term: i32 = (KD_Q12 * deriv) >> 12
    u: i32 = p_term + i_term + d_term
    act_lo: i32 = 0 - ACT_MAX
    if u > ACT_MAX:
        u = ACT_MAX
    if u < act_lo:
        u = act_lo

    store_i32(ADDR_INTEG, integ)
    store_i32(ADDR_PREV_ERR, err)
    store_i32(ADDR_ACTUATOR, u)

    # 5. Discrete 1st-order plant dynamics update
    plant_next: i32 = plant_y + ((u - plant_y) >> 3) + (noise >> 2)
    store_i32(ADDR_PLANT_Y, plant_next)

    # 6. Write telemetry frame & compute bit-exact IEEE CRC-32 over 16 bytes
    store_i32(ADDR_OUT_FRAME + 0, tick)
    store_i32(ADDR_OUT_FRAME + 4, filt_y)
    store_i32(ADDR_OUT_FRAME + 8, u)
    store_i32(ADDR_OUT_FRAME + 12, plant_next)

    bi: i32 = 0
    while bi < 16:
        bval: i32 = load_u8(ADDR_OUT_FRAME + bi)
        crc = crc32_byte_step(crc, bval)
        bi = bi + 1

    store_i32(ADDR_CRC, crc)
    store_i32(ADDR_TICK, tick + 1)

    # Return 64-bit signature: [63:32] = actuator_u & 0xFFFFFFFF, [31:0] = crc ^ 0xFFFFFFFF
    sig_hi: u64 = u64_shl(u64_from_u32(u), 32)
    sig_lo: u64 = u64_from_u32(crc ^ CRC_XOROUT)
    return u64_or(sig_hi, sig_lo)


if __name__ == "__main__":
    _host_init_mem()
    sigs = [rt_ctrl_tick() for _ in range(16)]
    print(f"rt_ctrl_tick[0]=0x{sigs[0]:016X} rt_ctrl_tick[15]=0x{sigs[15]:016X}")
