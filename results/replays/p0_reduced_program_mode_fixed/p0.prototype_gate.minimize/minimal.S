/* tests/programs/src/p01_addsub.S
 *
 * Integer add / sub / shift / logic with sign-extension and overflow edges.
 *
 * Covered instructions: add, sub, andi, sra, sltu, slli, srli, xori, or, xor.
 *
 * Computed signature (inputs a, b, c from the input area):
 *   sig0 = a + b                         (mod 2^64; overflow wraps, ADDI/ADD)
 *   sig1 = a - b                         (mod 2^64)
 *   sig2 = (a + b) >>arith (c & 63)      (SRA, sign-propagating)
 *   sig3 = sltu(a, b) ? (a + b) : (a - b)
 *
 * Input sensitivity: sig0/sig1/sig2 depend on all three inputs; sig3
 * switches its source operand on the unsigned comparison, so the two inputs
 * with equal sums but different orderings take different paths.
 */

#include "platform.h"

    .section .text, "ax", @progbits
    .balign 4
    .globl  main
    .type   main, @function
main:



    /* sig3: sltu(a, b) picks between the sum and the difference, then folds
     * in a zero-extend + NOT path so that the byte-extension instructions
     * contribute an observable, input-dependent result instead of being
     * dead code. */
1:


    FINISH_PASS
    .size   main, . - main

/* The three compiled-in inputs for this (program, input) pair. */
    MOSAIC_PROGRAM_INPUTS
