/* SPDX-License-Identifier: Apache-2.0 */
/* OpenSBI-style M-Mode Startup & SBI Trap Handler for ELF 4 (`w15_v58_linux_rt_silicon.elf`).
 * Linked at 0x4000_0000 in C2 DDR4. Strictly RV64IMACBFV LP64 (`FP64_INSNS == 0`). */

.section .text.init
.global _start
.global sbi_m_trap_entry
.global sbi_drop_to_smode

.extern opensbi_main_c
.extern opensbi_trap_c

_start:
    csrw mie, zero
    li   t0, 0x3A00           /* MPP=M, FS=Initial, VS=Initial, MIE=0 */
    csrw mstatus, t0
    la   sp, __stack_top
    csrw mscratch, sp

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
    la   t0, sbi_m_trap_entry
    csrw mtvec, t0

    call opensbi_main_c
3:
    wfi
    j    3b

.section .text
.align 2
sbi_m_trap_entry:
    csrrw sp, mscratch, sp
    addi sp, sp, -160
    sd   t0,    8(sp)
    sd   t1,   16(sp)
    sd   t2,   24(sp)

    /* Fast MTIP -> mip.STIP delegation */
    csrr t0, mcause
    li   t1, 1
    slli t1, t1, 63
    ori  t1, t1, 7
    bne  t0, t1, .Lsbi_slow_trap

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
    mv   a0, sp
    mv   a1, t0
    call opensbi_trap_c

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

.align 2
sbi_drop_to_smode:
    csrw satp, a0
    sfence.vma zero, zero
    csrw mepc, a1
    li   t0, 0x2A00           /* MPP=S, FS=Initial, VS=Initial, SIE=0 */
    csrw mstatus, t0
    mv   a0, a2
    mret
