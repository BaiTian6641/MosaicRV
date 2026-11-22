// SPDX-License-Identifier: Apache-2.0
// Wrapper executing unmodified RISC-V-tests Dhrystone 2.2 and verifying all 23
// architectural assertions + recording deterministic signature & telemetry.
#include "bench_mmap.h"
#include "dhrystone.h"
#include "util.h"

extern int dhrystone_main(int, char **);
extern Rec_Pointer Ptr_Glob, Next_Ptr_Glob;
extern int Int_Glob;
extern Boolean Bool_Glob;
extern char Ch_1_Glob, Ch_2_Glob;
extern int Arr_1_Glob[50], Arr_2_Glob[50][50];
extern long Begin_Time, End_Time, User_Time;

static unsigned long stats_start = 0, stats_end = 0;
static unsigned long instret_start = 0, instret_end = 0;

void setStats(int enable) {
  if (enable) {
    instret_start = read_csr(minstret);
    stats_start = read_csr(mcycle);
  } else {
    stats_end = read_csr(mcycle);
    instret_end = read_csr(minstret);
  }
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

static uint64_t hash_str(uint64_t h, const char *s) {
  while (*s) {
    h = bench_fnv1a_update(h, (uint64_t)(unsigned char)*s++);
  }
  return bench_fnv1a_update(h, 0xffULL);
}

int main(void) {
  int failed = 0;
  int checks = 0;
  dhrystone_main(0, (char **)0);

#define CHECK(condition)                                                       \
  do {                                                                         \
    checks++;                                                                  \
    if (!(condition)) {                                                        \
      failed++;                                                                \
      printf("DHRYSTONE_CHECK_FAIL %d\n", checks);                             \
    }                                                                          \
  } while (0)

  CHECK(Int_Glob == 5);
  CHECK(Bool_Glob == 1);
  CHECK(Ch_1_Glob == 'A');
  CHECK(Ch_2_Glob == 'B');
  CHECK(Arr_1_Glob[8] == 7);
  CHECK(Arr_1_Glob[9] == 7);
  CHECK(Arr_1_Glob[38] == 8);
  CHECK(Arr_2_Glob[8][7] == NUMBER_OF_RUNS + 10);
  CHECK(Arr_2_Glob[8][8] == 8);
  CHECK(Arr_2_Glob[8][9] == 8);
  CHECK(Arr_2_Glob[28][8] == 7);
  CHECK(Ptr_Glob->Ptr_Comp == Next_Ptr_Glob);
  CHECK(Next_Ptr_Glob->Ptr_Comp == Next_Ptr_Glob);
  CHECK(Ptr_Glob->Discr == Ident_1);
  CHECK(Ptr_Glob->variant.var_1.Enum_Comp == Ident_3);
  CHECK(Ptr_Glob->variant.var_1.Int_Comp == 17);
  CHECK(strcmp(Ptr_Glob->variant.var_1.Str_Comp,
               "DHRYSTONE PROGRAM, SOME STRING") == 0);
  CHECK(Next_Ptr_Glob->Discr == Ident_1);
  CHECK(Next_Ptr_Glob->variant.var_1.Enum_Comp == Ident_2);
  CHECK(Next_Ptr_Glob->variant.var_1.Int_Comp == 18);
  CHECK(strcmp(Next_Ptr_Glob->variant.var_1.Str_Comp,
               "DHRYSTONE PROGRAM, SOME STRING") == 0);
  CHECK(User_Time == End_Time - Begin_Time && User_Time > 0);
  CHECK(stats_end > stats_start);
#undef CHECK

  uint64_t timed_cycles = stats_end - stats_start;
  uint64_t timed_instret = instret_end - instret_start;
  if (instret_end <= instret_start) {
    failed++;
    printf("DHRYSTONE_INSTRET_FAIL\n");
  }

  // Deterministic architectural hash (independent of cycle counts or addresses)
  uint64_t arch_hash = 0xcbf29ce484222325ULL;
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Int_Glob);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Bool_Glob);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(unsigned char)Ch_1_Glob);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(unsigned char)Ch_2_Glob);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[8]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[9]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[38]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][7]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][8]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][9]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[28][8]);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->Discr);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Enum_Comp);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Int_Comp);
  arch_hash = hash_str(arch_hash, Ptr_Glob->variant.var_1.Str_Comp);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->Discr);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Enum_Comp);
  arch_hash = bench_fnv1a_update(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Int_Comp);
  arch_hash = hash_str(arch_hash, Next_Ptr_Glob->variant.var_1.Str_Comp);

  volatile uint64_t *telem_cycles = (volatile uint64_t *)BENCH_TELEM_CYCLES;
  volatile uint64_t *telem_instret = (volatile uint64_t *)BENCH_TELEM_INSTRET;
  volatile uint64_t *telem_iters = (volatile uint64_t *)BENCH_TELEM_ITERS;
  *telem_cycles = timed_cycles;
  *telem_instret = timed_instret;
  *telem_iters = (uint64_t)NUMBER_OF_RUNS;

  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x4448525900000000ULL | ((uint64_t)(uint16_t)checks << 16) |
           (uint64_t)(uint16_t)failed;
  sig[1] = arch_hash;
  sig[2] = ((uint64_t)(uint32_t)NUMBER_OF_RUNS << 32) | (uint64_t)(uint32_t)checks;
  sig[3] = (failed == 0) ? BENCH_STAMP_DHRYSTONE : (0xBAD0D45900000000ULL | (uint64_t)(uint32_t)failed);

  if (!failed) {
    printf("DHRYSTONE_FUNCTIONAL_PASS checks=%d runs=%d timed_cycles=%llu timed_instret=%llu\n",
           checks, NUMBER_OF_RUNS,
           (unsigned long long)timed_cycles,
           (unsigned long long)timed_instret);
  } else {
    printf("DHRYSTONE_FUNCTIONAL_FAIL failures=%d checks=%d runs=%d\n",
           failed, checks, NUMBER_OF_RUNS);
  }
  return failed;
}
