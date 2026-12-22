/* SPDX-License-Identifier: Apache-2.0 */
/* Minimal M-mode startup + guest U-mode trampoline for W4 v3.1 VCU1525 silicon */
.section .text.init, "ax"
.globl _start
.globl run_guest_umode_asm
.globl _guest_trap_entry
.globl write_tohost_and_halt

_start:
    /* Open full PMP (NAPOT all 64-bit PA) + enable FP (FS=3) + Vec (VS=3) */
    li    t0, -1
    srli  t0, t0, 2
    csrw  pmpaddr0, t0
    li    t0, 0x1F
    csrw  pmpcfg0, t0

    li    t0, (3 << 13) | (3 << 9)
    csrw  mstatus, t0
    li    t0, 0x7
    csrw  mcounteren, t0
    csrw  fcsr, zero
    csrw  mie, zero

    /* Clear BSS */
    la    t0, __bss_start
    la    t1, __bss_end
1:  bgeu  t0, t1, 2f
    sd    zero, 0(t0)
    addi  t0, t0, 8
    j     1b
2:
    la    sp, _stack_top
    call  main

    /* Fallback halt if main returns */
    li    a0, 1
    j     write_tohost_and_halt

/* void write_tohost_and_halt(uint64_t code) */
write_tohost_and_halt:
    fence
    la    t0, tohost
    sd    a0, 0(t0)
    .word 0x0022A00F    /* cbo.flush (t0=x5) */
    fence
3:  wfi
    j     3b

/*
 * void run_guest_umode_asm(guest_ctx_t *ctx)
 *
 * guest_ctx_t layout (all uint64_t, 8-byte offsets):
 *   +0x00: guest_pc
 *   +0x08: scfg_chimera (written right before MRET)
 *   +0x10: use_ext_e    (bit 0: seed/dump e0..e7 via f16..f23)
 *   +0x18: cyc_start
 *   +0x20: cyc_end
 *   +0x28: ins_start
 *   +0x30: ins_end
 *   +0x38: stat_start   (CSR 0xDC0)
 *   +0x40: stat_end     (CSR 0xDC0)
 *   +0x48: mcause
 *   +0x50: mepc
 *   +0x58: mtval
 *   +0x60..+0x98: seed_e[0..7]  (8 x 8B)
 *   +0xA0..+0xD8: dump_e[0..7]  (8 x 8B)
 *   +0xE0..+0x1D8: gpr[0..31]   (in/out for guest x1..x31)
 */
.section .text
.align 4
run_guest_umode_asm:
    addi  sp, sp, -128
    sd    ra,   0(sp)
    sd    s0,   8(sp)
    sd    s1,  16(sp)
    sd    s2,  24(sp)
    sd    s3,  32(sp)
    sd    s4,  40(sp)
    sd    s5,  48(sp)
    sd    s6,  56(sp)
    sd    s7,  64(sp)
    sd    s8,  72(sp)
    sd    s9,  80(sp)
    sd    s10, 88(sp)
    sd    s11, 96(sp)
    sd    gp, 104(sp)
    sd    tp, 112(sp)
    sd    a0, 120(sp)   /* ctx ptr */

    /* Save host sp in mscratch */
    csrw  mscratch, sp

    /* Set mtvec = _guest_trap_entry */
    la    t0, _guest_trap_entry
    csrw  mtvec, t0

    /* Write SCFG_CHIMERA (0x5C0) */
    ld    t0, 0x08(a0)
    csrw  0x5C0, t0
    fence

    /* Optionally seed e0..e7 via fld f16..f23 */
    ld    t0, 0x10(a0)
    andi  t0, t0, 1
    beqz  t0, 10f
    fld   f16, 0x60(a0)
    fld   f17, 0x68(a0)
    fld   f18, 0x70(a0)
    fld   f19, 0x78(a0)
    fld   f20, 0x80(a0)
    fld   f21, 0x88(a0)
    fld   f22, 0x90(a0)
    fld   f23, 0x98(a0)
    fence
