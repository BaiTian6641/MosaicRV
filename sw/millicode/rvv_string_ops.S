/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/millicode/rvv_string_ops.S -- W4 Chimera-Omni v3.1 Phase 5A Pillar 2
 * RVV 1.0 Hardware-Accelerated x86 String / Bulk Memory Operations.
 *
 * Uses strictly verified W4_STD_PROD RVV 1.0 instructions (VLEN=128):
 *   - 8-byte-aligned e64, m8 / e64, m4 bulk loops (vle64.v / vse64.v = 8B/beat)
 *   - Unaligned e8 prologue/epilogue & overlap-safe byte loops (vle8.v/vse8.v)
 *   - Element-width-agnostic byte compares (vmsne.vv, vmseq.vv, vmsne.vx,
 *     vmseq.vx, vsm.v) + Zbb ctz/clz!
 *
 * Implements:
 *   10: milli_rep_movsb(a0=rdi, a1=rsi, a2=rcx, a3=df)
 *       -> Out: a0=final_rdi, a1=final_rsi, a2=0
 *   11: milli_rep_stosb(a0=rdi, a1=al,  a2=rcx, a3=df)
 *       -> Out: a0=final_rdi, a1=0
 *   12: milli_rep_cmpsb(a0=rsi, a1=rdi, a2=rcx, a3=df, a4=repne)
 *       -> Out: a0=final_rsi, a1=final_rdi, a2=final_rcx, a3=zf, a4=diff
 *   13: milli_rep_scasb(a0=rdi, a1=al,  a2=rcx, a3=df, a4=repne)
 *       -> Out: a0=final_rdi, a1=final_rcx, a2=zf, a3=diff
 * ============================================================================
 */

#include "millicode_abi.h"

    .section .text.millicode.rvv_str, "ax", @progbits

/* ============================================================================
 * 10: milli_rep_movsb(a0=rdi, a1=rsi, a2=rcx, a3=df)
 * Handles DF=0 (forward) and DF=1 (backward) with 100% x86 byte-by-byte
 * overlap fidelity and 128B (e64, m8) aligned bulk RVV throughput.
 * ============================================================================
 */
    .align 2
    .globl milli_rep_movsb
    .type milli_rep_movsb, @function
milli_rep_movsb:
    beqz    a2, .Lmov_ret
    bnez    a3, .Lmov_bwd

    /* --- DF = 0 (forward): rdi[i] = rsi[i], i = 0..rcx-1 --- */
    beq     a0, a1, .Lmov_fwd_same
    bltu    a0, a1, .Lmov_fwd_fast_check
    sub     t3, a0, a1              /* dist = rdi - rsi > 0 */
    li      t1, 128
    bgeu    t3, t1, .Lmov_fwd_fast_check

    /* Overlapping forward copy: 1 <= dist < 128 */
    li      t2, 1
    beq     t3, t2, .Lmov_fwd_dist1
.Lmov_fwd_ovl:
    mv      t4, a2
    bltu    t4, t3, 1f
    mv      t4, t3
1:
    vsetvli t0, t4, e8, m8, ta, ma
    vle8.v  v8, (a1)
    vse8.v  v8, (a0)
    add     a1, a1, t0
    add     a0, a0, t0
    sub     a2, a2, t0
    bnez    a2, .Lmov_fwd_ovl
    ret

.Lmov_fwd_dist1:
    /* dist == 1 repeats rsi[0] across rdi[0..rcx-1] (exact x86 semantics!) */
    lbu     t2, 0(a1)
    add     a1, a1, a2              /* final_rsi = rsi + rcx */
    mv      t5, a1                  /* preserve final_rsi across stosb call */
    mv      a1, t2
    li      a3, 0
    mv      t6, ra
    jal     ra, milli_rep_stosb
    mv      ra, t6
    mv      a1, t5
    li      a2, 0
    ret

.Lmov_fwd_same:
    add     a0, a0, a2
    add     a1, a1, a2
    li      a2, 0
    ret

