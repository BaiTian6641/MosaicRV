/* SPDX-License-Identifier: Apache-2.0 */
/* Tang Console 138K v4 Startup (Unmodified FreeRTOS-Kernel + Chimera-Nano Guest Launcher) */

.section .text.init
.global _start
.global chimera_launch_guest_asm
.global rtos_run_guarded_container_asm

.extern freertos_risc_v_trap_handler
.extern boot_trap_c
.extern rtos_main

_start:
    /* Disable interrupts and set up boot stack */
    csrw mie, zero
    li   t0, 0x3A00
    csrw mstatus, t0
    la   sp, __stack_top

    /* Zero .bss in BRAM */
    la   t0, __bss_start
    la   t1, __bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    /* Install lightweight pre-scheduler boot trap vector (handles boot illegal-insn self-tests!) */
    la   t0, boot_trap_handler
    csrw mtvec, t0

    /* Enter C firmware initialization & start FreeRTOS scheduler */
    call rtos_main
3:
    wfi
    j    3b

.align 2
boot_trap_handler:
    addi sp, sp, -128
    sd   ra,    0(sp)
    sd   t0,    8(sp)
    sd   t1,   16(sp)
    sd   t2,   24(sp)
    sd   t3,   32(sp)
    sd   t4,   40(sp)
    sd   t5,   48(sp)
    sd   t6,   56(sp)
    sd   a0,   64(sp)
    sd   a1,   72(sp)
    sd   a2,   80(sp)
    sd   a3,   88(sp)
    sd   a4,   96(sp)
    sd   a5,  104(sp)
    sd   a6,  112(sp)
    sd   a7,  120(sp)
    csrr a0, mcause
    csrr a1, mepc
    csrr a2, mtval
    call boot_trap_c
    csrw mepc, a0
    ld   ra,    0(sp)
    ld   t0,    8(sp)
    ld   t1,   16(sp)
    ld   t2,   24(sp)
    ld   t3,   32(sp)
    ld   t4,   40(sp)
    ld   t5,   48(sp)
    ld   t6,   56(sp)
    ld   a0,   64(sp)
    ld   a1,   72(sp)
    ld   a2,   80(sp)
    ld   a3,   88(sp)
    ld   a4,   96(sp)
    ld   a5,  104(sp)
    ld   a6,  112(sp)
    ld   a7,  120(sp)
    addi sp, sp, 128
    mret

/* ==========================================================================
 * uint64_t chimera_launch_guest_asm(uint64_t guest_pc, uint64_t mode_val,
 *                                   uint64_t wdt_quota, uint64_t *exit_val_out)
 *
 * Atomically enters Chimera-Nano guest mode via mret with interrupts enabled
 * (so FreeRTOS 1 kHz MTIME & GPIO IRQs cleanly preempt mid-Wasm / Thumb-2 / GBA!),
 * and resumes at `.Lguest_exit_resume` when the guest returns (mcause=27) or
 * traps (mcause=20..26). Returns mcause in a0 and stores mtval/return in *exit_val_out.
 * ========================================================================== */
.global chimera_guest_resume_pc
.global chimera_guest_saved_sp

chimera_launch_guest_asm:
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
    sd   a3, 104(sp)

    /* Disable interrupts during guest entry handoff */
    csrrci zero, mstatus, 8

    la   t0, .Lguest_exit_resume
    la   t1, chimera_guest_resume_pc
    sd   t0, 0(t1)
    la   t1, chimera_guest_saved_sp
    sd   sp, 0(t1)

    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc, a0

    /* MPIE=1, MPP=M(3), FS=Initial, VS=Initial: mret enables interrupts & Chimera-Nano guest + FP/VPU! */
    li   t0, 0x3A80
    csrw mstatus, t0
    mret

.Lguest_exit_resume:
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
 * genuine FreeRTOS Supervisor Watchdog. If the container hangs (e.g., DoS loop),
 * vApplicationTickHook() rewinds Task 2's FreeRTOS TCB cleanly to
 * `.Lsw_wdt_abort_resume` with a0=0 and a1=elapsed_ticks!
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
    sd   a3, 104(sp)

    la   t0, .Lsw_wdt_abort_resume
    la   t1, sw_wdt_resume_pc
    sd   t0, 0(t1)
    la   t1, sw_wdt_saved_sp
    sd   sp, 0(t1)

    mv   t0, a0
    mv   a0, a1
    mv   a1, a2
    jalr ra, t0, 0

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
