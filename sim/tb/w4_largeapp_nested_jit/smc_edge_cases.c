// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 v2.7.1 Directed PBMT=0 Cacheable SMC Edge-Case Test Suite
//
// Executes identically on AArch64 (aarch64_omni_v2) and x86-64 (x86_64_omni_v2,
// live Ztso=1) with normal cacheable RWX pages (PBMT=0, ZERO FENCE.I, ZERO
// Svpbmt NC workaround!).
//
// Subtests (all folded into verified 64-bit golden digest):
//   1. CL-straddling SMC (CL0[60..63] -> CL1[0..15]): warms a single multi-op
//      superblock starting at byte 60 of CL0 into UOC, then patches ONLY CL1
//      byte 0..3 -> verifies spans_next_cl selective scrub + L1D/L1I coherence.
//   2. Page-boundary CL63 -> CL0 straddling SMC (Page0+0xFFC -> Page1+0x000):
//      warms superblock straddling 4 KiB page boundary, patches ONLY Page1
//      CL0 -> verifies 6-bit CL wrap (63 + 1 == 0) in selective scrub + L1D/L1I.
//   3. Adjacent-instruction SMC (Cold/Prefetched AND Warm-UOC):
//      a store instruction I0 patches the IMMEDIATELY NEXT instruction I1 with
//      NO branch and NO fence -> verifies ROB-head SMC replay squashes stale
//      in-flight / same-superblock I1 and re-fetches patched I1!
//   4. Selective preservation check: unrelated CL4 code stays valid across
//      CL0..1 patches and returns exact expected value.
// ============================================================================

#include <stddef.h>
#include <stdint.h>

#define NOINLINE __attribute__((noinline))

static inline uint64_t fnv_u64(uint64_t h, uint64_t v) {
  h ^= (v & 0xFFFFFFFFULL);
  h *= 0x100000001B3ULL;
  h ^= (v >> 32);
  h *= 0x100000001B3ULL;
  return h;
}

static inline void store_u32(void *p, uint32_t v) {
  volatile uint32_t *q = (volatile uint32_t *)p;
  __asm__ volatile("" : "+r"(q), "+r"(v));
  *q = v;
  __asm__ volatile("" : : : "memory");
}

static inline void store_u8(void *p, uint8_t v) {
  volatile uint8_t *q = (volatile uint8_t *)p;
  __asm__ volatile("" : "+r"(q), "+r"(v));
  *q = v;
  __asm__ volatile("" : : : "memory");
}

// 2 contiguous 4 KiB pages for CL0->CL1, CL4, adjacent-SMC, and CL63->CL0 page-wrap tests
typedef struct __attribute__((aligned(4096))) {
  uint8_t page0[4096];
  uint8_t page1[4096];
} SmcArena;

static SmcArena g_arena;

typedef uint32_t (*fn1_t)(uint32_t a);
typedef uint32_t (*fn_adj_t)(void *patch_addr, uint32_t new_word);

#if defined(__aarch64__) && !defined(BUILD_HOST_ORACLE)

static NOINLINE void emit_straddle_block(uint8_t *dst, uint32_t mid_imm) {
  // 4 insns (16B): starts at byte 60 of CL -> insn0 in CL[60..63], insn1..3 in next CL[0..11]
  store_u32(dst + 0,  0x11000400u);                        // add w0, w0, #1
  store_u32(dst + 4,  0x11000000u | ((mid_imm & 0xFFFu) << 10)); // add w0, w0, #mid_imm
  store_u32(dst + 8,  0x11019000u);                        // add w0, w0, #100
  store_u32(dst + 12, 0xD65F03C0u);                        // ret
}

static NOINLINE void patch_straddle_mid(uint8_t *dst, uint32_t new_mid_imm) {
  // Touch ONLY dst+4 (byte 0 of CL+1), NEVER touching dst+0 (CL)!
  store_u32(dst + 4, 0x11000000u | ((new_mid_imm & 0xFFFu) << 10));
}

static NOINLINE void emit_adjacent_block(uint8_t *dst) {
  // x0 = patch_addr (dst+8), w1 = new_word for dst+8
  store_u32(dst + 0,  0x52803E82u);  // mov w2, #500
  store_u32(dst + 4,  0xB9000001u);  // str w1, [x0]   <-- patches immediately next insn!
  store_u32(dst + 8,  0x11000442u);  // add w2, w2, #1 <-- overwritten live before executing!
  store_u32(dst + 12, 0x2A0203E0u);  // mov w0, w2
  store_u32(dst + 16, 0xD65F03C0u);  // ret
}

