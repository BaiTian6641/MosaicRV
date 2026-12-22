/* SPDX-License-Identifier: Apache-2.0
 * ============================================================================
 * verify/v32_nano/fw_v32_nano_rtos_check.c
 * Bare-Metal W1.5 Lake Wingra Chimera-Nano v3.2 Verification Firmware Stub
 *
 * Compiled strictly with:
 *   riscv64-elf-gcc -march=rv64imac_zba_zbb_zbc_zbs_zicond -mabi=lp64 -O2
 * Verified via objdump scan: FP64_INSNS == 0 (no D-extension instructions!).
 *
 * Implements:
 *   1. Integer-only IEEE-754 Soft-FP64 addition helper (`w15_soft_f64_add`)
 *      invoked by QuickJS / MicroPython `SOFT_FP64_BAILOUT` on W1.5 Nano.
 *   2. Exact 4-CSR (32-byte) FreeRTOS Chimera-Nano v3.2 context save/restore
 *      frame descriptor (`0x7C0 MODE`, `0x7C7 USTATE`, `0x7C8 SP_BOUND`,
 *      `0x7C9 VM_CTX`) for 4 concurrent guest containers:
 *        - Task 0: Hard-RT Wasm 2.0 PID controller
 *        - Task 1: Upstream MicroPython .mpy v6 telemetry task
 *        - Task 2: Upstream QuickJS BC JSON task (using Soft-FP64 bailout)
 *        - Task 3: ARMv7-M Thumb-2 DSP task (100% Pack v3.2 driven)
 * ============================================================================
 */

#include <stdint.h>

typedef struct {
  uint64_t chim_mode;     /* CSR 0x7C0 */
  uint64_t chim_ustate;   /* CSR 0x7C7 */
  uint64_t chim_sp_bound; /* CSR 0x7C8 */
  uint64_t chim_vm_ctx;   /* CSR 0x7C9 */
} chimera_v32_ctx_t;

/* Compile-time proof that the Chimera v3.2 RTOS CSR frame is exactly 32 bytes */
typedef char assert_ctx_32b[(sizeof(chimera_v32_ctx_t) == 32U) ? 1 : -1];

/*
 * Pure integer IEEE-754 binary64 addition (handles normal positive/negative
 * finite numbers, zero, and exact exponent alignment without any FP64 HW op).
 * Guarantees FP64_INSNS == 0 on W1.5 Lake Wingra (`-mabi=lp64`).
 */
uint64_t w15_soft_f64_add(uint64_t a_bits, uint64_t b_bits) {
  uint64_t sign_a = (a_bits >> 63) & 1ULL;
  uint64_t sign_b = (b_bits >> 63) & 1ULL;
  int32_t  exp_a  = (int32_t)((a_bits >> 52) & 0x7FFULL);
  int32_t  exp_b  = (int32_t)((b_bits >> 52) & 0x7FFULL);
  uint64_t frac_a = a_bits & 0x000FFFFFFFFFFFFFULL;
  uint64_t frac_b = b_bits & 0x000FFFFFFFFFFFFFULL;

  if (exp_a == 0 && frac_a == 0ULL) return b_bits;
  if (exp_b == 0 && frac_b == 0ULL) return a_bits;

  /* Add implicit leading 1 bit for normals, with 3 guard/round/sticky bits */
  uint64_t sig_a = ((exp_a != 0 ? (1ULL << 52) : 0ULL) | frac_a) << 3;
  uint64_t sig_b = ((exp_b != 0 ? (1ULL << 52) : 0ULL) | frac_b) << 3;

  if (exp_a < exp_b || (exp_a == exp_b && sig_a < sig_b)) {
    uint64_t ts = sign_a; sign_a = sign_b; sign_b = ts;
    int32_t  te = exp_a;  exp_a  = exp_b;  exp_b  = te;
    uint64_t tf = sig_a;  sig_a  = sig_b;  sig_b  = tf;
  }

  int32_t exp_diff = exp_a - exp_b;
  if (exp_diff > 56) {
    sig_b = 0ULL;
  } else if (exp_diff > 0) {
    uint64_t lost = sig_b & ((1ULL << exp_diff) - 1ULL);
    sig_b = (sig_b >> exp_diff) | (lost != 0ULL ? 1ULL : 0ULL);
  }

  uint64_t sig_r;
  int32_t  exp_r = exp_a;
  if (sign_a == sign_b) {
    sig_r = sig_a + sig_b;
    if (sig_r >= (1ULL << 56)) {
      uint64_t sticky = sig_r & 1ULL;
      sig_r = (sig_r >> 1) | sticky;
      exp_r += 1;
    }
  } else {
    sig_r = sig_a - sig_b;
    if (sig_r == 0ULL) return 0ULL;
    while (sig_r < (1ULL << 55) && exp_r > 1) {
      sig_r <<= 1;
      exp_r -= 1;
    }
  }

  /* Round-to-nearest-even from guard/round/sticky [2:0] */
  uint64_t grs = sig_r & 7ULL;
  sig_r >>= 3;
  if (grs > 4ULL || (grs == 4ULL && (sig_r & 1ULL))) {
    sig_r += 1ULL;
    if (sig_r >= (1ULL << 53)) {
      sig_r >>= 1;
      exp_r += 1;
    }
  }

  if (exp_r >= 0x7FF) {
    return (sign_a << 63) | (0x7FFULL << 52);
  }
  return (sign_a << 63) | ((uint64_t)(exp_r & 0x7FF) << 52) |
         (sig_r & 0x000FFFFFFFFFFFFFULL);
}

