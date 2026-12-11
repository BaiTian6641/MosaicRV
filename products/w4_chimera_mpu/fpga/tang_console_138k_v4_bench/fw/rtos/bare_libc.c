// SPDX-License-Identifier: Apache-2.0
// Minimal bare-metal libc + static DDR3 heap allocator for unmodified upstream wasm3.
// Zero POSIX dependencies; supports fast full heap reset between benchmark runs.
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include "bare_include/stdlib.h"
#include "bare_include/string.h"
#include "bare_include/stdio.h"
#include "bare_include/errno.h"
#include "bare_include/ctype.h"

int errno = 0;
static FILE g_dummy_file = { 0 };
FILE *stderr = &g_dummy_file;
FILE *stdout = &g_dummy_file;

// ============================================================================
// 1. Static Free-List Allocator inside Dedicated DDR3 Heap Arena (128 KiB)
// ============================================================================
typedef struct blk_hdr {
    size_t          size;    // payload bytes (multiple of 16)
    struct blk_hdr *next;
    uint32_t        free_f;
    uint32_t        magic;
} blk_hdr_t;

#define BLK_MAGIC 0x4D334850U

static uint8_t   *g_heap_base = NULL;
static size_t     g_heap_size = 0;
static blk_hdr_t *g_heap_head = NULL;
static size_t     g_heap_peak = 0;
static size_t     g_heap_used = 0;

void bare_heap_init(void *base, size_t size_bytes) {
    uintptr_t a = ((uintptr_t)base + 15ULL) & ~15ULL;
    size_t diff = (size_t)(a - (uintptr_t)base);
    g_heap_base = (uint8_t *)a;
    g_heap_size = (size_bytes > diff) ? ((size_bytes - diff) & ~15ULL) : 0ULL;
    g_heap_used = 0;
    g_heap_peak = 0;
    if (g_heap_size > sizeof(blk_hdr_t)) {
        g_heap_head         = (blk_hdr_t *)(void *)g_heap_base;
        g_heap_head->size   = g_heap_size - sizeof(blk_hdr_t);
        g_heap_head->next   = NULL;
        g_heap_head->free_f = 1U;
        g_heap_head->magic  = BLK_MAGIC;
    } else {
        g_heap_head = NULL;
    }
}

size_t bare_heap_get_peak(void) { return g_heap_peak; }
size_t bare_heap_get_used(void) { return g_heap_used; }

static void coalesce_heap(void) {
    blk_hdr_t *cur = g_heap_head;
    while (cur && cur->next) {
        if (cur->free_f && cur->next->free_f) {
            cur->size += sizeof(blk_hdr_t) + cur->next->size;
            cur->next  = cur->next->next;
        } else {
            cur = cur->next;
        }
    }
}

void *malloc(size_t sz) {
    if (sz == 0) sz = 16;
    sz = (sz + 15ULL) & ~15ULL;
    blk_hdr_t *cur = g_heap_head;
    while (cur) {
        if (cur->free_f && cur->size >= sz) {
            if (cur->size >= sz + sizeof(blk_hdr_t) + 16ULL) {
                blk_hdr_t *nxt = (blk_hdr_t *)(void *)((uint8_t *)(cur + 1) + sz);
                nxt->size   = cur->size - sz - sizeof(blk_hdr_t);
                nxt->next   = cur->next;
                nxt->free_f = 1U;
                nxt->magic  = BLK_MAGIC;
                cur->size   = sz;
                cur->next   = nxt;
            }
            cur->free_f = 0U;
            g_heap_used += cur->size;
            if (g_heap_used > g_heap_peak) g_heap_peak = g_heap_used;
            return (void *)(cur + 1);
        }
        cur = cur->next;
    }
    return NULL;
}

void *calloc(size_t n, size_t sz) {
    size_t total = n * sz;
    if (n != 0 && total / n != sz) return NULL;
    void *p = malloc(total);
    if (p) memset(p, 0, total);
    return p;
}

