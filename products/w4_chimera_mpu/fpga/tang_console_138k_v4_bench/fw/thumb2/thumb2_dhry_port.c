// SPDX-License-Identifier: Apache-2.0
// Minimal Cortex-M0 Thumb-2 bare-metal port for unmodified Dhrystone 2.2
// (NUMBER_OF_RUNS=200, 22 architectural checks -> golden 0x6B705F33111484FF).
#include "dhrystone.h"
#include "util.h"
#include <stddef.h>
#include <stdint.h>

extern int dhrystone_main(int, char **);
extern Rec_Pointer Ptr_Glob, Next_Ptr_Glob;
extern int Int_Glob;
extern Boolean Bool_Glob;
extern char Ch_1_Glob, Ch_2_Glob;
extern int Arr_1_Glob[50], Arr_2_Glob[50][50];
extern long Begin_Time, End_Time, User_Time;

volatile int g_dhry_runs = 200;
static long g_fake_time = 0;
static uint8_t g_rec_arena[512] __attribute__((aligned(16)));
static size_t g_rec_off = 0;

uint32_t __aeabi_uidiv(uint32_t n, uint32_t d) {
    uint32_t q = 0, r = 0;
    if (d == 0) return 0;
    for (int i = 31; i >= 0; --i) {
        r = (r << 1) | ((n >> i) & 1u);
        if (r >= d) { r -= d; q |= (1u << i); }
    }
    return q;
}

int32_t __aeabi_idiv(int32_t a, int32_t b) {
    int neg = (a < 0) ^ (b < 0);
    uint32_t ua = (a < 0) ? (uint32_t)(-(int64_t)a) : (uint32_t)a;
    uint32_t ub = (b < 0) ? (uint32_t)(-(int64_t)b) : (uint32_t)b;
    uint32_t q = __aeabi_uidiv(ua, ub);
    return neg ? -(int32_t)q : (int32_t)q;
}

uint64_t __aeabi_lmul(uint64_t a, uint64_t b) {
    uint32_t a0 = (uint32_t)a, a1 = (uint32_t)(a >> 32);
    uint32_t b0 = (uint32_t)b, b1 = (uint32_t)(b >> 32);
    // 32x32->64 unsigned mul via 16-bit limbs (pure Cortex-M0 MULS!)
    uint32_t al = a0 & 0xFFFFu, ah = a0 >> 16;
    uint32_t bl = b0 & 0xFFFFu, bh = b0 >> 16;
    uint32_t p0 = al * bl;
    uint32_t p1 = al * bh;
    uint32_t p2 = ah * bl;
    uint32_t p3 = ah * bh;
    uint32_t mid = (p0 >> 16) + (p1 & 0xFFFFu) + (p2 & 0xFFFFu);
    uint32_t lo = (p0 & 0xFFFFu) | (mid << 16);
    uint32_t hi = p3 + (p1 >> 16) + (p2 >> 16) + (mid >> 16) + a0 * b1 + a1 * b0;
    return ((uint64_t)hi << 32) | (uint64_t)lo;
}

void *wasm_dhry_alloc(size_t n) {
    size_t aligned = (n + 15u) & ~(size_t)15u;
    void *p = &g_rec_arena[g_rec_off];
    g_rec_off += aligned;
    return p;
}
long wasm_dhry_time(void) { g_fake_time += 1000L; return g_fake_time; }
void setStats(int enable) { (void)enable; }
int wasm_noop_printf(const char *fmt, ...) { (void)fmt; return 0; }

char *strcpy(char *d, const char *s) {
    char *base = d;
    do { *d++ = *s; } while (*s++);
    return base;
}
int strcmp(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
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
void __aeabi_memcpy(void *d, const void *s, size_t n) { memcpy(d, s, n); }
void __aeabi_memcpy4(void *d, const void *s, size_t n) { memcpy(d, s, n); }
void __aeabi_memset(void *d, size_t n, int c) { memset(d, c, n); }
void __aeabi_memclr(void *d, size_t n) { memset(d, 0, n); }
void __aeabi_memclr4(void *d, size_t n) { memset(d, 0, n); }

static uint64_t fnv1a_u64(uint64_t h, uint64_t val) {
    for (int i = 0; i < 8; ++i) {
        h ^= (val >> (i * 8)) & 0xffULL;
        h = __aeabi_lmul(h, 0x100000001b3ULL);
    }
    return h;
}
static uint64_t hash_str(uint64_t h, const char *s) {
    while (*s) h = fnv1a_u64(h, (uint64_t)(unsigned char)*s++);
    return fnv1a_u64(h, 0xffULL);
}

__attribute__((section(".text.entry")))
uint64_t thumb2_entry(uint32_t out_off) {
    g_rec_off = 0;
    g_fake_time = 0;
    g_dhry_runs = 200;
    dhrystone_main(0, (char **)0);

    int failed = 0;
    if (!(Int_Glob == 5)) ++failed;
    if (!(Bool_Glob == 1)) ++failed;
    if (!(Ch_1_Glob == 'A')) ++failed;
    if (!(Ch_2_Glob == 'B')) ++failed;
    if (!(Arr_1_Glob[8] == 7)) ++failed;
    if (!(Arr_1_Glob[9] == 7)) ++failed;
    if (!(Arr_1_Glob[38] == 8)) ++failed;
    if (!(Arr_2_Glob[8][7] == 210)) ++failed;
    if (!(Arr_2_Glob[8][8] == 8)) ++failed;
    if (!(Arr_2_Glob[8][9] == 8)) ++failed;
    if (!(Arr_2_Glob[28][8] == 7)) ++failed;
    if (!(Ptr_Glob->Ptr_Comp == Next_Ptr_Glob)) ++failed;
    if (!(Next_Ptr_Glob->Ptr_Comp == Next_Ptr_Glob)) ++failed;
    if (!(Ptr_Glob->Discr == Ident_1)) ++failed;
    if (!(Ptr_Glob->variant.var_1.Enum_Comp == Ident_3)) ++failed;
    if (!(Ptr_Glob->variant.var_1.Int_Comp == 17)) ++failed;
    if (!(strcmp(Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(Next_Ptr_Glob->Discr == Ident_1)) ++failed;
    if (!(Next_Ptr_Glob->variant.var_1.Enum_Comp == Ident_2)) ++failed;
    if (!(Next_Ptr_Glob->variant.var_1.Int_Comp == 18)) ++failed;
    if (!(strcmp(Next_Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(User_Time == End_Time - Begin_Time && User_Time > 0)) ++failed;

    uint64_t arch_hash = 0ULL;
    if (failed == 0) {
        arch_hash = 0xcbf29ce484222325ULL;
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
    }
    if (out_off) {
        volatile uint32_t *p = (volatile uint32_t *)(uintptr_t)out_off;
        p[0] = (uint32_t)arch_hash;
        p[1] = (uint32_t)(arch_hash >> 32);
    }
    return arch_hash;
}
