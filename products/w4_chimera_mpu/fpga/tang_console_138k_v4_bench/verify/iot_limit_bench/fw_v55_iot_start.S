/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal Bare-Metal M-mode Startup & Trap Handler for Experiment 1 IoT Benchmarks */

.section .text.init
.global _start
.extern main_iot_exp1

_start:
    csrw mie, zero
    li   t0, 0x3800
    csrw mstatus, t0
    la   sp, __stack_top

    /* Copy .data from Flash XIP LMA to DDR3 VMA */
    la   t0, __data_lma
    la   t1, __data_start
    la   t2, __data_end
1:
    bgeu t1, t2, 2f
    ld   t3, 0(t0)
    sd   t3, 0(t1)
    addi t0, t0, 8
    addi t1, t1, 8
    j    1b
2:
    /* Zero .bss */
    la   t0, __bss_start
    la   t1, __bss_end
3:
    bgeu t0, t1, 4f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    3b
4:
    la   t0, .Lexp1_trap
    csrw mtvec, t0

    li   t0, 7
    csrw mcounteren, t0

    call main_iot_exp1
5:
    wfi
    j    5b

.align 2
.Lexp1_trap:
    csrw 0x7C0, zero
    wfi
    j    .Lexp1_trap