void free(void *ptr) {
    if (!ptr) return;
    blk_hdr_t *hdr = ((blk_hdr_t *)ptr) - 1;
    if (hdr->magic != BLK_MAGIC || hdr->free_f) return;
    hdr->free_f = 1U;
    if (g_heap_used >= hdr->size) g_heap_used -= hdr->size;
    coalesce_heap();
}

void *realloc(void *ptr, size_t sz) {
    if (!ptr) return malloc(sz);
    if (sz == 0) { free(ptr); return NULL; }
    blk_hdr_t *hdr = ((blk_hdr_t *)ptr) - 1;
    if (hdr->magic != BLK_MAGIC) return NULL;
    size_t aligned = (sz + 15ULL) & ~15ULL;
    if (hdr->size >= aligned) return ptr;
    // Try in-place expansion into next free block
    if (hdr->next && hdr->next->free_f &&
        (hdr->size + sizeof(blk_hdr_t) + hdr->next->size) >= aligned) {
        size_t old_sz = hdr->size;
        hdr->size += sizeof(blk_hdr_t) + hdr->next->size;
        hdr->next  = hdr->next->next;
        if (hdr->size >= aligned + sizeof(blk_hdr_t) + 16ULL) {
            blk_hdr_t *nxt = (blk_hdr_t *)(void *)((uint8_t *)(hdr + 1) + aligned);
            nxt->size   = hdr->size - aligned - sizeof(blk_hdr_t);
            nxt->next   = hdr->next;
            nxt->free_f = 1U;
            nxt->magic  = BLK_MAGIC;
            hdr->size   = aligned;
            hdr->next   = nxt;
        }
        g_heap_used += (hdr->size - old_sz);
        if (g_heap_used > g_heap_peak) g_heap_peak = g_heap_used;
        return ptr;
    }
    void *np = malloc(sz);
    if (!np) return NULL;
    memcpy(np, ptr, hdr->size);
    free(ptr);
    return np;
}

void abort(void) {
    while (1) { __asm__ volatile("nop"); }
}

// ============================================================================
// 2. Freestanding Memory & String Primitives
// ============================================================================
void *memcpy(void *dst, const void *src, size_t n) {
    uint8_t       *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    while (n >= 8 && ((((uintptr_t)d | (uintptr_t)s) & 7ULL) == 0ULL)) {
        *(uint64_t *)(void *)d = *(const uint64_t *)(const void *)s;
        d += 8; s += 8; n -= 8;
    }
    while (n--) *d++ = *s++;
    return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
    uint8_t       *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    if (d == s || n == 0) return dst;
    if (d < s) {
        while (n--) *d++ = *s++;
    } else {
        d += n; s += n;
        while (n--) *--d = *--s;
    }
    return dst;
}

void *memset(void *dst, int c, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    uint8_t  v = (uint8_t)c;
    if (n >= 16 && (((uintptr_t)d & 7ULL) == 0ULL)) {
        uint64_t v64 = (uint64_t)v * 0x0101010101010101ULL;
        while (n >= 8) {
            *(uint64_t *)(void *)d = v64;
            d += 8; n -= 8;
        }
    }
    while (n--) *d++ = v;
    return dst;
}

int memcmp(const void *a, const void *b, size_t n) {
    const uint8_t *pa = (const uint8_t *)a;
    const uint8_t *pb = (const uint8_t *)b;
    while (n--) {
        if (*pa != *pb) return (int)*pa - (int)*pb;
        ++pa; ++pb;
    }
    return 0;
}

size_t strlen(const char *s) {
    size_t n = 0;
    while (s[n]) ++n;
    return n;
}

size_t strnlen(const char *s, size_t maxlen) {
    size_t n = 0;
    while (n < maxlen && s[n]) ++n;
    return n;
}

