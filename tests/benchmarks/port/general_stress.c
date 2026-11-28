// SPDX-License-Identifier: Apache-2.0
// Real-workload general stress benchmark suite (RV64IMAFDV + Zba/Zbb/Zbs/Zicond)
// spanning 6 architectural domains to guard against benchmark overfitting:
//   1. fe_icache_indirect_ras  : 16-target indirect dispatch + nested call/ret + irregular branches
//   2. mem_multipage_ptr_chase : 32 distinct 4 KiB pages (128 KiB) pointer chase + hash probe
//   3. mem_stream_stlf_triad   : streaming triad + mixed-width store-to-load forwarding & RMW
//   4. int_crypto_bitmanip_ilp : ARX crypto rounds + CRC64 bitmix + conditional select ILP
//   5. fp_stencil_newton_d     : 16x16 FP64 5-point stencil + Newton-Raphson 1/sqrt(x)
//   6. vec_rvv_axpy_masked_red : RVV 1.0 FP32 AXPY + masked filter/blend + widening i16->i32 dot
#include "bench_mmap.h"

#include <riscv_vector.h>
#include <stddef.h>
#include <stdint.h>

int ee_printf(const char *fmt, ...);

static inline uint64_t rotl64(uint64_t x, unsigned r) {
  r &= 63U;
  return r ? ((x << r) | (x >> (64U - r))) : x;
}

static inline uint64_t rotr64(uint64_t x, unsigned r) {
  r &= 63U;
  return r ? ((x >> r) | (x << (64U - r))) : x;
}

static inline uint64_t splitmix64(uint64_t *state) {
  uint64_t z = (*state += 0x9e3779b97f4a7c15ULL);
  z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
  z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
  return z ^ (z >> 31);
}

static inline uint64_t f64_bits(double x) {
  uint64_t u = 0;
  __builtin_memcpy(&u, &x, sizeof(u));
  return u;
}

static inline uint32_t f32_bits(float x) {
  uint32_t u = 0;
  __builtin_memcpy(&u, &x, sizeof(u));
  return u;
}

// Working-set buffers (static BSS within 2 MiB RAM)
static uint64_t g_pages[32][512] __attribute__((aligned(4096)));
static uint64_t g_stream_a[512] __attribute__((aligned(64)));
static uint64_t g_stream_b[512] __attribute__((aligned(64)));
static uint64_t g_stream_c[512] __attribute__((aligned(64)));
static double   g_grid0[16][16] __attribute__((aligned(64)));
static double   g_grid1[16][16] __attribute__((aligned(64)));
static float    g_vx[256] __attribute__((aligned(64)));
static float    g_vy[256] __attribute__((aligned(64)));
static int32_t  g_vi_a[256] __attribute__((aligned(64)));
static int32_t  g_vi_b[256] __attribute__((aligned(64)));
static int32_t  g_vi_out[256] __attribute__((aligned(64)));
static int16_t  g_vw_a[256] __attribute__((aligned(64)));
static int16_t  g_vw_b[256] __attribute__((aligned(64)));
static int32_t  g_vw_out[256] __attribute__((aligned(64)));

// --------------------------------------------------------------------------
// Kernel 1: Frontend, I-Cache, Indirect Branch (iBTB) & RAS Stress
// --------------------------------------------------------------------------
typedef uint64_t (*op_fn_t)(uint64_t a, uint64_t b);

__attribute__((noinline)) static uint64_t leaf_step_a(uint64_t x, uint64_t y) {
  return (x * 0x100000001b3ULL) ^ (y + 0x517cc1b727220a95ULL);
}
__attribute__((noinline)) static uint64_t leaf_step_b(uint64_t x, uint64_t y) {
  uint64_t t = leaf_step_a(x ^ 0xa5a5a5a5ULL, y);
  return rotl64(t, 17) + (y >> 3);
}
__attribute__((noinline)) static uint64_t mid_call_chain(uint64_t x, uint64_t y) {
  uint64_t t = leaf_step_b(x + 1ULL, y ^ 3ULL);
  return t ^ leaf_step_a(t, y + 7ULL);
}

