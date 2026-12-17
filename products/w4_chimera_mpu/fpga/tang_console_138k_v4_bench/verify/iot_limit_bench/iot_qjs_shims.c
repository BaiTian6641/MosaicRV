/* SPDX-License-Identifier: Apache-2.0 */
/* Bare-metal C runtime + O(1) segregated allocator + QuickJS -DDUMP_GC hook
 * for Experiment 1 (Zero modifications to upstream /tmp/w15_js_src!). */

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

volatile uint32_t g_qjs_gc_count = 0U;
volatile uint64_t g_qjs_gc_last_size = 0ULL;

/* O(1) Segregated Size-Class Allocator */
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

void abort(void) { while (1) { __asm__ volatile("wfi"); } }
void exit(int status) { (void)status; while (1) { __asm__ volatile("wfi"); } }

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
    uint8_t v = (uint8_t)c;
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
    const char *p = s;
    while (*p) ++p;
    return (size_t)(p - s);
}

int strcmp(const char *a, const char *b) {
    while (*a && (*a == *b)) { ++a; ++b; }
    return (int)(unsigned char)*a - (int)(unsigned char)*b;
}

int strncmp(const char *a, const char *b, size_t n) {
    while (n--) {
        if (*a != *b || *a == '\0') return (int)(unsigned char)*a - (int)(unsigned char)*b;
        ++a; ++b;
    }
    return 0;
}

char *strcpy(char *dst, const char *src) {
    char *r = dst;
    while ((*dst++ = *src++) != '\0') {}
    return r;
}

