/* SPDX-License-Identifier: Apache-2.0
 * Chip-specific FreeRTOS RISC-V extensions for W1.5 Lake Wingra Chimera-Nano v3.2.
 *
 * Preserves 100% unmodified upstream `FreeRTOS-Kernel` while seamlessly saving and
 * restoring ALL 4 compact 64-bit Chimera-Nano v3.2 architectural CSRs (32 B total)
 * across preemptive multi-container FreeRTOS task switches (closing CN-P0-07!):
 *   - 0x7C0 CSR_CHIM_MODE     (pack_id[7:0], saved_pack_id[15:8], flags[47:16],
 *                              bailout_active[48]: 1 while in native C BAILOUT_HELPER!)
 *   - 0x7C7 CSR_CHIM_USTATE   (restartable upc[3:0], pred, tos_head/depth, hook_seq)
 *   - 0x7C8 CSR_CHIM_SP_BOUND (65-bit wrap-safe guest_sp lower/split bounds)
 *   - 0x7C9 CSR_CHIM_VM_CTX   (C VM runtime context pointer for BAILOUT_HELPER)
 *
 * P0-W2-W15-1 (Preempted Native C BAILOUT_HELPER Safety):
 *   When a guest triggers `BAILOUT_HELPER` / `SOFT_FP64_BAILOUT`, hardware sets
 *   `CSR_CHIM_MODE.bailout_active (bit 48) = 1`, `saved_pack_id = P`, `pack_id = 0`.
 *   If an async FreeRTOS tick IRQ or Sv39 trap preempts the native C helper,
 *   hardware preserves `saved_pack_id = P` and `bailout_active = 1`, and this
 *   save/restore sequence preserves bit 48 verbatim (clearing only `pack_id[7:0]`
 *   before `mret`). On `mret`, hardware inspects `bailout_active`:
 *     - `bailout_active == 0` && `saved_pack_id != 0`: atomically enters guest `P`!
 *     - `bailout_active == 1`: returns to the preempted native C helper with
 *       `saved_pack_id = P` intact so its subsequent `CHIMERA.RESUME` succeeds!
 *
 * P1-W2-W15-4 (Non-Colliding Native ISR Stack vs Guest Operand Stack Discipline):
 *   Unmodified upstream `portContext.h` saves a 288-byte context frame (248 B core +
 *   40 B Chimera extension) directly below `x2 (sp)` BEFORE entering this macro.
 *   Therefore, ALL FreeRTOS tasks executing Chimera-Nano v3.2 guests MUST follow
 *   one of two non-overlapping stack disciplines:
 *     1. RECOMMENDED (Zero collision, 0 B extra stack): Configure a dedicated
 *        non-`x2` guest operand stack register in `CSR_CHIM_MODE.guest_sp_reg[37:32]`
 *        (canonical FreeRTOS default: `CHIMERA_V32_FREERTOS_GUEST_SP_REG = 9` (`s1/x9`),
 *        disjoint from native `sp (x2)`, bailout ABI `a0..a3 (x10..x13)`, and eBPF
 *        `R0..R9 (x14..x23)` / `R10 (x8)`!). Native `x2 (sp)` remains exclusively the
 *        FreeRTOS task stack and NEVER overlaps guest ToS spill/fill memory.
 *     2. LEGACY SHARED-`x2` MODE (`guest_sp_reg == 2`): Task stack allocation MUST
 *        reserve at least `CHIMERA_V32_FREERTOS_X2_HEADROOM_BYTES` (352 B = 288 B
 *        FreeRTOS frame + 64 B ToS spill guard) of valid writable RAM strictly BELOW
 *        `CSR_CHIM_SP_BOUND` (`sp_lo_bound`), so an async ISR frame written below `x2`
 *        can NEVER overwrite guest stack words or cross into an unmapped guard page.
 *
 * Strictly RV64IMACBF LP64 (`FP64_INSNS == 0`: zero fld/fsd instructions).
 * Preserves `t0` (`mstatus`) for upstream `portContext.h` FPU/VPU clean-bit hooks.
 *
 * Stack frame alignment (exact 16-byte RISC-V ABI alignment):
 *   portCONTEXT_SIZE               = 31 * 8 = 248 bytes
 *   portasmADDITIONAL_CONTEXT_SIZE =  5 * 8 =  40 bytes (4 CSRs = 32B + 8B align pad)
 *   Total saved task context frame = 36 * 8 = 288 bytes (18 * 16B, EXACT aligned!)
 *   Saved frame layout at pxTopOfStack:
 *     f[0]     = mepc
 *     f[1]     = CSR_CHIM_MODE     (0x7C0, incl. bit 48 bailout_active)
 *     f[2]     = CSR_CHIM_USTATE   (0x7C7)
 *     f[3]     = CSR_CHIM_SP_BOUND (0x7C8)
 *     f[4]     = CSR_CHIM_VM_CTX   (0x7C9)
 *     f[5]     = 0 (16-byte stack alignment pad)
 *     f[6]     = mstatus
 *     f[7]     = x1 (ra)
 *     f[8..34] = x5..x31
 *     f[35]    = xCriticalNesting
 */