#define DEF_OP(IDX, EXPR)                                                      \
  __attribute__((noinline)) static uint64_t fn_op_##IDX(uint64_t a,            \
                                                         uint64_t b) {         \
    uint64_t m = mid_call_chain(a ^ (uint64_t)(IDX), b);                       \
    return (EXPR);                                                             \
  }

DEF_OP(0,  m + (b << 5) - (b >> 2))
DEF_OP(1,  rotl64(m, 9) ^ (b + 0x9e37ULL))
DEF_OP(2,  (m ^ b) + rotr64(a, 13))
DEF_OP(3,  (m | 1ULL) * ((b & 0xffULL) + 3ULL))
DEF_OP(4,  m - rotl64(b, 21) + (a >> 7))
DEF_OP(5,  ((a & 1ULL) ? (m + b) : (m ^ b)) + 0x12345ULL)
DEF_OP(6,  rotr64(m + b, 11) ^ (a << 3))
DEF_OP(7,  (m ^ (b >> 5)) + ((b & 7ULL) * 19ULL))
DEF_OP(8,  rotl64(m ^ a, 27) + b)
DEF_OP(9,  m + ((a < b) ? (b - a) : (a - b)))
DEF_OP(10, (m >> 4) ^ (b * 0x2545f4914f6cdd1dULL))
DEF_OP(11, rotl64(m, 33) ^ rotr64(b, 19))
DEF_OP(12, ((m + a) ^ (b << 9)) + 0x7f4a7c15ULL)
DEF_OP(13, (m & 0xffffffffULL) + ((b >> 16) * 131ULL))
DEF_OP(14, rotl64(m - b, 7) ^ (a + 0xfeedfaceULL))
DEF_OP(15, m ^ rotl64(a + b, 41))

static op_fn_t const g_op_table[16] = {
    fn_op_0,  fn_op_1,  fn_op_2,  fn_op_3,  fn_op_4,  fn_op_5,  fn_op_6,  fn_op_7,
    fn_op_8,  fn_op_9,  fn_op_10, fn_op_11, fn_op_12, fn_op_13, fn_op_14, fn_op_15,
};

__attribute__((noinline)) static uint64_t k1_fe_icache_indirect_ras(void) {
  uint64_t rng = 0x13579bdf2468ace0ULL;
  uint64_t acc = 0xcbf29ce484222325ULL;
  for (uint32_t i = 0; i < 640U; ++i) {
    uint64_t v = splitmix64(&rng);
    // Mix predictable periodic indices + LFSR indirect dispatch + data-dependent switch
    uint32_t idx = (uint32_t)((v + (i * 5U)) & 15U);
    uint64_t res = g_op_table[idx](acc, v);
    switch ((res >> 4) & 3U) {
      case 0: acc ^= res + 0x11ULL; break;
      case 1: acc += rotl64(res, 5); break;
      case 2: acc ^= rotr64(res, 13); break;
      default: acc = (acc << 1) ^ res; break;
    }
    if ((v & 7U) == 0U) {
      acc += (res & 0xffU) * 17ULL;
    }
  }
  return acc;
}

// --------------------------------------------------------------------------
// Kernel 2: Multi-Page Memory Chase & Cross-Page Hash Probe (32 x 4 KiB pages)
// --------------------------------------------------------------------------
__attribute__((noinline)) static uint64_t k2_mem_multipage_ptr_chase(void) {
  // Initialize 32 x 4 KiB pages: each page p holds next-page + next-word + payload
  for (uint32_t p = 0; p < 32U; ++p) {
    uint32_t np = (p * 11U + 7U) & 31U;
    for (uint32_t w = 0; w < 64U; ++w) {
      uint32_t nw = (w * 13U + p + 5U) & 63U;
      g_pages[p][w * 8U + 0U] = ((uint64_t)np << 16) | (uint64_t)nw;
      g_pages[p][w * 8U + 1U] = ((uint64_t)(p + 1U) * 0x9e3779b1ULL) ^ ((uint64_t)w << 12);
    }
  }

  uint64_t h = 0x517cc1b727220a95ULL;
  uint32_t page = 0U;
  uint32_t slot = 3U;
  // Dependent multi-page pointer chase interleaved with cross-page hash reads/writes
  for (uint32_t step = 0; step < 1200U; ++step) {
    uint64_t link = g_pages[page][slot * 8U + 0U];
    uint64_t pay  = g_pages[page][slot * 8U + 1U];
    h = rotl64(h ^ pay, 7) + link;
    uint32_t alt_page = (uint32_t)((page + (uint32_t)h) & 31U);
    uint32_t alt_slot = (uint32_t)(((uint32_t)(h >> 8) & 63U) * 8U + 2U);
    g_pages[alt_page][alt_slot] = h ^ pay;
    h ^= g_pages[((alt_page + 17U) & 31U)][((step * 7U) & 63U) * 8U + 1U];
    page = (uint32_t)((link >> 16) & 31U);
    slot = (uint32_t)(link & 63U);
  }
  return h;
}