int __attribute__((optimize("O2"))) strcmp(const char *a, const char *b) {
    if ((((uintptr_t)a | (uintptr_t)b) & 7ULL) == 0ULL) {
        const uint64_t *wa = (const uint64_t *)(const void *)a;
        const uint64_t *wb = (const uint64_t *)(const void *)b;
        for (;;) {
            uint64_t va = *wa;
            uint64_t vb = *wb;
            if (va != vb || (((va - 0x0101010101010101ULL) & ~va & 0x8080808080808080ULL) != 0ULL)) {
                a = (const char *)wa;
                b = (const char *)wb;
                break;
            }
            ++wa;
            ++wb;
        }
    } else if ((((uintptr_t)a | (uintptr_t)b) & 3ULL) == 0ULL) {
        const uint32_t *wa = (const uint32_t *)(const void *)a;
        const uint32_t *wb = (const uint32_t *)(const void *)b;
        for (;;) {
            uint32_t va = *wa;
            uint32_t vb = *wb;
            if (va != vb || (((va - 0x01010101U) & ~va & 0x80808080U) != 0U)) {
                a = (const char *)wa;
                b = (const char *)wb;
                break;
            }
            ++wa;
            ++wb;
        }
    }
    while (*a && *a == *b) { ++a; ++b; }
    return (int)(uint8_t)*a - (int)(uint8_t)*b;
}

int strncmp(const char *a, const char *b, size_t n) {
    while (n && *a && *a == *b) { ++a; ++b; --n; }
    return n ? ((int)(uint8_t)*a - (int)(uint8_t)*b) : 0;
}

char * __attribute__((optimize("O2"))) strcpy(char *dst, const char *src) {
    char *r = dst;
    if ((((uintptr_t)dst | (uintptr_t)src) & 7ULL) == 0ULL) {
        uint64_t *wd = (uint64_t *)(void *)dst;
        const uint64_t *ws = (const uint64_t *)(const void *)src;
        for (;;) {
            uint64_t v = *ws;
            if (((v - 0x0101010101010101ULL) & ~v & 0x8080808080808080ULL) != 0ULL) {
                dst = (char *)wd;
                src = (const char *)ws;
                break;
            }
            *wd++ = v;
            ++ws;
        }
    } else if ((((uintptr_t)dst | (uintptr_t)src) & 3ULL) == 0ULL) {
        uint32_t *wd = (uint32_t *)(void *)dst;
        const uint32_t *ws = (const uint32_t *)(const void *)src;
        for (;;) {
            uint32_t v = *ws;
            if (((v - 0x01010101U) & ~v & 0x80808080U) != 0U) {
                dst = (char *)wd;
                src = (const char *)ws;
                break;
            }
            *wd++ = v;
            ++ws;
        }
    }
    while ((*dst++ = *src++) != '\0') {}
    return r;
}

char *strncpy(char *dst, const char *src, size_t n) {
    char *r = dst;
    while (n && (*dst++ = *src++) != '\0') --n;
    while (n--) *dst++ = '\0';
    return r;
}

char *strchr(const char *s, int c) {
    while (*s) {
        if (*s == (char)c) return (char *)s;
        ++s;
    }
    return (c == 0) ? (char *)s : NULL;
}

char *strstr(const char *hay, const char *ndl) {
    size_t nl = strlen(ndl);
    if (nl == 0) return (char *)hay;
    for (; *hay; ++hay) {
        if (*hay == *ndl && strncmp(hay, ndl, nl) == 0) return (char *)hay;
    }
    return NULL;
}

// ============================================================================
// 3. Number Parsing & Minimal Formatting Stubs
// ============================================================================
unsigned long long strtoull(const char *s, char **endptr, int base) {
    while (isspace((unsigned char)*s)) ++s;
    int neg = 0;
    if (*s == '-') { neg = 1; ++s; }
    else if (*s == '+') { ++s; }
    if (base == 0) {
        if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) { base = 16; s += 2; }
        else if (s[0] == '0') { base = 8; ++s; }
        else { base = 10; }
    } else if (base == 16 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
        s += 2;
    }
    unsigned long long acc = 0;
    while (*s) {
        int d;
        if (*s >= '0' && *s <= '9') d = *s - '0';
        else if (*s >= 'a' && *s <= 'z') d = *s - 'a' + 10;
        else if (*s >= 'A' && *s <= 'Z') d = *s - 'A' + 10;
        else break;
        if (d >= base) break;
        acc = acc * (unsigned long long)base + (unsigned long long)d;
        ++s;
    }
    if (endptr) *endptr = (char *)s;
    return neg ? (0ULL - acc) : acc;
}

