// SPDX-License-Identifier: Apache-2.0
// Frozen MosaicRV bare-metal benchmark memory map and protocol addresses.
#ifndef MOSAIC_BENCH_MMAP_H_
#define MOSAIC_BENCH_MMAP_H_

#define BENCH_RAM_BASE        0x80000000UL
#define BENCH_RAM_SIZE        0x00200000UL
#define BENCH_SIGNATURE_ADDR  0x80000400UL
#define BENCH_SIGNATURE_WORDS 4

#define BENCH_TOHOST          0x80001000UL
#define BENCH_FROMHOST        0x80001008UL

#define BENCH_TRAP_MCAUSE     0x800010C0UL
#define BENCH_TRAP_MEPC       0x800010C8UL
#define BENCH_TRAP_MTVAL      0x800010D0UL
#define BENCH_TELEM_CYCLES    0x800010D8UL
#define BENCH_TELEM_INSTRET   0x800010E0UL
#define BENCH_TELEM_ITERS     0x800010E8UL

#define BENCH_CONSOLE_LEN     0x800010F0UL
#define BENCH_CONSOLE_BUF     0x80001100UL
#define BENCH_CONSOLE_END     0x80005000UL
#define BENCH_CONSOLE_CAP     0x00003F00UL

#define BENCH_STAMP_COREMARK  0x434f52454d41524bULL
#define BENCH_STAMP_DHRYSTONE 0x4448525953544f4eULL
#define BENCH_STAMP_FPVEC     0x46505645434f4b31ULL
#define BENCH_STAMP_GENERAL   0x47454e5354524553ULL

#ifndef __ASSEMBLER__
#include <stdint.h>

extern volatile unsigned long mosaic_bench_status;

static inline uint64_t bench_read_mcycle(void) {
  uint64_t val;
  __asm__ volatile("csrr %0, mcycle" : "=r"(val));
  return val;
}

static inline uint64_t bench_read_minstret(void) {
  uint64_t val;
  __asm__ volatile("csrr %0, minstret" : "=r"(val));
  return val;
}

static inline uint64_t bench_fnv1a_update(uint64_t h, uint64_t val) {
  for (unsigned b = 0; b < 8; ++b) {
    h ^= (val >> (8u * b)) & 0xffULL;
    h *= 0x100000001b3ULL;
  }
  return h;
}
#endif

#endif  // MOSAIC_BENCH_MMAP_H_
