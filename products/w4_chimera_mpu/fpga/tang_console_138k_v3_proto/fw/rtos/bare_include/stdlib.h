// SPDX-License-Identifier: Apache-2.0
// Minimal freestanding stdlib.h shim for unmodified upstream wasm3
#ifndef BARE_STDLIB_H_
#define BARE_STDLIB_H_
#include <stddef.h>
#include <stdint.h>

void *malloc(size_t sz);
void *calloc(size_t n, size_t sz);
void *realloc(void *ptr, size_t sz);
void  free(void *ptr);
void  abort(void);

long               strtol(const char *s, char **endptr, int base);
unsigned long      strtoul(const char *s, char **endptr, int base);
long long          strtoll(const char *s, char **endptr, int base);
unsigned long long strtoull(const char *s, char **endptr, int base);
int                atoi(const char *s);
int                abs(int x);

#endif
