/* tests/programs/prog/prog.h
 *
 * Platform surface for the programs-v1 workload corpus
 * (docs/validation-plan.md, suite `programs-v1`, task V-074).
 *
 * Every constant below is transcribed from frozen configuration, not invented
 * here -- the same transcription rule as tests/programs/src/platform.h and
 * tests/programs/vec/vec.h:
 *
 *   - Region addresses/sizes : config/memory/p0.json          (profile p0)
 *   - Test protocol          : config/profiles/p0.json -> "test_protocol"
 *
 * The corpus is 12 bare-metal RV64IM (LP64, freestanding) workload programs x
 * 3 inputs = 36 instances.  The sources under generated/src/ are emitted by
 * `python3 tools/host_oracle.py --record --programs` and are NOT hand-edited;
 * this header and prog_crt0.S/prog_runtime.c/prog.ld are the hand-written
 * runtime they compile against.
 *
 * ---------------------------------------------------------- instance protocol
 *
 *   1. crt0 zeroes every NOLOAD region, applies the FROMHOST override of
 *      input word 0 (frozen protocol convention) and calls main().
 *   2. The program fills its two 64-byte guard regions (guard_lo 0xA5,
 *      guard_hi 0x5A), runs its workload into its result buffer counting one
 *      deterministic work unit per semantic step, folds the four signature
 *      words, re-verifies both guards byte by byte and returns.
 *   3. main() returning means PASS: crt0 writes the frozen PASS word
 *      (TOHOST == 1, bits [63:1] clear -- protocol pass code exactly 1).
 *      Any in-program mismatch calls prog_fail(), which records a packed
 *      status and ends the run with a non-zero TOHOST word whose bit 0 is
 *      clear (the frozen FAIL encoding).
 *   4. Any trap is fatal: the handler records 0x80000000 | mcause in
 *      mosaic_prog_status and ends the run with the FAIL encoding.
 *
 * The expected signatures, work counts, result bytes and guard fills are
 * derived by tools/mosaic/prog_oracle.py from the declared inputs alone --
 * nothing in a program image carries an expected result.
 */

#ifndef MOSAIC_PROG_PROG_H
#define MOSAIC_PROG_PROG_H

/* ------------------------------------------------------------------ */
/* Frozen memory map (config/memory/p0.json, profile p0)             */
/* ------------------------------------------------------------------ */
#define MOSAIC_RAM_BASE          0x80000000UL   /* 2 MiB  */
#define MOSAIC_RAM_SIZE          0x00200000UL

/* config/profiles/p0.json -> reset.reset_vector */
#define MOSAIC_RESET_VECTOR      0x80000000UL

/* ------------------------------------------------------------------ */
/* Frozen test protocol (config/profiles/p0.json -> test_protocol)    */
/* ------------------------------------------------------------------ */
#define MOSAIC_TOHOST            0x80001000UL   /* u64 in RAM; !=0 ends   */
#define MOSAIC_FROMHOST          0x80001008UL   /* u64 in RAM; input word */
#define MOSAIC_SIGNATURE_BASE    0x80000400UL   /* 4 x u64 in RAM         */
#define MOSAIC_SIGNATURE_WORDS   4
#define MOSAIC_PASS_CODE         1              /* TOHOST word for PASS   */

/* Guard regions flanking a program's data (firmware convention, mirrored by
 * the oracle and checked byte-by-byte by the consumer driver).  The two fills
 * differ so a check that reads the wrong region cannot pass by accident. */
#define MOSAIC_GUARD_BYTES       64
#define MOSAIC_GUARD_FILL_LO     0xA5
#define MOSAIC_GUARD_FILL_HI     0x5A

/* mosaic_prog_status encoding (read back by the consumer driver; 0 = clean):
 *   bit 31 clear : (check_index << 16) | (offset & 0xFFFF)
 *   bit 31 set   : 0x80000000 | mcause   (an unexpected trap)
 *
 * The three instance inputs are compiled in per ELF and overridable in word
 * 0 through FROMHOST exactly as the p0 corpus does.  Both are volatile:
 * crt0 (another translation unit) writes them before main(), so the compiler
 * must reload every read. */
#ifndef __ASSEMBLER__
extern volatile unsigned long mosaic_prog_status;
extern volatile unsigned long mosaic_prog_inputs[3];
#endif

#ifndef __ASSEMBLER__

/* ------------------------------------------------------------------ */
/* TOHOST / FROMHOST / signature accessors                            */
/* ------------------------------------------------------------------ */

static inline void mosaic_tohost_write(unsigned long value)
{
    *(volatile unsigned long *)(unsigned long)MOSAIC_TOHOST = value;
}

static inline unsigned long mosaic_input(unsigned int index)
{
    return mosaic_prog_inputs[index & 3u];
}

/* sig[i], i in [0, MOSAIC_SIGNATURE_WORDS) */
static inline void mosaic_sig_store(unsigned int index, unsigned long word)
{
    *(volatile unsigned long *)(unsigned long)
        (MOSAIC_SIGNATURE_BASE + 8UL * index) = word;
}