10:
    /* Set mepc = ctx->guest_pc and mstatus = FS=3|VS=3 (MPP=0 -> U-mode) */
    ld    t0, 0x00(a0)
    csrw  mepc, t0
    li    t0, (3 << 13) | (3 << 9)
    csrw  mstatus, t0

    /* Move ctx pointer to t6 (x31) temporarily while loading guest GPRs */
    mv    t6, a0
    /* Load guest GPRs x2, x5..x27 */
    ld    x2,  (0xE0 +  2*8)(t6)
    ld    x5,  (0xE0 +  5*8)(t6)
    ld    x6,  (0xE0 +  6*8)(t6)
    ld    x7,  (0xE0 +  7*8)(t6)
    ld    x8,  (0xE0 +  8*8)(t6)
    ld    x9,  (0xE0 +  9*8)(t6)
    ld    x10, (0xE0 + 10*8)(t6)
    ld    x11, (0xE0 + 11*8)(t6)
    ld    x12, (0xE0 + 12*8)(t6)
    ld    x13, (0xE0 + 13*8)(t6)
    ld    x14, (0xE0 + 14*8)(t6)
    ld    x15, (0xE0 + 15*8)(t6)
    ld    x16, (0xE0 + 16*8)(t6)
    ld    x17, (0xE0 + 17*8)(t6)
    ld    x18, (0xE0 + 18*8)(t6)
    ld    x19, (0xE0 + 19*8)(t6)
    ld    x20, (0xE0 + 20*8)(t6)
    ld    x21, (0xE0 + 21*8)(t6)
    ld    x22, (0xE0 + 22*8)(t6)
    ld    x23, (0xE0 + 23*8)(t6)
    ld    x24, (0xE0 + 24*8)(t6)
    ld    x25, (0xE0 + 25*8)(t6)
    ld    x26, (0xE0 + 26*8)(t6)
    ld    x27, (0xE0 + 27*8)(t6)

    /* Snapshot start counters right before MRET */
    csrr  t3, mcycle
    sd    t3, 0x18(t6)
    csrr  t3, minstret
    sd    t3, 0x28(t6)
    csrr  t3, 0xDC0
    sd    t3, 0x38(t6)

    /* Clear t3..t6 before guest entry */
    li    t3, 0
    li    t4, 0
    li    t5, 0
    li    t6, 0
    mret

.align 4
_guest_trap_entry:
    /* Immediately swap t6 with mscratch? Use t5/t6 to fetch host sp -> ctx */
    csrr  t5, mscratch
    ld    t6, 120(t5)   /* ctx ptr */

    /* Snapshot end counters FIRST */
    csrr  t4, mcycle
    sd    t4, 0x20(t6)
    csrr  t4, minstret
    sd    t4, 0x30(t6)
    csrr  t4, 0xDC0
    sd    t4, 0x40(t6)
    csrr  t4, mcause
    sd    t4, 0x48(t6)
    csrr  t4, mepc
    sd    t4, 0x50(t6)
    csrr  t4, mtval
    sd    t4, 0x58(t6)

    /* Save guest GPRs x2, x5..x27 */
    sd    x2,  (0xE0 +  2*8)(t6)
    sd    x5,  (0xE0 +  5*8)(t6)
    sd    x6,  (0xE0 +  6*8)(t6)
    sd    x7,  (0xE0 +  7*8)(t6)
    sd    x8,  (0xE0 +  8*8)(t6)
    sd    x9,  (0xE0 +  9*8)(t6)
    sd    x10, (0xE0 + 10*8)(t6)
    sd    x11, (0xE0 + 11*8)(t6)
    sd    x12, (0xE0 + 12*8)(t6)
    sd    x13, (0xE0 + 13*8)(t6)
    sd    x14, (0xE0 + 14*8)(t6)
    sd    x15, (0xE0 + 15*8)(t6)
    sd    x16, (0xE0 + 16*8)(t6)
    sd    x17, (0xE0 + 17*8)(t6)
    sd    x18, (0xE0 + 18*8)(t6)
    sd    x19, (0xE0 + 19*8)(t6)
    sd    x20, (0xE0 + 20*8)(t6)
    sd    x21, (0xE0 + 21*8)(t6)
    sd    x22, (0xE0 + 22*8)(t6)
    sd    x23, (0xE0 + 23*8)(t6)
    sd    x24, (0xE0 + 24*8)(t6)
    sd    x25, (0xE0 + 25*8)(t6)
    sd    x26, (0xE0 + 26*8)(t6)
    sd    x27, (0xE0 + 27*8)(t6)

    /* Optionally dump e0..e7 via fsd f16..f23 (BEFORE clearing SCFG_CHIMERA!) */
    ld    t4, 0x10(t6)
    andi  t4, t4, 1
    beqz  t4, 20f
    fsd   f16, 0xA0(t6)
    fsd   f17, 0xA8(t6)
    fsd   f18, 0xB0(t6)
    fsd   f19, 0xB8(t6)
    fsd   f20, 0xC0(t6)
    fsd   f21, 0xC8(t6)
    fsd   f22, 0xD0(t6)
    fsd   f23, 0xD8(t6)
    fence
20:
    /* Restore host sp and return cleanly to C */
    mv    sp, t5
    ld    ra,   0(sp)
    ld    s0,   8(sp)
    ld    s1,  16(sp)
    ld    s2,  24(sp)
    ld    s3,  32(sp)
    ld    s4,  40(sp)
    ld    s5,  48(sp)
    ld    s6,  56(sp)
    ld    s7,  64(sp)
    ld    s8,  72(sp)
    ld    s9,  80(sp)
    ld    s10, 88(sp)
    ld    s11, 96(sp)
    ld    gp, 104(sp)
    ld    tp, 112(sp)
    addi  sp, sp, 128
    ret
