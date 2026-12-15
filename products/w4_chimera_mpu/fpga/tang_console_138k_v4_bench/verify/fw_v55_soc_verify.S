/* SPDX-License-Identifier: Apache-2.0 */
/* Startup, M-mode Trap Catcher, S/U Privilege Switcher, Chimera-Nano Sv39 Launcher,
 * and Unrolled Pointer-Chase Kernel for W1.5 v5.5 End-to-End MCU SoC Verification. */

.section .text.init
.global _start
.global v55_run_in_priv_asm
.global v55_launch_chimera_priv_asm
.global v55_mprv_load64_asm
.global v55_mprv_store64_asm
.global v55_m_load64_guarded_asm
.global v55_m_store64_guarded_asm
.global v55_ptr_chase_asm

.extern main_v55_soc

.section .bss
.align 8
.global g_v55_resume_pc
.global g_v55_resume_sp
.global g_v55_last_mcause
.global g_v55_last_mtval
.global g_v55_last_mepc
.global g_v55_last_ret_a1
g_v55_resume_pc:   .quad 0
g_v55_resume_sp:   .quad 0
g_v55_last_mcause: .quad 0
g_v55_last_mtval:  .quad 0
g_v55_last_mepc:   .quad 0
g_v55_last_ret_a1: .quad 0

.section .text.init
_start:
    csrw mie, zero
    li   t0, 0x3800           /* MPP=M, FS=Initial, VS=Initial, MIE=0 */
    csrw mstatus, t0
    la   sp, __stack_top

    /* Copy .data from External Flash XIP LMA to BRAM VMA */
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
    /* Zero .bss in BRAM */
    la   t0, __bss_start
    la   t1, __bss_end
3:
    bgeu t0, t1, 4f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    3b
4:
    /* Install M-mode trap handler */
    la   t0, v55_m_trap_handler
    csrw mtvec, t0

    /* Allow S/U mode to read cycle/time/instret counters */
    li   t0, 7
    csrw mcounteren, t0

    /* Run main verification suite */
    call main_v55_soc
5:
    wfi
    j    5b

/* ==========================================================================
 * Unified M-mode Trap Handler:
 *   Captures mcause, mtval, mepc, a1 (for ECALL return values / guest retval),
 *   clears CHIM_MODE & mstatus.MPRV, restores M-mode sp, and resumes at
 *   g_v55_resume_pc with a0 = mcause, a1 = mtval (or guest/ecall retval).
 * ========================================================================== */
.section .text
.align 2
v55_m_trap_handler:
    /* Preserve S/U ECALL return value in a1 into mscratch temporarily? No, use a6/a7 */
    csrw mscratch, a1
    csrr a0, mcause
    csrr a1, mtval
    csrr a2, mepc

    /* Clear Chimera guest mode and MPRV immediately */
    csrw 0x7C0, zero
    li   t0, (1 << 17)
    csrc mstatus, t0

    la   t1, g_v55_last_mcause
    sd   a0, 0(t1)
    la   t1, g_v55_last_mtval
    sd   a1, 0(t1)
    la   t1, g_v55_last_mepc
    sd   a2, 0(t1)
    csrr t2, mscratch
    la   t1, g_v55_last_ret_a1
    sd   t2, 0(t1)

    la   t1, g_v55_resume_pc
    ld   t0, 0(t1)
    beqz t0, .Lhang_trap
    sd   zero, 0(t1)
    la   t1, g_v55_resume_sp
    ld   sp, 0(t1)
    jr   t0

.Lhang_trap:
    wfi
    j    .Lhang_trap

/* ==========================================================================
 * uint64_t v55_run_in_priv_asm(uint64_t fn_va, uint64_t arg0, uint64_t arg1,
 *                              uint64_t arg2, uint64_t mstatus_val,
 *                              uint64_t *tval_out, uint64_t *ret_a1_out)
 *
 * Enters fn_va at privilege specified by mstatus_val (MPP=S or U, SUM, MXR).
 * Callee executes with (a0=arg0, a1=arg1, a2=arg2) and exits via ECALL (with
 * return value in a1) or traps with architectural mcause.
 * ========================================================================== */
v55_run_in_priv_asm:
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
    sd   a5, 104(sp)   /* tval_out */
    sd   a6, 112(sp)   /* ret_a1_out */

    la   t0, .Lpriv_resume
    la   t1, g_v55_resume_pc
    sd   t0, 0(t1)
    la   t1, g_v55_resume_sp
    sd   sp, 0(t1)

    csrw mepc, a0
    csrw mstatus, a4
    mv   a0, a1
    mv   a1, a2
    mv   a2, a3
    mret

.Lpriv_resume:
    ld   t0, 104(sp)
    beqz t0, 1f
    sd   a1, 0(t0)
1:
    ld   t0, 112(sp)
    beqz t0, 2f
    la   t1, g_v55_last_ret_a1
    ld   t2, 0(t1)
    sd   t2, 0(t0)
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

/* ==========================================================================
 * uint64_t v55_launch_chimera_priv_asm(uint64_t guest_pc, uint64_t mode_val,
 *                                      uint64_t wdt_quota, uint64_t mstatus_val,
 *                                      uint64_t *tval_out)
 * ========================================================================== */
