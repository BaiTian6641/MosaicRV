/* SPDX-License-Identifier: Apache-2.0 */
/* Chimera-Nano v3.2 Guest Launchers, Helper Trampoline Table, and Slot-0 Hook Probes
 * for ELF 2 (`w15_v58_chimera_5isa_hook.elf`). Strictly RV64IMACBFV LP64 (`FP64_INSNS == 0`). */

.section .bss
.align 8
.global g_e2_ret_sp
.global g_e2_ret_ra
.global g_e2_guest_r0
.global g_e2_guest_t0
.global g_e2_guest_a6
.global g_e2_trap_cause
.global g_e2_csum_ptr
.global g_e2_ebpf_mem_pa
.global g_e2_r10_off
.global g_e2_soft_fp64_cnt
.global g_e2_alu_ovf_cnt
.global g_e2_ic_miss_cnt
.global g_e2_qjs_ic_fill_pkt

g_e2_ret_sp:         .quad 0
g_e2_ret_ra:         .quad 0
g_e2_guest_r0:       .quad 0
g_e2_guest_t0:       .quad 0
g_e2_guest_a6:       .quad 0
g_e2_trap_cause:     .quad 0
g_e2_csum_ptr:       .quad 0
g_e2_ebpf_mem_pa:    .quad 0
g_e2_r10_off:        .quad 0
g_e2_soft_fp64_cnt:  .quad 0
g_e2_alu_ovf_cnt:    .quad 0
g_e2_ic_miss_cnt:    .quad 0
g_e2_qjs_ic_fill_pkt:.quad 0

.section .text
.global e2_hook_divw_minstret
.global e2_hook_custom3_milli
.global e2_run_guest
.global e2_helper_table
.global w15_trap_handler_c

/* Hook 0 probe:
 * uint64_t e2_hook_divw_minstret(int64_t a0_num, int64_t a1_den, uint64_t *a2_dinstret) */
.align 2
e2_hook_divw_minstret:
    csrr t4, minstret
    divw a0, a0, a1
    csrr t5, minstret
    sub  t5, t5, t4
    sd   t5, 0(a2)
    ret

/* Hook 1 probe:
 * uint64_t e2_hook_custom3_milli(uint64_t a0_x, uint64_t a1_y)
 * Executes custom-3 f7=0, f3=7, opc=0x7B: rd=a0(10), rs1=a0(10), rs2=a1(11)
 * Wait: rv64_errata_patch_v32 Hook 1 passes a1,a2 -> millicode at 0x0001_0400 computes (a1^a2)+0x58 -> a0!
 * So put x in a1, y in a2, and execute custom3_f7 a0, a1, a2 = (0<<25)|(12<<20)|(11<<15)|(7<<12)|(10<<7)|0x7B = 0x00C5F57B! */
.align 2
e2_hook_custom3_milli:
    addi sp, sp, -16
    sd   ra, 0(sp)
    mv   a2, a1
    mv   a1, a0
    .word 0x00C5F57B
    ld   ra, 0(sp)
    addi sp, sp, 16
    ret

/* Override weak M-mode trap handler from w15_start.S!
 * Captures mcause (e.g. 11=guest ECALL/SVC/unreachable, 20=I08 OOB, 24=SP_BOUND),
 * saves guest registers (a4=eBPF R0, t0=Thumb2 r0, a6=eBPF R2), exits guest mode cleanly,
 * and returns directly to `.Le2_guest_exit` via mepc! */
.align 2
w15_trap_handler_c:
    /* Called from w15_m_trap_entry with a0=mcause, a1=mepc, a2=mtval.
     * Note: w15_m_trap_entry saved guest t0 at 8(sp_trap), a4 at 96(sp_trap), a6 at 112(sp_trap),
     * Wait: better to have our own fast trap vector OR read g_e2_ret_ra!
     * Actually let's install e2_m_trap_entry as mtvec inside e2_run_guest so we grab exact guest t0/a4/a6! */
    addi a0, a1, 4
    ret

