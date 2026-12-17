/* SPDX-License-Identifier: Apache-2.0 */
#ifndef _JS_BARE_FENV_H_
#define _JS_BARE_FENV_H_
#define FE_TONEAREST  0
#define FE_DOWNWARD   1
#define FE_UPWARD     2
#define FE_TOWARDZERO 3
static inline int fegetround(void) { return FE_TONEAREST; }
static inline int fesetround(int mode) { (void)mode; return 0; }
#endif
