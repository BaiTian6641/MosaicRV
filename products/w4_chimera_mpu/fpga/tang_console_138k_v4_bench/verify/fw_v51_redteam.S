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
    la   t0, g_trap_fflags
    csrr t1, fflags
    sd   t1, 0(t0)
    la   t0, g_trap_nzcv
    csrr t1, 0x7D0
    sd   t1, 0(t0)
    /* Capture f4 raw bits via fmv.x.w (does NOT modify mstatus.FS or fflags!) */
    la   t0, g_trap_f4
    fmv.x.w t1, f4
    sd   t1, 0(t0)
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
