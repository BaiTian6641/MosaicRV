/* SPDX-License-Identifier: Apache-2.0
 * Bare-metal startup, FP/RVV activation, trap handler, and tohost exit.
 */

#include "bench_mmap.h"

    .section .text.init, "ax", @progbits
    .balign 8
    .globl _start
    .type _start, @function
_start:
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop
    la      sp, __stack_top

    /* Direct-mode trap vector */
    la      t0, _bench_trap_handler
    csrw    mtvec, t0

    /* Enable mstatus.FS=1 (0x2000) and/or mstatus.VS=1 (0x0200) when built
     * with floating-point or vector extensions. */
#if defined(__riscv_flen) && defined(__riscv_vector)
    li      t0, 0x2200
    csrs    mstatus, t0
    csrwi   fcsr, 0
#elif defined(__riscv_flen)
    li      t0, 0x2000
    csrs    mstatus, t0
    csrwi   fcsr, 0
#elif defined(__riscv_vector)
    li      t0, 0x0200
    csrs    mstatus, t0
#endif

    /* Zero .bss */
    la      a0, __bss_start
    la      a1, __bss_end
    call    _bench_zero_region

    /* Zero .signature */
    la      a0, __signature_start
    la      a1, __signature_end
    call    _bench_zero_region

    /* Zero trap, telemetry, and console length header [0x800010C0, 0x80001100) */
    li      a0, BENCH_TRAP_MCAUSE
    li      a1, BENCH_CONSOLE_BUF
    call    _bench_zero_region

    call    main

    /* Pass iff (a0 == 0 && mosaic_bench_status == 0). */
    bnez    a0, 1f
    la      t0, mosaic_bench_status
    ld      a0, 0(t0)
    bnez    a0, 1f
    li      t0, 1
    j       2f
1:
    slli    t0, a0, 1
    ori     t0, t0, 1
2:
    fence
    fence.i
    li      t1, BENCH_TOHOST
    sd      t0, 0(t1)
    fence
    fence.i
    .globl _bench_park
_bench_park:
    j       _bench_park
    .size _start, . - _start

    .balign 4
_bench_zero_region:
    bgeu    a0, a1, 2f
1:
    sd      zero, 0(a0)
    addi    a0, a0, 8
    bltu    a0, a1, 1b
2:
    ret

    .balign 4
    .globl _bench_trap_handler
    .type _bench_trap_handler, @function
_bench_trap_handler:
    csrr    t0, mcause
    li      t1, BENCH_TRAP_MCAUSE
    sd      t0, 0(t1)
    csrr    t2, mepc
    sd      t2, 8(t1)
    csrr    t2, mtval
    sd      t2, 16(t1)

    /* Mark signature word 3 with trap sentinel */
    li      t2, 0xBAD0DEAD
    slli    t2, t2, 32
    andi    t3, t0, 0xff
    or      t2, t2, t3
    li      t1, BENCH_SIGNATURE_ADDR
    sd      t2, 24(t1)

    /* Encode fail tohost = (((0x80 | (mcause & 0x7f)) << 1) | 1) */
    andi    t0, t0, 0x7f
    ori     t0, t0, 0x80
    slli    t0, t0, 1
    ori     t0, t0, 1
    fence
    fence.i
    li      t1, BENCH_TOHOST
    sd      t0, 0(t1)
    fence
    fence.i
    j       _bench_park
    .size _bench_trap_handler, . - _bench_trap_handler
