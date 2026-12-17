// SPDX-License-Identifier: Apache-2.0
// JavaScript Regime B2 (idiomatic_telemetry_cyclic_ring): Idiomatic JS per-tick
// telemetry record linked into 8-tick doubly-linked telemetry ring windows
// (`node.prev = prev; prev.next = node;`). Because evicted windows retain
// bidirectional prev/next cycles, QuickJS refcounting cannot reclaim them inline
// and triggers natural Stop-The-World mark-sweep JS_RunGC() pauses when
// malloc_size exceeds JS_SetGCThreshold(rt, ...).

var g_ring   = [0, 0, 0, 0, 0, 0, 0, 0];
var g_coeffs = [1, 3, 6, 8, 8, 6, 3, 1];
var g_hist   = [null, null, null, null, null, null, null, null];
var g_prev_node = null;
var g_lcg    = 0x12345678 | 0;
var g_ridx   = 0;
var g_integ  = 0;
var g_perr   = 0;
var g_h_lo   = 0x84222325 | 0;
var g_h_hi   = 0xCBF29CE4 | 0;

function ctrl_init() {
  for (var i = 0; i < 8; i++) {
    g_ring[i] = 0;
    g_hist[i] = null;
  }
  g_prev_node = null;
  g_lcg   = 0x12345678 | 0;
  g_ridx  = 0;
  g_integ = 0;
  g_perr  = 0;
  g_h_lo  = 0x84222325 | 0;
  g_h_hi  = 0xCBF29CE4 | 0;
}

var imul = Math.imul;

function ctrl_tick(tick_idx) {
  var s = g_lcg | 0;
  var ridx = g_ridx | 0;
  var samples = [0, 0, 0, 0, 0, 0, 0, 0];
  var k, sample, j, acc, fir_out, setpoint, err, integ, flags, deriv;
  var p_term, i_term, d_term, pid_out, crc, i, b, w0, w1, h_lo, h_hi;

  for (k = 0; k < 8; k++) {
    s = (imul(s, 1664525) + 1013904223) | 0;
    sample = (s >>> 20) & 0xFFF;
    g_ring[ridx] = sample;
    samples[k] = sample;
    ridx = (ridx + 1) & 7;
  }
  g_lcg = s;
  g_ridx = ridx;

  acc = 0;
  for (j = 0; j < 8; j++) {
    acc = (acc + g_ring[(ridx + j) & 7] * g_coeffs[j]) | 0;
  }
  fir_out = ((acc * 910 + 16384) >> 15) | 0;

  setpoint = (2048 + (((tick_idx & 15) - 8) * 16)) | 0;
  err = (setpoint - fir_out) | 0;
  integ = (g_integ + err * 8) | 0;
  flags = 0;
  if (integ > 65536) {
    integ = 65536;
    flags = flags | 1;
  } else if (integ < -65536) {
    integ = -65536;
    flags = flags | 1;
  }
  g_integ = integ;

  deriv = (err - g_perr) | 0;
  g_perr = err;

  p_term = (imul(err, 242483) >> 16) | 0;
  i_term = (imul(integ, 19661) >> 16) | 0;
  d_term = (imul(deriv, 117965) >> 16) | 0;
  pid_out = (p_term + i_term + d_term) | 0;
  if (pid_out > 32767) {
    pid_out = 32767;
    flags = flags | 2;
  } else if (pid_out < -32768) {
    pid_out = -32768;
    flags = flags | 2;
  }
  if (fir_out > 2048) {
    flags = flags | 4;
  }

  var frame_bytes = [
    tick_idx & 0xFF,
    (tick_idx >> 8) & 0xFF,
    fir_out & 0xFF,
    (fir_out >> 8) & 0xFF,
    pid_out & 0xFF,
    (pid_out >> 8) & 0xFF,
    flags & 0xFF,
    tick_idx & 0xFF
  ];

  crc = 0xFFFF;
  for (i = 0; i < 8; i++) {
    crc = crc ^ (frame_bytes[i] << 8);
    for (b = 0; b < 8; b++) {
      if ((crc & 0x8000) !== 0) {
        crc = ((crc << 1) ^ 0x1021) & 0xFFFF;
      } else {
        crc = (crc << 1) & 0xFFFF;
      }
    }
  }

  // Doubly-linked telemetry ring node + self-referencing header metadata
  var node = {
    tick: tick_idx,
    fir: fir_out,
    pid: pid_out,
    crc: crc,
    flags: flags,
    samples: samples,
    raw: frame_bytes,
    prev: null,
    next: null
  };
  node.meta = { owner: node, seq: tick_idx & 0xFF, crc: crc };
  if ((tick_idx & 7) !== 0 && g_prev_node !== null) {
    node.prev = g_prev_node;
    g_prev_node.next = node;
  }
  g_prev_node = node;
  g_hist[tick_idx & 7] = node;

  w0 = (((fir_out & 0xFFFF) << 16) | (crc & 0xFFFF)) | 0;
  w1 = (((pid_out & 0xFFFF) << 16) | ((flags & 0xFF) << 8) | (tick_idx & 0xFF)) | 0;

  h_lo = g_h_lo | 0;
  h_hi = g_h_hi | 0;
  h_lo = imul(h_lo ^ w0, 0x01000193);
  h_hi = imul(h_hi ^ w1 ^ ((h_lo >>> 16) | (h_lo << 16)), 0x01000193);
  h_lo = ((h_lo ^ (h_hi >>> 13)) + 0x9E3779B9) | 0;
  g_h_lo = h_lo;
  g_h_hi = h_hi;

  return crc;
}

function ctrl_digest_lo() { return g_h_lo >>> 0; }
function ctrl_digest_hi() { return g_h_hi >>> 0; }
