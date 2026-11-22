// SPDX-License-Identifier: Apache-2.0
// Standalone RV64FD + RVV-1.0 floating-point & vector compute benchmark kernels
// with bit-exact golden 64-bit hashes and mcycle/minstret telemetry.
#include "bench_mmap.h"

#include <riscv_vector.h>
#include <stddef.h>
#include <stdint.h>

int ee_printf(const char *fmt, ...);

static inline uint64_t f64_to_bits(double x) {
  uint64_t u;
  __builtin_memcpy(&u, &x, sizeof(u));
  return u;
}

static inline uint32_t f32_to_bits(float x) {
  uint32_t u;
  __builtin_memcpy(&u, &x, sizeof(u));
  return u;
}

#define COMPILER_BARRIER(buf) __asm__ volatile("" : "+m"(buf) : : "memory")

__attribute__((noinline)) static void init_dgemm(double A[8][8], double B[8][8],
                                                 double C[8][8]) {
  for (int i = 0; i < 8; ++i) {
    for (int k = 0; k < 8; ++k) {
      A[i][k] = (double)((i * 7 + k * 3 + 1) & 31) * 0.125 - 1.5;
    }
    for (int j = 0; j < 8; ++j) {
      B[i][j] = (double)((i * 5 + j * 11 + 3) & 31) * 0.0625 - 0.75;
      C[i][j] = (double)(i + j) * 0.25;
    }
  }
}

__attribute__((noinline)) static uint64_t kernel_fp_dgemm_fma(
    double A[8][8], double B[8][8], double C[8][8]) {
  for (int i = 0; i < 8; ++i) {
    for (int j = 0; j < 8; ++j) {
      double acc = C[i][j];
      for (int k = 0; k < 8; ++k) {
        acc = __builtin_fma(A[i][k], B[k][j], acc);
      }
      C[i][j] = acc;
    }
  }
  uint64_t h = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 8; ++i) {
    for (int j = 0; j < 8; ++j) {
      h = bench_fnv1a_update(h, f64_to_bits(C[i][j]));
    }
  }
  return h;
}

__attribute__((noinline)) static uint64_t kernel_fp_div_sqrt_mix(
    volatile int n_steps) {
  double acc = 1.0;
  uint64_t h = 0xcbf29ce484222325ULL;
  for (int i = 0; i < n_steps; ++i) {
    double x = 1.5 + (double)i * 0.375;
    double d = 1.25 + (double)((i * 5) & 7) * 0.125;
    double q = x / d;
    double s = __builtin_sqrt(q + 0.5);
    acc = __builtin_fma(s, 0.75, acc * 0.5);
    h = bench_fnv1a_update(h, f64_to_bits(q));
    h = bench_fnv1a_update(h, f64_to_bits(s));
    h = bench_fnv1a_update(h, f64_to_bits(acc));
  }
  return h;
}

__attribute__((noinline)) static uint64_t kernel_vec_uniform_vadd_i32(
    const int32_t *a, const int32_t *b, int32_t *out, size_t n) {
  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  size_t idx = 0;
  while (idx < n) {
    size_t vl = __riscv_vsetvl_e32m1(n - idx);
    vint32m1_t va = __riscv_vle32_v_i32m1(a + idx, vl);
    vint32m1_t vb = __riscv_vle32_v_i32m1(b + idx, vl);
    vint32m1_t vc = __riscv_vadd_vv_i32m1(va, vb, vl);
    vint32m1_t vd = __riscv_vadd_vx_i32m1(vc, 0x55, vl);
    __riscv_vse32_v_i32m1(out + idx, vd, vl);
    idx += vl;
  }
  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  uint64_t h = 0xcbf29ce484222325ULL;
  for (size_t i = 0; i < n; ++i) {
    h = bench_fnv1a_update(h, (uint64_t)(uint32_t)out[i]);
  }
  return h;
}

__attribute__((noinline)) static uint64_t kernel_vec_saxpy_f32(
    const float *x, float *y, float alpha, size_t n) {
  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  size_t idx = 0;
  while (idx < n) {
    size_t vl = __riscv_vsetvl_e32m1(n - idx);
    vfloat32m1_t vx = __riscv_vle32_v_f32m1(x + idx, vl);
    vfloat32m1_t vy = __riscv_vle32_v_f32m1(y + idx, vl);
    vy = __riscv_vfmacc_vf_f32m1(vy, alpha, vx, vl);
    __riscv_vse32_v_f32m1(y + idx, vy, vl);
    idx += vl;
  }
  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  uint64_t h = 0xcbf29ce484222325ULL;
  for (size_t i = 0; i < n; ++i) {
    h = bench_fnv1a_update(h, (uint64_t)f32_to_bits(y[i]));
  }
  return h;
}

__attribute__((noinline)) static uint64_t kernel_vec_widen_mul_i16(
    const int16_t *a, const int16_t *b, int32_t *out, size_t n) {
  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  size_t idx = 0;
  while (idx < n) {
    size_t vl = __riscv_vsetvl_e16m1(n - idx);
    vint16m1_t va = __riscv_vle16_v_i16m1(a + idx, vl);
    vint16m1_t vb = __riscv_vle16_v_i16m1(b + idx, vl);
    vint32m2_t vc = __riscv_vwmul_vv_i32m2(va, vb, vl);
    __riscv_vse32_v_i32m2(out + idx, vc, vl);
    idx += vl;
  }
  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  uint64_t h = 0xcbf29ce484222325ULL;
  for (size_t i = 0; i < n; ++i) {
    h = bench_fnv1a_update(h, (uint64_t)(uint32_t)out[i]);
  }
  return h;
}