.Lmov_fwd_fast_check:
    li      t1, 16
    bltu    a2, t1, .Lmov_fwd_tail
    /* Peel 0..7 bytes so dst (a0) is 8-byte aligned */
    neg     t2, a0
    andi    t2, t2, 7
    beqz    t2, .Lmov_fwd_aligned_dst
    vsetvli zero, t2, e8, m1, ta, ma
    vle8.v  v8, (a1)
    vse8.v  v8, (a0)
    add     a0, a0, t2
    add     a1, a1, t2
    sub     a2, a2, t2
.Lmov_fwd_aligned_dst:
    andi    t2, a1, 7
    bnez    t2, .Lmov_fwd_misalign
    /* Both src & dst are 8-byte aligned: full e64, m8 (128B in 16 beats!) */
    srli    t3, a2, 3
    beqz    t3, .Lmov_fwd_tail_chk
.Lmov_fwd_e64:
    vsetvli t0, t3, e64, m8, ta, ma
    vle64.v v8, (a1)
    vse64.v v8, (a0)
    slli    t4, t0, 3
    add     a1, a1, t4
    add     a0, a0, t4
    sub     t3, t3, t0
    bnez    t3, .Lmov_fwd_e64
    andi    a2, a2, 7
.Lmov_fwd_tail_chk:
    beqz    a2, .Lmov_ret
    j       .Lmov_fwd_tail

.Lmov_fwd_misalign:
    /* dst is 8B-aligned, src is unaligned: vle8.v load + vse64.v 8B/beat store! */
    li      t1, 128
    li      t5, 16
    bltu    a2, t1, .Lmov_fwd_tail
.Lmov_fwd_128_mix:
    vsetvli zero, t1, e8, m8, ta, ma
    vle8.v  v8, (a1)
    vsetvli zero, t5, e64, m8, ta, ma
    vse64.v v8, (a0)
    addi    a1, a1, 128
    addi    a0, a0, 128
    addi    a2, a2, -128
    bgeu    a2, t1, .Lmov_fwd_128_mix
    beqz    a2, .Lmov_ret
.Lmov_fwd_tail:
    vsetvli t0, a2, e8, m8, ta, ma
    vle8.v  v8, (a1)
    vse8.v  v8, (a0)
    add     a1, a1, t0
    add     a0, a0, t0
    li      a2, 0
.Lmov_ret:
    ret

    /* --- DF = 1 (backward): *rdi-- = *rsi-- for rcx bytes --- */
.Lmov_bwd:
    beq     a0, a1, .Lmov_bwd_same
    bgtu    a0, a1, .Lmov_bwd_fast_check
    sub     t3, a1, a0              /* dist = rsi - rdi > 0 */
    li      t1, 128
    bgeu    t3, t1, .Lmov_bwd_fast_check

    /* Overlapping backward copy: 1 <= dist < 128 */
.Lmov_bwd_ovl:
    mv      t4, a2
    bltu    t4, t3, 1f
    mv      t4, t3
1:
    vsetvli t0, t4, e8, m8, ta, ma
    sub     t5, a1, t0
    addi    t5, t5, 1
    sub     t6, a0, t0
    addi    t6, t6, 1
    vle8.v  v8, (t5)
    vse8.v  v8, (t6)
    sub     a1, a1, t0
    sub     a0, a0, t0
    sub     a2, a2, t0
    bnez    a2, .Lmov_bwd_ovl
    ret

.Lmov_bwd_same:
    sub     a0, a0, a2
    sub     a1, a1, a2
    li      a2, 0
    ret

.Lmov_bwd_fast_check:
    li      t1, 16
    bltu    a2, t1, .Lmov_bwd_tail
    /* Peel 0..7 bytes so (a0 + 1) is 8-byte aligned */
    addi    t2, a0, 1
    andi    t2, t2, 7
    beqz    t2, .Lmov_bwd_aligned_dst
    vsetvli zero, t2, e8, m1, ta, ma
    sub     t5, a1, t2
    addi    t5, t5, 1
    sub     t6, a0, t2
    addi    t6, t6, 1
    vle8.v  v8, (t5)
    vse8.v  v8, (t6)
    sub     a1, a1, t2
    sub     a0, a0, t2
    sub     a2, a2, t2
.Lmov_bwd_aligned_dst:
    addi    t2, a1, 1
    andi    t2, t2, 7
    bnez    t2, .Lmov_bwd_misalign
    /* Both (src+1) & (dst+1) are 8B-aligned: full e64, m8 backward loop! */
    srli    t3, a2, 3
    beqz    t3, .Lmov_bwd_tail_chk
