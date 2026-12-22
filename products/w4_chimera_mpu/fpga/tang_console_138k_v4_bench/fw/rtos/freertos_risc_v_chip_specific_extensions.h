/* SPDX-License-Identifier: Apache-2.0
 * Chip-specific FreeRTOS RISC-V extensions for W1.5 Lake Wingra Chimera-Nano v3.2.
 *
 * Preserves 100% unmodified upstream `FreeRTOS-Kernel` while seamlessly saving and
 * restoring ALL 4 compact 64-bit Chimera-Nano v3.2 architectural CSRs (32 B total)
 * across preemptive multi-container FreeRTOS task switches (closing CN-P0-07!):
 *   - 0x7C0 CSR_CHIM_MODE     (pack_id, saved_pack_id, mode/tos/ic/bailout/rt flags)
 *   - 0x7C7 CSR_CHIM_USTATE   (restartable upc[3:0], pred, tos_head/depth, hook_seq)
 *   - 0x7C8 CSR_CHIM_SP_BOUND (65-bit wrap-safe guest_sp lower/split bounds)
 *   - 0x7C9 CSR_CHIM_VM_CTX   (C VM runtime context pointer for BAILOUT_HELPER)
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
 *     f[1]     = CSR_CHIM_MODE     (0x7C0)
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

#define portasmHAS_SIFIVE_CLINT         0
#define portasmHAS_MTIME                1
#define portasmADDITIONAL_CONTEXT_SIZE  5

#define CHIMERA_V32_CSR_MODE            0x7C0
#define CHIMERA_V32_CSR_USTATE          0x7C7
#define CHIMERA_V32_CSR_SP_BOUND        0x7C8
#define CHIMERA_V32_CSR_VM_CTX          0x7C9

.extern g_freertos_isr_entry_cyc
.extern g_freertos_isr_was_guest

.macro portasmSAVE_ADDITIONAL_REGISTERS
    /* Sample exact hardware mcycle for Tick ISR latency telemetry (preserve t0 = mstatus) */
    csrr    t1, mcycle
    la      t2, g_freertos_isr_entry_cyc
    store_x t1, 0( t2 )

    /* Allocate 40B (32B for 4 x 64b Chimera v3.2 CSRs + 8B 16-byte ABI alignment pad) */
    addi    sp, sp, -( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )

    /* Save all 4 compact 64-bit Chimera-Nano v3.2 context CSRs (32 bytes) */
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

    /* Restore CSR_CHIM_MODE keeping active pack_id[7:0]==0 so native mret runs and
     * hardware atomically restores pack_id <= saved_pack_id[15:8] + arms upc resume! */
    load_x  t1, 1 * portWORD_SIZE( sp )
    andi    t1, t1, -256
    csrw    0x7C0, t1

    addi    sp, sp, ( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )
.endm

#endif /* __FREERTOS_RISC_V_EXTENSIONS_H__ */
