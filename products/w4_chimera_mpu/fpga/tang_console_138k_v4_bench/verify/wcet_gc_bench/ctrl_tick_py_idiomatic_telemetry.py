# SPDX-License-Identifier: Apache-2.0
# MicroPython Regime B (idiomatic_telemetry): Normal idiomatic Python per-tick
# telemetry record dict + samples list + 8-entry rolling history list, triggering
# natural unmodified gc_collect() Stop-The-World pauses in a 32 KiB GC heap.

g_ring = [0, 0, 0, 0, 0, 0, 0, 0]
g_coeffs = (1, 3, 6, 8, 8, 6, 3, 1)
g_hist = [None, None, None, None, None, None, None, None]
g_lcg = 0x12345678
g_ridx = 0
g_integ = 0
g_perr = 0
g_h_lo = 0x84222325
g_h_hi = 0xCBF29CE4


def ctrl_init():
    global g_lcg, g_ridx, g_integ, g_perr, g_h_lo, g_h_hi
    for i in range(8):
        g_ring[i] = 0
        g_hist[i] = None
    g_lcg = 0x12345678
    g_ridx = 0
    g_integ = 0
    g_perr = 0
    g_h_lo = 0x84222325
    g_h_hi = 0xCBF29CE4


def ctrl_tick(tick_idx):
    global g_lcg, g_ridx, g_integ, g_perr, g_h_lo, g_h_hi
    ring = g_ring
    coeffs = g_coeffs
    s = g_lcg
    ridx = g_ridx
    samples = []

    for _ in range(8):
        s = (s * 1664525 + 1013904223) & 0xFFFFFFFF
        sample = (s >> 20) & 0xFFF
        ring[ridx] = sample
        samples.append(sample)
        ridx = (ridx + 1) & 7
    g_lcg = s
    g_ridx = ridx

    acc = 0
    for j in range(8):
        acc += ring[(ridx + j) & 7] * coeffs[j]
    fir_out = (acc * 910 + 16384) >> 15

    setpoint = 2048 + (((tick_idx & 15) - 8) * 16)
    err = setpoint - fir_out
    integ = g_integ + err * 8
    flags = 0
    if integ > 65536:
        integ = 65536
        flags |= 1
    elif integ < -65536:
        integ = -65536
        flags |= 1
    g_integ = integ

    deriv = err - g_perr
    g_perr = err

    p_term = (err * 242483) >> 16
    i_term = (integ * 19661) >> 16
    d_term = (deriv * 117965) >> 16
    pid_out = p_term + i_term + d_term
    if pid_out > 32767:
        pid_out = 32767
        flags |= 2
    elif pid_out < -32768:
        pid_out = -32768
        flags |= 2
    if fir_out > 2048:
        flags |= 4

    frame_bytes = [
        tick_idx & 0xFF,
        (tick_idx >> 8) & 0xFF,
        fir_out & 0xFF,
        (fir_out >> 8) & 0xFF,
        pid_out & 0xFF,
        (pid_out >> 8) & 0xFF,
        flags & 0xFF,
        tick_idx & 0xFF,
    ]

    crc = 0xFFFF
    for i in range(8):
        crc ^= frame_bytes[i] << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF

    rec = {
        "tick": tick_idx,
        "fir": fir_out,
        "pid": pid_out,
        "crc": crc,
        "flags": flags,
        "samples": samples,
        "raw": frame_bytes,
    }
    g_hist[tick_idx & 7] = rec

    w0 = ((fir_out & 0xFFFF) << 16) | (crc & 0xFFFF)
    w1 = ((pid_out & 0xFFFF) << 16) | ((flags & 0xFF) << 8) | (tick_idx & 0xFF)

    h_lo = ((g_h_lo ^ w0) * 0x01000193) & 0xFFFFFFFF
    rot = ((h_lo >> 16) | ((h_lo << 16) & 0xFFFFFFFF)) & 0xFFFFFFFF
    h_hi = ((g_h_hi ^ w1 ^ rot) * 0x01000193) & 0xFFFFFFFF
    h_lo = ((h_lo ^ (h_hi >> 13)) + 0x9E3779B9) & 0xFFFFFFFF
    g_h_lo = h_lo
    g_h_hi = h_hi

    return crc


def ctrl_digest_lo():
    return g_h_lo


def ctrl_digest_hi():
    return g_h_hi
