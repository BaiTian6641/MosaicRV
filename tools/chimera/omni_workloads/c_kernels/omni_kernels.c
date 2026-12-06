/* SPDX-License-Identifier: Apache-2.0 */
/* Real freestanding compute kernels for Chimera-Omni multi-ISA comparison:
 *   1) omni_crc32_bench  : table-free IEEE 802.3 CRC-32 (512+ inner bit iters)
 *   2) omni_mat_vec_dot  : CoreMark-style 8x8 integer matrix-vector MAC (512 MACs)
 *   3) omni_state_fsm_crc: CoreMark-style token FSM + state-transition accumulator
 *   4) omni_bitmanip_mix : Zbb-style clz/ctz/popcount/rotl/cselect mix kernel
 *
 * Self-contained with zero libc calls and zero external data dependencies so
 * extracted .text machine code runs cleanly across RVA23, x86-64, AArch64,
 * Thumb-2, and Wasm32.
 */
#include "omni_kernels.h"

static inline uint32_t rotl32(uint32_t x, uint32_t r) {
    uint32_t s = r & 31u;
    return (s == 0u) ? x : ((x << s) | (x >> (32u - s)));
}

static inline uint32_t rotr32(uint32_t x, uint32_t r) {
    uint32_t s = r & 31u;
    return (s == 0u) ? x : ((x >> s) | (x << (32u - s)));
}

static inline uint32_t clz32_sw(uint32_t x) {
    if (x == 0u) return 32u;
    uint32_t n = 0u;
    if ((x & 0xFFFF0000u) == 0u) { n += 16u; x <<= 16; }
    if ((x & 0xFF000000u) == 0u) { n += 8u;  x <<= 8;  }
    if ((x & 0xF0000000u) == 0u) { n += 4u;  x <<= 4;  }
    if ((x & 0xC0000000u) == 0u) { n += 2u;  x <<= 2;  }
    if ((x & 0x80000000u) == 0u) { n += 1u; }
    return n;
}

static inline uint32_t popcnt32_sw(uint32_t x) {
    uint32_t c = 0u;
    while (x != 0u) {
        x &= (x - 1u);
        c += 1u;
    }
    return c;
}

__attribute__((noinline))
uint32_t omni_crc32_bench(uint32_t n_bytes, uint32_t seed) {
    uint32_t crc = seed ^ 0xFFFFFFFFu;
    for (uint32_t i = 0u; i < n_bytes; ++i) {
        uint32_t byte_val = ((i * 37u + 13u) ^ (i >> 2)) & 0xFFu;
        crc ^= byte_val;
        for (uint32_t b = 0u; b < 8u; ++b) {
            uint32_t mask = (uint32_t)(-(int32_t)(crc & 1u));
            crc = (crc >> 1) ^ (0xEDB88320u & mask);
        }
    }
    return crc ^ 0xFFFFFFFFu;
}

__attribute__((noinline))
uint32_t omni_mat_vec_dot(uint32_t rounds) {
    int32_t vec[8];
    int32_t out[8];
    for (uint32_t j = 0u; j < 8u; ++j) {
        vec[j] = (int32_t)((j * 17u + 5u) & 0x3Fu) - 20;
        out[j] = 0;
    }
    uint32_t acc_hash = 0x13579BDFu;
    for (uint32_t r = 0u; r < rounds; ++r) {
        for (uint32_t i = 0u; i < 8u; ++i) {
            int32_t sum = 0;
            for (uint32_t j = 0u; j < 8u; ++j) {
                int32_t mij = (int32_t)(((i * 7u + j * 11u + r * 3u) & 0x1Fu) - 12);
                sum += mij * vec[j];
            }
            out[i] = sum;
            acc_hash = rotl32(acc_hash ^ (uint32_t)sum, 5u) + 0x9E3779B9u;
        }
        for (uint32_t i = 0u; i < 8u; ++i) {
            vec[i] = ((out[i] >> 4) ^ (int32_t)(i + r)) & 0xFF;
        }
    }
    return acc_hash;
}

__attribute__((noinline))
uint32_t omni_state_fsm_crc(uint32_t steps, uint32_t seed) {
    /* States: 0=INIT, 1=NUM, 2=HEX, 3=OP, 4=ERR */
    uint32_t state = 0u;
    uint32_t h = seed ^ 0xA5A55A5Au;
    uint32_t accept_cnt = 0u;
    for (uint32_t i = 0u; i < steps; ++i) {
        uint32_t ch = ((i * 29u + 7u + (h & 0x1Fu)) & 0x7Fu);
        if (ch < 16u) {
            /* delimiter */
            if (state == 1u || state == 2u) {
                accept_cnt += 1u;
                h ^= 0x11110001u + state;
            }
            state = 0u;
        } else if (ch < 48u) {
            /* decimal digit token */
            if (state == 0u || state == 3u) {
                state = 1u;
            } else if (state == 4u) {
                state = 0u;
            }
            h = (h * 33u) ^ ch;
        } else if (ch < 80u) {
            /* hex token */
            if (state == 0u || state == 1u) {
                state = 2u;
            } else if (state == 3u) {
                state = 4u;
            }
            h = rotl32(h, 3u) + ch;
        } else if (ch < 112u) {
            /* operator token */
            state = (state == 4u) ? 0u : 3u;
            h ^= (ch << 7) + state;
        } else {
            /* error / recovery token */
            state = 4u;
            h = rotr32(h, 5u) ^ 0xDEAD0007u;
        }
    }
    return h ^ (accept_cnt * 0x01010101u);
}

__attribute__((noinline))
uint32_t omni_bitmanip_mix(uint32_t iters, uint32_t seed) {
    uint32_t x = seed ^ 0xCAFEBABEu;
    uint32_t acc = 0x243F6A88u;
    for (uint32_t i = 0u; i < iters; ++i) {
        uint32_t lz = clz32_sw(x);
        uint32_t pc = popcnt32_sw(x);
        uint32_t cand_a = rotl32(x, (lz + 3u) & 31u) ^ (pc * 0x045D9F3Bu);
        uint32_t cand_b = rotr32(x, (pc + 5u) & 31u) + 0x7F4A7C15u;
        /* branchless conditional select */
        uint32_t sel = ((i ^ pc) & 1u) ? cand_a : cand_b;
        acc ^= sel + (i << 4);
        x = (sel ^ (acc >> 3)) | 1u;
    }
    return acc ^ x;
}

uint64_t omni_run_all(void) {
    uint32_t s0 = omni_crc32_bench(64u, 0x12345678u);
    uint32_t s1 = omni_mat_vec_dot(8u);
    uint32_t s2 = omni_state_fsm_crc(128u, 0x87654321u);
    uint32_t s3 = omni_bitmanip_mix(64u, 0x0F1E2D3Cu);
    uint64_t hi = (uint64_t)(s0 ^ s2);
    uint64_t lo = (uint64_t)(s1 ^ s3);
    return (hi << 32) | lo;
}
