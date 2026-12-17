/* SPDX-License-Identifier: Apache-2.0 */
/* Startup, M-mode Trap Handler, S-mode Function Trampoline, and Chimera-Nano
 * M-mode (Bare) / S-mode (Sv39) Launcher for W1.5 v5.5 WCET/GC Benchmark. */

.section .text.init
.global _start
.global bench_run_smode_fn_asm
.global bench_launch_chimera_asm

.extern main_v55_wcet_chimera

.section .bss
.align 8
.global g_bench_resume_pc
.global g_bench_resume_sp
.global g_bench_last_mcause
.global g_bench_last_mtval
.global g_bench_last_mepc
.global g_bench_last_ret_a1
g_bench_resume_pc:   .quad 0
g_bench_resume_sp:   .quad 0
g_bench_last_mcause: .quad 0
g_bench_last_mtval:  .quad 0
g_bench_last_mepc:   .quad 0
g_bench_last_ret_a1: .quad 0

.section .text.init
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
    la   t0, bench_m_trap_handler
    csrw mtvec, t0

    li   t0, 7
    csrw mcounteren, t0

    call main_v55_wcet_chimera
5:
    wfi
    j    5b

.section .text
.align 2
bench_m_trap_handler:
    csrw mscratch, a1
    csrr a0, mcause
    csrr a1, mtval
    csrr a2, mepc

    csrw 0x7C0, zero
    li   t0, (1 << 17)
    csrc mstatus, t0

    la   t1, g_bench_last_mcause
    sd   a0, 0(t1)
    la   t1, g_bench_last_mtval
    sd   a1, 0(t1)
    la   t1, g_bench_last_mepc
    sd   a2, 0(t1)
    csrr t2, mscratch
    la   t1, g_bench_last_ret_a1
    sd   t2, 0(t1)

    la   t1, g_bench_resume_pc
    ld   t0, 0(t1)
    beqz t0, .Lbench_hang
    sd   zero, 0(t1)
    la   t1, g_bench_resume_sp
    ld   sp, 0(t1)
    jr   t0

.Lbench_hang:
    wfi
    j    .Lbench_hang

.align 2
.Lsmode_trampoline:
    la   sp, __smode_stack_top
    mv   t0, a0
    mv   a0, a1
    jalr ra, t0, 0
    mv   a1, a0
    ecall
    j    .Lsmode_trampoline

bench_run_smode_fn_asm:
    addi sp, sp, -128
    sd   ra,   0(sp)
    sd   s0,   8(sp)
    sd   s1,  16(sp)
    sd   s2,  24(sp)
    sd   s3,  32(sp)
    sd   s4,  40(sp)
    sd   s5,  48(sp)
    sd   s6,  56(sp)
    sd   s7,  64(sp)
    sd   s8,  72(sp)
    sd   s9,  80(sp)
    sd   s10, 88(sp)
    sd   s11, 96(sp)
    sd   a2, 104(sp)
    sd   a3, 112(sp)

    la   t0, .Lsmode_resume
    la   t1, g_bench_resume_pc
    sd   t0, 0(t1)
    la   t1, g_bench_resume_sp
    sd   sp, 0(t1)

    la   t0, .Lsmode_trampoline
    csrw mepc, t0
    li   t0, 0x2A00
    csrw mstatus, t0
    mret

.Lsmode_resume:
    ld   t0, 104(sp)
    beqz t0, 1f
    la   t1, g_bench_last_ret_a1
    ld   t2, 0(t1)
    sd   t2, 0(t0)
1:
    ld   t0, 112(sp)
    beqz t0, 2f
    sd   a1, 0(t0)
2:
    ld   ra,   0(sp)
    ld   s0,   8(sp)
    ld   s1,  16(sp)
    ld   s2,  24(sp)
    ld   s3,  32(sp)
    ld   s4,  40(sp)
    ld   s5,  48(sp)
    ld   s6,  56(sp)
    ld   s7,  64(sp)
    ld   s8,  72(sp)
    ld   s9,  80(sp)
    ld   s10, 88(sp)
    ld   s11, 96(sp)
    addi sp, sp, 128
    ret

bench_launch_chimera_asm:
    addi sp, sp, -112
    sd   ra,   0(sp)
    sd   s0,   8(sp)
    sd   s1,  16(sp)
    sd   s2,  24(sp)
    sd   s3,  32(sp)
    sd   s4,  40(sp)
    sd   s5,  48(sp)
    sd   s6,  56(sp)
    sd   s7,  64(sp)
    sd   s8,  72(sp)
    sd   s9,  80(sp)
    sd   s10, 88(sp)
    sd   s11, 96(sp)
    sd   a4, 104(sp)

    la   t0, .Lchim_resume
    la   t1, g_bench_resume_pc
    sd   t0, 0(t1)
    la   t1, g_bench_resume_sp
    sd   sp, 0(t1)

    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc, a0
    csrw mstatus, a3
    mret

.Lchim_resume:
    ld   t0, 104(sp)
    beqz t0, 1f
    sd   a1, 0(t0)
1:
    ld   ra,   0(sp)
    ld   s0,   8(sp)
    ld   s1,  16(sp)
    ld   s2,  24(sp)
    ld   s3,  32(sp)
    ld   s4,  40(sp)
    ld   s5,  48(sp)
    ld   s6,  56(sp)
    ld   s7,  64(sp)
    ld   s8,  72(sp)
    ld   s9,  80(sp)
    ld   s10, 88(sp)
    ld   s11, 96(sp)
    addi sp, sp, 112
    ret
