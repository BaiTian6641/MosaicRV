// SPDX-License-Identifier: Apache-2.0
// Real TypeScript / AssemblyScript implementation of the periodic MCU control
// loop tick (`ctrl_tick`, N_TICKS = 200, ZERO GC, pure integer fixed-point).
// Compiled by upstream `asc -O3 --noAssert --runtime stub` to W3C `.wasm`
// (`chimera_js_assemblyscript_hw`) and transcoded to `qjs_nano_v1` (`QJSN`).

// Static mutable state block initialized in Wasm active data segment (>= 0x4000):
//   [0] lcg_state = 0x12345678
//   [1] ring_idx  = 0
//   [2] integral  = 0
//   [3] prev_err  = 0
//   [4] h_lo      = 0x84222325
//   [5] h_hi      = 0xCBF29CE4
const STATE_PTR: usize = memory.data<u32>([
  0x12345678, 0, 0, 0, 0x84222325, 0xCBF29CE4
]);

const COEFFS_PTR: usize = memory.data<i32>([1, 3, 6, 8, 8, 6, 3, 1]);

// Working buffers in low zero-initialized linear memory (0x0400..0x04FF)
const RING_PTR: usize  = 0x0400; // 8 x i32 = 32B
const FRAME_PTR: usize = 0x0440; // 8 x u8  = 8B

export function ctrl_tick(tick_idx: i32): u64 {
  let s: u32 = load<u32>(STATE_PTR, 0);
  let ridx: i32 = load<i32>(STATE_PTR, 4);

  // 0. 8 deterministic 12-bit pseudo-ADC samples into 8-element sliding ring
  for (let k: i32 = 0; k < 8; k++) {
    s = s * 1664525 + 1013904223;
    let sample: i32 = <i32>((s >>> 20) & 0xFFF);
    store<i32>(RING_PTR + (<usize>ridx << 2), sample);
    ridx = (ridx + 1) & 7;
  }
  store<u32>(STATE_PTR, s, 0);
  store<i32>(STATE_PTR, ridx, 4);

  // 1. 8-tap fixed-point Q15 symmetric FIR filter
  let acc: i32 = 0;
  for (let j: i32 = 0; j < 8; j++) {
    let idx: usize = <usize>((ridx + j) & 7);
    acc += load<i32>(RING_PTR + (idx << 2)) * load<i32>(COEFFS_PTR + (<usize>j << 2));
  }
  let fir_out: i32 = (acc * 910 + 16384) >> 15;

  // 2. Fixed-point Q16 PID controller
  let setpoint: i32 = 2048 + ((tick_idx & 15) - 8) * 16;
  let err: i32 = setpoint - fir_out;
  let integ: i32 = load<i32>(STATE_PTR, 8) + err * 8;
  let flags: i32 = 0;
  if (integ > 65536) {
    integ = 65536;
    flags |= 1;
  } else if (integ < -65536) {
    integ = -65536;
    flags |= 1;
  }
  store<i32>(STATE_PTR, integ, 8);

  let prev_err: i32 = load<i32>(STATE_PTR, 12);
  let deriv: i32 = err - prev_err;
  store<i32>(STATE_PTR, err, 12);

  let p_term: i32 = (err * 242483) >> 16;
  let i_term: i32 = (integ * 19661) >> 16;
  let d_term: i32 = (deriv * 117965) >> 16;
  let pid_out: i32 = p_term + i_term + d_term;
  if (pid_out > 32767) {
    pid_out = 32767;
    flags |= 2;
  } else if (pid_out < -32768) {
    pid_out = -32768;
    flags |= 2;
  }
  if (fir_out > 2048) {
    flags |= 4;
  }

  // 3. Telemetry frame CRC-16/CCITT (8 bytes)
  store<u8>(FRAME_PTR + 0, <u8>(tick_idx & 0xFF));
  store<u8>(FRAME_PTR + 1, <u8>((tick_idx >> 8) & 0xFF));
  store<u8>(FRAME_PTR + 2, <u8>(fir_out & 0xFF));
  store<u8>(FRAME_PTR + 3, <u8>((fir_out >> 8) & 0xFF));
  store<u8>(FRAME_PTR + 4, <u8>(pid_out & 0xFF));
  store<u8>(FRAME_PTR + 5, <u8>((pid_out >> 8) & 0xFF));
  store<u8>(FRAME_PTR + 6, <u8>(flags & 0xFF));
  store<u8>(FRAME_PTR + 7, <u8>(tick_idx & 0xFF));

  let crc: u32 = 0xFFFF;
  for (let i: i32 = 0; i < 8; i++) {
    crc ^= (<u32>load<u8>(FRAME_PTR + <usize>i)) << 8;
    for (let b: i32 = 0; b < 8; b++) {
      if ((crc & 0x8000) != 0) {
        crc = ((crc << 1) ^ 0x1021) & 0xFFFF;
      } else {
        crc = (crc << 1) & 0xFFFF;
      }
    }
  }

  // 4. Rolling 64-bit golden digest
  let w0: u32 = ((<u32>(fir_out & 0xFFFF)) << 16) | (crc & 0xFFFF);
  let w1: u32 = ((<u32>(pid_out & 0xFFFF)) << 16)
              | ((<u32>(flags & 0xFF)) << 8)
              | (<u32>(tick_idx & 0xFF));

  let h_lo: u32 = load<u32>(STATE_PTR, 16);
  let h_hi: u32 = load<u32>(STATE_PTR, 20);
  h_lo = (h_lo ^ w0) * 0x01000193;
  h_hi = (h_hi ^ w1 ^ ((h_lo >>> 16) | (h_lo << 16))) * 0x01000193;
  h_lo = (h_lo ^ (h_hi >>> 13)) + 0x9E3779B9;
  store<u32>(STATE_PTR, h_lo, 16);
  store<u32>(STATE_PTR, h_hi, 20);

  return ((<u64>h_hi) << 32) | (<u64>h_lo);
}
