// SPDX-License-Identifier: Apache-2.0
// Canonical Deterministic Hard-Real-Time Periodic MCU Control-Loop Tick
// (`ctrl_tick`, N_TICKS = 200, t = 0..199, 100% pure integer math, ZERO FP64).
//
// Stages per tick t:
//   0. 8 deterministic 12-bit pseudo-ADC samples via 32-bit LCG:
//        s = (s * 1664525 + 1013904223) & 0xFFFFFFFF;
//        sample = (s >> 20) & 0xFFF;
//      pushed into an 8-element sliding ring buffer.
//   1. 8-tap fixed-point Q15 symmetric FIR filter:
//        coeffs = [1, 3, 6, 8, 8, 6, 3, 1], sum = 36, Q15_INV_36 = 910
//        fir_out = (acc * 910 + 16384) >> 15
//   2. Fixed-point Q16 PID controller:
//        setpoint = 2048 + ((t & 15) - 8) * 16
//        err = setpoint - fir_out
//        integral = clamp(integral + err * 8, -65536, 65536)
//        deriv = err - prev_err
//        pid_out = clamp(((err*242483)>>16) + ((integral*19661)>>16) + ((deriv*117965)>>16),
//                        -32768, 32767)
//   3. Telemetry frame CRC-16/CCITT (poly 0x1021, init 0xFFFF, 8 bytes:
//        tick_lo, tick_hi, fir_lo, fir_hi, pid_lo, pid_hi, flags, seq)
//      + rolling 64-bit golden digest (h_hi << 32 | h_lo).

#ifndef CTRL_TICK_KERNEL_H_
#define CTRL_TICK_KERNEL_H_

#include <stdint.h>

#define CTRL_N_TICKS     200
#define CTRL_LCG_INIT    0x12345678U
#define CTRL_H_LO_INIT   0x84222325U
#define CTRL_H_HI_INIT   0xCBF29CE4U
#define CTRL_Q15_INV_36  910
#define CTRL_KP_Q16      242483
#define CTRL_KI_Q16      19661
#define CTRL_KD_Q16      117965

typedef struct {
    uint32_t lcg_state;
    int32_t  ring_idx;
    int32_t  integral;
    int32_t  prev_err;
    uint32_t h_lo;
    uint32_t h_hi;
    int32_t  ring[8];
    int32_t  coeffs[8];
} ctrl_state_t;

static inline void ctrl_state_init(ctrl_state_t *st) {
    st->lcg_state = CTRL_LCG_INIT;
    st->ring_idx  = 0;
    st->integral  = 0;
    st->prev_err  = 0;
    st->h_lo      = CTRL_H_LO_INIT;
    st->h_hi      = CTRL_H_HI_INIT;
    for (int i = 0; i < 8; ++i) st->ring[i] = 0;
    st->coeffs[0] = 1; st->coeffs[1] = 3; st->coeffs[2] = 6; st->coeffs[3] = 8;
    st->coeffs[4] = 8; st->coeffs[5] = 6; st->coeffs[6] = 3; st->coeffs[7] = 1;
}

static __attribute__((noinline)) uint64_t ctrl_tick_exec(ctrl_state_t *st, int32_t tick_idx) {
    uint32_t s = st->lcg_state;
    int32_t ridx = st->ring_idx;

    // 0. 8 deterministic 12-bit pseudo-ADC samples into 8-element sliding ring buffer
    for (int k = 0; k < 8; ++k) {
        s = (uint32_t)(s * 1664525U + 1013904223U);
        int32_t sample = (int32_t)((s >> 20) & 0xFFFU);
        st->ring[ridx] = sample;
        ridx = (ridx + 1) & 7;
    }
    st->lcg_state = s;
    st->ring_idx  = ridx;

    // 1. 8-tap fixed-point Q15 symmetric FIR filter
    int32_t acc = 0;
    for (int j = 0; j < 8; ++j) {
        acc += st->ring[(ridx + j) & 7] * st->coeffs[j];
    }
    int32_t fir_out = (acc * CTRL_Q15_INV_36 + 16384) >> 15;

    // 2. Fixed-point Q16 PID controller with anti-windup and actuator clamp
    int32_t setpoint = 2048 + ((tick_idx & 15) - 8) * 16;
    int32_t err = setpoint - fir_out;
    int32_t integ = st->integral + err * 8;
    int32_t flags = 0;
    if (integ > 65536) {
        integ = 65536;
        flags |= 1;
    } else if (integ < -65536) {
        integ = -65536;
        flags |= 1;
    }
    st->integral = integ;

    int32_t deriv = err - st->prev_err;
    st->prev_err = err;

    int32_t p_term = (err * CTRL_KP_Q16) >> 16;
    int32_t i_term = (integ * CTRL_KI_Q16) >> 16;
    int32_t d_term = (deriv * CTRL_KD_Q16) >> 16;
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

    // 3. Telemetry frame CRC-16/CCITT (8 bytes)
    uint8_t frame[8];
    frame[0] = (uint8_t)(tick_idx & 0xFF);
    frame[1] = (uint8_t)((tick_idx >> 8) & 0xFF);
    frame[2] = (uint8_t)(fir_out & 0xFF);
    frame[3] = (uint8_t)((fir_out >> 8) & 0xFF);
    frame[4] = (uint8_t)(pid_out & 0xFF);
    frame[5] = (uint8_t)((pid_out >> 8) & 0xFF);
    frame[6] = (uint8_t)(flags & 0xFF);
    frame[7] = (uint8_t)(tick_idx & 0xFF);

    uint32_t crc = 0xFFFFU;
    for (int i = 0; i < 8; ++i) {
        crc ^= ((uint32_t)frame[i]) << 8;
        for (int b = 0; b < 8; ++b) {
            if (crc & 0x8000U) {
                crc = ((crc << 1) ^ 0x1021U) & 0xFFFFU;
            } else {
                crc = (crc << 1) & 0xFFFFU;
            }
        }
    }

    // 4. Rolling 64-bit golden digest (exact 32-bit coupled halves)
    uint32_t w0 = ((uint32_t)(fir_out & 0xFFFF) << 16) | (crc & 0xFFFFU);
    uint32_t w1 = ((uint32_t)(pid_out & 0xFFFF) << 16)
                | ((uint32_t)(flags & 0xFF) << 8)
                | (uint32_t)(tick_idx & 0xFF);

    uint32_t h_lo = st->h_lo;
    uint32_t h_hi = st->h_hi;
    h_lo = (uint32_t)((h_lo ^ w0) * 0x01000193U);
    h_hi = (uint32_t)((h_hi ^ w1 ^ ((h_lo >> 16) | (h_lo << 16))) * 0x01000193U);
    h_lo = (uint32_t)((h_lo ^ (h_hi >> 13)) + 0x9E3779B9U);
    st->h_lo = h_lo;
    st->h_hi = h_hi;

    return ((uint64_t)h_hi << 32) | (uint64_t)h_lo;
}

#endif // CTRL_TICK_KERNEL_H_