long long strtoll(const char *s, char **endptr, int base) {
    return (long long)strtoull(s, endptr, base);
}

unsigned long strtoul(const char *s, char **endptr, int base) {
    return (unsigned long)strtoull(s, endptr, base);
}

long strtol(const char *s, char **endptr, int base) {
    return (long)strtoull(s, endptr, base);
}

int atoi(const char *s) { return (int)strtoll(s, NULL, 10); }
int abs(int x) { return x < 0 ? -x : x; }

int vsnprintf(char *buf, size_t n, const char *fmt, va_list ap) {
    (void)ap;
    if (!buf || n == 0) return 0;
    size_t i = 0;
    while (fmt && fmt[i] && i + 1 < n) { buf[i] = fmt[i]; ++i; }
    buf[i] = '\0';
    return (int)i;
}
int snprintf(char *buf, size_t n, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    int r = vsnprintf(buf, n, fmt, ap);
    va_end(ap);
    return r;
}
int sprintf(char *buf, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    int r = vsnprintf(buf, 128, fmt, ap);
    va_end(ap);
    return r;
}
int printf(const char *fmt, ...) { (void)fmt; return 0; }
int fprintf(FILE *f, const char *fmt, ...) { (void)f; (void)fmt; return 0; }
int puts(const char *s) { (void)s; return 0; }
int fflush(FILE *f) { (void)f; return 0; }

// ============================================================================
// 4. Minimal libgcc Bit-Count Builtins for RV64IMAC (no Zbb required)
// ============================================================================
int __clzdi2(uint64_t x) {
    if (x == 0ULL) return 64;
    int n = 0;
    if ((x & 0xFFFFFFFF00000000ULL) == 0ULL) { n += 32; x <<= 32; }
    if ((x & 0xFFFF000000000000ULL) == 0ULL) { n += 16; x <<= 16; }
    if ((x & 0xFF00000000000000ULL) == 0ULL) { n += 8;  x <<= 8;  }
    if ((x & 0xF000000000000000ULL) == 0ULL) { n += 4;  x <<= 4;  }
    if ((x & 0xC000000000000000ULL) == 0ULL) { n += 2;  x <<= 2;  }
    if ((x & 0x8000000000000000ULL) == 0ULL) { n += 1; }
    return n;
}

int __ctzdi2(uint64_t x) {
    if (x == 0ULL) return 64;
    int n = 0;
    if ((x & 0x00000000FFFFFFFFULL) == 0ULL) { n += 32; x >>= 32; }
    if ((x & 0x000000000000FFFFULL) == 0ULL) { n += 16; x >>= 16; }
    if ((x & 0x00000000000000FFULL) == 0ULL) { n += 8;  x >>= 8;  }
    if ((x & 0x000000000000000FULL) == 0ULL) { n += 4;  x >>= 4;  }
    if ((x & 0x0000000000000003ULL) == 0ULL) { n += 2;  x >>= 2;  }
    if ((x & 0x0000000000000001ULL) == 0ULL) { n += 1; }
    return n;
}

int __popcountdi2(uint64_t x) {
    x = x - ((x >> 1) & 0x5555555555555555ULL);
    x = (x & 0x3333333333333333ULL) + ((x >> 2) & 0x3333333333333333ULL);
    return (int)((((x + (x >> 4)) & 0x0F0F0F0F0F0F0F0FULL) * 0x0101010101010101ULL) >> 56);
}

int __clzsi2(uint32_t x) { return x ? (__clzdi2((uint64_t)x) - 32) : 32; }
int __ctzsi2(uint32_t x) { return x ? __ctzdi2((uint64_t)x) : 32; }
int __popcountsi2(uint32_t x) { return __popcountdi2((uint64_t)x); }
