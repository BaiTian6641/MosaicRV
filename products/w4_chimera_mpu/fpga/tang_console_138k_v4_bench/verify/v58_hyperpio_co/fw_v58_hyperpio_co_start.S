/* SPDX-License-Identifier: Apache-2.0 */
/* Startup, M-mode PLIC/CLINT Trap Vector, Chimera-Nano v3.2 eBPF Launcher,
 * and RVV 1.0 128-bit INT16 DSP Kernel for Lake Wingra v5.8 Suite B.
 * Strictly RV64IMACBFV LP64 (`FP64_INSNS == 0`). */

.section .text.init
.global _start
.global v58_m_trap_entry
.global v58_ebpf_helper_entry
.global v58_run_ebpf_guest
.global v58_vpu_dsp_i16

.extern main_v58_hyperpio_co
.extern v58_m_irq_handler

.section .bss
.align 8
.global g_ebpf_ret_sp
.global g_ebpf_ret_ra
.global g_ebpf_ret_val
g_ebpf_ret_sp:  .quad 0
g_ebpf_ret_ra:  .quad 0
g_ebpf_ret_val: .quad 0

.section .text.init
_start:
    csrw mie, zero
    /* mstatus: MPP=M (3<<11), FS=Initial (1<<13), VS=Initial (1<<9), MIE=0 */
    li   t0, 0x3A00
    csrw mstatus, t0
    la   sp, __stack_top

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
    /* Install M-mode trap handler (resident in BRAM .ramtext for zero-XIP-miss IRQ latency) */
    fence.i
    la   t0, v58_m_trap_entry
    csrw mtvec, t0

    /* Allow counter reads */
    li   t0, 7
    csrw mcounteren, t0

    call main_v58_hyperpio_co
5:
    wfi
    j    5b

/* ==========================================================================
 * M-Mode Trap / Interrupt Vector: saves caller-saved GPRs, invokes C handler,
 * restores context, and executes MRET.
 * ========================================================================== */
.section .ramtext, "ax"
.align 2
v58_m_trap_entry:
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
    call v58_m_irq_handler

    /* If C handler returned non-zero new mepc (e.g. synchronous trap recovery), update mepc */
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

.section .text
/* ==========================================================================
 * uint64_t v58_run_ebpf_guest(uint64_t code_pa, uint64_t pkt_off,
 *                             uint64_t r10_off, uint64_t r10_pa,
 *                             uint64_t chim_mode)
 *
 * Saves callee-saved registers (ebpf_v32 maps R0..R9 -> x14..x23, R10 -> x8),
 * enters eBPF guest via `chimera_resume`, and receives eBPF R0 (a4/x14) back
 * when `EXIT` vectors into `v58_ebpf_helper_entry`.
 * ========================================================================== */
.align 2
v58_run_ebpf_guest:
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

    la   t0, g_ebpf_ret_sp
    sd   sp, 0(t0)
    la   t0, .Lebpf_done
    la   t1, g_ebpf_ret_ra
    sd   t0, 0(t1)

    /* Configure helper base, mode, ustate */
    la   t0, v58_ebpf_helper_entry
    csrw 0x7CA, t0            /* CSR_CHIM_HELPER_BASE */
    csrw 0x7C0, a4            /* CSR_CHIM_MODE */
    csrw 0x7C7, zero          /* CSR_CHIM_USTATE */

    /* Set eBPF architectural registers: R0(a4)=0, R1(a5)=pkt_off, R10(s0)=r10_off */
    mv   s0, a2               /* x8  = R10 */
    li   a4, 0                /* x14 = R0 */
    mv   a5, a1               /* x15 = R1 */
    mv   a1, a3               /* rs2 = r10_pa (guest SP) */
    /* a0 already holds code_pa */
    /* chimera_resume a0, a1 -> (0x02<<25)|(11<<20)|(10<<15)|0x0B = 0x04B5000B */
    .word 0x04B5000B

.Lebpf_done:
    /* Clear Chimera mode */
    csrw 0x7C0, zero
    la   t0, g_ebpf_ret_val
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

/* Chimera-Nano v3.2 helper trampoline for ebpf_v32 EXIT (0x95) / BPF_CALL (0x85) */
.align 4
v58_ebpf_helper_entry:
    /* On entry: a1 = guest PC of helper/exit, a3 = guest SP, a4 = eBPF R0 */
    la   t0, g_ebpf_ret_val
    sd   a4, 0(t0)
    la   t0, g_ebpf_ret_sp
    ld   sp, 0(t0)
    la   t0, g_ebpf_ret_ra
    ld   t1, 0(t0)
    jr   t1

/* ==========================================================================
 * int64_t v58_vpu_dsp_i16(const int16_t *in8, int16_t *out8,
 *                         int64_t scale, int64_t bias)
 *
 * Executes real 128-bit RVV 1.0 SEW=16 DSP on `mcu_vpu_128`:
 *   out8[i] = in8[i] * scale + bias  (i = 0..7)
 *   return sum_{i=0..7} out8[i] via hardware `vredsum.vs` + `vmv.x.s`.
 * Raw RVV 1.0 .word encodings keep LP64 binary strictly `FP64_INSNS == 0`.
 * ========================================================================== */
.align 2
v58_vpu_dsp_i16:
    .word 0xCC8472D7          /* vsetivli t0, 8, e16, m1, ta, ma */
    .word 0x02055087          /* vle16.v  v1, (a0) */
    .word 0x5E064157          /* vmv.v.x  v2, a2   (scale) */
    .word 0x5E06C1D7          /* vmv.v.x  v3, a3   (bias)  */
    .word 0x96112257          /* vmul.vv  v4, v1, v2 */
    .word 0x024182D7          /* vadd.vv  v5, v4, v3 */
    .word 0x0205D2A7          /* vse16.v  v5, (a1) */
    .word 0x5E003057          /* vmv.v.i  v0, 0 */
    .word 0x02502357          /* vredsum.vs v6, v5, v0 */
    .word 0x42602557          /* vmv.x.s  a0, v6 */
    ret