static double g_A[8][8];
static double g_B[8][8];
static double g_C[8][8];
static int32_t g_va[64];
static int32_t g_vb[64];
static int32_t g_vout[64];
static float g_fx[64];
static float g_fy[64];
static int16_t g_w16_a[64];
static int16_t g_w16_b[64];
static int32_t g_w32_out[64];

int main(void) {
  init_dgemm(g_A, g_B, g_C);
  for (int i = 0; i < 64; ++i) {
    g_va[i] = 0x10203040;
    g_vb[i] = i * 17 - 100;
    g_fx[i] = (float)(i - 20) * 0.25f;
    g_fy[i] = (float)((i * 7) & 15) * 0.125f + 1.0f;
    g_w16_a[i] = (int16_t)((i * 23) - 500);
    g_w16_b[i] = (int16_t)(((i * 13) & 31) - 12);
  }
  COMPILER_BARRIER(g_A);
  COMPILER_BARRIER(g_B);
  COMPILER_BARRIER(g_C);
  COMPILER_BARRIER(g_va);
  COMPILER_BARRIER(g_vb);
  COMPILER_BARRIER(g_fx);
  COMPILER_BARRIER(g_fy);
  COMPILER_BARRIER(g_w16_a);
  COMPILER_BARRIER(g_w16_b);

  uint64_t instret0 = bench_read_minstret();
  uint64_t cyc0 = bench_read_mcycle();

  uint64_t h1 = kernel_fp_dgemm_fma(g_A, g_B, g_C);
  uint64_t h2 = kernel_fp_div_sqrt_mix(32);
  uint64_t h3 = kernel_vec_uniform_vadd_i32(g_va, g_vb, g_vout, 64);
  uint64_t h4 = kernel_vec_saxpy_f32(g_fx, g_fy, 1.375f, 64);
  uint64_t h5 = kernel_vec_widen_mul_i16(g_w16_a, g_w16_b, g_w32_out, 64);

  uint64_t cyc1 = bench_read_mcycle();
  uint64_t instret1 = bench_read_minstret();

  static const struct {
    const char *name;
    uint64_t expected;
  } kSpec[5] = {
      {"fp_dgemm_fma", 0x082bbad4e93f03f1ULL},
      {"fp_div_sqrt_mix", 0xfc9191cf26201ef8ULL},
      {"vec_uniform_vadd_i32", 0x9b4767cc61781989ULL},
      {"vec_saxpy_f32", 0x550ab01b533a55afULL},
      {"vec_widen_mul_i16", 0x7026d7ca21ec0d9fULL},
  };
  const uint64_t got[5] = {h1, h2, h3, h4, h5};

  uint32_t pass_mask = 0;
  int passed = 0;
  int failed = 0;
  uint64_t comb = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 5; ++i) {
    comb = bench_fnv1a_update(comb, got[i]);
    int ok = (got[i] == kSpec[i].expected);
    if (ok) {
      pass_mask |= (1U << (unsigned)i);
      ++passed;
    } else {
      ++failed;
    }
    ee_printf("KERNEL %-22s hash=0x%016llx expected=0x%016llx status=%s\n",
              kSpec[i].name,
              (unsigned long long)got[i],
              (unsigned long long)kSpec[i].expected,
              ok ? "PASS" : "FAIL");
  }

  uint64_t timed_cycles = cyc1 - cyc0;
  uint64_t timed_instret = instret1 - instret0;

  volatile uint64_t *telem_cycles = (volatile uint64_t *)BENCH_TELEM_CYCLES;
  volatile uint64_t *telem_instret = (volatile uint64_t *)BENCH_TELEM_INSTRET;
  volatile uint64_t *telem_iters = (volatile uint64_t *)BENCH_TELEM_ITERS;
  *telem_cycles = timed_cycles;
  *telem_instret = timed_instret;
  *telem_iters = 5ULL;

  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x4650564300000000ULL | ((uint64_t)(uint16_t)passed << 16) |
           (uint64_t)(uint16_t)failed;
  sig[1] = comb;
  sig[2] = (5ULL << 32) | (uint64_t)pass_mask;
  sig[3] = (failed == 0) ? BENCH_STAMP_FPVEC
                         : (0xBAD0F9EC00000000ULL | (uint64_t)(uint32_t)failed);

  if (failed == 0) {
    ee_printf("FP_VEC_PASS kernels=%d/5 timed_cycles=%llu timed_instret=%llu comb=0x%016llx\n",
              passed,
              (unsigned long long)timed_cycles,
              (unsigned long long)timed_instret,
              (unsigned long long)comb);
  } else {
    ee_printf("FP_VEC_FAIL passed=%d failed=%d timed_cycles=%llu\n",
              passed, failed, (unsigned long long)timed_cycles);
  }
  return failed;
}
