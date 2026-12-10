/* SPDX-License-Identifier: Apache-2.0 */
/* RV64IMA + Chimera-Nano Preemptive RTOS Startup, Context Switch, & Container Launcher */

.section .text.init
.global _start
.global trap_vector
.global rtos_start_first_task
.global chimera_launch_guest_asm
.global rtos_run_guarded_container_asm

/* Context frame layout on task stack (35 x 8 = 280 bytes, 16-byte aligned -> 288 bytes):
 *   0..240  : x1..x31 (31 GPRs: ra=0, sp_unused=8, gp=16, tp=24, t0=32, ..., t6=240)
 *   248     : mepc
 *   256     : mstatus
 *   264     : chim_mode (CSR 0x7C0, holds saved_mode_key in [15:8]!)
 *   272     : reserved/padding
 */
.equ CTX_SIZE, 288

_start:
    /* Disable interrupts and configure stack */
    csrw mie, zero
    li   t0, 0x1800
    csrw mstatus, t0
    la   sp, __stack_top

    /* Zero .bss */
    la   t0, __bss_start
    la   t1, __bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    /* Install preemptive trap vector */
    la   t0, trap_vector
    csrw mtvec, t0

    /* Jump to C RTOS entry */
    call rtos_main
3:
    wfi
    j    3b

/* ==========================================================================
 * Preemptive Trap / IRQ / Chimera-Nano Container Preemption Vector
 * ========================================================================== */
.align 4
trap_vector:
    /* Immediately allocate context frame and sample exact mcycle for jitter! */
    addi sp, sp, -CTX_SIZE
    sd   t0, 32(sp)
    sd   t1, 40(sp)
    csrr t0, mcycle          /* Exact entry cycle timestamp (only 3 insns from trap!) */

    /* Save remaining GPRs */
    sd   ra,   0(sp)
    sd   gp,  16(sp)
    sd   tp,  24(sp)
    sd   t2,  48(sp)
    sd   s0,  56(sp)
    sd   s1,  64(sp)
    sd   a0,  72(sp)
    sd   a1,  80(sp)
    sd   a2,  88(sp)
    sd   a3,  96(sp)
    sd   a4, 104(sp)
    sd   a5, 112(sp)
    sd   a6, 120(sp)
    sd   a7, 128(sp)
    sd   s2, 136(sp)
    sd   s3, 144(sp)
    sd   s4, 152(sp)
    sd   s5, 160(sp)
    sd   s6, 168(sp)
    sd   s7, 176(sp)
    sd   s8, 184(sp)
    sd   s9, 192(sp)
    sd   s10, 200(sp)
    sd   s11, 208(sp)
    sd   t3, 216(sp)
    sd   t4, 224(sp)
    sd   t5, 232(sp)
    sd   t6, 240(sp)

    /* Save architectural trap CSRs & Chimera saved_mode_key (CSR 0x7C0) */
    csrr t1, mepc
    sd   t1, 248(sp)
    csrr t1, mstatus
    sd   t1, 256(sp)
    csrr t1, 0x7C0
    sd   t1, 264(sp)

    /* Call C handler:
     *   uint64_t rtos_trap_handler(uint64_t cur_sp, uint64_t mcause,
     *                              uint64_t mepc, uint64_t mtval, uint64_t entry_cyc)
     */
    mv   a0, sp
    csrr a1, mcause
    csrr a2, mepc
    csrr a3, mtval
    mv   a4, t0
    call rtos_trap_handler

    /* Switch stack to next scheduled task returned in a0 */
    mv   sp, a0

    /* Restore Chimera saved_mode_key, mstatus, and mepc */
    ld   t1, 264(sp)
    /* Keep current mode_key[7:0]==0 so native mret executes, restore saved_mode_key[15:8]! */
    andi t0, t1, -256
    csrw 0x7C0, t0
    ld   t1, 256(sp)
    csrw mstatus, t1
    ld   t1, 248(sp)
    csrw mepc, t1

    /* Restore all GPRs */
    ld   ra,   0(sp)
    ld   gp,  16(sp)
    ld   tp,  24(sp)
    ld   t0,  32(sp)
    ld   t1,  40(sp)
    ld   t2,  48(sp)
    ld   s0,  56(sp)
    ld   s1,  64(sp)
    ld   a0,  72(sp)
    ld   a1,  80(sp)
    ld   a2,  88(sp)
    ld   a3,  96(sp)
    ld   a4, 104(sp)
    ld   a5, 112(sp)
    ld   a6, 120(sp)
    ld   a7, 128(sp)
    ld   s2, 136(sp)
    ld   s3, 144(sp)
    ld   s4, 152(sp)
    ld   s5, 160(sp)
    ld   s6, 168(sp)
    ld   s7, 176(sp)
    ld   s8, 184(sp)
    ld   s9, 192(sp)
    ld   s10, 200(sp)
    ld   s11, 208(sp)
    ld   t3, 216(sp)
    ld   t4, 224(sp)
    ld   t5, 232(sp)
    ld   t6, 240(sp)
    addi sp, sp, CTX_SIZE
    mret

