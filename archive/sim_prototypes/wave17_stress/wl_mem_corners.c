// SPDX-License-Identifier: Apache-2.0
// Wave 17 Stress Workload 4: `mem_corners` (Extreme Memory Corner Cases)
//   4A. Unaligned 2/4/8B accesses crossing 8B dword, 64B cache-line, and 4KB page boundaries
//   4B. Partial-overlap Store-to-Load Forwarding (STLF: byte->word, word->byte/half,
//       dword->unaligned word, 2x4B->8B/4B bridging, exact fast STLF)
//   4C. 4KB & 64KB set-aliasing cache thrash (6 x 64 KiB = 384 KiB arena overflows
//       4-way 64 KiB L1D) + Tile-L0 256B/1KB sector thrash & context-boundary sweep
//   4D. Prime-stride & indirect scatter/gather
//   4E. Store-buffer ordering (Dekker store-load pairs + fences) & atomic CAS / fetch-add contention
//   4F. 32B wide-block (`MSZ_32B`) arena edge & wrap-guard boundary pattern
#include "stress_common.h"

// 384 KiB (6 x 64 KiB) 4KB-aligned arena: fits inside 512 KiB Wasm (8 pages) and 2 MiB RAM,
// while guaranteeing true 6-way conflict thrash on 4-way 64 KiB L1D (16 KiB/way)!
#define MC_WAYS_64K  6u
#define MC_STRIDE_64 65536u
#define MC_ARENA_SZ  (MC_WAYS_64K * MC_STRIDE_64)

static uint8_t  g_mc_arena[MC_ARENA_SZ] __attribute__((aligned(4096)));
static volatile uint32_t g_mc_atomics[64] __attribute__((aligned(64)));
static uint32_t g_mc_idx[256];

// 4A: Unaligned 2/4/8B accesses across 8B, 64B cache-line, and 4KB page boundaries
__attribute__((noinline))
static uint64_t mc_unaligned_boundaries(void) {
  uint64_t sig = stress_sig_init();
  volatile uint8_t *base = g_mc_arena;

  // Seed pattern across 16 page boundaries (4KB..64KB)
  for (uint32_t p = 1u; p <= 16u; ++p) {
    uint32_t edge = p * 4096u;
    for (int d = -16; d < 16; ++d) {
      base[edge + (uint32_t)d] = (uint8_t)((p * 29u + (uint32_t)(d + 16) * 7u) & 0xFFu);
    }
  }

  // Cross 8B, 64B cache-line, and 4KB page boundaries with unaligned 2/4/8B stores & loads
  static const int kCrossOffs[7] = {-7, -5, -3, -2, -1, 1, 3};
  for (uint32_t p = 1u; p <= 16u; ++p) {
    uint32_t page_edge = p * 4096u;
    uint32_t line_edge = page_edge - 64u;
    for (uint32_t k = 0; k < 7u; ++k) {
      uint32_t a_pg = (uint32_t)((int32_t)page_edge + kCrossOffs[k]);
      uint32_t a_ln = (uint32_t)((int32_t)line_edge + kCrossOffs[k]);
      uint64_t pat64 = 0x0123456789ABCDEFULL ^ ((uint64_t)p << 40) ^ ((uint64_t)k << 12);
      uint32_t pat32 = (uint32_t)(pat64 ^ (pat64 >> 32));
      uint16_t pat16 = (uint16_t)(pat32 ^ (pat32 >> 16));

      stress_vst64u(base + a_pg, pat64);
      uint64_t r64 = stress_vld64u(base + a_pg);
      if (r64 != pat64) return 0ULL;

      stress_vst32u(base + a_ln, pat32);
      uint32_t r32 = stress_vld32u(base + a_ln);
      if (r32 != pat32) return 0ULL;

      stress_vst16u(base + a_pg - 1u, pat16);
      uint16_t r16 = stress_vld16u(base + a_pg - 1u);
      if (r16 != pat16) return 0ULL;

      // Read overlapping 8B across the 2B write to verify byte-exact merge
      uint64_t merged = stress_vld64u(base + a_pg - 3u);
      sig = stress_sig_u64(sig, r64 ^ ((uint64_t)r32 << 17) ^ merged ^ r16);
    }
  }
  return sig;
}