.Lmov_bwd_e64:
    vsetvli t0, t3, e64, m8, ta, ma
    slli    t4, t0, 3
    sub     t5, a1, t4
    addi    t5, t5, 1
    sub     t6, a0, t4
    addi    t6, t6, 1
    vle64.v v8, (t5)
    vse64.v v8, (t6)
    sub     a1, a1, t4
    sub     a0, a0, t4
    sub     t3, t3, t0
    bnez    t3, .Lmov_bwd_e64
    andi    a2, a2, 7
.Lmov_bwd_tail_chk:
    beqz    a2, .Lmov_ret
    j       .Lmov_bwd_tail

.Lmov_bwd_misalign:
    li      t1, 128
    li      t5, 16
    bltu    a2, t1, .Lmov_bwd_tail
.Lmov_bwd_128_mix:
    addi    t3, a1, -127
    addi    t6, a0, -127
    vsetvli zero, t1, e8, m8, ta, ma
    vle8.v  v8, (t3)
    vsetvli zero, t5, e64, m8, ta, ma
    vse64.v v8, (t6)
    addi    a1, a1, -128
    addi    a0, a0, -128
    addi    a2, a2, -128
    bgeu    a2, t1, .Lmov_bwd_128_mix
    beqz    a2, .Lmov_ret
.Lmov_bwd_tail:
    vsetvli t0, a2, e8, m8, ta, ma
    sub     t5, a1, t0
    addi    t5, t5, 1
    sub     t6, a0, t0
    addi    t6, t6, 1
    vle8.v  v8, (t5)
    vse8.v  v8, (t6)
    sub     a1, a1, t0
    sub     a0, a0, t0
    li      a2, 0
    ret
    .size milli_rep_movsb, .-milli_rep_movsb

/* ============================================================================
 * 11: milli_rep_stosb(a0=rdi, a1=al, a2=rcx, a3=df)
 * Replicates AL into 64-bit lanes of v8..v15 (e64, m8 = 128B in 16 beats),
 * peels 0..7 unaligned bytes, streams vse64.v, and finishes 0..7 tail bytes!
 * Returns a0=final_rdi, a1=0.
 * ============================================================================
 */
    .align 2
    .globl milli_rep_stosb
    .type milli_rep_stosb, @function
milli_rep_stosb:
    beqz    a2, .Lstos_done
    andi    a1, a1, 0xFF
    li      t1, 16
    bltu    a2, t1, .Lstos_small

    /* Replicate AL into all 8 bytes of a1 and splat into v8..v15 (e64, m8) */
    slli    t2, a1, 8
    or      a1, a1, t2
    slli    t2, a1, 16
    or      a1, a1, t2
    slli    t2, a1, 32
    or      a1, a1, t2
    vsetvli zero, t1, e64, m8, ta, ma
    vxor.vv v8, v8, v8
    vadd.vx v8, v8, a1
    bnez    a3, .Lstos_bwd_bulk

    /* DF = 0: peel 0..7 bytes -> e64, m8 bulk -> 0..7 tail */
    neg     t2, a0
    andi    t2, t2, 7
    beqz    t2, .Lstos_fwd_e64_prep
    vsetvli zero, t2, e8, m1, ta, ma
    vse8.v  v8, (a0)
    add     a0, a0, t2
    sub     a2, a2, t2
.Lstos_fwd_e64_prep:
    srli    t3, a2, 3
.Lstos_fwd_e64:
    vsetvli t0, t3, e64, m8, ta, ma
    vse64.v v8, (a0)
    slli    t4, t0, 3
    add     a0, a0, t4
    sub     t3, t3, t0
    bnez    t3, .Lstos_fwd_e64
    andi    a2, a2, 7
    beqz    a2, .Lstos_done
    vsetvli zero, a2, e8, m1, ta, ma
    vse8.v  v8, (a0)
    add     a0, a0, a2
    j       .Lstos_done

    /* DF = 1: peel (a0 + 1) & 7 bytes -> e64, m8 bulk -> 0..7 tail */