static NOINLINE uint32_t encode_adj_patch(uint32_t imm) {
  return 0x11000042u | ((imm & 0xFFFu) << 10);  // add w2, w2, #imm
}

static NOINLINE void emit_cl4_helper(uint8_t *dst) {
  store_u32(dst + 0, 0x11005400u);  // add w0, w0, #21
  store_u32(dst + 4, 0xD65F03C0u);  // ret
}

#elif defined(__x86_64__) && !defined(BUILD_HOST_ORACLE)

static NOINLINE void emit_straddle_block(uint8_t *dst, uint32_t mid_imm) {
  // SysV x86-64: edi = a, eax = return
  // Starts at byte 60 of CL:
  //   +0..+1 (CL[60..61]):    89 F8        (mov eax, edi)
  //   +2..+3 (CL[62..63]):    90 90        (nop; nop) -> exact 4 bytes in CL[60..63]!
  //   +4..+6 (next CL[0..2]): 83 C0 <imm8> (add eax, mid_imm) <-- PATCH TARGET!
  //   +7..+9 (next CL[3..5]): 83 C0 65     (add eax, 101)
  //   +10    (next CL[6]):    C3           (ret)
  store_u32(dst + 0, 0x9090F889u);
  store_u8(dst + 4, 0x83u);
  store_u8(dst + 5, 0xC0u);
  store_u8(dst + 6, (uint8_t)(mid_imm & 0x7Fu));
  store_u8(dst + 7, 0x83u);
  store_u8(dst + 8, 0xC0u);
  store_u8(dst + 9, 101u);
  store_u8(dst + 10, 0xC3u);
}

static NOINLINE void patch_straddle_mid(uint8_t *dst, uint32_t new_mid_imm) {
  // Touch ONLY next CL (dst+4..+7, 4B aligned store on CL+1 byte 0), NEVER touching CL!
  uint32_t w = 0x8300C083u | ((new_mid_imm & 0x7Fu) << 16);
  store_u32(dst + 4, w);
}

static NOINLINE void emit_adjacent_block(uint8_t *dst) {
  // SysV x86-64: rdi = patch_addr (dst+7), esi = new_word for dst+7
  //   +0..+4: B8 F4 01 00 00  mov eax, 500
  //   +5..+6: 89 37           mov [rdi], esi   <-- patches immediately next insn at +7!
  //   +7..+10: 83 C0 01 90    add eax, 1; nop  <-- overwritten live before executing!
  //   +11:    C3              ret
  store_u8(dst + 0, 0xB8u);
  store_u8(dst + 1, 0xF4u);
  store_u8(dst + 2, 0x01u);
  store_u8(dst + 3, 0x00u);
  store_u8(dst + 4, 0x00u);
  store_u8(dst + 5, 0x89u);
  store_u8(dst + 6, 0x37u);
  store_u8(dst + 7, 0x83u);
  store_u8(dst + 8, 0xC0u);
  store_u8(dst + 9, 0x01u);
  store_u8(dst + 10, 0x90u);
  store_u8(dst + 11, 0xC3u);
}

static NOINLINE uint32_t encode_adj_patch(uint32_t imm) {
  return 0x9000C083u | ((imm & 0x7Fu) << 16);  // add eax, imm; nop
}

static NOINLINE void emit_cl4_helper(uint8_t *dst) {
  // mov eax, edi; add eax, 21; ret
  store_u8(dst + 0, 0x89u);
  store_u8(dst + 1, 0xF8u);
  store_u8(dst + 2, 0x83u);
  store_u8(dst + 3, 0xC0u);
  store_u8(dst + 4, 21u);
  store_u8(dst + 5, 0xC3u);
}

#endif