// 4B: Partial-Overlap Store-to-Load Forwarding (STLF) Torture
__attribute__((noinline))
static uint64_t mc_stlf_torture(void) {
  uint64_t sig = stress_sig_init();
  volatile uint8_t *buf = g_mc_arena + 128u;
  for (uint32_t i = 0; i < 256u; ++i) buf[i] = (uint8_t)(i ^ 0xA5u);

  for (uint32_t iter = 0; iter < 192u; ++iter) {
    uint32_t off = (iter * 16u) & 192u;
    volatile uint8_t *p = buf + off;

    // Case 1: Byte -> Word partial STLF (write 1B inside word, immediately load 4B)
    uint32_t w0 = 0x11223344u ^ (iter * 0x01010101u);
    stress_vst32u(p, w0);
    uint8_t b_new = (uint8_t)((iter * 37u + 9u) & 0xFFu);
    stress_vst8(p + (iter & 3u), b_new);
    uint32_t w_after = stress_vld32u(p);
    uint32_t shift = (iter & 3u) * 8u;
    uint32_t w_exp = (w0 & ~(0xFFu << shift)) | ((uint32_t)b_new << shift);
    if (w_after != w_exp) return 0ULL;

    // Case 2: Word -> Byte & Halfword narrower STLF (aligned & unaligned)
    uint32_t w1 = 0xDEADBEEFu ^ (iter * 0x13579BDFu);
    stress_vst32u(p + 4u, w1);
    uint8_t  nb1 = stress_vld8(p + 5u);
    uint16_t nh1 = stress_vld16u(p + 5u);  // unaligned halfword inside word!
    uint16_t nh2 = stress_vld16u(p + 6u);
    if (nb1 != (uint8_t)(w1 >> 8) ||
        nh1 != (uint16_t)((w1 >> 8) & 0xFFFFu) ||
        nh2 != (uint16_t)((w1 >> 16) & 0xFFFFu)) return 0ULL;

    // Case 3: Dword -> Unaligned overlapping word + exact-match fast STLF
    uint64_t d0 = 0xFEDCBA9876543210ULL ^ ((uint64_t)iter * 0x0102030405060708ULL);
    stress_vst64u(p + 8u, d0);
    uint64_t d_fast = stress_vld64u(p + 8u);
    uint32_t w_mid  = stress_vld32u(p + 11u);  // bytes 3..6 of d0
    if (d_fast != d0 || w_mid != (uint32_t)(d0 >> 24)) return 0ULL;

    // Case 4: Two adjacent 4B stores -> bridging 8B & unaligned 4B load
    uint32_t lo = 0x55AA00FFu ^ iter;
    uint32_t hi = 0xAA55FF00u ^ (iter << 3);
    stress_vst32u(p + 16u, lo);
    stress_vst32u(p + 20u, hi);
    uint64_t bridge8 = stress_vld64u(p + 16u);
    uint32_t bridge4 = stress_vld32u(p + 18u);
    uint64_t exp8 = ((uint64_t)hi << 32) | (uint64_t)lo;
    if (bridge8 != exp8 || bridge4 != (uint32_t)(exp8 >> 16)) return 0ULL;

    sig = stress_sig_u64(sig, w_after ^ ((uint64_t)nh1 << 32) ^ d_fast ^ bridge8 ^ bridge4);
  }
  return sig;
}

