/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_STDIO_H_
#define _JS_BARE_STDIO_H_
#include_next <stdio.h>
static inline int fputc(int c, FILE *f) { (void)c; (void)f; return c; }
static inline int putchar(int c) { return c; }
static inline int fputs(const char *s, FILE *f) { (void)s; (void)f; return 0; }
#endif
