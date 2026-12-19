/* SPDX-License-Identifier: Apache-2.0 */
/*
 * Nested-JIT + Live SMC Inline-Cache Patching Benchmark for 4 ISAs:
 *   riscv64, arm (ARMv7-A A32), aarch64, x86_64.
 *
 * Allocates an RWX page via mmap(PROT_READ|PROT_WRITE|PROT_EXEC), dynamically
 * emits native machine code for `uint32_t jit_ic(uint32_t x) { return ((x * M) + C) ^ K; }`,
 * executes hot invocation loops, then live-patches the constants (M, C, K)
 * in-place inside the executable page across 64 SMC rounds (65,536 total calls),
 * verifying bit-exact equivalence against a C oracle and emitting an identical
 * cross-ISA 64-bit FNV-1a golden digest.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>

#ifndef TARGET_ISA_NAME
#define TARGET_ISA_NAME "unknown"
#endif

typedef uint32_t (*jit_fn_t)(uint32_t);

static uint64_t monotonic_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static inline uint64_t fnv1a_u32(uint64_t h, uint32_t v) {
  for (unsigned b = 0; b < 4; ++b) {
    h ^= (uint64_t)((v >> (8u * b)) & 0xFFu);
    h *= 0x100000001b3ULL;
  }
  return h;
}

static inline void put_le32(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v & 0xFFu);
  p[1] = (uint8_t)((v >> 8) & 0xFFu);
  p[2] = (uint8_t)((v >> 16) & 0xFFu);
  p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static size_t emit_jit_ic(uint8_t *buf, uint32_t m, uint32_t c, uint32_t k) {
#if defined(__x86_64__)
  /* SysV ABI: edi = x, return eax = ((x * m) + c) ^ k */
  /* 69 c7 <imm32 m> : imul eax, edi, m */
  buf[0] = 0x69;
  buf[1] = 0xC7;
  put_le32(buf + 2, m);
  /* 05 <imm32 c> : add eax, c */
  buf[6] = 0x05;
  put_le32(buf + 7, c);
  /* 35 <imm32 k> : xor eax, k */
  buf[11] = 0x35;
  put_le32(buf + 12, k);
  /* c3 : ret */
  buf[16] = 0xC3;
  return 17;
#elif defined(__aarch64__)
  /* AAPCS64: w0 = x, return w0 = ((x * m) + c) ^ k */
  uint32_t *w = (uint32_t *)buf;
  w[0] = 0x52800001u | ((m & 0xFFFFu) << 5); /* movz w1, #m */
  w[1] = 0x52800002u | ((c & 0xFFFFu) << 5); /* movz w2, #c */
  w[2] = 0x52800003u | ((k & 0xFFFFu) << 5); /* movz w3, #k */
  w[3] = 0x1B010800u;                        /* madd w0, w0, w1, w2 */
  w[4] = 0x4A030000u;                        /* eor  w0, w0, w3 */
  w[5] = 0xD65F03C0u;                        /* ret */
  return 24;
#elif defined(__arm__)
  /* ARMv7-A A32 mode: r0 = x, return r0 = ((x * m) + c) ^ k */
  uint32_t *w = (uint32_t *)buf;
  w[0] = 0xE3001000u | (((m >> 12) & 0xFu) << 16) | (m & 0xFFFu); /* movw r1, #m */
  w[1] = 0xE3002000u | (((c >> 12) & 0xFu) << 16) | (c & 0xFFFu); /* movw r2, #c */
  w[2] = 0xE3003000u | (((k >> 12) & 0xFu) << 16) | (k & 0xFFFu); /* movw r3, #k */
  w[3] = 0xE0222190u; /* mla r2, r0, r1, r2  (Rd=r2 != Rn=r0, Ra=r2, Rm=r1) */
  w[4] = 0xE0220003u; /* eor r0, r2, r3 */
  w[5] = 0xE12FFF1Eu; /* bx  lr */
  return 24;