/* ==========================================================================
 * Start first RTOS task from initial stack pointer in a0
 * ========================================================================== */
rtos_start_first_task:
    mv   sp, a0
    ld   t1, 264(sp)
    andi t0, t1, -256
    csrw 0x7C0, t0
    ld   t1, 256(sp)
    csrw mstatus, t1
    ld   t1, 248(sp)
    csrw mepc, t1
    ld   ra,   0(sp)
    ld   gp,  16(sp)
    ld   tp,  24(sp)
    ld   t0,  32(sp)
    ld   t1,  40(sp)
    ld   t2,  48(sp)
    ld   s0,  56(sp)
    ld   s1,  64(sp)
    ld   a0,  72(sp)
    ld   a1,  80(sp)
    ld   a2,  88(sp)
    ld   a3,  96(sp)
    ld   a4, 104(sp)
    ld   a5, 112(sp)
    ld   a6, 120(sp)
    ld   a7, 128(sp)
    ld   s2, 136(sp)
    ld   s3, 144(sp)
    ld   s4, 152(sp)
    ld   s5, 160(sp)
    ld   s6, 168(sp)
    ld   s7, 176(sp)
    ld   s8, 184(sp)
    ld   s9, 192(sp)
    ld   s10, 200(sp)
    ld   s11, 208(sp)
    ld   t3, 216(sp)
    ld   t4, 224(sp)
    ld   t5, 232(sp)
    ld   t6, 240(sp)
    addi sp, sp, CTX_SIZE
    mret

/* ==========================================================================
 * uint64_t chimera_launch_guest_asm(uint64_t guest_pc, uint64_t mode_val,
 *                                   uint64_t wdt_quota, uint64_t *exit_val_out)
 *
 * Atomically enters Chimera-Nano guest mode via mret with interrupts enabled
 * (so RTOS MTIME/GPIO IRQs cleanly preempt mid-Wasm-frame!), and resumes at
 * `.Lguest_exit_resume` when the guest returns (mcause=27) or traps (20..26).
 * Returns mcause in a0 and stores mtval/return value into *exit_val_out.
 * ========================================================================== */
.global chimera_guest_resume_pc
.global chimera_guest_saved_sp

chimera_launch_guest_asm:
    /* Save callee-saved registers on Task 2 stack */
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
    sd   a3, 104(sp)   /* exit_val_out pointer */

    /* Disable interrupts during handoff setup */
    csrrci zero, mstatus, 8

    /* Record resume PC & SP for trap handler on guest exit/fault */
    la   t0, .Lguest_exit_resume
    la   t1, chimera_guest_resume_pc
    sd   t0, 0(t1)
    la   t1, chimera_guest_saved_sp
    sd   sp, 0(t1)

    /* Flush C-Stack + O-Stack, configure saved_mode_key & cond_pop_op (passed in a1), WDT in a2 */
    /* Note: CSR 0x7C0 clears ibuf_valid_q; BSRAM UOC stays warm across frames & flushes on fence.i/pack switch! */
    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc, a0

    /* Set MPIE=1, MPP=M(3) so mret enables interrupts & enters Chimera-Nano guest mode! */
    li   t0, 0x1880
    csrw mstatus, t0
    mret

.Lguest_exit_resume:
    /* Trap handler redirects here with a0 = exit_mcause, a1 = exit_mtval, MIE = 1 */
    ld   a3, 104(sp)
    beqz a3, 1f
    sd   a1, 0(a3)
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

/* ==========================================================================
 * uint64_t rtos_run_guarded_container_asm(uint64_t (*fn)(uint64_t, uint64_t),
 *                                         uint64_t arg0, uint64_t arg1,
 *                                         uint64_t *wdt_killed_ticks_out)
 *
 * Runs a software Wasm interpreter or native C plugin inside Task 2 under a
 * genuine RTOS Supervisor Frame-Deadline Watchdog. If the container hangs in
 * an infinite loop (e.g. attack_dos_loop.wasm), the 1 kHz MTIME ISR unwinds
 * Task 2 cleanly to `.Lsw_wdt_abort_resume` with a0=0 and a1=elapsed_ticks!
 * ========================================================================== */
.global sw_wdt_resume_pc
.global sw_wdt_saved_sp

rtos_run_guarded_container_asm:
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
    sd   a3, 104(sp)   /* wdt_killed_ticks_out */

    /* Record unwind target for RTOS Supervisor Watchdog hard-kill */
    la   t0, .Lsw_wdt_abort_resume
    la   t1, sw_wdt_resume_pc
    sd   t0, 0(t1)
    la   t1, sw_wdt_saved_sp
    sd   sp, 0(t1)

    /* Call fn(arg0, arg1) with interrupts enabled */
    mv   t0, a0
    mv   a0, a1
    mv   a1, a2
    jalr ra, t0, 0

    /* Normal return (not killed by RTOS WDT): set *wdt_killed_ticks_out = 0 */
    li   a1, 0
.Lsw_wdt_abort_resume:
    ld   a3, 104(sp)
    beqz a3, 1f
    sd   a1, 0(a3)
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
