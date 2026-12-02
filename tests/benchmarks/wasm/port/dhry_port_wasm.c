// SPDX-License-Identifier: Apache-2.0
// Bare-metal W3C WebAssembly port for unmodified Dhrystone 2.2 (NUMBER_OF_RUNS=200).
// Verifies all architectural checks from tests/benchmarks/port/dhry_port/check.c
// and emits the exact FNV-1a architectural hash matching golden_spike.json
// (0x6b705f33111484ff).
#include "dhrystone.h"
#include "util.h"

#include <stddef.h>
#include <stdint.h>

#define WASM_MARKER_ADDR ((volatile uint32_t *)0x4000u)
#define WASM_MARKER_START 0x54494D31u  // "TIM1"
#define WASM_MARKER_STOP  0x54494D32u  // "TIM2"

extern int dhrystone_main(int, char **);
extern Rec_Pointer Ptr_Glob, Next_Ptr_Glob;
extern int Int_Glob;
extern Boolean Bool_Glob;
extern char Ch_1_Glob, Ch_2_Glob;
extern int Arr_1_Glob[50], Arr_2_Glob[50][50];
extern long Begin_Time, End_Time, User_Time;

volatile int g_dhry_runs = 200;
static long g_fake_time = 0;

// Deterministic arena for dhrystone_main's two alloca(sizeof(Rec_Type)) calls
static uint8_t g_rec_arena[512] __attribute__((aligned(16)));
static size_t g_rec_off = 0;

void *wasm_dhry_alloc(size_t n) {
  size_t aligned = (n + 15u) & ~(size_t)15u;
  void *p = &g_rec_arena[g_rec_off];
  g_rec_off += aligned;
  return p;
}

long wasm_dhry_time(void) {
  g_fake_time += 1000L;
  return g_fake_time;
}

void setStats(int enable) {
  *WASM_MARKER_ADDR = enable ? WASM_MARKER_START : WASM_MARKER_STOP;
}

int wasm_noop_printf(const char *fmt, ...) {
  (void)fmt;
  return 0;
}

char *strcpy(char *d, const char *s) {
  char *base = d;
  do {
    *d++ = *s;
  } while (*s++);
  return base;
}

int strcmp(const char *a, const char *b) {
  while (*a && *a == *b) {
    ++a;
    ++b;
  }
  return (int)(unsigned char)*a - (int)(unsigned char)*b;
}

void *memcpy(void *dst, const void *src, size_t n) {
  unsigned char *d = (unsigned char *)dst;
  const unsigned char *s = (const unsigned char *)src;
  for (size_t i = 0; i < n; ++i) d[i] = s[i];
  return dst;
}

void *memset(void *dst, int v, size_t n) {
  unsigned char *d = (unsigned char *)dst;
  for (size_t i = 0; i < n; ++i) d[i] = (unsigned char)v;
  return dst;
}

static inline uint64_t fnv1a_u64(uint64_t h, uint64_t val) {
  for (int i = 0; i < 8; ++i) {
    h ^= (val >> (i * 8)) & 0xffULL;
    h *= 0x100000001b3ULL;
  }
  return h;
}

static uint64_t hash_str(uint64_t h, const char *s) {
  while (*s) {
    h = fnv1a_u64(h, (uint64_t)(unsigned char)*s++);
  }
  return fnv1a_u64(h, 0xffULL);
}

uint64_t run_dhrystone_n(int runs) {
  g_rec_off = 0;
  g_fake_time = 0;
  g_dhry_runs = runs;
  dhrystone_main(0, (char **)0);

  if (runs <= 0) {
    return 1ULL;
  }

  int failed = 0;
  if (!(Int_Glob == 5)) ++failed;
  if (!(Bool_Glob == 1)) ++failed;
  if (!(Ch_1_Glob == 'A')) ++failed;
  if (!(Ch_2_Glob == 'B')) ++failed;
  if (!(Arr_1_Glob[8] == 7)) ++failed;
  if (!(Arr_1_Glob[9] == 7)) ++failed;
  if (!(Arr_1_Glob[38] == 8)) ++failed;
  if (!(Arr_2_Glob[8][7] == runs + 10)) ++failed;
  if (!(Arr_2_Glob[8][8] == 8)) ++failed;
  if (!(Arr_2_Glob[8][9] == 8)) ++failed;
  if (!(Arr_2_Glob[28][8] == 7)) ++failed;
  if (!(Ptr_Glob->Ptr_Comp == Next_Ptr_Glob)) ++failed;
  if (!(Next_Ptr_Glob->Ptr_Comp == Next_Ptr_Glob)) ++failed;
  if (!(Ptr_Glob->Discr == Ident_1)) ++failed;
  if (!(Ptr_Glob->variant.var_1.Enum_Comp == Ident_3)) ++failed;
  if (!(Ptr_Glob->variant.var_1.Int_Comp == 17)) ++failed;
  if (!(strcmp(Ptr_Glob->variant.var_1.Str_Comp,
               "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
  if (!(Next_Ptr_Glob->Discr == Ident_1)) ++failed;
  if (!(Next_Ptr_Glob->variant.var_1.Enum_Comp == Ident_2)) ++failed;
  if (!(Next_Ptr_Glob->variant.var_1.Int_Comp == 18)) ++failed;
  if (!(strcmp(Next_Ptr_Glob->variant.var_1.Str_Comp,
               "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
  if (!(User_Time == End_Time - Begin_Time && User_Time > 0)) ++failed;

  if (failed != 0) return 0ULL;

  // Exact same FNV-1a architectural hash as tests/benchmarks/port/dhry_port/check.c
  uint64_t arch_hash = 0xcbf29ce484222325ULL;
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Int_Glob);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Bool_Glob);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(unsigned char)Ch_1_Glob);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(unsigned char)Ch_2_Glob);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[8]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[9]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[38]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][7]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][8]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][9]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[28][8]);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->Discr);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Enum_Comp);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Int_Comp);
  arch_hash = hash_str(arch_hash, Ptr_Glob->variant.var_1.Str_Comp);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->Discr);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Enum_Comp);
  arch_hash = fnv1a_u64(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Int_Comp);
  arch_hash = hash_str(arch_hash, Next_Ptr_Glob->variant.var_1.Str_Comp);
  return arch_hash;
}

uint64_t run_dhrystone(void) {
  return run_dhrystone_n(200);
}
