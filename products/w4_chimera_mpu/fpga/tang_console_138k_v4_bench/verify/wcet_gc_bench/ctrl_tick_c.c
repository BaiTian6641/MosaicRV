// SPDX-License-Identifier: Apache-2.0
// Standalone C -> W3C WebAssembly 1.0 (MVP integer-only) control-loop tick
// Compiled with `/usr/bin/clang --target=wasm32 -mcpu=mvp -O3 -c` and linked
// to a zero-import W3C `.wasm` module for Chimera-Nano HW (`wasm_core_v1`)
// and unmodified software `wasm3`.

#include <stdint.h>

static uint32_t g_lcg_state = 0x12345678U;
static int32_t  g_ring_idx  = 0;
static int32_t  g_integral  = 0;
static int32_t  g_prev_err  = 0;
static uint32_t g_h_lo      = 0x84222325U;
static uint32_t g_h_hi      = 0xCBF29CE4U;
static int32_t  g_ring[8]   = {0, 0, 0, 0, 0, 0, 0, 0};
static int32_t  g_coeffs[8] = {1, 3, 6, 8, 8, 6, 3, 1};
static uint8_t  g_frame[8]  = {0, 0, 0, 0, 0, 0, 0, 0};

__attribute__((export_name("ctrl_tick")))
uint64_t ctrl_tick(int32_t tick_idx) {
    uint32_t s = g_lcg_state;
    int32_t ridx = g_ring_idx;

    for (int k = 0; k < 8; ++k) {
        s = (uint32_t)(s * 1664525U + 1013904223U);
        int32_t sample = (int32_t)((s >> 20) & 0xFFFU);
        g_ring[ridx] = sample;
        ridx = (ridx + 1) & 7;
    }
    g_lcg_state = s;
    g_ring_idx  = ridx;

    int32_t acc = 0;
    for (int j = 0; j < 8; ++j) {
        acc += g_ring[(ridx + j) & 7] * g_coeffs[j];
    }
    int32_t fir_out = (acc * 910 + 16384) >> 15;

    int32_t setpoint = 2048 + ((tick_idx & 15) - 8) * 16;
    int32_t err = setpoint - fir_out;
    int32_t integ = g_integral + err * 8;
    int32_t flags = 0;
    if (integ > 65536) {
        integ = 65536;
        flags |= 1;
    } else if (integ < -65536) {
        integ = -65536;
        flags |= 1;
    }
    g_integral = integ;

    int32_t deriv = err - g_prev_err;
    g_prev_err = err;

    int32_t p_term = (err * 242483) >> 16;
    int32_t i_term = (integ * 19661) >> 16;
    int32_t d_term = (deriv * 117965) >> 16;
    int32_t pid_out = p_term + i_term + d_term;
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

    g_frame[0] = (uint8_t)(tick_idx & 0xFF);
    g_frame[1] = (uint8_t)((tick_idx >> 8) & 0xFF);
    g_frame[2] = (uint8_t)(fir_out & 0xFF);
    g_frame[3] = (uint8_t)((fir_out >> 8) & 0xFF);
    g_frame[4] = (uint8_t)(pid_out & 0xFF);
    g_frame[5] = (uint8_t)((pid_out >> 8) & 0xFF);
    g_frame[6] = (uint8_t)(flags & 0xFF);
    g_frame[7] = (uint8_t)(tick_idx & 0xFF);

    uint32_t crc = 0xFFFFU;
    for (int i = 0; i < 8; ++i) {
        crc ^= ((uint32_t)g_frame[i]) << 8;
        for (int b = 0; b < 8; ++b) {
            if (crc & 0x8000U) {
                crc = ((crc << 1) ^ 0x1021U) & 0xFFFFU;
            } else {
                crc = (crc << 1) & 0xFFFFU;
            }
        }
    }

    uint32_t w0 = ((uint32_t)(fir_out & 0xFFFF) << 16) | (crc & 0xFFFFU);
    uint32_t w1 = ((uint32_t)(pid_out & 0xFFFF) << 16)
                | ((uint32_t)(flags & 0xFF) << 8)
                | (uint32_t)(tick_idx & 0xFF);

    uint32_t h_lo = g_h_lo;
    uint32_t h_hi = g_h_hi;
    h_lo = (uint32_t)((h_lo ^ w0) * 0x01000193U);
    h_hi = (uint32_t)((h_hi ^ w1 ^ ((h_lo >> 16) | (h_lo << 16))) * 0x01000193U);
    h_lo = (uint32_t)((h_lo ^ (h_hi >> 13)) + 0x9E3779B9U);
    g_h_lo = h_lo;
    g_h_hi = h_hi;

    return ((uint64_t)h_hi << 32) | (uint64_t)h_lo;
}