#elif defined(__riscv) && (__riscv_xlen == 64)
  /* RV64IM: a0(x10) = x, return a0(x10) = ((x * m) + c) ^ k (m,c,k in 1..2047) */
  uint32_t *w = (uint32_t *)buf;
  w[0] = ((m & 0x7FFu) << 20) | (0u << 15) | (0u << 12) | (5u << 7) | 0x13u;  /* addi t0, x0, m */
  w[1] = ((c & 0x7FFu) << 20) | (0u << 15) | (0u << 12) | (6u << 7) | 0x13u;  /* addi t1, x0, c */
  w[2] = ((k & 0x7FFu) << 20) | (0u << 15) | (0u << 12) | (7u << 7) | 0x13u;  /* addi t2, x0, k */
  w[3] = (0x01u << 25) | (5u << 20) | (10u << 15) | (0u << 12) | (10u << 7) | 0x3Bu; /* mulw a0, a0, t0 */
  w[4] = (0x00u << 25) | (6u << 20) | (10u << 15) | (0u << 12) | (10u << 7) | 0x3Bu; /* addw a0, a0, t1 */
  w[5] = (0x00u << 25) | (7u << 20) | (10u << 15) | (4u << 12) | (10u << 7) | 0x33u; /* xor  a0, a0, t2 */
  w[6] = 0x00008067u; /* jalr x0, ra, 0 (ret) */
  return 28;
#else
#error "Unsupported target ISA for nested_jit"
#endif
}

static void sync_icache(void *start, size_t len) {
#if defined(__riscv)
  __builtin___clear_cache((char *)start, (char *)start + len);
  __asm__ volatile("fence.i" ::: "memory");
#elif defined(__aarch64__) || defined(__arm__)
  __builtin___clear_cache((char *)start, (char *)start + len);
#else
  (void)start;
  (void)len;
  __asm__ volatile("" ::: "memory");
#endif
}

int main(int argc, char **argv) {
  uint32_t smc_rounds = 64;
  uint32_t calls_per_round = 1024;
  if (argc >= 2 && argv[1] && argv[1][0] != '\0') {
    long v = strtol(argv[1], NULL, 10);
    if (v > 0 && v <= 4096) smc_rounds = (uint32_t)v;
  }
  if (argc >= 3 && argv[2] && argv[2][0] != '\0') {
    long v = strtol(argv[2], NULL, 10);
    if (v > 0 && v <= 65536) calls_per_round = (uint32_t)v;
  }

  void *page = mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (page == MAP_FAILED) {
    perror("mmap(RWX)");
    return 2;
  }

  uint8_t *code = (uint8_t *)page;
  jit_fn_t fn = (jit_fn_t)page;

  uint64_t t0 = monotonic_ns();
  uint64_t digest = 0xcbf29ce484222325ULL;
  uint32_t x = 0x13579BDFu;
  uint32_t total_calls = 0;

  for (uint32_t r = 0; r < smc_rounds; ++r) {
    /* Deterministic 11-bit positive constants (1..2047) identical across all 4 ISAs */
    uint32_t m = ((r * 37u + 13u) & 0x7FEu) | 1u;
    uint32_t c = ((r * 101u + 29u) & 0x7FFu) | 1u;
    uint32_t k = ((r * 251u + 71u) & 0x7FFu) | 1u;

    /* Live in-place SMC inline-cache patch inside RWX page */
    size_t nbytes = emit_jit_ic(code, m, c, k);
    sync_icache(code, nbytes);

    for (uint32_t i = 0; i < calls_per_round; ++i) {
      uint32_t got = fn(x);
      uint32_t exp = ((uint32_t)(x * m + c)) ^ k;
      if (got != exp) {
        fprintf(stderr, "NESTED_JIT_FAIL arch=%s round=%u iter=%u x=0x%08X got=0x%08X exp=0x%08X\n",
                TARGET_ISA_NAME, r, i, x, got, exp);
        munmap(page, 4096);
        return 1;
      }
      digest = fnv1a_u32(digest, got);
      x = got ^ (i + r + 1u);
      total_calls++;
    }
  }

  uint64_t elapsed_us = (monotonic_ns() - t0) / 1000ULL;
  munmap(page, 4096);

  struct rusage ru;
  memset(&ru, 0, sizeof(ru));
  getrusage(RUSAGE_SELF, &ru);

  printf("NESTED_JIT_PASS arch=%s smc_rounds=%u calls=%u sig=0x%016llX elapsed_us=%llu maxrss_kb=%ld\n",
         TARGET_ISA_NAME, smc_rounds, total_calls,
         (unsigned long long)digest, (unsigned long long)elapsed_us, (long)ru.ru_maxrss);
  return 0;
}
