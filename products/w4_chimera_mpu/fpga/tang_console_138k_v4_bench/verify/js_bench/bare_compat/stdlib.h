/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_STDLIB_H_
#define _JS_BARE_STDLIB_H_

#include <stddef.h>
#include <stdint.h>

#define RAND_MAX 0x7fffffff
#define alloca(sz) __builtin_alloca(sz)

void *malloc(size_t sz);
void *calloc(size_t n, size_t sz);
void *realloc(void *ptr, size_t sz);
void  free(void *ptr);
size_t malloc_usable_size(void *ptr);
void  abort(void) __attribute__((noreturn));
void  exit(int status) __attribute__((noreturn));

int                atoi(const char *s);
long               strtol(const char *s, char **endptr, int base);
unsigned long      strtoul(const char *s, char **endptr, int base);
long long          strtoll(const char *s, char **endptr, int base);
unsigned long long strtoull(const char *s, char **endptr, int base);
double             strtod(const char *s, char **endptr);
int                abs(int x);
long               labs(long x);
long long          llabs(long long x);

int  rand(void);
void srand(unsigned int seed);
void qsort(void *base, size_t nmemb, size_t size, int (*compar)(const void *, const void *));

#endif