#ifndef __FREERTOS_RISC_V_EXTENSIONS_H__
#define __FREERTOS_RISC_V_EXTENSIONS_H__

#define portasmHAS_SIFIVE_CLINT              0
#define portasmHAS_MTIME                     1
#define portasmADDITIONAL_CONTEXT_SIZE       5

#define CHIMERA_V32_CSR_MODE                 0x7C0
#define CHIMERA_V32_CSR_USTATE               0x7C7
#define CHIMERA_V32_CSR_SP_BOUND             0x7C8
#define CHIMERA_V32_CSR_VM_CTX               0x7C9
#define CHIMERA_V32_MODE_BAILOUT_BIT         48
#define CHIMERA_V32_FREERTOS_GUEST_SP_REG    9    /* Dedicated s1/x9 (disjoint from native x2 sp!) */
#define CHIMERA_V32_FREERTOS_ISR_FRAME_BYTES 288  /* 36 * 8 B exact FreeRTOS + Chimera frame */
#define CHIMERA_V32_FREERTOS_X2_HEADROOM_BYTES 352 /* 288 B ISR frame + 64 B ToS spill guard */

.extern g_freertos_isr_entry_cyc
.extern g_freertos_isr_was_guest

.macro portasmSAVE_ADDITIONAL_REGISTERS
    /* Sample exact hardware mcycle for Tick ISR latency telemetry (preserve t0 = mstatus) */
    csrr    t1, mcycle
    la      t2, g_freertos_isr_entry_cyc
    store_x t1, 0( t2 )

    /* Allocate 40B (32B for 4 x 64b Chimera v3.2 CSRs + 8B 16-byte ABI alignment pad) */
    addi    sp, sp, -( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )

    /* Save all 4 compact 64-bit Chimera-Nano v3.2 context CSRs (32 bytes, incl. bit 48 bailout_active) */
    csrr    t1, 0x7C0
    store_x t1, 1 * portWORD_SIZE( sp )
    la      t2, g_freertos_isr_was_guest
    store_x t1, 0( t2 )

    csrr    t1, 0x7C7
    store_x t1, 2 * portWORD_SIZE( sp )

    csrr    t1, 0x7C8
    store_x t1, 3 * portWORD_SIZE( sp )

    csrr    t1, 0x7C9
    store_x t1, 4 * portWORD_SIZE( sp )

    store_x x0, 5 * portWORD_SIZE( sp )

    /* Quiesce Chimera mode & micro-PC so M-mode ISR and native tasks stay strictly native */
    csrw    0x7C0, x0
    csrw    0x7C7, x0
.endm

.macro portasmRESTORE_ADDITIONAL_REGISTERS
    /* Restore VM context, stack guard bounds, and restartable micro-PC / ToS USTATE */
    load_x  t1, 4 * portWORD_SIZE( sp )
    csrw    0x7C9, t1

    load_x  t1, 3 * portWORD_SIZE( sp )
    csrw    0x7C8, t1

    load_x  t1, 2 * portWORD_SIZE( sp )
    csrw    0x7C7, t1

    /* Restore CSR_CHIM_MODE keeping active pack_id[7:0]==0 while preserving saved_pack_id[15:8]
     * and bailout_active[48]. Native mret then atomically restores guest pack_id when
     * bailout_active==0, or resumes the preempted native C BAILOUT_HELPER when bailout_active==1! */
    load_x  t1, 1 * portWORD_SIZE( sp )
    andi    t1, t1, -256
    csrw    0x7C0, t1

    addi    sp, sp, ( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )
.endm

#endif /* __FREERTOS_RISC_V_EXTENSIONS_H__ */
