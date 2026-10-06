/* tests/programs/prog/prog_runtime.c
 *
 * Freestanding runtime support for the programs-v1 workload corpus.
 *
 * The workload programs are compiled -ffreestanding -fno-builtin, but GCC may
 * still synthesize calls to memcpy/memset/memmove for block moves and
 * initializations it recognizes (this is allowed even under -fno-builtin).
 * The definitions below give such a call a home inside the image so nothing
 * can be pulled in from libc or libgcc.  They are compiled with
 * -fno-tree-loop-distribute-patterns so the byte loops below cannot be
 * transformed back into calls to themselves.
 *
 * The build links with -ffunction-sections + --gc-sections, so these
 * definitions are stripped from every ELF no workload actually needs one in
 * (this corpus's volatile byte loops cannot be pattern-matched into a
 * synthesized call, and tests/programs/audit/check_p0_isa.py forbids the
 * bare names).  If the audit still names memcpy/memset/memmove in a
 * workload ELF, some change has made GCC synthesize the call: keep the
 * definition that is named, and audit the workload that grew it.
 *
 * Workload bodies never call these by name: the memcpy/memmove workloads
 * implement their own byte movement under program-local names, so a change
 * to the runtime can never silently change a workload's measured behavior.
 */

#include "prog.h"

/* Packed failure status; 0 while the run is clean. */
volatile unsigned long mosaic_prog_status;

/* The three instance inputs are DEFINED by each generated workload source
 * with its own -DPROG_INPUTn initializer, so the input values are part of
 * that program's object (and ELF) exactly as the p0 corpus embeds
 * mosaic_prog_inputs per program; crt0's FROMHOST override then applies in
 * RAM before main(). */
extern volatile unsigned long mosaic_prog_inputs[3];

/* Guard regions flanking a program's data (see prog.h).  Defined once here
 * so every workload ELF carries them, volatile so the fill/verify loops
 * below cannot be forward-propagated away by the compiler. */
volatile unsigned char mosaic_guard_lo[MOSAIC_GUARD_BYTES]
    __attribute__((section(".mosaic.guard_lo")));
volatile unsigned char mosaic_guard_hi[MOSAIC_GUARD_BYTES]
    __attribute__((section(".mosaic.guard_hi")));

void *memcpy(void *dst, const void *src, unsigned long n)
{
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    unsigned long i;
    for (i = 0; i < n; i++) {
        d[i] = s[i];
    }
    return dst;
}

void *memset(void *dst, int c, unsigned long n)
{
    unsigned char *d = (unsigned char *)dst;
    unsigned long i;
    for (i = 0; i < n; i++) {
        d[i] = (unsigned char)c;
    }
    return dst;
}

void *memmove(void *dst, const void *src, unsigned long n)
{
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    unsigned long i;
    if ((unsigned long)d < (unsigned long)s) {
        for (i = 0; i < n; i++) {
            d[i] = s[i];
        }
    } else {
        for (i = n; i > 0; i--) {
            d[i - 1] = s[i - 1];
        }
    }
    return dst;
}