static NOINLINE uint64_t run_smc_edge_cases(void) {
  uint64_t h = 0xCBF29CE484222325ULL;

#ifdef BUILD_HOST_ORACLE
  // Mathematical golden oracle
  h = fnv_u64(h, 1111u);  // T1 warm 0
  h = fnv_u64(h, 1111u);  // T1 warm 1
  h = fnv_u64(h, 1111u);  // T1 warm 2
  h = fnv_u64(h, 1151u);  // T1 post-patch CL1 (mid=50)
  h = fnv_u64(h, 1181u);  // T1 second patch CL1 (mid=80)
  h = fnv_u64(h, 1111u);  // T2 page-wrap CL63->CL0 warm 0
  h = fnv_u64(h, 1111u);  // T2 page-wrap CL63->CL0 warm 1
  h = fnv_u64(h, 1111u);  // T2 page-wrap CL63->CL0 warm 2
  h = fnv_u64(h, 1171u);  // T2 post-patch Page1 CL0 (mid=70)
  h = fnv_u64(h, 577u);   // T3 adjacent SMC cold/prefetched (+77)
  h = fnv_u64(h, 577u);   // T3 warm-up call (+77)
  h = fnv_u64(h, 599u);   // T3 adjacent SMC warm-UOC (+99)
  h = fnv_u64(h, 542u);   // T3 adjacent SMC warm-UOC again (+42)
  h = fnv_u64(h, 221u);   // T4 CL4 helper before patch
  h = fnv_u64(h, 321u);   // T4 CL4 helper after patch
  return h;
#else
  // Test 4 helper in CL4 (+0x100)
  uint8_t *p_cl4 = &g_arena.page0[0x100];
  emit_cl4_helper(p_cl4);
  fn1_t fn_cl4 = (fn1_t)(void *)p_cl4;

  // Test 1: CL0[60..63] -> CL1[0..15] straddling SMC
  uint8_t *p_t1 = &g_arena.page0[0x3C];
  emit_straddle_block(p_t1, 10u);
  fn1_t fn_t1 = (fn1_t)(void *)p_t1;
  uint32_t r1_0 = fn_t1(1000u);
  uint32_t r1_1 = fn_t1(1000u);
  uint32_t r1_2 = fn_t1(1000u);
  h = fnv_u64(h, r1_0);
  h = fnv_u64(h, r1_1);
  h = fnv_u64(h, r1_2);

  // Warm CL4 helper before patching CL1
  uint32_t r4_0 = fn_cl4(200u);

  // Patch ONLY CL1 (byte 0 of CL1), re-call CL0[60] straddling superblock!
  patch_straddle_mid(p_t1, 50u);
  uint32_t r1_p1 = fn_t1(1000u);
  h = fnv_u64(h, r1_p1);

  patch_straddle_mid(p_t1, 80u);
  uint32_t r1_p2 = fn_t1(1000u);
  h = fnv_u64(h, r1_p2);

  // Test 2: Page-boundary CL63[60..63] -> Page1 CL0[0..15] wrap straddling SMC
  uint8_t *p_t2 = &g_arena.page0[0xFFC];
  emit_straddle_block(p_t2, 10u);
  fn1_t fn_t2 = (fn1_t)(void *)p_t2;
  uint32_t r2_0 = fn_t2(1000u);
  uint32_t r2_1 = fn_t2(1000u);
  uint32_t r2_2 = fn_t2(1000u);
  h = fnv_u64(h, r2_0);
  h = fnv_u64(h, r2_1);
  h = fnv_u64(h, r2_2);

  patch_straddle_mid(p_t2, 70u);
  uint32_t r2_p1 = fn_t2(1000u);
  h = fnv_u64(h, r2_p1);

  // Test 3: Adjacent-instruction SMC (NO branch, NO fence, PBMT=0!)
  uint8_t *p_t3 = &g_arena.page0[0x200];
  emit_adjacent_block(p_t3);
  fn_adj_t fn_t3 = (fn_adj_t)(void *)p_t3;
#if defined(__aarch64__)
  void *adj_tgt = (void *)(p_t3 + 8);
#else
  void *adj_tgt = (void *)(p_t3 + 7);
#endif
  // 3a: Cold/prefetched adjacent patch (+1 -> +77)
  uint32_t r3_0 = fn_t3(adj_tgt, encode_adj_patch(77u));
  // 3b: Warm-up call so 0x200..0x210 (with +77) is resident in UOC
  uint32_t r3_1 = fn_t3(adj_tgt, encode_adj_patch(77u));
  // 3c: Warm-UOC adjacent patch (+77 -> +99 inside SAME cached superblock!)
  uint32_t r3_2 = fn_t3(adj_tgt, encode_adj_patch(99u));
  // 3d: Second warm-UOC adjacent patch (+99 -> +42!)
  uint32_t r3_3 = fn_t3(adj_tgt, encode_adj_patch(42u));
  h = fnv_u64(h, r3_0);
  h = fnv_u64(h, r3_1);
  h = fnv_u64(h, r3_2);
  h = fnv_u64(h, r3_3);

  // Test 4: CL4 helper after all CL0/CL1/CL63/CL8 patches
  uint32_t r4_1 = fn_cl4(300u);
  h = fnv_u64(h, r4_0);
  h = fnv_u64(h, r4_1);
  return h;
#endif
}

#ifndef BUILD_HOST_ORACLE
__attribute__((section(".text.entry"), used))
uint64_t _start(volatile uint64_t *out_ptr) {
  uint64_t sig = run_smc_edge_cases();
  if (out_ptr) {
    *out_ptr = sig;
  }
  return sig;
}
#endif
