/* SPDX-License-Identifier: Apache-2.0 */
/* S-Mode Canonical High-Half (`0xFFFF_FFFF_8000_0000`) Linux-RT (`PREEMPT_RT`)
 * Kernel Entry, Nested-Safe Trap Vector, Lazy VPU Context Save/Restore,
 * LR/SC Spinlocks, and U-Mode Task Launchers.
 * Strictly RV64IMACBFV LP64 (`FP64_INSNS == 0`). */

.section .text.entry
.global _s_entry
.global s_trap_entry
.global s_sbi_call
.global s_enter_umode
.global s_enter_umode_chim
.global s_lr_sc_normal
.global s_lr_trap_sc
.global s_lr_dma_sc
.global s_sc_fault_probe
.global s_vpu_save_ctx
.global s_vpu_restore_ctx
.global s_vpu_store_only_vse32
.global s_vpu_load_add_vle32
.global s_vpu_vfadd_vv
.global s_umode_vpu_code_start
.global s_umode_vpu_code_end
.global s_umode_sc_fault_start
.global s_umode_sc_fault_end
.global s_umode_ucsr_attack_start
.global s_umode_ucsr_attack_end

.extern linux_rt_main_c
.extern linux_rt_trap_c

.section .bss
.align 8
.global g_trap_entry_time
.global g_s_resume_pc
.global g_s_resume_sp
.global g_s_last_scause
.global g_s_last_stval
.global g_s_last_sepc
g_trap_entry_time: .quad 0
g_s_resume_pc:     .quad 0
g_s_resume_sp:     .quad 0
g_s_last_scause:   .quad 0
g_s_last_stval:    .quad 0
g_s_last_sepc:     .quad 0

.section .text.entry
_s_entry:
    /* Set kernel stack in canonical high-half VA and zero .bss */
    la   sp, __kern_stack_top
    csrw sscratch, zero
    mv   s0, a0               /* preserve kern_root arg from OpenSBI */

    la   t0, __kern_bss_start
    la   t1, __kern_bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    /* Install S-mode trap vector at canonical high-half VA */
    la   t0, s_trap_entry
    csrw stvec, t0

    /* Enable U-mode cycle/time/instret counter reads */
    li   t0, 7
    csrw scounteren, t0

    mv   a0, s0
    call linux_rt_main_c
3:
    wfi
    j    3b

/* ==========================================================================
 * OpenSBI ECALL Wrapper:
 *   uint64_t s_sbi_call(uint64_t eid, uint64_t a0, uint64_t a1,
 *                       uint64_t a2, uint64_t a3, uint64_t a4,
 *                       uint64_t *val_out)
 * ========================================================================== */
.section .text
.align 2
s_sbi_call:
    mv   a7, a0
    mv   a0, a1
    mv   a1, a2
    mv   a2, a3
    mv   a3, a4
    mv   a4, a5
    mv   t6, a6
    ecall
    beqz t6, 1f
    sd   a1, 0(t6)
1:
    ret

/* ==========================================================================
 * Nested-Safe S-Mode Linux-RT Trap/IRQ Vector (`stvec`):
 *   - Captures exact `rdtime` at trap entry for PREEMPT_RT latency audit.
 *   - Cleanly distinguishes traps from U-mode (`sscratch != 0`) vs nested
 *     S-mode (`sscratch == 0`), allowing nested PLIC priority preemption!
 * ========================================================================== */
.align 2
s_trap_entry:
    csrrw sp, sscratch, sp
    bnez  sp, .Ltrap_from_u
    /* Trap came from S-mode: restore kernel sp, leave sscratch=0 */
    csrrw sp, sscratch, sp
    addi sp, sp, -272
    sd   zero, 240(sp)        /* saved_user_sp = 0 (from S) */
    j    .Ltrap_save_regs

.Ltrap_from_u:
    /* Trap came from U-mode: sp = kern_sp, sscratch = user_sp */
    addi sp, sp, -272
    sd   t0,   32(sp)         /* save user t0 BEFORE clobbering! */
    csrrw t0, sscratch, zero  /* t0 = user_sp; clear sscratch=0 for nested S IRQs */
    sd   t0,  240(sp)         /* saved_user_sp */
    j    .Ltrap_save_common

.Ltrap_save_regs:
    sd   t0,   32(sp)
    j    .Ltrap_save_common