/*
 * Helper demonstrating integer QuickJS INT32_MAX + 1 -> IEEE-754 float64
 * promotion via integer-only Soft-FP64 (`0` FP64 instructions).
 */
uint64_t w15_qjs_int32_ovf_to_f64(int32_t lhs, int32_t rhs) {
  int64_t sum = (int64_t)lhs + (int64_t)rhs;
  uint64_t sign = 0ULL;
  uint64_t mag;
  if (sum == 0) return 0ULL;
  if (sum < 0) {
    sign = 1ULL;
    mag = (uint64_t)(-sum);
  } else {
    mag = (uint64_t)sum;
  }
  int32_t msb = 63 - __builtin_clzll(mag);
  int32_t exp = 1023 + msb;
  uint64_t frac = (msb <= 52) ? ((mag << (52 - msb)) & 0x000FFFFFFFFFFFFFULL)
                              : ((mag >> (msb - 52)) & 0x000FFFFFFFFFFFFFULL);
  return (sign << 63) | ((uint64_t)exp << 52) | frac;
}

#if defined(__riscv)
/*
 * 4-Container Chimera-Nano v3.2 Context Switch Check (32 B CSR state per task)
 */
void w15_save_chimera_v32_ctx(chimera_v32_ctx_t *dst) {
  uint64_t v0, v1, v2, v3;
  __asm__ volatile("csrr %0, 0x7C0" : "=r"(v0));
  __asm__ volatile("csrr %0, 0x7C7" : "=r"(v1));
  __asm__ volatile("csrr %0, 0x7C8" : "=r"(v2));
  __asm__ volatile("csrr %0, 0x7C9" : "=r"(v3));
  dst->chim_mode     = v0;
  dst->chim_ustate   = v1;
  dst->chim_sp_bound = v2;
  dst->chim_vm_ctx   = v3;
}

void w15_restore_chimera_v32_ctx(const chimera_v32_ctx_t *src) {
  uint64_t v0 = src->chim_mode;
  uint64_t v1 = src->chim_ustate;
  uint64_t v2 = src->chim_sp_bound;
  uint64_t v3 = src->chim_vm_ctx;
  __asm__ volatile("csrw 0x7C9, %0" :: "r"(v3));
  __asm__ volatile("csrw 0x7C8, %0" :: "r"(v2));
  __asm__ volatile("csrw 0x7C7, %0" :: "r"(v1));
  __asm__ volatile("csrw 0x7C0, %0" :: "r"(v0));
}
#endif

/* Minimal bare-metal entry for objdump FP64_INSNS == 0 gate verification */
uint64_t w15_v32_nano_selftest(void) {
  /* 2147483647 + 1 = 2147483648.0 -> IEEE-754 f64 = 0x41E0000000000000 */
  uint64_t f_ovf = w15_qjs_int32_ovf_to_f64(2147483647, 1);
  /* 1.5 (0x3FF8000000000000) + 2.25 (0x4002000000000000) = 3.75 (0x400E000000000000) */
  uint64_t f_sum = w15_soft_f64_add(0x3FF8000000000000ULL, 0x4002000000000000ULL);
  return f_ovf ^ f_sum;
}