// --------------------------------------------------------------------------
// Kernel 3: Streaming Triad + Mixed-Width Store-to-Load Forwarding & RMW
// --------------------------------------------------------------------------
__attribute__((noinline)) static uint64_t k3_mem_stream_stlf_triad(void) {
  for (size_t i = 0; i < 512U; ++i) {
    g_stream_a[i] = (uint64_t)(i * 17U + 3U);
    g_stream_b[i] = (uint64_t)(i * 31U ^ 0x55a5ULL);
    g_stream_c[i] = (uint64_t)(i * 13U + 9ULL);
  }
  // Streaming triad (256-entry bursts, 4 reps)
  for (int rep = 0; rep < 4; ++rep) {
    for (size_t i = 0; i < 512U; ++i) {
      g_stream_a[i] = g_stream_b[i] + g_stream_c[i] * 3ULL + (uint64_t)rep;
    }
    for (size_t i = 0; i < 512U; ++i) {
      g_stream_b[i] = (g_stream_a[i] ^ rotr64(g_stream_c[i], 5)) + 1ULL;
    }
  }
  // Sub-word and doubleword same-line RMW + store-to-load forwarding stress
  volatile uint8_t *p8 = (volatile uint8_t *)g_stream_c;
  volatile uint32_t *p32 = (volatile uint32_t *)g_stream_c;
  uint64_t acc = 0ULL;
  for (uint32_t k = 0; k < 256U; ++k) {
    uint32_t off = (k * 3U) & 127U;
    p8[off] = (uint8_t)(k ^ 0x5aU);
    uint8_t r8 = p8[off];
    p32[off & 63U] += (uint32_t)r8 + k;
    uint32_t r32 = p32[off & 63U];
    g_stream_a[off] ^= (uint64_t)r32 << 16;
    acc += g_stream_a[off] + (uint64_t)r32;
  }
  for (size_t i = 0; i < 512U; ++i) {
    acc ^= rotl64(g_stream_a[i] + g_stream_b[i], (unsigned)(i & 31U));
  }
  return acc;
}

// --------------------------------------------------------------------------
// Kernel 4: Integer Crypto ARX + Bitmanip + Parallel Select ILP
// --------------------------------------------------------------------------
__attribute__((noinline)) static uint64_t k4_int_crypto_bitmanip_ilp(void) {
  uint64_t s0 = 0x0123456789abcdefULL, s1 = 0xfedcba9876543210ULL;
  uint64_t s2 = 0x0f1e2d3c4b5a6978ULL, s3 = 0x8796a5b4c3d2e1f0ULL;
  uint64_t crc = 0xffffffffffffffffULL;
  for (uint32_t r = 0; r < 600U; ++r) {
    // Two independent ARX lanes
    s0 = rotr64(s0, 8);
    s0 += s1;
    s0 ^= (uint64_t)r * 0x9e3779b9ULL;
    s1 = rotl64(s1, 3) ^ s0;

    s2 = rotr64(s2, 8);
    s2 += s3;
    s2 ^= ((uint64_t)r + 17ULL) * 0xc2b2ae3dULL;
    s3 = rotl64(s3, 3) ^ s2;

    // Bitmanip + branchless conditional mix (exercises Zbb/Zicond)
    uint64_t pop = (uint64_t)__builtin_popcountll(s0 ^ s2);
    uint64_t cond = (s1 ^ s3) & 1ULL;
    crc ^= cond ? (s0 + pop) : (s2 - pop);
    crc = rotr64(crc, 1) ^ ((crc & 1ULL) ? 0xc96c5795d7870f42ULL : 0ULL);
  }
  return s0 ^ s1 ^ s2 ^ s3 ^ crc;
}