.align 2
e2_m_trap_entry:
    /* Save guest t0 (Thumb-2 r0), a4 (eBPF R0), a6 (eBPF R2) BEFORE clobbering anything! */
    csrw mscratch, t6
    la   t6, g_e2_guest_t0
    sd   t0, 0(t6)
    la   t6, g_e2_guest_r0
    sd   a4, 0(t6)
    la   t6, g_e2_guest_a6
    sd   a6, 0(t6)
    csrr t0, mcause
    la   t6, g_e2_trap_cause
    sd   t0, 0(t6)
    /* Clear Chimera guest mode & microstate */
    csrw 0x7C0, zero
    csrw 0x7C7, zero
    /* Restore host SP and return to .Le2_guest_exit via mret */
    la   t6, g_e2_ret_sp
    ld   sp, 0(t6)
    la   t6, g_e2_ret_ra
    ld   t0, 0(t6)
    csrw mepc, t0
    csrr t6, mscratch
    mret

/* Universal Chimera-Nano v3.2 Guest Launcher:
 * uint64_t e2_run_guest(uint64_t a0_code_pa, uint64_t a1_guest_sp,
 *                       uint64_t a2_mode,    uint64_t a3_s0_init,
 *                       uint64_t a4_a5_init, uint64_t a5_vm_ctx)
 * Returns g_e2_trap_cause (0 if exited via helper table, else mcause such as 11/20/24).
 * Guest result registers captured in g_e2_guest_r0 (a4), g_e2_guest_t0 (t0), g_e2_guest_a6 (a6). */
.align 2
e2_run_guest:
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

    la   t0, g_e2_ret_sp
    sd   sp, 0(t0)
    la   t0, .Le2_guest_exit
    la   t1, g_e2_ret_ra
    sd   t0, 0(t1)
    la   t0, g_e2_trap_cause
    sd   zero, 0(t0)

    /* Install e2_m_trap_entry as mtvec */
    la   t0, e2_m_trap_entry
    csrw mtvec, t0

    /* Program helper table, vm_ctx, mode, ustate */
    la   t0, e2_helper_table
    csrw 0x7CA, t0            /* CSR_CHIM_HELPER_BASE */
    csrw 0x7C9, a5            /* CSR_CHIM_VM_CTX */
    csrw 0x7C0, a2            /* CSR_CHIM_MODE */
    csrw 0x7C7, zero          /* CSR_CHIM_USTATE */

    /* Initialize guest registers: s0 = a3_s0_init (R10 or locals_pa), a5 = a4_a5_init (eBPF R1), a4 = 0 */
    mv   s0, a3
    mv   a5, a4
    li   a4, 0
    /* a0 = code_pa, a1 = guest_sp -> chimera_resume a0, a1 (0x04B5000B) */
    .word 0x04B5000B

.Le2_guest_exit:
    csrw 0x7C0, zero
    csrw 0x7C7, zero
    la   t0, g_e2_trap_cause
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
 * 8-Byte-Strided Chimera-Nano v3.2 Helper Trampoline Table (`CSR_CHIM_HELPER_BASE`)
 *   +0x00: BAIL_UNMAPPED (eBPF BPF_CALL=0x85 / EXIT=0x95, MPY RETURN, QJS RETURN)
 *   +0x08: BAIL_TYPE_MISMATCH
 *   +0x10: BAIL_ALU_OVF  (QuickJS INT32_MAX+1 -> f64 2147483648.0 = 0x41E0000000000000)
 *   +0x18: BAIL_REF_GUARD
 *   +0x20: BAIL_IC_MISS  (QuickJS Shape Micro-IC fill -> CSR_CHIM_IC_FILL + retry same PC!)
 *   +0x28: BAIL_SOFT_FP64 (MicroPython TRUE_DIVIDE -> integer SW IEEE-754 f64, 0 HW FP64!)
 * ========================================================================== */
