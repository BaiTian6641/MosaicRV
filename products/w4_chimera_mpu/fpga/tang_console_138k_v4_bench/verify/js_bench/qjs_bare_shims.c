// SPDX-License-Identifier: Apache-2.0
// Minimal bare-metal C runtime + O(1) segregated size-class heap allocator +
// IEEE-754 soft-float math/time shims for UNMODIFIED upstream QuickJS on W1.5 RV64 lp64.

#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <sys/time.h>
#include <math.h>

int errno = 0;
static FILE g_dummy_file = { 0 };
FILE *stderr = &g_dummy_file;
FILE *stdout = &g_dummy_file;

// ============================================================================
// 1. O(1) Segregated Size-Class Allocator (Zero O(N) coalesce stalls)
// ============================================================================
#define QJS_BLK_MAGIC 0x514A534DU
#define NUM_CLASSES   28

static const size_t k_class_sizes[NUM_CLASSES] = {
    16, 32, 48, 64, 96, 128, 192, 256,
    384, 512, 768, 1024, 1536, 2048, 3072, 4096,
    6144, 8192, 12288, 16384, 24576, 32768, 49152, 65536,
    131072, 262144, 524288, 1048576
};

typedef struct qjs_hdr {
    size_t   cap;
    uint32_t cls;
    uint32_t magic;
} qjs_hdr_t;

typedef struct qjs_fnode {
    struct qjs_fnode *next;
} qjs_fnode_t;

static uint8_t     *g_arena_base = NULL;
static uint8_t     *g_arena_cur  = NULL;
static uint8_t     *g_arena_end  = NULL;
static qjs_fnode_t *g_free_lists[NUM_CLASSES];
static size_t       g_cur_used   = 0;
static size_t       g_peak_used  = 0;

void qjs_heap_init(void *base, size_t size_bytes) {
    uintptr_t a = ((uintptr_t)base + 15ULL) & ~15ULL;
    size_t diff = (size_t)(a - (uintptr_t)base);
    g_arena_base = (uint8_t *)a;
    g_arena_cur  = g_arena_base;
    g_arena_end  = g_arena_base + ((size_bytes > diff) ? ((size_bytes - diff) & ~15ULL) : 0ULL);
    g_cur_used   = 0;
    g_peak_used  = 0;
    for (int i = 0; i < NUM_CLASSES; ++i) g_free_lists[i] = NULL;
}

size_t qjs_heap_get_peak(void)   { return g_peak_used; }
size_t qjs_heap_get_used(void)   { return g_cur_used; }
size_t qjs_heap_get_bumped(void) { return (size_t)(g_arena_cur - g_arena_base); }

static int size_to_class(size_t sz) {
    for (int i = 0; i < NUM_CLASSES; ++i) {
        if (sz <= k_class_sizes[i]) return i;
    }
    return -1;
}

void *malloc(size_t sz) {
    if (sz == 0) sz = 16;
    int cls = size_to_class(sz);
    if (cls < 0) return NULL;
    size_t cap = k_class_sizes[cls];
    qjs_hdr_t *hdr = NULL;
    if (g_free_lists[cls] != NULL) {
        qjs_fnode_t *fn = g_free_lists[cls];
        g_free_lists[cls] = fn->next;
        hdr = ((qjs_hdr_t *)(void *)fn) - 1;
    } else {
        size_t need = sizeof(qjs_hdr_t) + cap;
        if ((size_t)(g_arena_end - g_arena_cur) < need) return NULL;
        hdr = (qjs_hdr_t *)(void *)g_arena_cur;
        g_arena_cur += need;
        hdr->cap   = cap;
        hdr->cls   = (uint32_t)cls;
        hdr->magic = QJS_BLK_MAGIC;
    }
    g_cur_used += cap;
    if (g_cur_used > g_peak_used) g_peak_used = g_cur_used;
    return (void *)(hdr + 1);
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
    qjs_hdr_t *hdr = ((qjs_hdr_t *)ptr) - 1;
    if (hdr->magic != QJS_BLK_MAGIC) return;
    if (g_cur_used >= hdr->cap) g_cur_used -= hdr->cap;
    qjs_fnode_t *fn = (qjs_fnode_t *)ptr;
    fn->next = g_free_lists[hdr->cls];
    g_free_lists[hdr->cls] = fn;
}

size_t malloc_usable_size(void *ptr) {
    if (!ptr) return 0;
    qjs_hdr_t *hdr = ((qjs_hdr_t *)ptr) - 1;
    return (hdr->magic == QJS_BLK_MAGIC) ? hdr->cap : 0;
}

