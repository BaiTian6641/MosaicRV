/* SPDX-License-Identifier: Apache-2.0 */
/* Common Bare-Metal M-Mode Startup & Trap Vector for W1.5 v5.8 Silicon ELFs 1 & 2
 * Linked at 0x4000_0000 in C2 DDR4. Strictly RV64IMACBFV LP64 (`FP64_INSNS == 0`). */

.section .text.init
.global _start
.global w15_m_trap_entry

.extern main
.extern w15_trap_handler_c

_start:
    csrw mie, zero
    /* mstatus: MPP=M (3<<11), FS=Initial (1<<13), VS=Initial (1<<9), MIE=0 */
    li   t0, 0x3A00
    csrw mstatus, t0
    la   sp, __stack_top
    csrw mscratch, sp

    /* Zero .bss */
    la   t0, __bss_start
    la   t1, __bss_end
1:
    bgeu t0, t1, 2f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    1b
2:
    fence rw, rw
    fence.i

    la   t0, w15_m_trap_entry
    csrw mtvec, t0

    /* Allow cycle/time/instret counter reads */
    li   t0, 7
    csrw mcounteren, t0

    call main
3:
    wfi
    j    3b

/* Weak default trap handler (can be overridden by ELF 1 or ELF 2) */
.section .text
.align 2
.weak w15_trap_handler_c
w15_trap_handler_c:
    addi a0, a1, 4
    ret

.align 2
w15_m_trap_entry:
    addi sp, sp, -144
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
    call w15_trap_handler_c

    beqz a0, 1f
    csrw mepc, a0
1:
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
    addi sp, sp, 144
    mret