.Ltrap_save_common:
    sd   t1,   40(sp)
    /* Capture exact hardware trap-entry rdtime immediately (before 26-GPR context save!) */
    rdtime t0
    la   t1, g_trap_entry_time
    sd   t0, 0(t1)

    sd   ra,    0(sp)
    sd   gp,    8(sp)
    sd   tp,   16(sp)
    sd   t2,   48(sp)
    sd   s0,   56(sp)
    sd   s1,   64(sp)
    sd   a0,   72(sp)
    sd   a1,   80(sp)
    sd   a2,   88(sp)
    sd   a3,   96(sp)
    sd   a4,  104(sp)
    sd   a5,  112(sp)
    sd   a6,  120(sp)
    sd   a7,  128(sp)
    sd   s2,  136(sp)
    sd   s3,  144(sp)
    sd   s4,  152(sp)
    sd   s5,  160(sp)
    sd   s6,  168(sp)
    sd   s7,  176(sp)
    sd   s8,  184(sp)
    sd   s9,  192(sp)
    sd   s10, 200(sp)
    sd   s11, 208(sp)
    sd   t3,  216(sp)
    sd   t4,  224(sp)
    sd   t5,  232(sp)
    sd   t6,  248(sp)

    csrr t1, sepc
    csrr t2, sstatus
    csrr a1, scause
    csrr a2, stval
    sd   t1, 256(sp)          /* sepc */
    sd   t2, 264(sp)          /* sstatus */

    mv   a0, sp
    call linux_rt_trap_c

    /* If C handler returned non-zero in a0, abort to saved kernel resume point */
    bnez a0, .Ltrap_resume_kernel

    /* Restore sepc & sstatus */
    ld   t1, 256(sp)
    ld   t2, 264(sp)
    csrw sepc, t1
    csrw sstatus, t2

    /* Check SPP (bit 8 of restored sstatus): 0 = returning to U-mode */
    andi t3, t2, (1 << 8)
    bnez t3, .Lret_to_s

    /* Returning to U-mode: load user_sp into sscratch, then swap right before sret */
    ld   t0, 240(sp)
    addi t1, sp, 272
    csrw sscratch, t1         /* sscratch = kern_sp for next U-mode trap! */
    /* Wait: restore all GPRs, then load user_sp into sp from 240(sp) last! */
    ld   ra,    0(sp)
    ld   gp,    8(sp)
    ld   tp,   16(sp)
    ld   t0,   32(sp)
    ld   t1,   40(sp)
    ld   t2,   48(sp)
    ld   s0,   56(sp)
    ld   s1,   64(sp)
    ld   a0,   72(sp)
    ld   a1,   80(sp)
    ld   a2,   88(sp)
    ld   a3,   96(sp)
    ld   a4,  104(sp)
    ld   a5,  112(sp)
    ld   a6,  120(sp)
    ld   a7,  128(sp)
    ld   s2,  136(sp)
    ld   s3,  144(sp)
    ld   s4,  152(sp)
    ld   s5,  160(sp)
    ld   s6,  168(sp)
    ld   s7,  176(sp)
    ld   s8,  184(sp)
    ld   s9,  192(sp)
    ld   s10, 200(sp)
    ld   s11, 208(sp)
    ld   t3,  216(sp)
    ld   t4,  224(sp)
    ld   t5,  232(sp)
    ld   t6,  248(sp)
    ld   sp,  240(sp)         /* sp = user_sp; sscratch = kern_sp! */
    sret

.Lret_to_s:
    ld   ra,    0(sp)
    ld   gp,    8(sp)
    ld   tp,   16(sp)
    ld   t0,   32(sp)
    ld   t1,   40(sp)
    ld   t2,   48(sp)
    ld   s0,   56(sp)
    ld   s1,   64(sp)
    ld   a0,   72(sp)
    ld   a1,   80(sp)
    ld   a2,   88(sp)
    ld   a3,   96(sp)
    ld   a4,  104(sp)
    ld   a5,  112(sp)
    ld   a6,  120(sp)
    ld   a7,  128(sp)
    ld   s2,  136(sp)
    ld   s3,  144(sp)
    ld   s4,  152(sp)
    ld   s5,  160(sp)
    ld   s6,  168(sp)
    ld   s7,  176(sp)
    ld   s8,  184(sp)
    ld   s9,  192(sp)
    ld   s10, 200(sp)
    ld   s11, 208(sp)
    ld   t3,  216(sp)
    ld   t4,  224(sp)
    ld   t5,  232(sp)
    ld   t6,  248(sp)
    addi sp, sp, 272
    sret