/* ------------------------------------------------------------------ */
/* Exit paths                                                         */
/* ------------------------------------------------------------------ */

/* Frozen FAIL encoding: non-zero TOHOST word with bit 0 clear, code in
 * bits [63:1].  Records the packed status first so the driver can name the
 * first failing check.  Does not return. */
static inline void prog_fail(unsigned long check_index, unsigned long offset)
{
    unsigned long packed = (check_index << 16) | (offset & 0xFFFFUL);
    mosaic_prog_status = packed;
    mosaic_tohost_write(2UL);          /* non-zero, bit 0 clear: FAIL */
    for (;;) {
        __asm__ volatile ("" : : : "memory");
    }
}

/* Fatal trap path is assembly (prog_crt0.S); it shares this encoding. */

/* ------------------------------------------------------------------ */
/* Guard regions                                                      */
/* ------------------------------------------------------------------ */

extern volatile unsigned char mosaic_guard_lo[MOSAIC_GUARD_BYTES];
extern volatile unsigned char mosaic_guard_hi[MOSAIC_GUARD_BYTES];

static inline void mosaic_guards_fill(void)
{
    unsigned long i;
    for (i = 0; i < MOSAIC_GUARD_BYTES; i++) {
        mosaic_guard_lo[i] = MOSAIC_GUARD_FILL_LO;
        mosaic_guard_hi[i] = MOSAIC_GUARD_FILL_HI;
    }
}

/* Byte-by-byte guard verify.  Returns -1 when both guards are intact,
 * otherwise the offset of the first differing byte in a combined guard
 * space: 0..63 for guard_lo, 64..127 for guard_hi.  This is the driver's
 * layout too, so an in-program failure index and a driver failure name the
 * same byte. */
static inline long mosaic_guards_first_bad(void)
{
    unsigned long i;
    for (i = 0; i < MOSAIC_GUARD_BYTES; i++) {
        if (mosaic_guard_lo[i] != MOSAIC_GUARD_FILL_LO) {
            return (long)i;
        }
    }
    for (i = 0; i < MOSAIC_GUARD_BYTES; i++) {
        if (mosaic_guard_hi[i] != MOSAIC_GUARD_FILL_HI) {
            return (long)(MOSAIC_GUARD_BYTES + i);
        }
    }
    return -1;
}

static inline void mosaic_guards_verify_or_fail(unsigned long check_index)
{
    long bad = mosaic_guards_first_bad();
    if (bad >= 0) {
        prog_fail(check_index, (unsigned long)bad);
    }
}

/* ------------------------------------------------------------------ */
/* Signature folds                                                    */
/*                                                                    */
/* fold0 is FNV-1a 64 (offset basis 0xcbf29ce484222325, prime                        */
/* 0x100000001b3).  fold1 is a second, structurally different fold: a     */
/* rotate-left-then-add chain seeded with the golden-ratio constant.  Both */
/* are mirrored step-for-step by tools/mosaic/prog_oracle.py; a program   */
/* result byte that the DUT got wrong cannot wash out of either fold.     */
/* ------------------------------------------------------------------ */

static inline unsigned long mosaic_rotl64(unsigned long x, unsigned r)
{
    return (x << r) | (x >> (64 - r));
}

static inline unsigned long mosaic_fnv1a(const volatile unsigned char *p,
                                         unsigned long n)
{
    unsigned long h = 0xCBF29CE484222325UL;
    unsigned long i;
    for (i = 0; i < n; i++) {
        h = (h ^ (unsigned long)p[i]) * 0x100000001B3UL;
    }
    return h;
}

static inline unsigned long mosaic_fold1(const volatile unsigned char *p,
                                         unsigned long n)
{
    unsigned long h = 0x9E3779B97F4A7C15UL;
    unsigned long i;
    for (i = 0; i < n; i++) {
        h = mosaic_rotl64(h ^ (unsigned long)p[i], 7) +
            (unsigned long)p[i] + (i + 1UL);
    }
    return h;
}

/* Deterministic per-instance element expansion, shared by the workload
 * bodies and mirrored by the oracle: splitmix64 finalizer over (seed, k).
 * Only u64 wrap arithmetic, so C and Python agree bit for bit. */
static inline unsigned long mosaic_mix(unsigned long x, unsigned long k)
{
    unsigned long z = x + k;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9UL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBUL;
    return z ^ (z >> 31);
}

#endif /* !__ASSEMBLER__ */

/* ------------------------------------------------------------------ */
/* Assembly surface (prog_crt0.S)                                     */
/* ------------------------------------------------------------------ */
#ifdef __ASSEMBLER__

/* prog_finish(a0 = code, a1 = pass): the frozen exit encoding.
 * TOHOST = (code << 1) | pass; pass == 1 with code 0 is the PASS word. */
.macro PROG_FINISH
    call    prog_finish
.endm

#endif /* __ASSEMBLER__ */

#endif /* MOSAIC_PROG_PROG_H */
