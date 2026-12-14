// SPDX-License-Identifier: Apache-2.0
// Minimal RV64IMAF_Zicsr_Zifencei startup + trap handler + guest launcher for W1.5-v5.1 red-team suite.
.section .text.start, "ax"
.global _start
.global redteam_trap_entry
.global redteam_launch_guest
.global redteam_resume_guest
.global redteam_npipe_lw_fadd
.global redteam_amocas_w
.global redteam_amocas_d
.global redteam_amocas_b
.global redteam_amocas_h
.global redteam_amocas_q
.global redteam_amocas_q_x0rd
.global redteam_amocas_q_x0rs2
.global redteam_launch_guest_fsoff
.global redteam_trap_insn_1
.global redteam_trap_lr_w
.global redteam_trap_lr_d
.global redteam_trap_sc_w
.global redteam_trap_sc_d
.global redteam_trap_amoadd_w
.global redteam_trap_amoadd_d
.global redteam_lrsc_seq
.global redteam_trap_sd
.global redteam_call_trapped
.global redteam_vset_change_x0x0
.global redteam_vs_off_csr
.global redteam_vs_dirty_csr
.global redteam_wrap_irq_latency

_start:
    la   sp, __stack_top
    /* Enable FPU (FS=Initial = 0x2000) & VPU (VS=Initial = 0x0200) */
    li   t0, 0x2200
    csrs mstatus, t0
    /* Clear BSS */
    la   t0, __bss_start
    la   t1, __bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    la   t0, redteam_trap_entry
    csrw mtvec, t0
    call redteam_main
3:
    j    3b

/* ==========================================================================
 * Trap Handler:
 *   Saves trap telemetry (mcause, mepc, mtval, mstatus, fflags, guest NZCV)
 *   into g_trap_info, and either:
 *     - if g_trap_resume_pc != 0 (used by host tests & guest launcher),
 *       jumps cleanly back to g_trap_resume_pc with a0 = mcause, a1 = mtval!
 * ========================================================================== */
.balign 4
redteam_trap_entry:
    /* Preserve sp & gp; capture exact CSRs BEFORE touching any FP reg or fflags! */
    csrw mscratch, t0
    la   t0, g_trap_mcause
    csrr t1, mcause
    sd   t1, 0(t0)
    la   t0, g_trap_mepc
    csrr t1, mepc
    sd   t1, 0(t0)
    la   t0, g_trap_mtval
    csrr t1, mtval
    sd   t1, 0(t0)
    la   t0, g_trap_mstatus
    csrr t1, mstatus
    sd   t1, 0(t0)
    la   t0, g_trap_nzcv
    csrr t1, 0x7D0
    sd   t1, 0(t0)
    /* Capture fflags & f4 raw bits ONLY when mstatus.FS != Off (bits [14:13] != 0)! */
    la   t0, g_trap_mstatus
    ld   t1, 0(t0)
    srli t1, t1, 13
    andi t1, t1, 3
    beqz t1, .Lskip_f4_cap
    la   t0, g_trap_fflags
    csrr t1, fflags
    sd   t1, 0(t0)
    la   t0, g_trap_f4
    fmv.x.w t1, f4
    sd   t1, 0(t0)
    j    .Ldone_fp_cap
.Lskip_f4_cap:
    la   t0, g_trap_fflags
    sd   zero, 0(t0)
.Ldone_fp_cap:
    /* Also clear external testbench MTI IRQ latch via MMIO if MTI (cause bit 63 == 1) */
    la   t0, g_trap_mcause
    ld   t1, 0(t0)
    bgez t1, 1f
    li   t0, 0x800010F0
    sd   zero, 0(t0)
1:
    la   t0, g_trap_saved_sp
    ld   sp, 0(t0)
    la   t0, g_trap_resume_pc
    ld   t1, 0(t0)
    csrr a0, mcause
    csrr a1, mtval
    /* Ensure host mode (CSR_CHIM_MODE == 0) is already active on trap; jump to resume handler */
    jr   t1

