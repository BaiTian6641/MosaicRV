/* SPDX-License-Identifier: Apache-2.0 */
/* Experiment 2 Startup, Preemptive CLINT mtime Timer ISR (saving ALL 30 GPRs +
 * mepc + mstatus), and Nested Chimera-Nano HW Guest Launcher for W1.5 v5.5. */

.section .text.init
.global _start
.global iot_launch_chimera_asm

.extern main_iot_preempt
.extern iot_mti_isr_c

.section .bss
.align 8
.global g_chim_resume_pc
.global g_chim_resume_sp
.global g_chim_last_mcause
.global g_chim_last_mtval
.global g_chim_last_mepc
g_chim_resume_pc:   .quad 0
g_chim_resume_sp:   .quad 0
g_chim_last_mcause: .quad 0
g_chim_last_mtval:  .quad 0
g_chim_last_mepc:   .quad 0

.section .text.init
_start:
    csrw mie, zero
    li   t0, 0x3A00        /* MPP=M, FS=Initial, VS=Initial, MIE=0 */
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
    /* Install unified M-mode trap handler (handles BOTH CLINT MTI IRQs & Chimera guest exits) */
    la   t0, iot_preempt_trap_handler
    csrw mtvec, t0

    li   t0, 7
    csrw mcounteren, t0

    call main_iot_preempt
5:
    csrw mie, zero
    csrrci zero, mstatus, 8
    wfi
    j    5b

/* ==========================================================================
 * Unified M-Mode Trap Handler:
 *   - mcause[63] == 1 (interrupt, e.g. CLINT MTI 0x8000000000000007):
 *       Immediately captures exact mcycle & mtime, saves ALL 30 GPRs +
 *       mepc + mstatus onto stack, invokes iot_mti_isr_c() (which launches
 *       Chimera-Nano HW atomically with MIE=0), restores CSRs & all 30 GPRs,
 *       and mrets seamlessly back to interrupted MicroPython (even mid-GC!).
 *   - mcause[63] == 0 (synchronous trap, e.g. EXC_CHIM_GUEST_RET = 27):
 *       Clears Chimera guest mode (0x7C0) & MPRV, records mcause/mtval/mepc,
 *       and resumes iot_launch_chimera_asm cleanly inside the ISR or boot!
 * ========================================================================== */
.section .text
.align 2
iot_preempt_trap_handler:
    csrw mscratch, t0
    csrr t0, mcause
    bltz t0, .Lirq_entry

    /* Synchronous trap (Chimera-Nano guest return / fault) */
    csrw 0x7C0, zero
    li   t1, (1 << 17)
    csrc mstatus, t1

    mv   a0, t0
    csrr a1, mtval
    csrr a2, mepc

    la   t1, g_chim_last_mcause
    sd   a0, 0(t1)
    la   t1, g_chim_last_mtval
    sd   a1, 0(t1)
    la   t1, g_chim_last_mepc
    sd   a2, 0(t1)

    la   t1, g_chim_resume_pc
    ld   t0, 0(t1)
    beqz t0, .Lsync_hang
    sd   zero, 0(t1)
    la   t1, g_chim_resume_sp
    ld   sp, 0(t1)
    jr   t0

.Lsync_hang:
    wfi
    j    .Lsync_hang

.Lirq_entry:
    /* Capture exact hardware mcycle & mtime immediately upon IRQ entry */
    addi sp, sp, -272
    sd   t1,   8(sp)
    sd   t2,  16(sp)
    csrr t1, mcycle
    csrr t2, time
    sd   t1, 240(sp)
    sd   t2, 248(sp)

    /* Save original t0 from mscratch and ALL remaining 27 GPRs */
    csrr t1, mscratch
    sd   t1,   0(sp)
    sd   ra,  24(sp)
    sd   gp,  32(sp)
    sd   tp,  40(sp)
    sd   t3,  48(sp)
    sd   t4,  56(sp)
    sd   t5,  64(sp)
    sd   t6,  72(sp)
    sd   s0,  80(sp)
    sd   s1,  88(sp)
    sd   s2,  96(sp)
    sd   s3, 104(sp)
    sd   s4, 112(sp)
    sd   s5, 120(sp)
    sd   s6, 128(sp)
    sd   s7, 136(sp)
    sd   s8, 144(sp)
    sd   s9, 152(sp)
    sd   s10, 160(sp)
    sd   s11, 168(sp)
    sd   a0, 176(sp)
    sd   a1, 184(sp)
    sd   a2, 192(sp)
    sd   a3, 200(sp)
    sd   a4, 208(sp)
    sd   a5, 216(sp)
    sd   a6, 224(sp)
    sd   a7, 232(sp)

    /* Save interrupted background mepc and mstatus across nested Chimera mret */
    csrr t1, mepc
    csrr t2, mstatus
    sd   t1, 256(sp)
    sd   t2, 264(sp)

    /* Invoke C ISR: iot_mti_isr_c(mcause, t_enter_cyc, t_enter_mtime) */
    mv   a0, t0
    ld   a1, 240(sp)
    ld   a2, 248(sp)
    call iot_mti_isr_c

    /* Ensure Chimera guest mode is off & restore interrupted background mepc/mstatus */
    csrw 0x7C0, zero
    ld   t1, 256(sp)
    ld   t2, 264(sp)
    csrw mepc, t1
    csrw mstatus, t2

    /* Restore ALL 30 GPRs */
    ld   ra,  24(sp)
    ld   gp,  32(sp)
    ld   tp,  40(sp)
    ld   t3,  48(sp)
    ld   t4,  56(sp)
    ld   t5,  64(sp)
    ld   t6,  72(sp)
    ld   s0,  80(sp)
    ld   s1,  88(sp)
    ld   s2,  96(sp)
    ld   s3, 104(sp)
    ld   s4, 112(sp)
    ld   s5, 120(sp)
    ld   s6, 128(sp)
    ld   s7, 136(sp)
    ld   s8, 144(sp)
    ld   s9, 152(sp)
    ld   s10, 160(sp)
    ld   s11, 168(sp)
    ld   a0, 176(sp)
    ld   a1, 184(sp)
    ld   a2, 192(sp)
    ld   a3, 200(sp)
    ld   a4, 208(sp)
    ld   a5, 216(sp)
    ld   a6, 224(sp)
    ld   a7, 232(sp)
    ld   t0,   0(sp)
    ld   t1,   8(sp)
    ld   t2,  16(sp)
    addi sp, sp, 272
    mret

/* ==========================================================================
 * uint64_t iot_launch_chimera_asm(uint64_t guest_pc, uint64_t mode_val,
 *                                 uint64_t wdt_quota, uint64_t mstatus_val,
 *                                 uint64_t *tval_out)
 * Runs atomically with mstatus.MIE = 0 (mstatus_val has MPIE=0, MPP=M).
 * ========================================================================== */
iot_launch_chimera_asm:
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
    la   t1, g_chim_resume_pc
    sd   t0, 0(t1)
    la   t1, g_chim_resume_sp
    sd   sp, 0(t1)

    csrw 0x7C6, a2        /* CHIM_WDT */
    csrw 0x7C0, a1        /* CHIM_MODE (activated atomically by mret!) */
    csrw mepc, a0
    csrw mstatus, a3      /* MPP=M, MPIE=0, FS=Initial, VS=Initial -> MIE stays 0! */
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
