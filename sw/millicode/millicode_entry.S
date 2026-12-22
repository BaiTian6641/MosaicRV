/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/millicode/millicode_entry.S -- W4 v3.1 Phase 5A Millicode ROM Header,
 * Fixed-Offset Dispatch Table, Direct Jump Trampolines, and On-Core CRC-32C
 * Self-Verification Routine.
 * ============================================================================
 */

#include "millicode_abi.h"

    .section .millicode.hdr, "a", @progbits
    .globl __millicode_hdr
__millicode_hdr:
    /* 0x00 */ .word MILLICODE_MAGIC
    /* 0x04 */ .word MILLICODE_VERSION
    /* 0x08 */ .word (__millicode_end - __millicode_start)
    /* 0x0C */ .word MILLICODE_ENTRY_COUNT
    /* 0x10 */ .word 0x00000000 /* Patched by build_millicode.py with Castagnoli CRC-32C */
    /* 0x14 */ .word (MILLICODE_FEAT_FP80_X87 | MILLICODE_FEAT_RVV10_STR | MILLICODE_FEAT_HS_IDT | MILLICODE_FEAT_CRC32C)
    /* 0x18 */ .word MILLICODE_OFFSET_TABLE_OFF
    /* 0x1C */ .word MILLICODE_JUMP_TABLE_OFF
    /* 0x20 */ .word (__millicode_text_end - __millicode_text_start)
    /* 0x24 */ .word (__millicode_rodata_end - __millicode_rodata_start)
    /* 0x28..0x3F */
    .word 0, 0, 0, 0, 0, 0

    /* Fixed offset table at 0x40..0x7F: 16 x uint32_t byte offsets from ROM base */
    .section .millicode.offsets, "a", @progbits
    .globl __millicode_offset_table
__millicode_offset_table:
    .word (milli_fsin          - __millicode_start)  /*  0 */
    .word (milli_fcos          - __millicode_start)  /*  1 */
    .word (milli_fsincos       - __millicode_start)  /*  2 */
    .word (milli_fptan         - __millicode_start)  /*  3 */
    .word (milli_fpatan        - __millicode_start)  /*  4 */
    .word (milli_f2xm1         - __millicode_start)  /*  5 */
    .word (milli_fyl2x         - __millicode_start)  /*  6 */
    .word (milli_fyl2xp1       - __millicode_start)  /*  7 */
    .word (milli_fprem         - __millicode_start)  /*  8 */
    .word (milli_fprem1        - __millicode_start)  /*  9 */
    .word (milli_rep_movsb     - __millicode_start)  /* 10 */
    .word (milli_rep_stosb     - __millicode_start)  /* 11 */
    .word (milli_rep_cmpsb     - __millicode_start)  /* 12 */
    .word (milli_rep_scasb     - __millicode_start)  /* 13 */
    .word (milli_hs_idt_inject - __millicode_start)  /* 14 */
    .word (milli_verify_crc32c - __millicode_start)  /* 15 */

    /* Direct 4-byte-stride jump trampoline table at 0x80..0xBF */
    .section .millicode.jumps, "ax", @progbits
    .option push
    .option norvc
    .globl __millicode_jump_table
__millicode_jump_table:
    j milli_fsin           /* 0x80 + 0x00 (ID  0) */
    j milli_fcos           /* 0x80 + 0x04 (ID  1) */
    j milli_fsincos        /* 0x80 + 0x08 (ID  2) */
    j milli_fptan          /* 0x80 + 0x0C (ID  3) */
    j milli_fpatan         /* 0x80 + 0x10 (ID  4) */
    j milli_f2xm1          /* 0x80 + 0x14 (ID  5) */
    j milli_fyl2x          /* 0x80 + 0x18 (ID  6) */
    j milli_fyl2xp1        /* 0x80 + 0x1C (ID  7) */
    j milli_fprem          /* 0x80 + 0x20 (ID  8) */
    j milli_fprem1         /* 0x80 + 0x24 (ID  9) */
    j milli_rep_movsb      /* 0x80 + 0x28 (ID 10) */
    j milli_rep_stosb      /* 0x80 + 0x2C (ID 11) */
    j milli_rep_cmpsb      /* 0x80 + 0x30 (ID 12) */
    j milli_rep_scasb      /* 0x80 + 0x34 (ID 13) */
    j milli_hs_idt_inject  /* 0x80 + 0x38 (ID 14) */
    j milli_verify_crc32c  /* 0x80 + 0x3C (ID 15) */
    .option pop