.Lstos_bwd_bulk:
    addi    t2, a0, 1
    andi    t2, t2, 7
    beqz    t2, .Lstos_bwd_e64_prep
    vsetvli zero, t2, e8, m1, ta, ma
    sub     t6, a0, t2
    addi    t6, t6, 1
    vse8.v  v8, (t6)
    sub     a0, a0, t2
    sub     a2, a2, t2
.Lstos_bwd_e64_prep:
    srli    t3, a2, 3
.Lstos_bwd_e64:
    vsetvli t0, t3, e64, m8, ta, ma
    slli    t4, t0, 3
    sub     t6, a0, t4
    addi    t6, t6, 1
    vse64.v v8, (t6)
    sub     a0, a0, t4
    sub     t3, t3, t0
    bnez    t3, .Lstos_bwd_e64
    andi    a2, a2, 7
    beqz    a2, .Lstos_done
    vsetvli zero, a2, e8, m1, ta, ma
    sub     t6, a0, a2
    addi    t6, t6, 1
    vse8.v  v8, (t6)
    sub     a0, a0, a2
    j       .Lstos_done

.Lstos_small:
    vsetvli t0, a2, e8, m1, ta, ma
    vxor.vv v8, v8, v8
    vadd.vx v8, v8, a1
    bnez    a3, .Lstos_small_bwd
    vse8.v  v8, (a0)
    add     a0, a0, t0
    j       .Lstos_done
.Lstos_small_bwd:
    sub     t6, a0, t0
    addi    t6, t6, 1
    vse8.v  v8, (t6)
    sub     a0, a0, t0
.Lstos_done:
    li      a1, 0
    ret
    .size milli_rep_stosb, .-milli_rep_stosb

/* ============================================================================
 * 12: milli_rep_cmpsb(a0=rsi, a1=rdi, a2=rcx, a3=df, a4=repne)
 * Uses 8B-aligned e64, m4 loads (vle64.v = 64B in 8 beats!) followed by
 * element-width-agnostic e8, m4 compare + vsm.v + Zbb ctz/clz!
 * ============================================================================
 */
    .align 2
    .globl milli_rep_cmpsb
    .type milli_rep_cmpsb, @function
milli_rep_cmpsb:
    beqz    a2, .Lcmps_rcx0
    addi    sp, sp, -16
    li      t6, 64

.Lcmps_loop:
    bnez    a3, .Lcmps_load_bwd
    /* DF = 0: fast e64, m4 load when a0 is 8B-aligned and a2 >= 8 */
    li      t4, 8
    bltu    a2, t4, .Lcmps_fwd_e8
    andi    t5, a0, 7
    beqz    t5, .Lcmps_fwd_a0_al
    /* Peel 1..7 bytes on first iteration to align a0 to 8B */
    neg     t4, a0
    andi    t4, t4, 7
    vsetvli t0, t4, e8, m4, ta, ma
    vle8.v  v8, (a0)
    vle8.v  v12, (a1)
    j       .Lcmps_cmp
.Lcmps_fwd_a0_al:
    srli    t4, a2, 3
    vsetvli t3, t4, e64, m4, ta, ma
    vle64.v v8, (a0)
    slli    t0, t3, 3
    andi    t5, a1, 7
    bnez    t5, .Lcmps_fwd_a1_un
    vle64.v v12, (a1)
    vsetvli zero, t0, e8, m4, ta, ma
    j       .Lcmps_cmp
.Lcmps_fwd_a1_un:
    vsetvli zero, t0, e8, m4, ta, ma
    vle8.v  v12, (a1)
    j       .Lcmps_cmp
.Lcmps_fwd_e8:
    vsetvli t0, a2, e8, m4, ta, ma
    vle8.v  v8, (a0)
    vle8.v  v12, (a1)
    j       .Lcmps_cmp

.Lcmps_load_bwd:
    li      t4, 8
    bltu    a2, t4, .Lcmps_bwd_e8
    addi    t5, a0, 1
    andi    t5, t5, 7
    beqz    t5, .Lcmps_bwd_a0_al
    /* Peel 1..7 bytes so (a0 + 1) is 8B-aligned */
    vsetvli t0, t5, e8, m4, ta, ma
    sub     t3, a0, t0
    addi    t3, t3, 1
    sub     t4, a1, t0
    addi    t4, t4, 1
    vle8.v  v8, (t3)
    vle8.v  v12, (t4)
    j       .Lcmps_cmp
