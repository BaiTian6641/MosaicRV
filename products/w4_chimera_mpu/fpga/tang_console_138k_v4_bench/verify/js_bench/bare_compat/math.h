/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_MATH_H_
#define _JS_BARE_MATH_H_

#include_next <math.h>
#include <stdint.h>

double round(double x);
double trunc(double x);
long   lrint(double x);
double fmin(double x, double y);
double fmax(double x, double y);
double hypot(double x, double y);
double modf(double x, double *iptr);

static inline int signbit(double x) {
    union { double d; uint64_t u; } v;
    v.d = x;
    return (int)(v.u >> 63);
}

#ifndef isfinite
static inline int isfinite(double x) {
    union { double d; uint64_t u; } v;
    v.d = x;
    return ((v.u >> 52) & 0x7FFULL) != 0x7FFULL;
}
#endif
#ifndef isinf
static inline int isinf(double x) {
    union { double d; uint64_t u; } v;
    v.d = x;
    return (((v.u >> 52) & 0x7FFULL) == 0x7FFULL) && ((v.u & 0xFFFFFFFFFFFFFULL) == 0ULL);
}
#endif
#ifndef isnan
static inline int isnan(double x) {
    return x != x;
}
#endif

#endif