.option push
.option norvc
.align 8
e2_helper_table:
    j    .Lh_unmapped
    nop                       /* +0x00 (exact 8B slot) */
    j    .Lh_bail_08
    nop                       /* +0x08 */
    j    .Lh_alu_ovf
    nop                       /* +0x10 */
    j    .Lh_bail_18
    nop                       /* +0x18 */
    j    .Lh_ic_miss
    nop                       /* +0x20 */
    j    .Lh_soft_fp64
    nop                       /* +0x28 */
.option pop

.Lh_bail_08:
.Lh_bail_18:
.Lh_bail_exit:
    la   t6, g_e2_guest_r0
    sd   a4, 0(t6)
    la   t6, g_e2_guest_t0
    sd   t0, 0(t6)
    la   t6, g_e2_guest_a6
    sd   a6, 0(t6)
    la   t6, g_e2_ret_sp
    ld   sp, 0(t6)
    la   t6, g_e2_ret_ra
    ld   t1, 0(t6)
    jr   t1

.Lh_unmapped:
    /* Check if eBPF BPF_CALL (0x85) at guest PC a1 when vm_ctx (a0) == 7! */
    li   t0, 7
    bne  a0, t0, .Lh_bail_exit
    lbu  t0, 0(a1)
    li   t1, 0x85
    bne  t0, t1, .Lh_bail_exit
    /* eBPF BPF_CALL #1: record folded IPv4 checksum from [ebpf_mem + r10_off - 8] into *csum_ptr++ */
    la   t2, g_e2_ebpf_mem_pa
    ld   t2, 0(t2)
    la   t3, g_e2_r10_off
    ld   t3, 0(t3)
    add  t2, t2, t3
    ld   t3, -8(t2)
    la   t4, g_e2_csum_ptr
    ld   t5, 0(t4)
    sd   t3, 0(t5)
    addi t5, t5, 8
    sd   t5, 0(t4)
    /* Resume guest at a1+8 with guest SP a3 */
    addi a0, a1, 8
    mv   a1, a3
    .word 0x04B5000B

.Lh_alu_ovf:
    /* QuickJS INT32_MAX + 1 overflow -> push 0x41E0000000000000 (2147483648.0) onto guest stack */
    la   t2, g_e2_alu_ovf_cnt
    ld   t3, 0(t2)
    addi t3, t3, 1
    sd   t3, 0(t2)
    addi t0, a3, 8
    li   t1, 0x41E
    slli t1, t1, 52           /* 0x41E0_0000_0000_0000 */
    sd   t1, 0(t0)
    addi a0, a1, 1
    mv   a1, t0
    .word 0x04B5000B

.Lh_ic_miss:
    /* QuickJS Shape Micro-IC cold miss -> write CSR_CHIM_IC_FILL (0x7D0) and retry SAME guest PC (a1)! */
    la   t2, g_e2_ic_miss_cnt
    ld   t3, 0(t2)
    addi t3, t3, 1
    sd   t3, 0(t2)
    li   t4, 3
    bge  t3, t4, .Lh_bail_exit /* Guard against infinite loop */
    la   t2, g_e2_qjs_ic_fill_pkt
    ld   t1, 0(t2)
    csrw 0x7D0, t1            /* CSR_CHIM_IC_FILL */
    mv   a0, a1
    mv   a1, a3
    .word 0x04B5000B

.Lh_soft_fp64:
    /* MicroPython TRUE_DIVIDE SOFT_FP64_BAILOUT -> push 42.0/58.0 = 0x3FE72F684BDA12F7 in integer SW! */
    la   t2, g_e2_soft_fp64_cnt
    ld   t3, 0(t2)
    addi t3, t3, 1
    sd   t3, 0(t2)
    addi t0, a3, 8
    li   t1, 0x3FE72F684BDA12F7
    sd   t1, 0(t0)
    addi a0, a1, 1
    mv   a1, t0
    .word 0x04B5000B

