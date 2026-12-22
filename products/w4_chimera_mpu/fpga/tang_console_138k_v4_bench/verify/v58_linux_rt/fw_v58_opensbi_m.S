/* SPDX-License-Identifier: Apache-2.0 */
/* OpenSBI-style M-Mode Startup, Trap/SBI Handler, & S-Mode Sv39 High-Half Launcher
 * for Lake Wingra v5.8 Suite C. Strictly RV64IMACBFV LP64 (`FP64_INSNS == 0`). */

.section .text.init
.global _start
.global sbi_m_trap_entry
.global sbi_drop_to_smode

.extern opensbi_main_c
.extern opensbi_trap_c

.section .text.init
_start:
    csrw mie, zero
    /* mstatus: MPP=M (3<<11), FS=Initial (1<<13), VS=Initial (1<<9), MIE=0 */
    li   t0, 0x3A00
    csrw mstatus, t0
    la   sp, __sbi_stack_top
    csrw mscratch, sp

    /* Copy .ramtext (M-mode trap/SBI fast-path) from Flash XIP LMA to cached RAM (0x401F_0000) */
    la   t0, __ramtext_lma
    la   t1, __ramtext_start
    la   t2, __ramtext_end
0:
    bgeu t1, t2, 10f
    ld   t3, 0(t0)
    sd   t3, 0(t1)
    addi t0, t0, 8
    addi t1, t1, 8
    j    0b
10:
    /* Copy .data from Flash XIP LMA to BRAM VMA */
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
    fence rw, rw
    fence.i
    la   t0, sbi_m_trap_entry
    csrw mtvec, t0

    call opensbi_main_c
5:
    wfi
    j    5b

/* ==========================================================================
 * M-Mode Trap / OpenSBI Handler:
 *   Swaps to M-mode stack via mscratch so S/U sp is 100% untouched.
 *   Handles:
 *     - MTIP (cause = 0x8000..0007): masks mie.MTIE, sets mip.STIP (bit 5)
 *       for fast OpenSBI -> S-mode Linux-RT timer virtualization!
 *     - S-mode ECALL (cause = 9): calls opensbi_trap_c(eid=a7, a0..a4),
 *       advances mepc += 4, returns result in a0/a1!
 * ========================================================================== */
.section .ramtext, "ax"
.align 2
sbi_m_trap_entry:
    csrrw sp, mscratch, sp
    addi sp, sp, -160
    sd   t0,    8(sp)
    sd   t1,   16(sp)
    sd   t2,   24(sp)

    /* Ultra-fast BRAM-resident MTIP -> mip.STIP delegation (~16 cycles!) */
    csrr t0, mcause
    li   t1, 1
    slli t1, t1, 63
    ori  t1, t1, 7
    bne  t0, t1, .Lsbi_slow_trap

    /* Mask mie.MTIE (bit 7) and set mip.STIP (bit 5) */
    li   t2, (1 << 7)
    csrc mie, t2
    li   t2, (1 << 5)
    csrs mip, t2
    ld   t0,    8(sp)
    ld   t1,   16(sp)
    ld   t2,   24(sp)
    addi sp, sp, 160
    csrrw sp, mscratch, sp
    mret

.Lsbi_slow_trap:
    sd   ra,    0(sp)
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
    /* Slow path: pass frame pointer (sp) and mcause to C handler */
    mv   a0, sp
    mv   a1, t0
    call opensbi_trap_c

.Lsbi_mret:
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
    addi sp, sp, 160
    csrrw sp, mscratch, sp
    mret

.section .text

/* ==========================================================================
 * void sbi_drop_to_smode(uint64_t satp_val, uint64_t entry_va, uint64_t arg0)
 *
 * Writes satp, sfence.vma, sets MPP=S (1), MPIE=0, FS=Initial, VS=Initial,
 * mepc=entry_va, and executes MRET directly into canonical high-half Sv39 S-mode!
 * ========================================================================== */
.align 2
sbi_drop_to_smode:
    csrw satp, a0
    sfence.vma zero, zero
    csrw mepc, a1
    /* mstatus: MPP=S (1<<11 = 0x800), FS=Initial (1<<13 = 0x2000), VS=Initial (1<<9 = 0x200) -> 0x2A00 */
    li   t0, 0x2A00
    csrw mstatus, t0
    mv   a0, a2
    mret
