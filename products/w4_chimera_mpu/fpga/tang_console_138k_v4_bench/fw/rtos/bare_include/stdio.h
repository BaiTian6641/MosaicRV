// SPDX-License-Identifier: Apache-2.0
#ifndef BARE_STDIO_H_
#define BARE_STDIO_H_
#include <stddef.h>
#include <stdarg.h>

typedef struct { int dummy; } FILE;
extern FILE *stderr;
extern FILE *stdout;

#define SEEK_SET 0
#define SEEK_CUR 1
#define SEEK_END 2

int    printf(const char *fmt, ...);
int    fprintf(FILE *f, const char *fmt, ...);
int    snprintf(char *buf, size_t n, const char *fmt, ...);
int    vsnprintf(char *buf, size_t n, const char *fmt, va_list ap);
int    sprintf(char *buf, const char *fmt, ...);
int    puts(const char *s);
int    fflush(FILE *f);

static inline FILE  *fopen(const char *p, const char *m) { (void)p; (void)m; return (FILE *)0; }
static inline int    fclose(FILE *f) { (void)f; return 0; }
static inline int    fseek(FILE *f, long o, int w) { (void)f; (void)o; (void)w; return -1; }
static inline long   ftell(FILE *f) { (void)f; return -1; }
static inline size_t fread(void *p, size_t s, size_t n, FILE *f) { (void)p; (void)s; (void)n; (void)f; return 0; }
static inline size_t fwrite(const void *p, size_t s, size_t n, FILE *f) { (void)p; (void)s; (void)n; (void)f; return 0; }
static inline int    remove(const char *p) { (void)p; return -1; }
static inline int    rename(const char *a, const char *b) { (void)a; (void)b; return -1; }

#endif