.Lcmps_bwd_a0_al:
    srli    t4, a2, 3
    vsetvli t3, t4, e64, m4, ta, ma
    slli    t0, t3, 3
    sub     t3, a0, t0
    addi    t3, t3, 1
    sub     t4, a1, t0
    addi    t4, t4, 1
    vle64.v v8, (t3)
    andi    t5, t4, 7
    bnez    t5, .Lcmps_bwd_a1_un
    vle64.v v12, (t4)
    vsetvli zero, t0, e8, m4, ta, ma
    j       .Lcmps_cmp
.Lcmps_bwd_a1_un:
    vsetvli zero, t0, e8, m4, ta, ma
    vle8.v  v12, (t4)
    j       .Lcmps_cmp
.Lcmps_bwd_e8:
    vsetvli t0, a2, e8, m4, ta, ma
    sub     t3, a0, t0
    addi    t3, t3, 1
    sub     t4, a1, t0
    addi    t4, t4, 1
    vle8.v  v8, (t3)
    vle8.v  v12, (t4)

.Lcmps_cmp:
    bnez    a4, .Lcmps_eq
    vmsne.vv v0, v8, v12            /* REPE: stop bit = 1 where bytes differ */
    j       .Lcmps_mask
.Lcmps_eq:
    vmseq.vv v0, v8, v12            /* REPNE: stop bit = 1 where bytes match */

.Lcmps_mask:
    vsm.v   v0, (sp)
    ld      t1, 0(sp)
    sub     t5, t6, t0              /* 64 - vl in [0..63] */
    li      t2, -1
    srl     t2, t2, t5              /* mask to exact vl bits */
    and     t1, t1, t2
    bnez    t1, .Lcmps_found

    bnez    a3, .Lcmps_adv_bwd
    add     a0, a0, t0
    add     a1, a1, t0
    j       .Lcmps_adv_cnt
.Lcmps_adv_bwd:
    sub     a0, a0, t0
    sub     a1, a1, t0
.Lcmps_adv_cnt:
    sub     a2, a2, t0
    bnez    a2, .Lcmps_loop

    addi    sp, sp, 16
    bnez    a3, .Lcmps_end_bwd
    lbu     t1, -1(a0)
    lbu     t2, -1(a1)
    j       .Lcmps_end_flags
.Lcmps_end_bwd:
    lbu     t1, 1(a0)
    lbu     t2, 1(a1)
.Lcmps_end_flags:
    sub     a4, t1, t2
    seqz    a3, a4
    ret

.Lcmps_found:
    addi    sp, sp, 16
    bnez    a3, .Lcmps_found_bwd
    ctz     t2, t1
    add     t3, a0, t2
    add     t4, a1, t2
    lbu     t5, 0(t3)
    lbu     t6, 0(t4)
    addi    t2, t2, 1
    add     a0, a0, t2
    add     a1, a1, t2
    sub     a2, a2, t2
    sub     a4, t5, t6
    seqz    a3, a4
    ret

.Lcmps_found_bwd:
    clz     t2, t1
    li      t3, 63
    sub     t2, t3, t2
    addi    t3, t0, -1
    sub     t2, t3, t2
    sub     t3, a0, t2
    sub     t4, a1, t2
    lbu     t5, 0(t3)
    lbu     t6, 0(t4)
    addi    t2, t2, 1
    sub     a0, a0, t2
    sub     a1, a1, t2
    sub     a2, a2, t2
    sub     a4, t5, t6
    seqz    a3, a4
    ret

.Lcmps_rcx0:
    li      a3, 2
    li      a4, 0
    ret
    .size milli_rep_cmpsb, .-milli_rep_cmpsb

/* ============================================================================
 * 13: milli_rep_scasb(a0=rdi, a1=al, a2=rcx, a3=df, a4=repne)
 * Uses 8B-aligned e64, m4 loads (vle64.v = 64B in 8 beats!) followed by
 * element-width-agnostic e8, m4 compare + vsm.v + Zbb ctz/clz!
 * ============================================================================
 */
    .align 2
    .globl milli_rep_scasb
    .type milli_rep_scasb, @function