// 4C: 4KB & 64KB Set-Aliasing Thrash + Tile-L0 Sector Thrash
__attribute__((noinline))
static uint64_t mc_aliasing_and_tile_l0(void) {
  uint64_t sig = stress_sig_init();

  // Initialize 6 x 64 KiB aliased ways (sets 0..7)
  for (uint32_t w = 0; w < MC_WAYS_64K; ++w) {
    for (uint32_t line = 0; line < 8u; ++line) {
      uint32_t off = w * MC_STRIDE_64 + line * 64u;
      stress_st64u(g_mc_arena + off, ((uint64_t)(w + 1u) << 32) | (line * 0x9E37u + 1u));
      stress_st64u(g_mc_arena + off + 8u, 0x5A5A5A5A5A5A5A5AULL ^ (uint64_t)off);
    }
  }

  // 64KB set-aliasing conflict thrash: 6 distinct addresses mapping to the EXACT same L1D set!
  for (uint32_t rep = 0; rep < 24u; ++rep) {
    for (uint32_t line = 0; line < 8u; ++line) {
      uint64_t acc = rep;
      for (uint32_t w = 0; w < MC_WAYS_64K; ++w) {
        uint32_t off = w * MC_STRIDE_64 + line * 64u;
        uint64_t v = stress_ld64u(g_mc_arena + off);
        uint64_t u = stress_rotl64(v ^ acc, 7u) + (uint64_t)(w + line + 1u);
        stress_st64u(g_mc_arena + off, u);
        acc ^= u;
      }
      sig = stress_sig_u64(sig, acc);
    }
  }

  // 4KB page-aliasing + Tile-L0 256B/1KB sector thrash across 24 distinct 4KB pages
  for (uint32_t rep = 0; rep < 12u; ++rep) {
    for (uint32_t p = 0; p < 24u; ++p) {
      uint32_t sector = ((p + rep) & 3u) * 256u;
      uint32_t off = p * 4096u + sector;
      uint64_t oldv = stress_ld64u(g_mc_arena + off);
      uint64_t newv = (oldv * 0x100000001B3ULL) ^ ((uint64_t)p << 16) ^ rep;
      stress_st64u(g_mc_arena + off, newv);
      // Cross-sector read 1KB away in same page
      uint64_t peer = stress_ld64u(g_mc_arena + p * 4096u + ((sector + 1024u) & 3071u));
      sig = stress_sig_u64(sig, newv ^ peer);
    }
  }
  return sig;
}

// 4D: Prime-Stride & Indirect Scatter/Gather
__attribute__((noinline))
static uint64_t mc_scatter_gather(void) {
  uint32_t rng = 0x31415926u;
  for (uint32_t i = 0; i < 256u; ++i) {
    // Non-power-of-two unaligned offsets spanning entire 384 KiB arena (leaving 16B margin)
    g_mc_idx[i] = (stress_xorshift32(&rng) % (MC_ARENA_SZ - 32u));
  }
  uint64_t sig = stress_sig_init();
  for (uint32_t round = 0; round < 6u; ++round) {
    // Scatter
    for (uint32_t i = 0; i < 256u; ++i) {
      uint32_t off = g_mc_idx[i];
      uint32_t val = (i * 0x9E3779B1u) ^ (round * 0x517CC1B7u) ^ off;
      stress_st32u(g_mc_arena + off, val);
    }
    // Gather in prime-strided permutation
    for (uint32_t i = 0; i < 256u; ++i) {
      uint32_t pi = (i * 73u + round * 19u) & 255u;
      uint32_t off = g_mc_idx[pi];
      uint32_t v = stress_ld32u(g_mc_arena + off);
      sig = stress_sig_u64(sig, v ^ pi);
    }
  }
  return sig;
}