/* ==========================================================================
 * uint64_t redteam_launch_guest(uint64_t guest_pc, uint64_t mode_val,
 *                               uint64_t wdt_quota, uint64_t mpie_enable)
 * ========================================================================== */
redteam_launch_guest:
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

    csrrci zero, mstatus, 8
    la   t0, .Lguest_done
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)

    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc, a0

    /* mstatus: MPP=3(M), FS=Initial(1<<13), VS=Initial(1<<9), MPIE = a3?1:0 */
    li   t0, 0x3A00
    beqz a3, 1f
    ori  t0, t0, 0x80
1:
    csrw mstatus, t0
    mret

.Lguest_done:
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
 * uint64_t redteam_resume_guest(uint64_t resume_pc, uint64_t saved_mode_val,
 *                               uint64_t wdt_quota)
 * Resumes guest WITHOUT flushing guest registers/stack (`bits 24/25 == 0`)!
 * ========================================================================== */
redteam_resume_guest:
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

    csrrci zero, mstatus, 8
    la   t0, .Lguest_done
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)

    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc, a0
    li   t0, 0x3A00
    csrw mstatus, t0
    mret

/* ==========================================================================
 * uint64_t redteam_npipe_lw_fadd(uint64_t addr, uint32_t f4_init_bits,
 *                                uint32_t f1_bits, uint32_t f2_bits,
 *                                uint64_t *lw_pc_out)
 *
 * Sets f4=f4_init, f1=f1_bits, f2=f2_bits, fflags=0, mstatus.FS=Clean (2'b10),
 * then executes an 8-byte aligned dual-issue pair in CORE_NPIPE:
 *   Pipe-0 (older):   lw     t3, 0(a0)
 *   Pipe-1 (younger): fadd.s f4, f1, f2
 * Returns 0 if no trap (storing final f4/fflags/mstatus in g_trap_*), or
 * returns mcause if LW trapped (g_trap_* already captured at trap entry!).
 * ========================================================================== */
redteam_npipe_lw_fadd:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   s0, 8(sp)

    /* Prepare FP registers BEFORE setting FS=Clean and fflags=0 */
    fmv.w.x f4, a1
    fmv.w.x f1, a2
    fmv.w.x f2, a3
    csrw fflags, zero

    /* Set mstatus.FS = Clean (2'b10 at bits [14:13] = 0x4000, clear bit 13) */
    csrr t0, mstatus
    li   t1, ~(3 << 13)
    and  t0, t0, t1
    li   t1, (2 << 13)
    or   t0, t0, t1
    csrw mstatus, t0

    /* Arm trap return */
    la   t0, .Lnpipe_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)

    la   t0, .Lnpipe_pair_pc
    sd   t0, 0(a4)

    /* Jump into 8-byte aligned NPIPE block so I-Cache delivers both 32b words together! */
    j    .Lnpipe_pair_pc

.p2align 3
.Lnpipe_pair_pc:
    lw     t3, 0(a0)
    fadd.s f4, f1, f2
    nop
    nop
    nop
    nop

    /* No trap path: capture post-commit f4, fflags, mstatus */
    la   t0, g_trap_mstatus
    csrr t1, mstatus
    sd   t1, 0(t0)
    la   t0, g_trap_fflags
    csrr t1, fflags
    sd   t1, 0(t0)
    la   t0, g_trap_f4
    fmv.x.w t1, f4
    sd   t1, 0(t0)
    li   a0, 0
    j    .Lnpipe_ret

.Lnpipe_trapped:
    /* a0 already holds mcause from trap handler */
.Lnpipe_ret:
    ld   ra, 0(sp)
    ld   s0, 8(sp)
    addi sp, sp, 32
    ret

/* ==========================================================================
 * Zacas AMOCAS helpers (`rd=a0(10)`, `rs1=a1(11)`, `rs2=a2(12)`):
 *   uint64_t redteam_amocas_{w,d,b}(uint64_t expected, uint64_t addr, uint64_t swap, uint64_t *trapped_out)
 * ========================================================================== */