char *strchr(const char *s, int c) {
    char ch = (char)c;
    while (*s) {
        if (*s == ch) return (char *)s;
        ++s;
    }
    return (ch == '\0') ? (char *)s : NULL;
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

int isspace(int c) { return (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f'); }
int isdigit(int c) { return (c >= '0' && c <= '9'); }
int isxdigit(int c) { return isdigit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'); }
int isalpha(int c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
int isalnum(int c) { return isalpha(c) || isdigit(c); }
int islower(int c) { return (c >= 'a' && c <= 'z'); }
int isupper(int c) { return (c >= 'A' && c <= 'Z'); }
int tolower(int c) { return isupper(c) ? (c - 'A' + 'a') : c; }
int toupper(int c) { return islower(c) ? (c - 'a' + 'A') : c; }

unsigned long strtoul(const char *nptr, char **endptr, int base) {
    const char *p = nptr;
    while (isspace((unsigned char)*p)) ++p;
    if (base == 0) {
        if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) { base = 16; p += 2; }
        else if (p[0] == '0') { base = 8; ++p; }
        else base = 10;
    } else if (base == 16 && p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
        p += 2;
    }
    unsigned long acc = 0;
    while (*p) {
        int d = -1;
        if (*p >= '0' && *p <= '9') d = *p - '0';
        else if (*p >= 'a' && *p <= 'z') d = *p - 'a' + 10;
        else if (*p >= 'A' && *p <= 'Z') d = *p - 'A' + 10;
        if (d < 0 || d >= base) break;
        acc = acc * (unsigned long)base + (unsigned long)d;
        ++p;
    }
    if (endptr) *endptr = (char *)p;
    return acc;
}

long strtol(const char *nptr, char **endptr, int base) {
    const char *p = nptr;
    while (isspace((unsigned char)*p)) ++p;
    int neg = 0;
    if (*p == '-') { neg = 1; ++p; }
    else if (*p == '+') { ++p; }
    unsigned long v = strtoul(p, endptr, base);
    return neg ? -(long)v : (long)v;
}

/* QuickJS -DDUMP_GC triggers printf("GC: size=%" PRIu64 "\n", malloc_size) inside js_trigger_gc! */
int printf(const char *fmt, ...) {
    if (fmt && fmt[0] == 'G' && fmt[1] == 'C' && fmt[2] == ':') {
        va_list ap;
        va_start(ap, fmt);
        uint64_t sz = va_arg(ap, uint64_t);
        va_end(ap);
        g_qjs_gc_count++;
        g_qjs_gc_last_size = sz;
    }
    return 0;
}

int fprintf(FILE *stream, const char *fmt, ...) { (void)stream; (void)fmt; return 0; }
int puts(const char *s) { (void)s; return 0; }
int fflush(FILE *stream) { (void)stream; return 0; }

int vsnprintf(char *buf, size_t size, const char *fmt, va_list ap) {
    size_t pos = 0;
    #define PUTCH(ch) do { if (size && pos + 1 < size) buf[pos] = (ch); pos++; } while (0)
    while (*fmt) {
        if (*fmt != '%') { PUTCH(*fmt++); continue; }
        ++fmt;
        int is_long = 0;
        while (*fmt == '-' || *fmt == '+' || *fmt == ' ' || *fmt == '0' || *fmt == '#') ++fmt;
        while (*fmt >= '0' && *fmt <= '9') ++fmt;
        if (*fmt == '.') { ++fmt; while (*fmt >= '0' && *fmt <= '9') ++fmt; }
        while (*fmt == 'l' || *fmt == 'z') { is_long++; ++fmt; }
        char spec = *fmt ? *fmt++ : '\0';
        if (spec == '%') { PUTCH('%'); }
        else if (spec == 'c') { PUTCH((char)va_arg(ap, int)); }
        else if (spec == 's') {
            const char *s = va_arg(ap, const char *);
            if (!s) s = "(null)";
            while (*s) PUTCH(*s++);
        } else if (spec == 'd' || spec == 'i' || spec == 'u' || spec == 'x' || spec == 'X' || spec == 'p') {
            int uns = (spec == 'u' || spec == 'x' || spec == 'X' || spec == 'p');
            unsigned long long uv;
            if (spec == 'p') uv = (unsigned long long)(uintptr_t)va_arg(ap, void *);
            else if (is_long >= 2) uv = uns ? va_arg(ap, unsigned long long) : (unsigned long long)va_arg(ap, long long);
            else if (is_long == 1) uv = uns ? va_arg(ap, unsigned long) : (unsigned long long)(long long)va_arg(ap, long);
            else uv = uns ? va_arg(ap, unsigned int) : (unsigned long long)(long long)va_arg(ap, int);
            if (!uns && (long long)uv < 0) { PUTCH('-'); uv = (unsigned long long)(-(long long)uv); }
            unsigned base = (spec == 'x' || spec == 'X' || spec == 'p') ? 16U : 10U;
            const char *digs = (spec == 'X') ? "0123456789ABCDEF" : "0123456789abcdef";
            char tmp[32]; int n = 0;
            if (uv == 0ULL) tmp[n++] = '0';
            else while (uv && n < 31) { tmp[n++] = digs[uv % base]; uv /= base; }
            while (n > 0) PUTCH(tmp[--n]);
        }
    }
    if (size) buf[(pos < size) ? pos : (size - 1)] = '\0';
    #undef PUTCH
    return (int)pos;
}

int snprintf(char *buf, size_t size, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int r = vsnprintf(buf, size, fmt, ap);
    va_end(ap);
    return r;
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

struct tm *localtime_r(const time_t *t, struct tm *res) {
    (void)t;
    if (res) memset(res, 0, sizeof(*res));
    return res;
}

int fegetround(void) { return 0; }
int fesetround(int r) { (void)r; return 0; }

/* IEEE-754 double math wrappers backed by jerryscript-math.c (zero FP64 insns) */
extern double acos(double x);
extern double asin(double x);
extern double atan(double x);
extern double atan2(double y, double x);
extern double ceil(double x);
extern double cos(double x);
extern double exp(double x);
extern double fabs(double x);
extern double floor(double x);
extern double fmod(double x, double y);
extern double log(double x);
extern double pow(double x, double y);
extern double sin(double x);
extern double sqrt(double x);
extern double tan(double x);
extern double cosh(double x);
extern double sinh(double x);
extern double tanh(double x);
extern double acosh(double x);
extern double asinh(double x);
extern double atanh(double x);
extern double cbrt(double x);
extern double expm1(double x);
extern double log1p(double x);
extern double log2(double x);
extern double log10(double x);
extern double scalbn(double x, int n);

double trunc(double x) {
    if (!isfinite(x)) return x;
    return (x >= 0.0) ? floor(x) : ceil(x);
}
double rint(double x) {
    double f = floor(x), d = x - f;
    if (d > 0.5) return f + 1.0;
    if (d < 0.5) return f;
    return (fmod(f, 2.0) != 0.0) ? (f + 1.0) : f;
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
long lrint(double x) { return (long)round(x); }
double modf(double x, double *iptr) {
    double i = trunc(x);
    if (iptr) *iptr = i;
    return isinf(x) ? (signbit(x) ? -0.0 : 0.0) : (x - i);
}
double ldexp(double x, int e) { return scalbn(x, e); }
double fmin(double x, double y) { return isnan(x) ? y : (isnan(y) ? x : ((x < y) ? x : y)); }
double fmax(double x, double y) { return isnan(x) ? y : (isnan(y) ? x : ((x > y) ? x : y)); }
double hypot(double x, double y) {
    x = fabs(x); y = fabs(y);
    if (isinf(x) || isinf(y)) return x + y;
    if (x == 0.0) return y;
    if (y == 0.0) return x;
    if (x < y) { double t = x; x = y; y = t; }
    double r = y / x;
    return x * sqrt(1.0 + r * r);
}
int __fpclassifyd(double x) {
    union { double d; uint64_t u; } u = { x };
    uint64_t e = (u.u >> 52) & 0x7FFULL;
    uint64_t m = u.u & 0xFFFFFFFFFFFFFULL;
    if (e == 0x7FFULL) return m ? 0 : 1;
    if (e == 0ULL) return m ? 3 : 2;
    return 4;
}