.Ltrap_resume_kernel:
    /* Restore kernel resume point (g_s_resume_pc / g_s_resume_sp) */
    csrw sscratch, zero
    la   t1, g_s_resume_pc
    ld   t0, 0(t1)
    sd   zero, 0(t1)
    la   t1, g_s_resume_sp
    ld   sp, 0(t1)
    jr   t0

/* ==========================================================================
 * uint64_t s_enter_umode(uint64_t u_pc, uint64_t u_sp, uint64_t u_a0,
 *                        uint64_t u_a1, uint64_t u_a5, uint64_t u_s0)
 *
 * Enters U-mode (SPP=0, SPIE=1) at u_pc with user stack u_sp and initial regs.
 * Returns scause when U-mode exits via ECALL (8) or faults (2/12/13/15), or
 * returns 0x100 + cause if preempted and yielded back to scheduler!
 * ========================================================================== */
.align 2
s_enter_umode:
    addi sp, sp, -112
    sd   ra,    0(sp)
    sd   s0,    8(sp)
    sd   s1,   16(sp)
    sd   s2,   24(sp)
    sd   s3,   32(sp)
    sd   s4,   40(sp)
    sd   s5,   48(sp)
    sd   s6,   56(sp)
    sd   s7,   64(sp)
    sd   s8,   72(sp)
    sd   s9,   80(sp)
    sd   s10,  88(sp)
    sd   s11,  96(sp)

    la   t0, .Lumode_back
    la   t1, g_s_resume_pc
    sd   t0, 0(t1)
    la   t1, g_s_resume_sp
    sd   sp, 0(t1)

    /* Prepare sscratch = kernel sp so next U-mode trap lands cleanly on kernel stack */
    csrw sscratch, sp
    csrw sepc, a0

    /* Clear SPP (bit 8 -> U-mode), set SPIE (bit 5 -> enable S IRQs in U-mode) */
    li   t0, (1 << 8)
    csrc sstatus, t0
    li   t0, (1 << 5)
    csrs sstatus, t0

    /* Load user GPRs and user SP, then SRET */
    mv   sp, a1
    mv   a0, a2
    mv   a1, a3
    mv   s0, a5
    mv   a5, a4
    li   a4, 0
    sret

.Lumode_back:
    la   t0, g_s_last_scause
    ld   a0, 0(t0)

    ld   ra,    0(sp)
    ld   s0,    8(sp)
    ld   s1,   16(sp)
    ld   s2,   24(sp)
    ld   s3,   32(sp)
    ld   s4,   40(sp)
    ld   s5,   48(sp)
    ld   s6,   56(sp)
    ld   s7,   64(sp)
    ld   s8,   72(sp)
    ld   s9,   80(sp)
    ld   s10,  88(sp)
    ld   s11,  96(sp)
    addi sp, sp, 112
    ret

/* ==========================================================================
 * uint64_t s_enter_umode_chim(uint64_t mode, uint64_t lin_base, uint64_t lin_lim,
 *                             uint64_t helper_base, uint64_t u_pc, uint64_t u_sp,
 *                             uint64_t u_s0)
 *
 * Atomically enters U-mode Chimera-Nano v3.2 container via OpenSBI
 * SBI_EXT_CHIM_LAUNCH (0x0A000006), setting sp=u_sp, s0=u_s0, a4=0, a5=0.
 * Returns scause on U-mode ECALL (8), timer preemption, or fault!
 * ========================================================================== */
.align 2
s_enter_umode_chim:
    addi sp, sp, -112
    sd   ra,    0(sp)
    sd   s0,    8(sp)
    sd   s1,   16(sp)
    sd   s2,   24(sp)
    sd   s3,   32(sp)
    sd   s4,   40(sp)
    sd   s5,   48(sp)
    sd   s6,   56(sp)
    sd   s7,   64(sp)
    sd   s8,   72(sp)
    sd   s9,   80(sp)
    sd   s10,  88(sp)
    sd   s11,  96(sp)

    la   t0, .Lumode_back
    la   t1, g_s_resume_pc
    sd   t0, 0(t1)
    la   t1, g_s_resume_sp
    sd   sp, 0(t1)

    csrw sscratch, sp
    mv   s0, a6
    mv   sp, a5
    li   a7, 0x0A000006
    ecall
    j    .Lumode_back