void *realloc(void *ptr, size_t sz) {
    if (!ptr) return malloc(sz);
    if (sz == 0) { free(ptr); return NULL; }
    qjs_hdr_t *hdr = ((qjs_hdr_t *)ptr) - 1;
    if (hdr->magic != QJS_BLK_MAGIC) return NULL;
    if (hdr->cap >= sz) return ptr;
    void *np = malloc(sz);
    if (!np) return NULL;
    memcpy(np, ptr, hdr->cap);
    free(ptr);
    return np;
}

void abort(void) {
    while (1) { __asm__ volatile("wfi"); }
}
void exit(int status) {
    (void)status;
    while (1) { __asm__ volatile("wfi"); }
}

// ============================================================================
// 2. Freestanding Memory & String Primitives
// ============================================================================
void *memcpy(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
    const uint8_t *s = (const uint8_t *)src;
    while (n >= 8 && ((((uintptr_t)d | (uintptr_t)s) & 7ULL) == 0ULL)) {
        *(uint64_t *)(void *)d = *(const uint64_t *)(const void *)s;
        d += 8; s += 8; n -= 8;
    }
    while (n--) *d++ = *s++;
    return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
    uint8_t *d = (uint8_t *)dst;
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

void *memchr(const void *s, int c, size_t n) {
    const uint8_t *p = (const uint8_t *)s;
    uint8_t ch = (uint8_t)c;
    while (n--) {
        if (*p == ch) return (void *)p;
        ++p;
    }
    return NULL;
}

size_t strlen(const char *s) {
    size_t n = 0;
    while (s[n]) ++n;
    return n;
}

int strcmp(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return (int)(uint8_t)*a - (int)(uint8_t)*b;
}

char *strchr(const char *s, int c) {
    while (*s) {
        if (*s == (char)c) return (char *)s;
        ++s;
    }
    return (c == 0) ? (char *)s : NULL;
}

char *strrchr(const char *s, int c) {
    const char *last = NULL;
    while (*s) {
        if (*s == (char)c) last = s;
        ++s;
    }
    if (c == 0) return (char *)s;
    return (char *)last;
}

int abs(int x) { return x < 0 ? -x : x; }
long labs(long x) { return x < 0 ? -x : x; }
long long llabs(long long x) { return x < 0 ? -x : x; }

// Minimal snprintf/vsnprintf/fprintf for QuickJS internal error strings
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
int fprintf(FILE *f, const char *fmt, ...) { (void)f; (void)fmt; return 0; }

// ============================================================================
// 3. Soft-Float Math & Minimal Time Shims (Zero FP64 hardware insns!)
// ============================================================================
double trunc(double x) {
    if (!isfinite(x)) return x;
    return (x >= 0.0) ? floor(x) : ceil(x);
}

double round(double x) {
    if (!isfinite(x)) return x;
    if (x >= 0.0) {
        double f = floor(x);
        return (x - f >= 0.5) ? (f + 1.0) : f;
    } else {
        double c = ceil(x);
        return (c - x >= 0.5) ? (c - 1.0) : c;
    }
}

long lrint(double x) {
    double r = round(x);
    return (long)r;
}

double fmin(double x, double y) {
    if (isnan(x)) return y;
    if (isnan(y)) return x;
    return (x < y) ? x : y;
}

double fmax(double x, double y) {
    if (isnan(x)) return y;
    if (isnan(y)) return x;
    return (x > y) ? x : y;
}

double hypot(double x, double y) {
    x = fabs(x); y = fabs(y);
    if (isinf(x) || isinf(y)) return x + y;
    if (x == 0.0) return y;
    if (y == 0.0) return x;
    if (x < y) { double t = x; x = y; y = t; }
    double r = y / x;
    return x * sqrt(1.0 + r * r);
}

double modf(double x, double *iptr) {
    double i = trunc(x);
    if (iptr) *iptr = i;
    return isinf(x) ? (signbit(x) ? -0.0 : 0.0) : (x - i);
}

int gettimeofday(struct timeval *tv, struct timezone *tz) {
    if (tv) { tv->tv_sec = 0; tv->tv_usec = 0; }
    if (tz) { tz->tz_minuteswest = 0; tz->tz_dsttime = 0; }
    return 0;
}

int clock_gettime(int clk_id, struct timespec *tp) {
    (void)clk_id;
    if (tp) { tp->tv_sec = 0; tp->tv_nsec = 0; }
    return 0;
}

struct tm *localtime_r(const time_t *timep, struct tm *result) {
    (void)timep;
    if (result) memset(result, 0, sizeof(*result));
    return result;
}