redteam_amocas_w:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a3, 8(sp)
    sd   zero, 0(a3)
    la   t0, .Lamo_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* amocas.w a0, a2, (a1) -> f5=00101, rs2=12, rs1=11, f3=010, rd=10, opc=0x2F */
    .word 0x28C5A52F
    j    .Lamo_ok

redteam_amocas_d:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a3, 8(sp)
    sd   zero, 0(a3)
    la   t0, .Lamo_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* amocas.d a0, a2, (a1) -> f3=011 */
    .word 0x28C5B52F
    j    .Lamo_ok

redteam_amocas_b:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a3, 8(sp)
    sd   zero, 0(a3)
    la   t0, .Lamo_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* amocas.b a0, a2, (a1) -> f3=000 */
    .word 0x28C5852F
    j    .Lamo_ok

.Lamo_trapped:
    ld   t0, 8(sp)
    sd   a0, 0(t0)
    li   a0, -1
.Lamo_ok:
    ld   ra, 0(sp)
    addi sp, sp, 32
    ret

/* ==========================================================================
 * [A0-P1-01] Launch Guest with mstatus.FS=0 & VS=0 (Live ICG Wake Proof!)
 * ========================================================================== */
redteam_launch_guest_fsoff:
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
    csrrci zero, mstatus, 8
    la   t0, .Lguest_fsoff_done
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc, a0
    /* MPP=3(M), FS=0(Off), VS=0(Off), MPIE=0 */
    li   t0, 0x1800
    csrw mstatus, t0
    mret
.Lguest_fsoff_done:
    /* Re-enable FS=Initial, VS=Initial for host */
    li   t0, 0x2200
    csrs mstatus, t0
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
 * [A0-P0-04 / A0-P2-03] AMOCAS.H, AMOCAS.Q, LR/SC/AMO Misalignment & Precision
 * ========================================================================== */
redteam_amocas_h:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a3, 8(sp)
    sd   zero, 0(a3)
    la   t0, .Lamo_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    .word 0x28C5952F
    j    .Lamo_ok

/* uint64_t redteam_amocas_q(uint64_t exp_lo, uint64_t exp_hi, uint64_t sw_lo, uint64_t sw_hi,
 *                           uint64_t addr, uint64_t *hi_out, uint64_t *trapped_out)
 * a0=exp_lo, a1=exp_hi, a2=sw_lo, a3=sw_hi, a4=addr, a5=hi_out, a6=trapped_out */
redteam_amocas_q:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a5, 8(sp)
    sd   a6, 16(sp)
    sd   zero, 0(a6)
    la   t0, .Lcasq_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* amocas.q a0(10), a2(12), (a4(14)) */
    .word 0x28C7452F
    ld   t0, 8(sp)
    sd   a1, 0(t0)
    j    .Lcasq_ok
.Lcasq_trapped:
    ld   t0, 16(sp)
    sd   a0, 0(t0)
    li   a0, -1
.Lcasq_ok:
    ld   ra, 0(sp)
    addi sp, sp, 32
    ret

/* uint64_t redteam_amocas_q_x0rd(uint64_t sw_lo, uint64_t sw_hi, uint64_t addr, uint64_t *trapped_out) */
redteam_amocas_q_x0rd:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a3, 16(sp)
    sd   zero, 0(a3)
    mv   a4, a2
    mv   a3, a1
    mv   a2, a0
    la   t0, .Lcasq_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* amocas.q x0(0), a2(12), (a4(14)) -> must NOT clobber ra(x1)! */
    .word 0x28C7402F
    li   a0, 0
    j    .Lcasq_ok

/* uint64_t redteam_amocas_q_x0rs2(uint64_t exp_lo, uint64_t exp_hi, uint64_t addr, uint64_t *hi_out, uint64_t *trapped_out) */
redteam_amocas_q_x0rs2:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a3, 8(sp)
    sd   a4, 16(sp)
    sd   zero, 0(a4)
    mv   a4, a2
    la   t0, .Lcasq_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* amocas.q a0(10), x0(0), (a4(14)) */
    .word 0x2807452F
    ld   t0, 8(sp)
    sd   a1, 0(t0)
    j    .Lcasq_ok

