/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/chimera_stack/thunklibs/chimera_thunks.S
 * W4 Chimera-Omni v3.1 Phase 6A -- Domain 3: Real Native RV64 ThunkLibs Entry
 * Trampolines & Millicode Dispatchers (UOP_CALL_NATIVE -> Native -> CHIMERA.RET)
 *
 * Execution Contract:
 *   - Entered from Guest Mode via 1-cycle UOP_CALL_NATIVE (U -> U, 0 traps!).
 *   - On entry, hardware has ALREADY atomically swapped x2 (guest SP) <-> e6
 *     (native SP). Thus `sp` (`x2`) is the clean native RV64 stack pointer, and
 *     guest stack pointer is safely preserved in `e6`!
 *   - Every thunk preserves `ra`, `s0..s1`, and restores `sp` to exact entry
 *     value before executing `CHIMERA.RET` (0x0200000B), which atomically swaps
 *     x2 <-> e6 back and resumes guest execution at `uchimera_ret_pc` (0x804)!
 *
 * Zero hardcoded guest opcodes (R01 == 0). Zero external libc dependencies.
 * ============================================================================
 */

#include "chimera_thunk_abi.h"

.macro CHIMERA_RET
    .word CHIMERA_INSN_RET_DEFAULT
.endm

/* Load configured 16 KiB Millicode ROM base from PIC header at offset 0x10 */
.macro LOAD_MILLI_BASE rd
    lla     \rd, _thunk_header
    ld      \rd, THUNK_HDR_OFF_MILLI_BASE(\rd)
.endm

/* ============================================================================
 * Fixed 64-byte PIC Header (0x00..0x3F) + Fixed Jump Table (0x40..0x5F)
 * ============================================================================ */
    .section .thunk.hdr, "a", @progbits
    .align 3
    .globl _thunk_header
_thunk_header:
    .word   THUNKLIB_MAGIC
    .word   THUNKLIB_VERSION
    .word   THUNKLIB_ENTRY_COUNT
    .word   0x0000000F
    .quad   THUNKLIB_DEFAULT_MILLI_BASE
    .quad   0, 0, 0, 0, 0

    .section .thunk.jtab, "ax", @progbits
    .option push
    .option norvc
    .align 2
    .globl _thunk_jump_table
_thunk_jump_table:
    j       thunk_nop_ping          /* ID 0: +0x40 */
    j       thunk_memcpy            /* ID 1: +0x44 */
    j       thunk_memset            /* ID 2: +0x48 */
    j       thunk_sin_fp80          /* ID 3: +0x4C */
    j       thunk_atan2_fp80        /* ID 4: +0x50 */
    j       thunk_crc32c            /* ID 5: +0x54 */
    j       thunk_posix_write       /* ID 6: +0x58 */
    j       thunk_vulkan_cmd_submit /* ID 7: +0x5C */
    .option pop

/* ============================================================================
 * Fixed-Offset Bounds-Checked Dispatcher (+0x60)
 *   In:  t0 = thunk_id (0..THUNKLIB_ENTRY_COUNT-1), a0..a4 = thunk args
 *   Out: Dispatches to jump table entry; OOB ID returns CHIMERA_THUNK_EINVAL!
 * ============================================================================ */
    .section .thunk.dispatch, "ax", @progbits
    .align 2
    .globl thunk_dispatch
thunk_dispatch:
    li      t1, THUNKLIB_ENTRY_COUNT
    bgeu    t0, t1, .Lthunk_bad_id
    lla     t2, _thunk_jump_table
    slli    t1, t0, 2
    add     t2, t2, t1
    jr      t2
.Lthunk_bad_id:
    li      a0, CHIMERA_THUNK_EINVAL
    CHIMERA_RET

/* ============================================================================
 * Thunk Entrypoints (All exit via 1-cycle CHIMERA.RET with 0 kernel traps)
 * ============================================================================ */
    .section .text.thunk.ops, "ax", @progbits

/* ID 0: thunk_nop_ping() -- minimal zero-stack CALL_NATIVE -> CHIMERA.RET probe
 * Also writes current native sp into a1 so caller can verify exact x2<->e6 swap! */
    .align 2
    .globl thunk_nop_ping
thunk_nop_ping:
    mv      a1, sp
    li      a0, 0x54484B33
    CHIMERA_RET

/* ID 1: thunk_memcpy(a0=dst, a1=src, a2=len) -> a0=dst (or EINVAL on NULL with len>0)
 * Dispatches directly into certified 16 KiB Millicode RVV 1.0 milli_rep_movsb! */
    .align 2
    .globl thunk_memcpy
