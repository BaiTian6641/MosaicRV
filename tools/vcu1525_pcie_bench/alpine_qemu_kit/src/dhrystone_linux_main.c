/* SPDX-License-Identifier: Apache-2.0 */
/* Linux static-musl Dhrystone 2.2 runner verifying all 23 checks + exact golden signature 0x6B705F33111484FF. */
#define _POSIX_C_SOURCE 200809L
#include "dhrystone.h"
#include "util.h"

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

#ifndef TARGET_ISA_NAME
#define TARGET_ISA_NAME "unknown"
#endif

#define GOLDEN_DHRYSTONE_SIG 0x6B705F33111484FFULL

extern int dhrystone_main(int, char **);
extern Rec_Pointer Ptr_Glob, Next_Ptr_Glob;
extern int Int_Glob;
extern Boolean Bool_Glob;
extern char Ch_1_Glob, Ch_2_Glob;
extern int Arr_1_Glob[50], Arr_2_Glob[50][50];
extern long Begin_Time, End_Time, User_Time;

static uint64_t g_stats_start = 0;
static uint64_t g_stats_end = 0;

static unsigned char g_pool[4096] __attribute__((aligned(16)));
static size_t g_pool_off = 0;

void *dhry_static_alloc(size_t n) {
  size_t aligned = (n + 15u) & ~(size_t)15u;
  if (g_pool_off + aligned > sizeof(g_pool)) {
    g_pool_off = 0;
  }
  void *p = &g_pool[g_pool_off];
  g_pool_off += aligned;
  return p;
}

static uint64_t monotonic_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

long dhry_linux_now_ns(void) {
  static uint64_t t0 = 0;
  uint64_t now = monotonic_ns();
  if (t0 == 0) t0 = now;
  long delta = (long)(now - t0) + 1000L;
  return (delta > 0) ? delta : 1000L;
}

void setStats(int enable) {
  if (enable) {
    g_stats_start = monotonic_ns();
  } else {
    g_stats_end = monotonic_ns();
  }
}

static inline uint64_t fnv1a_update(uint64_t h, uint64_t val) {
  for (unsigned b = 0; b < 8; ++b) {
    h ^= (val >> (8u * b)) & 0xffULL;
    h *= 0x100000001b3ULL;
  }
  return h;
}

static uint64_t hash_str(uint64_t h, const char *s) {
  while (*s) {
    h = fnv1a_update(h, (uint64_t)(unsigned char)*s++);
  }
  return fnv1a_update(h, 0xffULL);
}

int main(int argc, char **argv) {
  long reps = 1;
  const char *env_reps = getenv("DHRY_REPS");
  if (argc >= 2 && argv[1] && argv[1][0] != '\0') {
    long v = strtol(argv[1], NULL, 10);
    if (v > 0 && v <= 100000L) reps = v;
  } else if (env_reps && env_reps[0] != '\0') {
    long v = strtol(env_reps, NULL, 10);
    if (v > 0 && v <= 100000L) reps = v;
  }

  uint64_t t_all_start = monotonic_ns();
  int failed = 0;
  int checks = 0;
  uint64_t arch_hash = 0;

  for (long r = 0; r < reps; ++r) {
    g_pool_off = 0;
    dhrystone_main(0, NULL);

    checks = 0;
    failed = 0;
#define CHECK(cond)                                             \
  do {                                                          \
    checks++;                                                   \
    if (!(cond)) {                                              \
      failed++;                                                 \
      fprintf(stderr, "DHRYSTONE_CHECK_FAIL %d\n", checks);     \
    }                                                           \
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
    CHECK(strcmp(Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0);
    CHECK(Next_Ptr_Glob->Discr == Ident_1);
    CHECK(Next_Ptr_Glob->variant.var_1.Enum_Comp == Ident_2);
    CHECK(Next_Ptr_Glob->variant.var_1.Int_Comp == 18);
    CHECK(strcmp(Next_Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0);
    CHECK(User_Time == End_Time - Begin_Time && User_Time >= 0);
    CHECK(g_stats_end >= g_stats_start);
#undef CHECK

    arch_hash = 0xcbf29ce484222325ULL;
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Int_Glob);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Bool_Glob);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(unsigned char)Ch_1_Glob);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(unsigned char)Ch_2_Glob);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[8]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[9]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_1_Glob[38]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][7]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][8]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[8][9]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Arr_2_Glob[28][8]);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->Discr);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Enum_Comp);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Int_Comp);
    arch_hash = hash_str(arch_hash, Ptr_Glob->variant.var_1.Str_Comp);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->Discr);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Enum_Comp);
    arch_hash = fnv1a_update(arch_hash, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Int_Comp);
    arch_hash = hash_str(arch_hash, Next_Ptr_Glob->variant.var_1.Str_Comp);

    if (failed != 0 || arch_hash != GOLDEN_DHRYSTONE_SIG) {
      fprintf(stderr, "DHRYSTONE_LINUX_FAIL arch=%s rep=%ld checks=%d failed=%d sig=0x%016llX expected=0x%016llX\n",
              TARGET_ISA_NAME, r, checks, failed,
              (unsigned long long)arch_hash, (unsigned long long)GOLDEN_DHRYSTONE_SIG);
      return 1;
    }
  }

  uint64_t elapsed_us = (monotonic_ns() - t_all_start) / 1000ULL;
  struct rusage ru;
  memset(&ru, 0, sizeof(ru));
  getrusage(RUSAGE_SELF, &ru);

  printf("DHRYSTONE_LINUX_PASS arch=%s runs=%d reps=%ld checks=%d sig=0x%016llX elapsed_us=%llu maxrss_kb=%ld\n",
         TARGET_ISA_NAME, (int)NUMBER_OF_RUNS, reps, checks,
         (unsigned long long)arch_hash, (unsigned long long)elapsed_us, (long)ru.ru_maxrss);
  return 0;
}