/* Misalignment trap helpers: return 0 if no trap, else mcause; keep sentinel in t3 to check no rd clobber */
redteam_trap_lr_w:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    la   t0, .Lmis_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    li   t3, 0x55AA55AA
    lr.w t3, (a0)
    li   a0, 0
    j    .Lmis_done

redteam_trap_lr_d:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    la   t0, .Lmis_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    li   t3, 0x55AA55AA
    lr.d t3, (a0)
    li   a0, 0
    j    .Lmis_done

redteam_trap_sc_w:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    la   t0, .Lmis_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    li   t3, 0x55AA55AA
    li   t4, 0x12345678
    sc.w t3, t4, (a0)
    li   a0, 0
    j    .Lmis_done

redteam_trap_sc_d:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    la   t0, .Lmis_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    li   t3, 0x55AA55AA
    li   t4, 0x12345678
    sc.d t3, t4, (a0)
    li   a0, 0
    j    .Lmis_done

redteam_trap_amoadd_w:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    la   t0, .Lmis_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    li   t3, 0x55AA55AA
    li   t4, 1
    amoadd.w t3, t4, (a0)
    li   a0, 0
    j    .Lmis_done

redteam_trap_amoadd_d:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    la   t0, .Lmis_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    li   t3, 0x55AA55AA
    li   t4, 1
    amoadd.d t3, t4, (a0)
    li   a0, 0
    j    .Lmis_done

.Lmis_trapped:
    /* a0 = mcause */
.Lmis_done:
    ld   t0, 8(sp)
    beqz t0, 1f
    sd   t3, 0(t0)
1:
    ld   ra, 0(sp)
    addi sp, sp, 32
    ret

/* uint64_t redteam_lrsc_seq(uint64_t lr_addr, uint64_t sc_addr, uint64_t mode, uint64_t sw_addr)
 * mode: 0=lr.w->sc.w, 1=lr.d->sc.w, 2=lr.w->sc.d, 3=lr.w->sw(sw_addr)->sc.w */
redteam_lrsc_seq:
    li   t4, 0x33445566
    beq  a2, zero, .Lseq_ww
    li   t0, 1
    beq  a2, t0, .Lseq_dw
    li   t0, 2
    beq  a2, t0, .Lseq_wd
    /* mode 3: lr.w -> sw -> sc.w */
    lr.w t1, (a0)
    sw   t4, 0(a3)
    sc.w a0, t4, (a1)
    ret
.Lseq_ww:
    lr.w t1, (a0)
    sc.w a0, t4, (a1)
    ret
.Lseq_dw:
    lr.d t1, (a0)
    sc.w a0, t4, (a1)
    ret
.Lseq_wd:
    lr.w t1, (a0)
    sc.d a0, t4, (a1)
    ret

/* uint64_t redteam_trap_sd(uint64_t addr, uint64_t val): returns 0 or mcause */
redteam_trap_sd:
    addi sp, sp, -16
    sd   ra, 0(sp)
    la   t0, .Lsd_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    sd   a1, 0(a0)
    fence
    li   a0, 0
.Lsd_trapped:
    ld   ra, 0(sp)
    addi sp, sp, 16
    ret

/* uint64_t redteam_call_trapped(uint64_t fn_pc, uint64_t *cause_out): calls fn_pc; returns fn a0 or -1 on trap */
redteam_call_trapped:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   a1, 8(sp)
    sd   zero, 0(a1)
    la   t0, .Lcall_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    jalr ra, a0, 0
    j    .Lcall_ok
.Lcall_trapped:
    ld   t0, 8(sp)
    sd   a0, 0(t0)
    li   a0, -1
.Lcall_ok:
    ld   ra, 0(sp)
    addi sp, sp, 32
    ret

