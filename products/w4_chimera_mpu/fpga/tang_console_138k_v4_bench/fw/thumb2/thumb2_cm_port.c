// SPDX-License-Identifier: Apache-2.0
// Minimal Cortex-M0 Thumb-2 bare-metal port for unmodified EEMBC CoreMark 1.0
// (seeds 0, 0, 0x66, ITERATIONS=1, 2000B static -> golden 0xE9F5E7141FD78E3A).
#include "coremark.h"
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

volatile ee_s32 seed1_volatile = 0;
volatile ee_s32 seed2_volatile = 0;
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;
ee_u32 default_num_contexts = 1;

static uint16_t g_cap_seedcrc, g_cap_crclist, g_cap_crcmatrix, g_cap_crcstate, g_cap_crcfinal;
static uint32_t g_cap_errors;
static uint64_t g_last_sig;

extern int coremark_orig_main(void);

// ARM EABI software integer division helpers (Cortex-M0 has no hardware UDIV/SDIV)
uint32_t __aeabi_uidiv(uint32_t n, uint32_t d) {
    uint32_t q = 0, r = 0;
    if (d == 0) return 0;
    for (int i = 31; i >= 0; --i) {
        r = (r << 1) | ((n >> i) & 1u);
        if (r >= d) { r -= d; q |= (1u << i); }
    }
    return q;
}

uint64_t __aeabi_uidivmod(uint32_t n, uint32_t d) {
    uint32_t q = 0, r = 0;
    if (d == 0) return 0;
    for (int i = 31; i >= 0; --i) {
        r = (r << 1) | ((n >> i) & 1u);
        if (r >= d) { r -= d; q |= (1u << i); }
    }
    return ((uint64_t)r << 32) | (uint64_t)q;
}

int32_t __aeabi_idiv(int32_t a, int32_t b) {
    int neg = (a < 0) ^ (b < 0);
    uint32_t ua = (a < 0) ? (uint32_t)(-(int64_t)a) : (uint32_t)a;
    uint32_t ub = (b < 0) ? (uint32_t)(-(int64_t)b) : (uint32_t)b;
    uint32_t q = __aeabi_uidiv(ua, ub);
    return neg ? -(int32_t)q : (int32_t)q;
}

uint64_t __aeabi_idivmod(int32_t a, int32_t b) {
    int neg_q = (a < 0) ^ (b < 0);
    int neg_r = (a < 0);
    uint32_t ua = (a < 0) ? (uint32_t)(-(int64_t)a) : (uint32_t)a;
    uint32_t ub = (b < 0) ? (uint32_t)(-(int64_t)b) : (uint32_t)b;
    uint64_t qr = __aeabi_uidivmod(ua, ub);
    int32_t q = neg_q ? -(int32_t)(uint32_t)qr : (int32_t)(uint32_t)qr;
    int32_t r = neg_r ? -(int32_t)(uint32_t)(qr >> 32) : (int32_t)(uint32_t)(qr >> 32);
    return ((uint64_t)(uint32_t)r << 32) | (uint32_t)q;
}

void start_time(void) {}
void stop_time(void) {}
CORE_TICKS get_time(void) { return 100u; }
secs_ret time_in_secs(CORE_TICKS ticks) { return (secs_ret)(ticks / 10u); }
void portable_init(core_portable *p, int *argc, char *argv[]) {
    (void)argc; (void)argv; p->portable_id = 1;
}

static int str_eq(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return (*a == 0 && *b == 0);
}
static int str_starts(const char *s, const char *p) {
    while (*p) { if (*s != *p) return 0; ++s; ++p; }
    return 1;
}

int ee_printf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    if (str_eq(fmt, "seedcrc          : 0x%04x\n")) {
        g_cap_seedcrc = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq(fmt, "[%d]crclist       : 0x%04x\n")) {
        (void)va_arg(ap, int); g_cap_crclist = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq(fmt, "[%d]crcmatrix     : 0x%04x\n")) {
        (void)va_arg(ap, int); g_cap_crcmatrix = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq(fmt, "[%d]crcstate      : 0x%04x\n")) {
        (void)va_arg(ap, int); g_cap_crcstate = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq(fmt, "[%d]crcfinal      : 0x%04x\n")) {
        (void)va_arg(ap, int); g_cap_crcfinal = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_starts(fmt, "[%u]ERROR!") || str_starts(fmt, "ERROR!") ||
               str_starts(fmt, "Errors detected") || str_starts(fmt, "Cannot validate")) {
        ++g_cap_errors;
    }
    va_end(ap);
    return 0;
}

void portable_fini(core_portable *p) {
    p->portable_id = 0;
    if (g_cap_seedcrc != 0xe9f5u || g_cap_crclist != 0xe714u ||
        g_cap_crcmatrix != 0x1fd7u || g_cap_crcstate != 0x8e3au ||
        g_cap_crcfinal != 0xe714u) {
        ++g_cap_errors;
    }
    if (g_cap_errors == 0u) {
        g_last_sig = ((uint64_t)g_cap_seedcrc << 48) | ((uint64_t)g_cap_crclist << 32) |
                     ((uint64_t)g_cap_crcmatrix << 16) | (uint64_t)g_cap_crcstate;
    } else {
        g_last_sig = 0ULL;
    }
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
void *memmove(void *dst, const void *src, size_t n) {
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    if ((uintptr_t)d < (uintptr_t)s) {
        for (size_t i = 0; i < n; ++i) d[i] = s[i];
    } else if ((uintptr_t)d > (uintptr_t)s) {
        for (size_t i = n; i > 0; --i) d[i - 1] = s[i - 1];
    }
    return dst;
}
void __aeabi_memcpy(void *d, const void *s, size_t n) { memcpy(d, s, n); }
void __aeabi_memcpy4(void *d, const void *s, size_t n) { memcpy(d, s, n); }
void __aeabi_memset(void *d, size_t n, int c) { memset(d, c, n); }
void __aeabi_memclr(void *d, size_t n) { memset(d, 0, n); }
void __aeabi_memclr4(void *d, size_t n) { memset(d, 0, n); }

// Entry point placed first in .text.entry (offset 0x1000): returns sig in (r1<<32)|r0
// and also stores 64-bit signature at [r0] if r0 != 0!
__attribute__((section(".text.entry")))
uint64_t thumb2_entry(uint32_t out_off) {
    g_cap_seedcrc = g_cap_crclist = g_cap_crcmatrix = g_cap_crcstate = g_cap_crcfinal = 0;
    g_cap_errors = 0;
    g_last_sig = 0;
    (void)coremark_orig_main();
    if (out_off) {
        volatile uint32_t *p = (volatile uint32_t *)(uintptr_t)out_off;
        p[0] = (uint32_t)g_last_sig;
        p[1] = (uint32_t)(g_last_sig >> 32);
    }
    return g_last_sig;
}