v55_launch_chimera_priv_asm:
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
    la   t1, g_v55_resume_pc
    sd   t0, 0(t1)
    la   t1, g_v55_resume_sp
    sd   sp, 0(t1)

    csrw 0x7C6, a2     /* CHIM_WDT */
    csrw 0x7C0, a1     /* CHIM_MODE */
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

/* ==========================================================================
 * uint64_t v55_mprv_load64_asm(uint64_t va, uint64_t mstatus_mprv,
 *                              uint64_t *val_out, uint64_t *tval_out)
 * Returns 0 on success (writes *val_out), or non-zero mcause on trap.
 * ========================================================================== */
v55_mprv_load64_asm:
    addi sp, sp, -48
    sd   ra,  0(sp)
    sd   s0,  8(sp)
    sd   s1, 16(sp)
    sd   a2, 24(sp)
    sd   a3, 32(sp)

    csrr s0, mstatus
    la   t0, .Lmprv_ld_trap
    la   t1, g_v55_resume_pc
    sd   t0, 0(t1)
    la   t1, g_v55_resume_sp
    sd   sp, 0(t1)

    csrw mstatus, a1
    ld   s1, 0(a0)
    csrw mstatus, s0

    la   t1, g_v55_resume_pc
    sd   zero, 0(t1)
    ld   t0, 24(sp)
    beqz t0, 1f
    sd   s1, 0(t0)
1:
    li   a0, 0
    j    .Lmprv_ld_done

.Lmprv_ld_trap:
    csrw mstatus, s0
    ld   t0, 32(sp)
    beqz t0, .Lmprv_ld_done
    sd   a1, 0(t0)

.Lmprv_ld_done:
    ld   ra,  0(sp)
    ld   s0,  8(sp)
    ld   s1, 16(sp)
    addi sp, sp, 48
    ret

/* ==========================================================================
 * uint64_t v55_m_load64_guarded_asm(uint64_t addr, uint64_t *val_out)
 * Guarded M-mode load (catches bus DECERR/SLVERR mcause=5).
 * ========================================================================== */
v55_m_load64_guarded_asm:
    addi sp, sp, -32
    sd   ra,  0(sp)
    sd   a1,  8(sp)

    la   t0, .Lm_ld_trap
    la   t1, g_v55_resume_pc
    sd   t0, 0(t1)
    la   t1, g_v55_resume_sp
    sd   sp, 0(t1)

    ld   t2, 0(a0)
    la   t1, g_v55_resume_pc
    sd   zero, 0(t1)
    ld   t0, 8(sp)
    beqz t0, 1f
    sd   t2, 0(t0)
1:
    li   a0, 0
    j    .Lm_ld_done

.Lm_ld_trap:
    /* a0 already holds mcause */
.Lm_ld_done:
    ld   ra,  0(sp)
    addi sp, sp, 32
    ret

/* ==========================================================================
 * uint64_t v55_m_store64_guarded_asm(uint64_t addr, uint64_t val)
 * Guarded M-mode store + fence (catches bus error / STB bus err).
 * ========================================================================== */
v55_m_store64_guarded_asm:
    addi sp, sp, -16
    sd   ra, 0(sp)
    la   t0, .Lm_st_trap
    la   t1, g_v55_resume_pc
    sd   t0, 0(t1)
    la   t1, g_v55_resume_sp
    sd   sp, 0(t1)
    sd   a1, 0(a0)
    fence rw, rw
    la   t1, g_v55_resume_pc
    sd   zero, 0(t1)
    li   a0, 0
    j    .Lm_st_done
.Lm_st_trap:
.Lm_st_done:
    ld   ra, 0(sp)
    addi sp, sp, 16
    ret

/* ==========================================================================
 * Tight 8x-unrolled pointer-chase kernel placed in `.xip_s_code_page` so it
 * can be called identically in BOTH Bare M-mode AND Sv39 S-mode!
 *   a0 = head pointer, a1 = steps (multiple of 8), a2 = is_s_mode (0=ret, 1=ecall)
 * ========================================================================== */
.section .xip_s_code_page, "ax"
.align 4
.global v55_s_load64
.global v55_s_store64
.global v55_s_loop_load64
.global v55_s_exec_ok
v55_s_load64:
    ld   a1, 0(a0)
    ecall
.align 4
v55_s_store64:
    sd   a1, 0(a0)
    fence rw, rw
    li   a1, 1
    ecall
.align 4
v55_s_loop_load64:
    li   t0, 0
    mv   t1, a1
1:
    beqz t1, 2f
    ld   t2, 0(a0)
    xor  t0, t0, t2
    addi t1, t1, -1
    j    1b
2:
    mv   a1, t0
    ecall
.align 4
v55_s_exec_ok:
    li   a1, 0x55AA1234
    ecall
.align 4
v55_ptr_chase_asm:
    srli t0, a1, 3
    mv   t1, a0
    csrr t2, cycle
3:
    beqz t0, 4f
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    ld   t1, 0(t1)
    addi t0, t0, -1
    j    3b
4:
    csrr t3, cycle
    sub  a1, t3, t2
    beqz a2, 5f
    ecall
5:
    mv   a0, a1
    ret