/* Execute a single dynamic 32-bit instruction placed at RAM buf `a0` with `a0=arg` -> returns 0 or mcause */
redteam_trap_insn_1:
    addi sp, sp, -16
    sd   ra, 0(sp)
    la   t0, .Linsn_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    mv   t2, a0
    mv   a0, a1
    jalr ra, t2, 0
    li   a0, 0
.Linsn_trapped:
    ld   ra, 0(sp)
    addi sp, sp, 16
    ret

/* [A0-P1-06] vsetvli t0, x0, e32, m1 -> vsetvli x0, x0, e16, m1 -> store {vtype, vl} */
redteam_vset_change_x0x0:
    /* vsetvli t0, x0, e32, m1 */
    .word 0x010072D7
    /* vsetvli x0, x0, e16, m1 -> VLMAX changes 4->8 -> MUST set vill=1, vl=0! */
    .word 0x00807057
    csrr t1, 0xC21 /* vtype */
    csrr t2, 0xC20 /* vl */
    sd   t1, 0(a0)
    sd   t2, 8(a0)
    ret

/* [A0-P2-03] Access vstart(0)/vxsat(1)/vl(2) with mstatus.VS=Off -> returns mcause (must be 2!) */
redteam_vs_off_csr:
    addi sp, sp, -16
    sd   ra, 0(sp)
    la   t0, .Lvs_trapped
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* Clear mstatus.VS (bits [10:9] = 0x600) */
    li   t0, 0x600
    csrc mstatus, t0
    beq  a0, zero, .Lvs_vstart
    li   t0, 1
    beq  a0, t0, .Lvs_vxsat
    csrr t1, 0xC20 /* vl */
    j    .Lvs_notrap
.Lvs_vstart:
    csrr t1, 0x008 /* vstart */
    j    .Lvs_notrap
.Lvs_vxsat:
    csrr t1, 0x009 /* vxsat */
.Lvs_notrap:
    li   a0, 0
.Lvs_trapped:
    /* Restore mstatus.VS = Initial */
    li   t0, 0x200
    csrs mstatus, t0
    ld   ra, 0(sp)
    addi sp, sp, 16
    ret

/* [A0-P2-03] Set mstatus.VS=Clean(2'b10), write vstart(a0==0) or vxsat(a0==1), return post-write VS bits */
redteam_vs_dirty_csr:
    li   t0, 0x600
    csrc mstatus, t0
    li   t0, 0x400 /* VS=Clean (2'b10 << 9) */
    csrs mstatus, t0
    beq  a0, zero, 1f
    csrw 0x009, a1
    j    2f
1:
    csrw 0x008, a1
2:
    csrr a0, mstatus
    srli a0, a0, 9
    andi a0, a0, 3
    ret

/* [A0-P3-01] Immediately after guest flush triggers wrap scrub, arm MTI in 5 cyc, enable MIE, measure latency! */
redteam_wrap_irq_latency:
    addi sp, sp, -32
    sd   ra, 0(sp)
    sd   s0, 8(sp)
    la   t0, .Lwrap_isr
    la   t1, g_trap_resume_pc
    sd   t0, 0(t1)
    la   t1, g_trap_saved_sp
    sd   sp, 0(t1)
    /* Arm MTI in 5 cycles & read cyc_start */
    li   t0, 0x800010E8
    li   t1, 5
    sd   t1, 0(t0)
    li   t0, 0x80001080
    ld   s0, 0(t0)
    /* Enable MTIE + MIE */
    li   t0, 0x80
    csrw mie, t0
    csrsi mstatus, 8
    /* Spin until MTI fires */
1:
    j    1b
.Lwrap_isr:
    csrrci zero, mstatus, 8
    csrw mie, zero
    li   t0, 0x80001080
    ld   a0, 0(t0)
    sub  a0, a0, s0
    ld   s0, 8(sp)
    ld   ra, 0(sp)
    addi sp, sp, 32
    ret