// --------------------------------------------------------------------------
// Kernel 5: FP64 5-Point Stencil + Newton-Raphson Reciprocal Sqrt
// --------------------------------------------------------------------------
__attribute__((noinline)) static uint64_t k5_fp_stencil_newton_d(void) {
  for (int i = 0; i < 16; ++i) {
    for (int j = 0; j < 16; ++j) {
      double v = 1.0 + (double)((i * 7 + j * 13) & 31) * 0.0625;
      g_grid0[i][j] = v;
      g_grid1[i][j] = v;
    }
  }
  for (int iter = 0; iter < 6; ++iter) {
    for (int i = 1; i < 15; ++i) {
      for (int j = 1; j < 15; ++j) {
        g_grid1[i][j] = 0.5 * g_grid0[i][j] +
                        0.125 * (g_grid0[i - 1][j] + g_grid0[i + 1][j] +
                                 g_grid0[i][j - 1] + g_grid0[i][j + 1]);
      }
    }
    for (int i = 1; i < 15; ++i) {
      for (int j = 1; j < 15; ++j) {
        g_grid0[i][j] = g_grid1[i][j];
      }
    }
  }
  double nr_acc = 1.0;
  for (int k = 1; k <= 32; ++k) {
    double a = 1.25 + (double)k * 0.25;
    double y = 1.0 / __builtin_sqrt(a);
    y = y * (1.5 - 0.5 * a * y * y);
    nr_acc = __builtin_fma(y, 0.75, nr_acc * 0.5);
  }
  uint64_t h = f64_bits(nr_acc);
  for (int i = 0; i < 16; ++i) {
    for (int j = 0; j < 16; ++j) {
      h = bench_fnv1a_update(h, f64_bits(g_grid0[i][j]));
    }
  }
  return h;
}

// --------------------------------------------------------------------------
// Kernel 6: RVV 1.0 FP32 AXPY + Masked Filter/Blend + Widening Dot-Product
// --------------------------------------------------------------------------
__attribute__((noinline)) static uint64_t k6_vec_rvv_axpy_masked_red(void) {
  for (size_t i = 0; i < 256U; ++i) {
    g_vx[i]     = (float)((int)(i & 31U) - 16) * 0.25f;
    g_vy[i]     = (float)(i & 15U) * 0.5f + 0.25f;
    g_vi_a[i]   = (int32_t)((i * 19U) & 127U) - 64;
    g_vi_b[i]   = (int32_t)((i * 7U + 3U) & 63U) - 32;
    g_vw_a[i]   = (int16_t)(((int)(i * 11U) & 255) - 128);
    g_vw_b[i]   = (int16_t)(((int)(i * 5U + 1U) & 127) - 64);
  }

  __asm__ volatile("fence\n\tfence.i" : : : "memory");
  size_t idx = 0;
  while (idx < 256U) {
    size_t vl = __riscv_vsetvl_e32m2(256U - idx);
    vfloat32m2_t vx = __riscv_vle32_v_f32m2(g_vx + idx, vl);
    vfloat32m2_t vy = __riscv_vle32_v_f32m2(g_vy + idx, vl);
    vy = __riscv_vfmacc_vf_f32m2(vy, 1.375f, vx, vl);
    __riscv_vse32_v_f32m2(g_vy + idx, vy, vl);

    vint32m2_t va = __riscv_vle32_v_i32m2(g_vi_a + idx, vl);
    vint32m2_t vb = __riscv_vle32_v_i32m2(g_vi_b + idx, vl);
    vbool16_t mask = __riscv_vmslt_vv_i32m2_b16(va, vb, vl);
    va = __riscv_vadd_vv_i32m2_mu(mask, va, va, vb, vl);
    __riscv_vse32_v_i32m2(g_vi_out + idx, va, vl);
    idx += vl;
  }

  idx = 0;
  while (idx < 256U) {
    size_t vl = __riscv_vsetvl_e16m1(256U - idx);
    vint16m1_t wa = __riscv_vle16_v_i16m1(g_vw_a + idx, vl);
    vint16m1_t wb = __riscv_vle16_v_i16m1(g_vw_b + idx, vl);
    vint32m2_t wp = __riscv_vwmul_vv_i32m2(wa, wb, vl);
    __riscv_vse32_v_i32m2(g_vw_out + idx, wp, vl);
    idx += vl;
  }
  __asm__ volatile("fence\n\tfence.i" : : : "memory");

  uint64_t h = 0xcbf29ce484222325ULL;
  for (size_t i = 0; i < 256U; ++i) {
    h = bench_fnv1a_update(h, (uint64_t)f32_bits(g_vy[i]));
    h = bench_fnv1a_update(h, (uint64_t)(uint32_t)g_vi_out[i]);
    h = bench_fnv1a_update(h, (uint64_t)(uint32_t)g_vw_out[i]);
  }
  return h;
}