thunk_memcpy:
    beqz    a2, .Lmemcpy_zero
    beqz    a0, .Lthunk_null_err
    beqz    a1, .Lthunk_null_err
    addi    sp, sp, -32
    sd      ra, 24(sp)
    sd      s0, 16(sp)
    mv      s0, a0                  /* preserve original dst */
    li      a3, 0                   /* df = 0 (forward copy) */
    LOAD_MILLI_BASE t0
    addi    t0, t0, THUNK_MILLI_JMP_REP_MOVSB
    jalr    ra, t0, 0
    mv      a0, s0                  /* return original dst per C memcpy ABI */
    ld      s0, 16(sp)
    ld      ra, 24(sp)
    addi    sp, sp, 32
.Lmemcpy_zero:
    CHIMERA_RET

/* ID 2: thunk_memset(a0=dst, a1=val, a2=len) -> a0=dst (or EINVAL on NULL with len>0)
 * Dispatches directly into certified 16 KiB Millicode RVV 1.0 milli_rep_stosb! */
    .align 2
    .globl thunk_memset
thunk_memset:
    beqz    a2, .Lmemset_zero
    beqz    a0, .Lthunk_null_err
    addi    sp, sp, -32
    sd      ra, 24(sp)
    sd      s0, 16(sp)
    mv      s0, a0                  /* preserve original dst */
    andi    a1, a1, 0xFF
    li      a3, 0                   /* df = 0 (forward fill) */
    LOAD_MILLI_BASE t0
    addi    t0, t0, THUNK_MILLI_JMP_REP_STOSB
    jalr    ra, t0, 0
    mv      a0, s0                  /* return original dst per C memset ABI */
    ld      s0, 16(sp)
    ld      ra, 24(sp)
    addi    sp, sp, 32
.Lmemset_zero:
    CHIMERA_RET

/* ID 3: thunk_sin_fp80(a0=mant, a1=sign_exp, a2=millicode_fp80_res_t *out) -> a0=0
 * Dispatches directly into certified 16 KiB Millicode milli_fsin (<= 0.500 ULP)! */
    .align 2
    .globl thunk_sin_fp80
thunk_sin_fp80:
    beqz    a2, .Lthunk_null_err
    addi    sp, sp, -32
    sd      ra, 24(sp)
    LOAD_MILLI_BASE t0
    addi    t0, t0, THUNK_MILLI_JMP_FSIN
    jalr    ra, t0, 0
    li      a0, CHIMERA_THUNK_OK
    ld      ra, 24(sp)
    addi    sp, sp, 32
    CHIMERA_RET

/* ID 4: thunk_atan2_fp80(a0=y_m, a1=y_se, a2=x_m, a3=x_se, a4=out) -> a0=0
 * Dispatches directly into certified 16 KiB Millicode milli_fpatan (<= 0.500 ULP)! */
    .align 2
    .globl thunk_atan2_fp80
thunk_atan2_fp80:
    beqz    a4, .Lthunk_null_err
    addi    sp, sp, -32
    sd      ra, 24(sp)
    LOAD_MILLI_BASE t0
    addi    t0, t0, THUNK_MILLI_JMP_FPATAN
    jalr    ra, t0, 0
    li      a0, CHIMERA_THUNK_OK
    ld      ra, 24(sp)
    addi    sp, sp, 32
    CHIMERA_RET

.Lthunk_null_err:
    li      a0, CHIMERA_THUNK_EINVAL
    CHIMERA_RET

/* ID 5: thunk_crc32c(a0=buf, a1=len, a2=init_crc) -> a0=crc32c */
    .align 2
    .globl thunk_crc32c
thunk_crc32c:
    addi    sp, sp, -32
    sd      ra, 24(sp)
    call    thunk_crc32c_impl
    ld      ra, 24(sp)
    addi    sp, sp, 32
    CHIMERA_RET

/* ID 6: thunk_posix_write(a0=chimera_posix_write_desc_t *desc) -> a0=written */
    .align 2
    .globl thunk_posix_write
thunk_posix_write:
    addi    sp, sp, -32
    sd      ra, 24(sp)
    call    thunk_posix_write_impl
    ld      ra, 24(sp)
    addi    sp, sp, 32
    CHIMERA_RET

/* ID 7: thunk_vulkan_cmd_submit(a0=chimera_vk_submit_desc_t *desc) -> a0=vk_result */
    .align 2
    .globl thunk_vulkan_cmd_submit
thunk_vulkan_cmd_submit:
    addi    sp, sp, -32
    sd      ra, 24(sp)
    call    thunk_vulkan_cmd_submit_impl
    ld      ra, 24(sp)
    addi    sp, sp, 32
    CHIMERA_RET