// 4E: Store-Buffer Ordering (Dekker Store-Load) + Atomic CAS / Fetch-Add Contention
__attribute__((noinline))
static uint64_t mc_ztso_and_atomics(void) {
  for (uint32_t i = 0; i < 64u; ++i) g_mc_atomics[i] = i * 3u + 1u;
  uint64_t sig = stress_sig_init();

  for (uint32_t k = 0; k < 160u; ++k) {
    uint32_t slot_a = (k * 5u) & 31u;
    uint32_t slot_b = (slot_a + 17u) & 31u;

    // Dekker store-buffer ordering pattern (store A -> fence -> load B; store B -> fence -> load A)
    g_mc_atomics[slot_a] = k ^ 0x5A5A0001u;
    stress_mem_fence();
    uint32_t rb = g_mc_atomics[slot_b];
    g_mc_atomics[slot_b] = rb + k + 7u;
    stress_mem_fence();
    uint32_t ra = g_mc_atomics[slot_a];

    // Atomic CAS contention: intentional first-try fail + retry succeed!
    volatile uint32_t *cell = &g_mc_atomics[32u + (k & 7u)];
    uint32_t wrong_exp = (*cell) ^ 1u;
    bool fail_try = stress_atomic_cas32(cell, &wrong_exp, wrong_exp + 11u);
    if (fail_try) return 0ULL;
    // Now wrong_exp holds the real current value -> retry CAS must succeed!
    bool ok_try = stress_atomic_cas32(cell, &wrong_exp, wrong_exp + 13u + (k & 7u));
    if (!ok_try) return 0ULL;

    // Atomic fetch-add on contending hot slot
    uint32_t prev = stress_atomic_add32(&g_mc_atomics[40u + (k & 3u)], (k & 15u) + 1u);
    sig = stress_sig_u64(sig, ((uint64_t)ra << 32) | (uint64_t)(rb ^ prev ^ wrong_exp));
  }
  for (uint32_t i = 0; i < 64u; ++i) sig = stress_sig_u64(sig, g_mc_atomics[i]);
  return sig;
}

// 4F: 32-Byte Wide Block (`MSZ_32B`) Arena Boundary Sweep
__attribute__((noinline))
static uint64_t mc_wide32b_edge(void) {
  uint64_t sig = stress_sig_init();
  // Touch exact top 32-byte blocks right up to MC_ARENA_SZ - 32 (and 32B unaligned)
  uint8_t *top64 = g_mc_arena + MC_ARENA_SZ - 64u;
  uint8_t *top32 = g_mc_arena + MC_ARENA_SZ - 32u;
  for (uint32_t i = 0; i < 32u; ++i) {
    top64[i] = (uint8_t)(0xE0u ^ (i * 5u));
    top32[i] = (uint8_t)(0x3Cu ^ (i * 9u));
  }
  for (uint32_t r = 0; r < 16u; ++r) {
    for (uint32_t w = 0; w < 4u; ++w) {
      uint64_t a = stress_ld64u(top64 + w * 8u);
      uint64_t b = stress_ld64u(top32 + w * 8u);
      uint64_t c = stress_rotl64(a ^ b, (r + w) & 31u) + 0x9E3779B9ULL;
      stress_st64u(top32 + w * 8u, c);
      stress_st64u(top64 + w * 8u, b ^ (c >> 3));
      sig = stress_sig_u64(sig, c);
    }
  }
  return sig;
}

__attribute__((noinline))
uint64_t wl_mem_corners_run(void) {
  uint64_t s1 = mc_unaligned_boundaries();
  if (s1 == 0ULL) return 0ULL;
  uint64_t s2 = mc_stlf_torture();
  if (s2 == 0ULL) return 0ULL;
  uint64_t s3 = mc_aliasing_and_tile_l0();
  uint64_t s4 = mc_scatter_gather();
  uint64_t s5 = mc_ztso_and_atomics();
  if (s5 == 0ULL) return 0ULL;
  uint64_t s6 = mc_wide32b_edge();

  uint64_t sig = stress_sig_init();
  sig = stress_sig_u64(sig, s1);
  sig = stress_sig_u64(sig, s2);
  sig = stress_sig_u64(sig, s3);
  sig = stress_sig_u64(sig, s4);
  sig = stress_sig_u64(sig, s5);
  sig = stress_sig_u64(sig, s6);
  return sig;
}