/* ============================================================================
 * milli_verify_crc32c(a0 = rom_base)
 * Verifies magic, version, size_bytes <= 16384, and reflected Castagnoli
 * CRC-32C (poly 0x82F63B78, init 0xFFFFFFFF, final ~crc) with header.crc32c
 * bytes [0x10..0x13] hashed as 0x00.
 * Returns: a0 = 0 on PASS, non-zero error code on FAIL; a1 = computed CRC-32C.
 * ============================================================================
 */
    .section .text.millicode.crc32c, "ax", @progbits
    .align 2
    .globl milli_verify_crc32c
    .type milli_verify_crc32c, @function
milli_verify_crc32c:
    /* P1-2: Reject NULL rom_base before any memory load */
    beqz    a0, .Lcrc_bad_hdr

    /* Check magic */
    lwu     t0, 0(a0)
    li      t1, MILLICODE_MAGIC
    bne     t0, t1, .Lcrc_bad_magic

    /* P1-2: Check version == MILLICODE_VERSION */
    lwu     t0, 4(a0)
    li      t1, MILLICODE_VERSION
    bne     t0, t1, .Lcrc_bad_hdr

    /* Check size_bytes in [0xC0, 16384] and 8-byte aligned */
    lwu     t2, 8(a0)
    li      t1, 0xC0
    bltu    t2, t1, .Lcrc_bad_size
    li      t1, MILLICODE_MAX_BYTES
    bgtu    t2, t1, .Lcrc_bad_size
    andi    t5, t2, 7
    bnez    t5, .Lcrc_bad_size

    /* P1-2: Check entry_count == MILLICODE_ENTRY_COUNT (16) */
    lwu     t0, 12(a0)
    li      t1, MILLICODE_ENTRY_COUNT
    bne     t0, t1, .Lcrc_bad_hdr

    /* P1-2: Check code_bytes != 0 and 0xC0 + code_bytes + rodata_bytes <= size_bytes
     * using 64-bit zero-extended arithmetic (prevents 32-bit wrap bypass) */
    lwu     t0, 32(a0)
    beqz    t0, .Lcrc_bad_size
    lwu     t1, 36(a0)
    add     t0, t0, t1
    addi    t0, t0, 0xC0
    bgtu    t0, t2, .Lcrc_bad_size

    /* Load expected crc32c */
    lwu     t6, 16(a0)

    /* Fast 4-bit nibble-table Castagnoli CRC-32C (poly 0x82F63B78) over [0 .. size_bytes) */
    li      t0, 0xFFFFFFFF          /* crc = 0xFFFFFFFF */
    slli    t0, t0, 32
    srli    t0, t0, 32
    lla     t3, .Lcrc32c_nib_tab
    li      t4, 0                   /* i = 0 */

.Lcrc_byte_loop:
    add     t5, a0, t4
    lbu     t1, 0(t5)
    /* Mask header.crc32c field [16..19] to 0x00 during CRC computation */
    addi    t5, t4, -16
    sltiu   t5, t5, 4
    czero.nez t1, t1, t5

    /* Low nibble */
    xor     t0, t0, t1
    andi    t5, t0, 0xF
    sh2add  t5, t5, t3
    lwu     t5, 0(t5)
    srli    t0, t0, 4
    xor     t0, t0, t5

    /* High nibble */
    andi    t5, t0, 0xF
    sh2add  t5, t5, t3
    lwu     t5, 0(t5)
    srli    t0, t0, 4
    xor     t0, t0, t5

    addi    t4, t4, 1
    bltu    t4, t2, .Lcrc_byte_loop

    /* Final XOR with 0xFFFFFFFF */
    not     t0, t0
    slli    t0, t0, 32
    srli    a1, t0, 32              /* a1 = computed CRC-32C */
    xor     a0, a1, t6              /* 0 if match, non-zero if mismatch */
    snez    a0, a0
    ret

.Lcrc_bad_magic:
    li      a0, 2
    li      a1, 0
    ret

.Lcrc_bad_size:
    li      a0, 3
    li      a1, 0
    ret

.Lcrc_bad_hdr:
    li      a0, 4
    li      a1, 0
    ret
    .size milli_verify_crc32c, .-milli_verify_crc32c

    .section .rodata.millicode.crc32c, "a", @progbits
    .align 2
.Lcrc32c_nib_tab:
    .word 0x00000000, 0x105EC76F, 0x20BD8EDE, 0x30E349B1
    .word 0x417B1DBC, 0x5125DAD3, 0x61C69362, 0x7198540D
    .word 0x82F63B78, 0x92A8FC17, 0xA24BB5A6, 0xB21572C9
    .word 0xC38D26C4, 0xD3D3E1AB, 0xE330A81A, 0xF36E6F75
