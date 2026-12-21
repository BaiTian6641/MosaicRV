/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/millicode/hs_idt_inject.S -- W4 Chimera-Omni v3.1 Phase 5A Pillar 3
 * Fast-Path HS-Mode Guest IDT / Virtual Interrupt Injection Handler.
 *
 * Executed in HS-mode (priv = S, V = 0). Inspects millicode_idt_desc_t in a0:
 *   1. Performs fault-safe guest stack underflow, lower/upper window bounds,
 *      and 8-byte alignment checks BEFORE modifying any memory or CSR state.
 *   2. Pushes exact 40-byte (no error code) or 48-byte (with error code)
 *      x86-64 / guest-format interrupt stack frame onto guest stack.
 *   3. Updates real W4 H-ext CSRs:
 *        - vsepc   (0x241) <= guest_rip
 *        - vscause (0x242) <= vscause_val
 *        - vstval  (0x243) <= vstval_val
 *        - hvip    (0x645) |= hvip_set_mask  (when MILLI_IDT_FLAG_SET_HVIP)
 *        - sepc    (0x141) <= idt_handler_pc (HS-mode SRET target)
 *        - hstatus (0x600) |= SPV (bit 7)    (transitions V: 0 -> 1 on SRET)
 *        - sstatus (0x100) SPP (bit 8)       (1 = VS-mode, 0 = VU-mode)
 *   4. Executes SRET directly into VS/VU guest handler with:
 *        a0 = new_guest_rsp (top of pushed interrupt frame)
 *        a1 = vscause_val
 *
 * On pre-SRET fault-safe rejection: returns negative MILLI_IDT_ERR_* in a0
 * with ZERO guest memory writes and ZERO CSR mutations.
 * ============================================================================
 */

#include "millicode_abi.h"

    .section .text.millicode.hs_idt, "ax", @progbits
    .align 2
    .globl milli_hs_idt_inject
    .type milli_hs_idt_inject, @function
milli_hs_idt_inject:
    beqz    a0, .Lidt_err_null

    /* Load control flags, guest RSP, and fault-safe stack window bounds */
    ld      t0, MILLI_IDT_OFF_FLAGS(a0)
    /* P2-1: Reject non-zero reserved desc->flags[63:3] before mutating state */
    srli    t4, t0, 3
    bnez    t4, .Lidt_err_flags
    ld      t1, MILLI_IDT_OFF_GUEST_RSP(a0)
    ld      t2, MILLI_IDT_OFF_STACK_LO(a0)
    ld      t3, MILLI_IDT_OFF_STACK_HI(a0)

    /* frame_bytes = (flags & HAS_ERR) ? 48 : 40 */
    andi    t4, t0, 1
    li      t5, 40
    slli    t6, t4, 3
    add     t5, t5, t6
    sub     t6, t1, t5              /* t6 = new_rsp = guest_rsp - frame_bytes */

    /* Fault-safe validation BEFORE any write or CSR update:
     *   1. Unsigned underflow: new_rsp >= guest_rsp
     *   2. Lower bound:        new_rsp < stack_limit_lo
     *   3. Upper bound:        guest_rsp > stack_limit_hi
     *   4. 8-byte alignment:   (new_rsp & 7) != 0 */
    bgeu    t6, t1, .Lidt_err_under
    bltu    t6, t2, .Lidt_err_oob
    bgtu    t1, t3, .Lidt_err_oob
    andi    t5, t6, 7
    bnez    t5, .Lidt_err_align

    /* P1-1: Enter atomic HS-mode critical section by masking HS interrupts
     * (sstatus.SIE = 0) before mutating guest stack, out_guest_rsp, or CSRs. */
    csrci   0x100, 2

    /* Load guest frame fields and push 40B or 48B interrupt frame */
    ld      a2, MILLI_IDT_OFF_GUEST_RIP(a0)
    ld      a3, MILLI_IDT_OFF_GUEST_CS(a0)
    ld      a4, MILLI_IDT_OFF_GUEST_RFLAGS(a0)
    ld      a5, MILLI_IDT_OFF_GUEST_SS(a0)

    bnez    t4, .Lidt_push_48

    /* 40-byte frame: [RIP, CS, RFLAGS, RSP, SS] */
    sd      a2, 0(t6)
    sd      a3, 8(t6)
    sd      a4, 16(t6)
    sd      t1, 24(t6)
    sd      a5, 32(t6)
    j       .Lidt_update_csrs