milli_rep_scasb:
    beqz    a2, .Lscas_rcx0
    andi    a1, a1, 0xFF
    addi    sp, sp, -16
    li      t6, 64

.Lscas_loop:
    bnez    a3, .Lscas_load_bwd
    li      t4, 8
    bltu    a2, t4, .Lscas_fwd_e8
    andi    t5, a0, 7
    beqz    t5, .Lscas_fwd_e64
    neg     t4, a0
    andi    t4, t4, 7
    vsetvli t0, t4, e8, m4, ta, ma
    vle8.v  v8, (a0)
    j       .Lscas_cmp
.Lscas_fwd_e64:
    srli    t4, a2, 3
    vsetvli t3, t4, e64, m4, ta, ma
    vle64.v v8, (a0)
    slli    t0, t3, 3
    vsetvli zero, t0, e8, m4, ta, ma
    j       .Lscas_cmp
.Lscas_fwd_e8:
    vsetvli t0, a2, e8, m4, ta, ma
    vle8.v  v8, (a0)
    j       .Lscas_cmp

.Lscas_load_bwd:
    li      t4, 8
    bltu    a2, t4, .Lscas_bwd_e8
    addi    t5, a0, 1
    andi    t5, t5, 7
    beqz    t5, .Lscas_bwd_e64
    vsetvli t0, t5, e8, m4, ta, ma
    sub     t3, a0, t0
    addi    t3, t3, 1
    vle8.v  v8, (t3)
    j       .Lscas_cmp
.Lscas_bwd_e64:
    srli    t4, a2, 3
    vsetvli t3, t4, e64, m4, ta, ma
    slli    t0, t3, 3
    sub     t3, a0, t0
    addi    t3, t3, 1
    vle64.v v8, (t3)
    vsetvli zero, t0, e8, m4, ta, ma
    j       .Lscas_cmp
.Lscas_bwd_e8:
    vsetvli t0, a2, e8, m4, ta, ma
    sub     t3, a0, t0
    addi    t3, t3, 1
    vle8.v  v8, (t3)

.Lscas_cmp:
    bnez    a4, .Lscas_eq
    vmsne.vx v0, v8, a1
    j       .Lscas_mask
.Lscas_eq:
    vmseq.vx v0, v8, a1

.Lscas_mask:
    vsm.v   v0, (sp)
    ld      t1, 0(sp)
    sub     t5, t6, t0
    li      t2, -1
    srl     t2, t2, t5
    and     t1, t1, t2
    bnez    t1, .Lscas_found

    bnez    a3, .Lscas_adv_bwd
    add     a0, a0, t0
    j       .Lscas_adv_cnt
.Lscas_adv_bwd:
    sub     a0, a0, t0
.Lscas_adv_cnt:
    sub     a2, a2, t0
    bnez    a2, .Lscas_loop

    addi    sp, sp, 16
    bnez    a3, .Lscas_end_bwd
    lbu     t2, -1(a0)
    j       .Lscas_end_flags
.Lscas_end_bwd:
    lbu     t2, 1(a0)
.Lscas_end_flags:
    sub     a3, a1, t2
    seqz    a2, a3
    li      a1, 0
    ret

.Lscas_found:
    addi    sp, sp, 16
    bnez    a3, .Lscas_found_bwd
    ctz     t2, t1
    add     t3, a0, t2
    lbu     t5, 0(t3)
    addi    t2, t2, 1
    add     a0, a0, t2
    sub     t4, a2, t2
    sub     a3, a1, t5
    seqz    a2, a3
    mv      a1, t4
    ret

.Lscas_found_bwd:
    clz     t2, t1
    li      t3, 63
    sub     t2, t3, t2
    addi    t3, t0, -1
    sub     t2, t3, t2
    sub     t3, a0, t2
    lbu     t5, 0(t3)
    addi    t2, t2, 1
    sub     a0, a0, t2
    sub     t4, a2, t2
    sub     a3, a1, t5
    seqz    a2, a3
    mv      a1, t4
    ret

.Lscas_rcx0:
    li      a1, 0
    li      a2, 2
    li      a3, 0
    ret
    .size milli_rep_scasb, .-milli_rep_scasb