/* ==========================================================================
 * LR.D / SC.D High-Half Sv39 Spinlock & M3-DMA Snoop Primitives
 * ========================================================================== */
.align 2
/* uint64_t s_lr_sc_normal(uint64_t *addr, uint64_t new_val) -> returns sc rd (0=ok) */
s_lr_sc_normal:
    lr.d t0, (a0)
    sc.d a0, a1, (a0)
    ret

/* uint64_t s_lr_trap_sc(uint64_t *addr, uint64_t new_val) -> ebreak trap clears rsv -> rd=1 */
s_lr_trap_sc:
    lr.d t0, (a0)
    ebreak
    sc.d a0, a1, (a0)
    ret

/* uint64_t s_lr_dma_sc(uint64_t *addr, uint64_t new_val, volatile uint64_t *gpio_led_va)
 * Executes lr.d, pokes GPIO LED_OUT = 0xD3 (triggers TB M3 Write-DMA to PA 0x4021_0000),
 * waits ~160 cycles without touching memory/trapping, then runs sc.d (MUST return 1!). */
s_lr_dma_sc:
    lr.d t0, (a0)
    li   t1, 0x0000FFD3       /* PWM=255 (bits[15:8]=0xFF), LED=0xD3 -> triggers TB M3 DMA! */
    sd   t1, 0(a2)
    li   t2, 80
1:
    addi t2, t2, -1
    bnez t2, 1b
    sc.d a0, a1, (a0)
    ret

/* uint64_t s_sc_fault_probe(uint64_t va)
 * Runs sc.d with NO active reservation (rsv_valid==0) to a RO/unmapped page.
 * MUST raise Store/AMO Page Fault (scause=15), NEVER silently return rd=1!
 * Returns scause if trapped, or 0xFF00 | rd if it failed to trap! */
s_sc_fault_probe:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   s0, 8(sp)
    la   t0, .Lsc_trapped
    la   t1, g_s_resume_pc
    sd   t0, 0(t1)
    la   t1, g_s_resume_sp
    sd   sp, 0(t1)

    li   t2, 0x1234
    sc.d t3, t2, (a0)         /* MUST trap scause=15! */
    /* If we reach here, [P0-CORE-SC-FAULT] failed to trap! */
    la   t1, g_s_resume_pc
    sd   zero, 0(t1)
    ori  a0, t3, 0x700
    j    .Lsc_exit
.Lsc_trapped:
    la   t0, g_s_last_scause
    ld   a0, 0(t0)
.Lsc_exit:
    ld   ra, 0(sp)
    ld   s0, 8(sp)
    addi sp, sp, 32
    ret

/* ==========================================================================
 * 128-bit VPU Context Save/Restore & Architectural VS/FS Audit Primitives
 * Raw RVV 1.0 `.word` encodings keep LP64 kernel strictly `FP64_INSNS == 0`.
 * ========================================================================== */
.align 2
/* void s_vpu_save_ctx(void *buf64) : saves v1..v4 (64B) via vse32.v */
s_vpu_save_ctx:
    .word 0xCD0272D7          /* vsetivli t0, 4, e32, m1, ta, ma */
    .word 0x020560A7          /* vse32.v v1, (a0) */
    addi a0, a0, 16
    .word 0x02056127          /* vse32.v v2, (a0) */
    addi a0, a0, 16
    .word 0x020561A7          /* vse32.v v3, (a0) */
    addi a0, a0, 16
    .word 0x02056227          /* vse32.v v4, (a0) */
    ret

/* void s_vpu_restore_ctx(const void *buf64) : restores v1..v4 via vle32.v */
s_vpu_restore_ctx:
    .word 0xCD0272D7          /* vsetivli t0, 4, e32, m1, ta, ma */
    .word 0x02056087          /* vle32.v v1, (a0) */
    addi a0, a0, 16
    .word 0x02056107          /* vle32.v v2, (a0) */
    addi a0, a0, 16
    .word 0x02056187          /* vle32.v v3, (a0) */
    addi a0, a0, 16
    .word 0x02056207          /* vle32.v v4, (a0) */
    ret

