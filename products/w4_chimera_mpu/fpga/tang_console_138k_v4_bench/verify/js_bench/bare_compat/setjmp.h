/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal RV64 lp64 (soft-float, zero FP64 D regs) setjmp.h for bare-metal MCU JS engines */
#ifndef _BARE_COMPAT_SETJMP_H_
#define _BARE_COMPAT_SETJMP_H_

#include <stdint.h>

/* Saves: ra, sp, s0..s11 = 14 x uint64_t */
typedef uint64_t jmp_buf[14];

int setjmp(jmp_buf env);
void longjmp(jmp_buf env, int val) __attribute__((noreturn));

#endif /* _BARE_COMPAT_SETJMP_H_ */
