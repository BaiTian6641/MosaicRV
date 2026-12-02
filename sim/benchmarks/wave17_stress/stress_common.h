// SPDX-License-Identifier: Apache-2.0
// MosaicRV Wave 17 Multi-ISA IPC Stress Suite -- Common Freestanding Helpers
// Strictly freestanding C99, 32/64-bit portable, deterministic 64-bit golden signatures.
#ifndef WAVE17_STRESS_COMMON_H_
#define WAVE17_STRESS_COMMON_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Portable unaligned little-endian load/store helpers (emit native unaligned
// memory operations on targets supporting hardware misaligned access without C UB).
typedef struct __attribute__((packed)) { uint16_t v; } stress_packed_u16_t;
typedef struct __attribute__((packed)) { uint32_t v; } stress_packed_u32_t;
typedef struct __attribute__((packed)) { uint64_t v; } stress_packed_u64_t;

static inline uint16_t stress_ld16u(const void *p) {
  return ((const stress_packed_u16_t *)p)->v;
}
static inline uint32_t stress_ld32u(const void *p) {
  return ((const stress_packed_u32_t *)p)->v;
}
static inline uint64_t stress_ld64u(const void *p) {
  return ((const stress_packed_u64_t *)p)->v;
}
static inline void stress_st16u(void *p, uint16_t val) {
  ((stress_packed_u16_t *)p)->v = val;
}
static inline void stress_st32u(void *p, uint32_t val) {
  ((stress_packed_u32_t *)p)->v = val;
}
static inline void stress_st64u(void *p, uint64_t val) {
  ((stress_packed_u64_t *)p)->v = val;
}

// Volatile unaligned accessors for STLF & boundary-crossing stress
static inline uint8_t stress_vld8(const volatile uint8_t *p) { return *p; }
static inline void stress_vst8(volatile uint8_t *p, uint8_t v) { *p = v; }

static inline uint16_t stress_vld16u(const volatile void *p) {
  return ((const volatile stress_packed_u16_t *)p)->v;
}
static inline uint32_t stress_vld32u(const volatile void *p) {
  return ((const volatile stress_packed_u32_t *)p)->v;
}
static inline uint64_t stress_vld64u(const volatile void *p) {
  return ((const volatile stress_packed_u64_t *)p)->v;
}
static inline void stress_vst16u(volatile void *p, uint16_t v) {
  ((volatile stress_packed_u16_t *)p)->v = v;
}
static inline void stress_vst32u(volatile void *p, uint32_t v) {
  ((volatile stress_packed_u32_t *)p)->v = v;
}
static inline void stress_vst64u(volatile void *p, uint64_t v) {
  ((volatile stress_packed_u64_t *)p)->v = v;
}

// Big-endian network helpers
static inline uint16_t stress_bswap16(uint16_t x) {
  return (uint16_t)((x >> 8) | (x << 8));
}
static inline uint32_t stress_bswap32(uint32_t x) {
  return ((x & 0x000000FFu) << 24) | ((x & 0x0000FF00u) << 8) |
         ((x & 0x00FF0000u) >> 8)  | ((x & 0xFF000000u) >> 24);
}
static inline uint16_t stress_ld16be(const uint8_t *p) {
  return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}
static inline uint32_t stress_ld32be(const uint8_t *p) {
  return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
         ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}
static inline void stress_st16be(uint8_t *p, uint16_t v) {
  p[0] = (uint8_t)(v >> 8);
  p[1] = (uint8_t)(v & 0xFFu);
}
static inline void stress_st32be(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v >> 24);
  p[1] = (uint8_t)((v >> 16) & 0xFFu);
  p[2] = (uint8_t)((v >> 8) & 0xFFu);
  p[3] = (uint8_t)(v & 0xFFu);
}

// Deterministic SplitMix64 & xorshift32 PRNGs
static inline uint64_t stress_splitmix64(uint64_t *st) {
  uint64_t z = (*st += 0x9E3779B97F4A7C15ULL);
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
  return z ^ (z >> 31);
}

static inline uint32_t stress_xorshift32(uint32_t *st) {
  uint32_t x = *st;
  x ^= x << 13;
  x ^= x >> 17;
  x ^= x << 5;
  *st = x;
  return x;
}

static inline uint64_t stress_rotl64(uint64_t x, unsigned r) {
  r &= 63u;
  return r ? ((x << r) | (x >> (64u - r))) : x;
}

static inline uint32_t stress_rotl32(uint32_t x, unsigned r) {
  r &= 31u;
  return r ? ((x << r) | (x >> (32u - r))) : x;
}

// 64-bit FNV-1a signature accumulator
static inline uint64_t stress_sig_init(void) {
  return 0xCBF29CE484222325ULL;
}

static inline uint64_t stress_sig_u64(uint64_t h, uint64_t v) {
  h ^= v;
  h *= 0x100000001B3ULL;
  h ^= (h >> 33);
  h *= 0xFF51AFD7ED558CCDULL;
  h ^= (h >> 33);
  return h;
}

static inline uint64_t stress_sig_bytes(uint64_t h, const uint8_t *buf, size_t len) {
  for (size_t i = 0; i < len; ++i) {
    h ^= (uint64_t)buf[i];
    h *= 0x100000001B3ULL;
  }
  return h;
}

// IEEE 802.3 CRC32 (tableless nibble-by-nibble -> compact, deterministic, fast)
static inline uint32_t stress_crc32(const uint8_t *buf, size_t len) {
  static const uint32_t kNib[16] = {
      0x00000000u, 0x1DB71064u, 0x3B6E20C8u, 0x26D930ACu,
      0x76DC4190u, 0x6B6B51F4u, 0x4DB26158u, 0x5005713Cu,
      0xEDB88320u, 0xF00F9344u, 0xD6D6A3E8u, 0xCB61B38Cu,
      0x9B64C2B0u, 0x86D3D2D4u, 0xA00AE278u, 0xBDBDF21Cu,
  };
  uint32_t crc = 0xFFFFFFFFu;
  for (size_t i = 0; i < len; ++i) {
    crc ^= (uint32_t)buf[i];
    crc = (crc >> 4) ^ kNib[crc & 0x0Fu];
    crc = (crc >> 4) ^ kNib[crc & 0x0Fu];
  }
  return crc ^ 0xFFFFFFFFu;
}

// Real CRC64-ECMA-182 (standard xz integrity check, reflected poly 0xC96C5795D7870F42)
static inline uint64_t stress_crc64_ecma(const uint8_t *buf, size_t len) {
  uint64_t crc = 0xFFFFFFFFFFFFFFFFULL;
  for (size_t i = 0; i < len; ++i) {
    crc ^= (uint64_t)buf[i];
    for (int b = 0; b < 8; ++b) {
      uint64_t mask = (uint64_t)(-(int64_t)(crc & 1ULL));
      crc = (crc >> 1) ^ (0xC96C5795D7870F42ULL & mask);
    }
  }
  return crc ^ 0xFFFFFFFFFFFFFFFFULL;
}

// Portable freestanding memory helpers (no libc dependency)
static inline void stress_memset(void *dst, uint8_t v, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  for (size_t i = 0; i < n; ++i) d[i] = v;
}

static inline void stress_memcpy(void *dst, const void *src, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  for (size_t i = 0; i < n; ++i) d[i] = s[i];
}

static inline int stress_memcmp(const void *a, const void *b, size_t n) {
  const uint8_t *pa = (const uint8_t *)a;
  const uint8_t *pb = (const uint8_t *)b;
  for (size_t i = 0; i < n; ++i) {
    if (pa[i] != pb[i]) return (int)pa[i] - (int)pb[i];
  }
  return 0;
}

// Portable atomic CAS, atomic fetch-add, and memory-order barrier.
// On native freestanding targets this lowers directly to hardware atomic
// instructions and hardware memory fences; on single-threaded Wasm MVP it
// executes exact equivalent semantics with a compiler barrier so all targets
// produce 100% bit-exact golden signatures.
#if defined(__wasm__)
static inline void stress_mem_fence(void) {
  __asm__ volatile("" ::: "memory");
}
static inline bool stress_atomic_cas32(volatile uint32_t *addr,
                                       uint32_t *expected,
                                       uint32_t desired) {
  uint32_t cur = *addr;
  if (cur == *expected) {
    *addr = desired;
    stress_mem_fence();
    return true;
  }
  *expected = cur;
  stress_mem_fence();
  return false;
}
static inline uint32_t stress_atomic_add32(volatile uint32_t *addr,
                                           uint32_t delta) {
  uint32_t old = *addr;
  *addr = old + delta;
  stress_mem_fence();
  return old;
}
#else
static inline void stress_mem_fence(void) {
  __atomic_thread_fence(__ATOMIC_SEQ_CST);
}
static inline bool stress_atomic_cas32(volatile uint32_t *addr,
                                       uint32_t *expected,
                                       uint32_t desired) {
  return __atomic_compare_exchange_n(addr, expected, desired, false,
                                     __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}
static inline uint32_t stress_atomic_add32(volatile uint32_t *addr,
                                           uint32_t delta) {
  return __atomic_fetch_add(addr, delta, __ATOMIC_ACQ_REL);
}
#endif

// Workload entry points (all return deterministic 64-bit golden signature; 0 = self-check FAIL)
uint64_t wl_spec_like_run(void);
uint64_t wl_tar_gz_xz_run(void);
uint64_t wl_lzma_7zip_run(void);
uint64_t wl_mem_corners_run(void);
uint64_t wl_net_switch_run(void);

#endif  // WAVE17_STRESS_COMMON_H_