/* [P1-CORE-VS-DIRTY]: Execute ONLY vse32.v (no vsetvli/vle/ALU!) -> sstatus.VS MUST stay Clean! */
s_vpu_store_only_vse32:
    .word 0x020560A7          /* vse32.v v1, (a0) */
    ret

/* Load v1, v2 from a0/a0+16, compute v3 = v1 + v2, store v3 to a1 */
s_vpu_load_add_vle32:
    .word 0xCD0272D7          /* vsetivli t0, 4, e32, m1, ta, ma */
    .word 0x02056087          /* vle32.v v1, (a0) */
    addi a0, a0, 16
    .word 0x02056107          /* vle32.v v2, (a0) */
    .word 0x021101D7          /* vadd.vv v3, v1, v2 */
    .word 0x0205E1A7          /* vse32.v v3, (a1) */
    ret

/* [P0-CORE-VFP-FS]: Guarded vfadd.vv v4, v1, v2 (traps scause=2 when FS==Off; dirties FS when NX!=0)
 * Returns 0 on normal completion, or scause if trapped! */
s_vpu_vfadd_vv:
    addi sp, sp, -32
    sd   ra, 0(sp)
    la   t0, .Lvf_trapped
    la   t1, g_s_resume_pc
    sd   t0, 0(t1)
    la   t1, g_s_resume_sp
    sd   sp, 0(t1)

    .word 0x02111257          /* vfadd.vv v4, v1, v2 */
    .word 0x0205E227          /* vse32.v  v4, (a1) */
    la   t1, g_s_resume_pc
    sd   zero, 0(t1)
    li   a0, 0
    j    .Lvf_done
.Lvf_trapped:
    la   t0, g_s_last_scause
    ld   a0, 0(t0)
.Lvf_done:
    ld   ra, 0(sp)
    addi sp, sp, 32
    ret

/* ==========================================================================
 * Position-Independent U-Mode Payloads (copied into USER_CODE_VA = 0x10000)
 * ========================================================================== */
.align 4
/* U-mode VPU Worker: loops a1 iterations of vadd.vv on v1/v2 -> v3, stores result to (a0+32), then ecall */
s_umode_vpu_code_start:
    .word 0xCD0272D7          /* vsetivli t0, 4, e32, m1, ta, ma */
    .word 0x02056087          /* vle32.v v1, (a0)      [a0+0] */
    addi t1, a0, 16
    mv   t2, a0
    mv   a0, t1
    .word 0x02056107          /* vle32.v v2, (a0)      [a0+16] */
    mv   a0, t2
    .word 0x021101D7          /* vadd.vv v3, v1, v2 */
1:
    .word 0x023101D7          /* vadd.vv v3, v3, v2 */
    addi a1, a1, -1
    bnez a1, 1b
    addi a1, a0, 32
    .word 0x0205E1A7          /* vse32.v v3, (a1)      [a0+32] */
    ecall
s_umode_vpu_code_end:

.align 4
/* U-mode [P0-CORE-SC-FAULT] Attack: sc.d to S-only page (a0 = 0x20000, U=0) */
s_umode_sc_fault_start:
    li   t0, 0x55
    sc.d t1, t0, (a0)
    ecall
s_umode_sc_fault_end:

.align 4
/* U-mode [P2-CORE-UCSR-SANDBOX] Privilege Escalation Probes (indexed by a0 = 0..4) */
s_umode_ucsr_attack_start:
    beqz a0, .Luatk0
    addi a0, a0, -1
    beqz a0, .Luatk1
    addi a0, a0, -1
    beqz a0, .Luatk2
    addi a0, a0, -1
    beqz a0, .Luatk3
    /* Case 4: write CSR_CHIM_U_HELPER_BASE (0x806) while locked/guest */
    csrw 0x806, a1
    ecall
.Luatk0:
    csrw sstatus, zero
    ecall
.Luatk1:
    csrw satp, zero
    ecall
.Luatk2:
    csrw 0x7C0, zero
    ecall
.Luatk3:
    csrw 0x7C4, zero
    ecall
s_umode_ucsr_attack_end:
