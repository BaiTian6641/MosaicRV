/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * verify/arm7_vm_bench/thumb2_sw_vm.h -- Portable Bare-Metal ARMv7-M / Thumb-2
 * Software Interpreter VM (16-bit Thumb + 32-bit Thumb-2 + APSR NZCV + IT).
 *
 * Designed for both host verification (-DHOST_STANDALONE) and bare-metal RV64
 * (-O3, computed-goto dispatch, zero heap allocations, zero FP64).
 * ============================================================================ */
#ifndef THUMB2_SW_VM_H_
#define THUMB2_SW_VM_H_

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Return sentinel matching W1.5 Chimera-Nano HW Thumb-2 (CSR 0x7D3 = 0xFFFFFFFE) */
#define THUMB2_VM_RET_SENTINEL  0xFFFFFFFEU
#define THUMB2_VM_LR_INIT       0xFFFFFFFFU
#define THUMB2_VM_DEFAULT_MEMSZ 0x00010000U  /* 64 KiB linear guest arena */
#define THUMB2_VM_GUARD_PAD     8U           /* Guard bytes past mem_size */

typedef enum {
    THUMB2_VM_OK          = 0,
    THUMB2_VM_ERR_UNSUP   = 1,
    THUMB2_VM_ERR_MAXINSN = 2,
    THUMB2_VM_ERR_BADARG  = 3
} thumb2_vm_status_t;

typedef struct {
    uint8_t  *mem;           /* Linear guest RAM (power-of-2 size + 8B guard pad) */
    uint32_t  mem_size;      /* Must be power of 2 (e.g., 65536) */
    uint32_t  r[16];         /* Architectural r0..r15 (r13=SP, r14=LR, r15=PC) */
    uint32_t  pc;            /* Current guest PC (even byte offset) */
    uint32_t  apsr;          /* Packed NZCV in bits [31:28] */
    uint32_t  it_state;      /* ARMv7-M ITSTATE[7:0] */
    uint64_t  guest_insns;   /* Exact retired guest Thumb-2 instruction count */
    uint32_t  fault_pc;      /* PC of faulting/unsupported instruction if err != 0 */
    uint32_t  fault_hw0;     /* First halfword of faulting instruction */
    uint32_t  fault_hw1;     /* Second halfword (if 32-bit) of faulting instruction */
} thumb2_vm_t;

/* Reset VM architectural state and attach caller-supplied guest RAM arena.
 * `mem_buf` must be at least 16-byte aligned and have size >= mem_size + 8. */
int thumb2_vm_init(thumb2_vm_t *vm, uint8_t *mem_buf, uint32_t mem_size);

/* Load a flat binary image at `code_off`, set entry registers/SP/LR/PC, and run
 * faithfully until return to THUMB2_VM_RET_SENTINEL or `max_insns` reached. */
thumb2_vm_status_t thumb2_vm_run(thumb2_vm_t *vm, uint64_t max_insns);

#ifdef __cplusplus
}
#endif

#endif /* THUMB2_SW_VM_H_ */