typedef uint64_t (*kernel_entry_t)(void);

int main(void) {
  static const struct {
    const char *name;
    kernel_entry_t fn;
  } kKernels[6] = {
      {"fe_icache_indirect_ras", k1_fe_icache_indirect_ras},
      {"mem_multipage_ptr_chase", k2_mem_multipage_ptr_chase},
      {"mem_stream_stlf_triad", k3_mem_stream_stlf_triad},
      {"int_crypto_bitmanip_ilp", k4_int_crypto_bitmanip_ilp},
      {"fp_stencil_newton_d", k5_fp_stencil_newton_d},
      {"vec_rvv_axpy_masked_red", k6_vec_rvv_axpy_masked_red},
  };

  uint64_t hashes[6];
  uint64_t k_cyc[6];
  uint64_t k_inst[6];

  uint64_t c_all0 = bench_read_mcycle();
  uint64_t i_all0 = bench_read_minstret();

  for (int i = 0; i < 6; ++i) {
    uint64_t c0 = bench_read_mcycle();
    uint64_t ins0 = bench_read_minstret();
    hashes[i] = kKernels[i].fn();
    uint64_t c1 = bench_read_mcycle();
    uint64_t ins1 = bench_read_minstret();
    k_cyc[i] = c1 - c0;
    k_inst[i] = ins1 - ins0;
  }

  uint64_t c_all1 = bench_read_mcycle();
  uint64_t i_all1 = bench_read_minstret();

  uint64_t comb = 0xcbf29ce484222325ULL;
  for (int i = 0; i < 6; ++i) {
    comb = bench_fnv1a_update(comb, hashes[i]);
    ee_printf("KERNEL %-25s cyc=%llu inst=%llu hash=0x%016llx\n",
              kKernels[i].name,
              (unsigned long long)k_cyc[i],
              (unsigned long long)k_inst[i],
              (unsigned long long)hashes[i]);
  }

  uint64_t timed_cycles = c_all1 - c_all0;
  uint64_t timed_instret = i_all1 - i_all0;

  volatile uint64_t *telem_cycles = (volatile uint64_t *)BENCH_TELEM_CYCLES;
  volatile uint64_t *telem_instret = (volatile uint64_t *)BENCH_TELEM_INSTRET;
  volatile uint64_t *telem_iters = (volatile uint64_t *)BENCH_TELEM_ITERS;
  *telem_cycles = timed_cycles;
  *telem_instret = timed_instret;
  *telem_iters = 6ULL;

  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x4753545200060000ULL;
  sig[1] = comb;
  sig[2] = (6ULL << 32) | 0x3fULL;
  sig[3] = BENCH_STAMP_GENERAL;

  ee_printf("GENERAL_STRESS_PASS kernels=6/6 timed_cycles=%llu timed_instret=%llu comb=0x%016llx\n",
            (unsigned long long)timed_cycles,
            (unsigned long long)timed_instret,
            (unsigned long long)comb);
  return 0;
}
