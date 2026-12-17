/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_STRING_H_
#define _JS_BARE_STRING_H_
#include_next <string.h>
void *memchr(const void *s, int c, size_t n);
char *strrchr(const char *s, int c);
#endif
