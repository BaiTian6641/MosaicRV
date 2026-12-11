/* SPDX-License-Identifier: Apache-2.0
 * Chip-specific FreeRTOS RISC-V extensions for Tang Console 138K Mini Mosaic RV v4.
 *
 * Preserves 100% unmodified upstream `FreeRTOS-Kernel` while seamlessly saving/restoring
 * Chimera-Nano guest preemption state (`CSR 0x7C0` `saved_mode_key[15:8]`) across
 * FreeRTOS task switches AND capturing exact hardware ISR entry `mcycle` for jitter!
 *
 * Stack frame alignment:
 *   portCONTEXT_SIZE = 31 * 8 = 248 bytes
 *   portasmADDITIONAL_CONTEXT_SIZE = 1 (8 bytes -> total 256 bytes, EXACT 16-byte aligned!)
 *   Saved frame layout at pxTopOfStack:
 *     f[0]  = mepc
 *     f[1]  = CSR_CHIM_MODE (0x7C0)
 *     f[2]  = mstatus
 *     f[3]  = x1 (ra)
 *     f[4..30] = x5..x31
 *     f[31] = xCriticalNesting
 */
#ifndef __FREERTOS_RISC_V_EXTENSIONS_H__
#define __FREERTOS_RISC_V_EXTENSIONS_H__

#define portasmHAS_SIFIVE_CLINT         0
#define portasmHAS_MTIME                1
#define portasmADDITIONAL_CONTEXT_SIZE  1

.extern g_freertos_isr_entry_cyc
.extern g_freertos_isr_was_guest

.macro portasmSAVE_ADDITIONAL_REGISTERS
    /* Sample exact hardware mcycle for 1 kHz Tick ISR jitter telemetry! */
    csrr    t0, mcycle
    la      t1, g_freertos_isr_entry_cyc
    store_x t0, 0( t1 )

    /* Save Chimera-Nano CSR_CHIM_MODE (0x7C0) and record guest-preemption flag */
    addi    sp, sp, -( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )
    csrr    t0, 0x7C0
    store_x t0, 1 * portWORD_SIZE( sp )
    la      t1, g_freertos_isr_was_guest
    store_x t0, 0( t1 )

    /* Clear saved_mode_key so M-mode ISR and other native tasks never enter guest mode */
    csrw    0x7C0, zero
.endm

.macro portasmRESTORE_ADDITIONAL_REGISTERS
    /* Restore Chimera-Nano saved_mode_key[15:8] (keep mode_key[7:0]==0 so native mret runs!) */
    load_x  t0, 1 * portWORD_SIZE( sp )
    andi    t0, t0, -256
    csrw    0x7C0, t0
    addi    sp, sp, ( portasmADDITIONAL_CONTEXT_SIZE * portWORD_SIZE )
.endm

#endif /* __FREERTOS_RISC_V_EXTENSIONS_H__ */