.Lidt_push_48:
    /* 48-byte frame: [ERR, RIP, CS, RFLAGS, RSP, SS] */
    ld      a6, MILLI_IDT_OFF_ERROR_CODE(a0)
    sd      a6, 0(t6)
    sd      a2, 8(t6)
    sd      a3, 16(t6)
    sd      a4, 24(t6)
    sd      t1, 32(t6)
    sd      a5, 40(t6)

.Lidt_update_csrs:
    /* Publish updated guest RSP in descriptor */
    sd      t6, MILLI_IDT_OFF_OUT_RSP(a0)

    /* Load H-ext CSR payloads */
    ld      a1, MILLI_IDT_OFF_VSCAUSE(a0)
    ld      t2, MILLI_IDT_OFF_VSTVAL(a0)
    ld      t3, MILLI_IDT_OFF_HANDLER_PC(a0)

    /* Update real W4 H-ext CSRs: vsepc, vscause, vstval */
    csrw    0x241, a2               /* vsepc   <= guest_rip */
    csrw    0x242, a1               /* vscause <= vscause_val */
    csrw    0x243, t2               /* vstval  <= vstval_val */

    /* Optional virtual interrupt injection via hvip (0x645) */
    andi    t4, t0, 4               /* MILLI_IDT_FLAG_SET_HVIP */
    beqz    t4, .Lidt_skip_hvip
    ld      t5, MILLI_IDT_OFF_HVIP_SET(a0)
    csrs    0x645, t5               /* hvip |= hvip_set_mask */
.Lidt_skip_hvip:

    /* Set HS-mode SRET target PC (sepc = 0x141) */
    csrw    0x141, t3               /* sepc <= idt_handler_pc */

    /* Set hstatus.SPV = 1 (bit 7 = 0x80) so SRET enters V=1 */
    li      t5, 0x80
    csrs    0x600, t5               /* hstatus |= HSTATUS_SPV */

    /* Select VS-mode (SPP=1) vs VU-mode (SPP=0) via sstatus (0x100, bit 8) */
    li      t5, 0x100
    andi    t4, t0, 2               /* MILLI_IDT_FLAG_TARGET_VS */
    beqz    t4, .Lidt_target_vu
    csrs    0x100, t5               /* sstatus.SPP = 1 -> VS-mode */
    j       .Lidt_sret
.Lidt_target_vu:
    csrc    0x100, t5               /* sstatus.SPP = 0 -> VU-mode */

.Lidt_sret:
    /* Deliver new_guest_rsp in a0 and vscause_val in a1 directly to guest.
     * P0-1: Zero all 14 caller-saved/temp GPRs (ra, t0..t6, a2..a7) so no
     * HS-mode return PC, vstval, descriptor pointer, or scratch leaks to VU/VS. */
    mv      a0, t6
    li      ra, 0
    li      t0, 0
    li      t1, 0
    li      t2, 0
    li      t3, 0
    li      t4, 0
    li      t5, 0
    li      t6, 0
    li      a2, 0
    li      a3, 0
    li      a4, 0
    li      a5, 0
    li      a6, 0
    li      a7, 0
    sret

.Lidt_err_null:
    li      a0, MILLI_IDT_ERR_NULL_DESC
    ret
.Lidt_err_under:
    li      a0, MILLI_IDT_ERR_STACK_UNDER
    ret
.Lidt_err_oob:
    li      a0, MILLI_IDT_ERR_STACK_OOB
    ret
.Lidt_err_align:
    li      a0, MILLI_IDT_ERR_STACK_ALIGN
    ret
.Lidt_err_flags:
    li      a0, MILLI_IDT_ERR_BAD_FLAGS
    ret
    .size milli_hs_idt_inject, .-milli_hs_idt_inject
