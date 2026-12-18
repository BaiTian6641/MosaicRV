/* SPDX-License-Identifier: Apache-2.0 */
/* W1.5 v5.6 External Write-DMA Coherence firmware: startup + MPRV checkers.
 *   v56_mprv_check(va, pa, nwords, seq, mstatus_val) -> #words != pattern(seq, pa)
 *   v56_mprv_touch(va, nlines, mstatus_val)          -> XOR of 1 dword per 32B line
 * Both routines execute with `mstatus_val` (MPRV=1/MPP=S -> Sv39 data
 * translation, or MPRV=0 -> bare M-mode) and touch NO stack while MPRV=1.
 * pattern(seq, pa) = (seq << 32) | pa[31:0]   (identical in tb_v56_dma_coherence.cpp)
 */
.section .text.init
.global _start
.global v56_mprv_check
.global v56_mprv_touch
.global v56_launch_guest
.global v56_ic_evict
.global v56_amoswap_w
.extern main_v56_dma

_start:
    csrw mie, zero
    li   t0, 0x1800           /* MPP=M, MIE=0 */
    csrw mstatus, t0
    la   sp, __stack_top
    la   t0, __data_lma
    la   t1, __data_start
    la   t2, __data_end
1:  bgeu t1, t2, 2f
    ld   t3, 0(t0)
    sd   t3, 0(t1)
    addi t0, t0, 8
    addi t1, t1, 8
    j    1b
2:  la   t0, __bss_start
    la   t1, __bss_end
3:  bgeu t0, t1, 4f
    sd   zero, 0(t0)
    addi t0, t0, 8
    j    3b
4:  la   t0, v56_trap
    csrw mtvec, t0
    call main_v56_dma
5:  wfi
    j    5b

.section .text
.align 2
v56_trap:
    /* Expected guest exit trap when g_v56_guest_resume_pc != 0; else fatal */
    csrw mscratch, t0
    la   t0, g_v56_guest_resume_pc
    ld   t1, 0(t0)
    beqz t1, .Lv56_fatal_trap
    sd   zero, 0(t0)
    csrr a0, mcause
    csrr a1, mtval
    la   t0, g_v56_guest_mtval
    sd   a1, 0(t0)
    la   t0, g_v56_guest_saved_sp
    ld   sp, 0(t0)
    jr   t1
.Lv56_fatal_trap:
    li   t0, (1 << 17)
    csrc mstatus, t0
    csrr a0, mcause
    csrr a1, mtval
    csrr a2, mepc
    la   t1, g_v56_trap_cause
    sd   a0, 0(t1)
    sd   a1, 8(t1)
    sd   a2, 16(t1)
6:  wfi
    j    6b

/* uint64_t v56_launch_guest(uint64_t guest_pc, uint64_t mode_val, uint64_t wdt_quota) */
.align 2
v56_launch_guest:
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
    la   t0, .Lv56_guest_done
    la   t1, g_v56_guest_resume_pc
    sd   t0, 0(t1)
    la   t1, g_v56_guest_saved_sp
    sd   sp, 0(t1)
    csrw 0x7C6, a2
    csrw 0x7C0, a1
    csrw mepc,  a0
    li   t0, 0x1800
    csrw mstatus, t0
    mret
.Lv56_guest_done:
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

/* void v56_ic_evict(uint64_t stub_pa): call native `ret` stub to evict 1 I$ line WITHOUT fence.i */
.align 2
v56_ic_evict:
    jr   a0

/* uint32_t v56_amoswap_w(uint64_t pa, uint32_t new_val): non-posted 1.0-LSU AMO store -> tap1 */
.align 2
v56_amoswap_w:
    amoswap.w.aqrl a0, a1, (a0)
    ret

.align 2
v56_mprv_check:
    csrr t6, mstatus
    slli a3, a3, 32
    li   t5, 0
    csrw mstatus, a4
1:  beqz a2, 2f
    ld   t0, 0(a0)
    slli t1, a1, 32
    srli t1, t1, 32
    or   t1, t1, a3
    beq  t0, t1, 3f
    addi t5, t5, 1
3:  addi a0, a0, 8
    addi a1, a1, 8
    addi a2, a2, -1
    j    1b
2:  csrw mstatus, t6
    mv   a0, t5
    ret

.align 2
v56_mprv_touch:
    csrr t6, mstatus
    li   t5, 0
    csrw mstatus, a2
1:  beqz a1, 2f
    ld   t0, 0(a0)
    xor  t5, t5, t0
    addi a0, a0, 32
    addi a1, a1, -1
    j    1b
2:  csrw mstatus, t6
    mv   a0, t5
    ret

.section .bss
.align 3
.global g_v56_trap_cause
.global g_v56_guest_resume_pc
.global g_v56_guest_saved_sp
.global g_v56_guest_mtval
g_v56_trap_cause:      .quad 0, 0, 0
g_v56_guest_resume_pc: .quad 0
g_v56_guest_saved_sp:  .quad 0
g_v56_guest_mtval:     .quad 0
