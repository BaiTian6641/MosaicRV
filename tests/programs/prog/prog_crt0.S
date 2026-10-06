/* tests/programs/prog/prog_crt0.S
 *
 * Reset path for the programs-v1 workload corpus (suite programs-v1, V-074).
 *
 * Own reset path, like tests/programs/vec/crt0.S: these programs are not the
 * p01..p13 firmware corpus, they are not in tests/programs/corpus.json, and
 * they touch neither golden.json nor the p0 oracle models.  The memory map,
 * the TOHOST/FROMHOST protocol and the reset vector are the frozen p0 ones
 * (prog.h transcribes them from config/).
 *
 * Boot sequence:
 *   1. establish the stack
 *   2. install the fatal trap handler (mtvec, direct mode)
 *   3. zero every NOLOAD region, one region at a time (.bss, the signature
 *      area, the stacks) -- RAM contents out of reset are not assumed
 *   4. apply the FROMHOST override of input word 0 (frozen protocol
 *      convention: FROMHOST == 0 means "no override")
 *   5. call main(); if it returns, the run is a PASS (TOHOST == 1)
 *
 * Any trap is fatal: mosaic_prog_status = 0x80000000 | mcause, TOHOST = 2
 * (non-zero, bit 0 clear -- the frozen FAIL encoding).
 */

#include "prog.h"

    .equ PROG_STACK_SIZE,    8192
    .equ PROG_TRAPSTACK_SIZE, 2048
    .equ PROG_STACK_ALIGN,   16

/* ================================================================== */
/* .stack: the boot/program stack and the trap stack.                  */
/* ================================================================== */
    .section .stack, "aw", @nobits
    .balign PROG_STACK_ALIGN
    .globl  prog_stack_bottom
prog_stack_bottom:
    .space  PROG_STACK_SIZE, 0
    .balign PROG_STACK_ALIGN
    .globl  prog_stack_top
prog_stack_top:
    .size   prog_stack_top, 0

    .section .trapstack, "aw", @nobits
    .balign PROG_STACK_ALIGN
    .globl  prog_trapstack_bottom
prog_trapstack_bottom:
    .space  PROG_TRAPSTACK_SIZE, 0
    .balign PROG_STACK_ALIGN
    .globl  prog_trapstack_top
prog_trapstack_top:
    .size   prog_trapstack_top, 0

/* ================================================================== */
/* .text.init: the reset path and the two exit helpers.                */
/* ================================================================== */
    .section .text.init, "ax", @progbits
    .balign 4
    .globl  _start
    .type   _start, @function
_start:
    /* 1. stack */
    la      sp, prog_stack_top

    /* 2. mtvec = prog_trap_fatal, direct mode (BASE[1:0] forced to 0) */
    la      t0, prog_trap_fatal
    csrw    mtvec, t0

    /* 3. zero every NOLOAD region */
    la      a0, __bss_start
    la      a1, __bss_end
    call    zero_region

    la      a0, __signature_start
    la      a1, __signature_end
    call    zero_region

    la      a0, __stack_section_start
    la      a1, __trapstack_section_end
    call    zero_region

    /* 4. FROMHOST override of input word 0.  Zero means "no override",
     * never an input value. */
    li      t3, MOSAIC_FROMHOST
    ld      t4, 0(t3)
    beqz    t4, 5f
    la      t5, mosaic_prog_inputs
    sd      t4, 0(t5)
5:

    /* 5. run the program */
    call    main

    /* main returned without ending the run itself: report PASS.
     * The workload protocol reserves TOHOST writes for prog_fail()/traps;
     * a clean main() fall-through lands here. */
    li      a0, 0
    li      a1, 1
    call    prog_finish
    .size   _start, . - _start

/* ------------------------------------------------------------------ */
/* prog_finish(a0 = code, a1 = pass)                                   */
/*                                                                     */
/* Frozen protocol: writing a non-zero word to TOHOST ends the run.    */
/* Bit 0 is the PASS bit, bits [63:1] carry the program-defined code,  */
/* exactly like p0's tohost_finish (HTIF reads the same encoding).     */
/* ------------------------------------------------------------------ */
    .globl  prog_finish
    .type   prog_finish, @function
prog_finish:
    slli    t0, a0, 1
    or      t0, t0, a1
    li      t1, MOSAIC_TOHOST
    sd      t0, 0(t1)
1:
    j       1b
    .size   prog_finish, . - prog_finish

/* ------------------------------------------------------------------ */
/* zero_region(a0 = start, a1 = end)                                   */
/*                                                                     */
/* Zero [start, end) with 8-byte stores once the cursor is 8-byte      */
/* aligned, then a byte-at-a-time tail.  Same shape as the proven p0   */
/* helper: a NOLOAD region never depends on the linker having produced */
/* a length that is a multiple of 8.                                   */
/* ------------------------------------------------------------------ */
    .globl  zero_region
    .type   zero_region, @function
zero_region:
    beq     a0, a1, 9f

    /* byte-align the cursor first */
1:
    andi    t0, a0, 7
    beqz    t0, 3f
    sb      zero, 0(a0)
    addi    a0, a0, 1
    bne     a0, a1, 1b
    j       9f

    /* 8-byte body */
3:
    addi    t2, a1, -8
    bltu    a0, t2, 5f
    sd      zero, 0(a0)
    addi    a0, a0, 8
    j       3b

    /* tail */
5:
    bgeu    a0, a1, 9f
    sb      zero, 0(a0)
    addi    a0, a0, 1
    j       5b

9:
    ret
    .size   zero_region, . - zero_region

/* ------------------------------------------------------------------ */
/* prog_trap_fatal -- any trap ends the run with FAIL.                 */
/*                                                                     */
/* mosaic_prog_status = 0x80000000 | mcause, TOHOST = 2.               */
/* ------------------------------------------------------------------ */
    .globl  prog_trap_fatal
    .type   prog_trap_fatal, @function
prog_trap_fatal:
    csrr    t0, mcause
    li      t1, 1
    slli    t1, t1, 31
    or      t0, t0, t1
    la      t1, mosaic_prog_status
    sd      t0, 0(t1)
    li      t0, MOSAIC_TOHOST
    li      t1, 2
    sd      t1, 0(t0)
1:
    j       1b
    .size   prog_trap_fatal, . - prog_trap_fatal
