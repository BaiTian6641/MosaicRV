/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/millicode/millicode_abi.h -- W4 Chimera-Omni v3.1 Phase 5A
 * Write-Locked <= 16 KiB Native RV64 Millicode ROM Binary ABI Contract
 *
 * Shared across RV64 assembly (.S), freestanding C (.c), and C++ testbench.
 * Zero guest ISA opcodes (R01 == 0), zero external libc dependencies.
 * ============================================================================
 */

#ifndef MOSAIC_W4_V31_MILLICODE_ABI_H_
#define MOSAIC_W4_V31_MILLICODE_ABI_H_

/* Header identification & size limits */
#define MILLICODE_MAGIC             0x4D435633U  /* "MCV3" */
#define MILLICODE_VERSION           0x00030100U  /* v3.1.0 */
#define MILLICODE_MAX_BYTES         16384U       /* 16 KiB write-locked ROM */
#define MILLICODE_HEADER_BYTES      64U          /* 0x00..0x3F */
#define MILLICODE_OFFSET_TABLE_OFF  0x40U        /* 16 x uint32_t offsets */
#define MILLICODE_JUMP_TABLE_OFF    0x80U        /* 16 x 4B direct jumps */
#define MILLICODE_ENTRY_COUNT       16U

/* Feature flags in header.flags */
#define MILLICODE_FEAT_FP80_X87     (1U << 0)
#define MILLICODE_FEAT_RVV10_STR    (1U << 1)
#define MILLICODE_FEAT_HS_IDT       (1U << 2)
#define MILLICODE_FEAT_CRC32C       (1U << 3)

/* Fixed dispatch table entry IDs (0..15) */
#define MILLI_ID_FSIN               0U
#define MILLI_ID_FCOS               1U
#define MILLI_ID_FSINCOS            2U
#define MILLI_ID_FPTAN              3U
#define MILLI_ID_FPATAN             4U
#define MILLI_ID_F2XM1              5U
#define MILLI_ID_FYL2X              6U
#define MILLI_ID_FYL2XP1            7U
#define MILLI_ID_FPREM              8U
#define MILLI_ID_FPREM1             9U
#define MILLI_ID_REP_MOVSB          10U
#define MILLI_ID_REP_STOSB          11U
#define MILLI_ID_REP_CMPSB          12U
#define MILLI_ID_REP_SCASB          13U
#define MILLI_ID_HS_IDT_INJECT      14U
#define MILLI_ID_VERIFY_CRC32C      15U

/* x87 condition code & IEEE fflags packed status word */
#define MILLI_CC_C0                 (1ULL << 0)
#define MILLI_CC_C1                 (1ULL << 1)
#define MILLI_CC_C2                 (1ULL << 2)
#define MILLI_CC_C3                 (1ULL << 3)
#define MILLI_FF_NX                 (1ULL << 8)
#define MILLI_FF_UF                 (1ULL << 9)
#define MILLI_FF_OF                 (1ULL << 10)
#define MILLI_FF_DZ                 (1ULL << 11)
#define MILLI_FF_NV                 (1ULL << 12)

/* HS-mode IDT descriptor field byte offsets (matches millicode_idt_desc_t) */
#define MILLI_IDT_OFF_GUEST_RIP     0x00
#define MILLI_IDT_OFF_GUEST_CS      0x08
#define MILLI_IDT_OFF_GUEST_RFLAGS  0x10
#define MILLI_IDT_OFF_GUEST_RSP     0x18
#define MILLI_IDT_OFF_GUEST_SS      0x20
#define MILLI_IDT_OFF_ERROR_CODE    0x28
#define MILLI_IDT_OFF_STACK_LO      0x30
#define MILLI_IDT_OFF_STACK_HI      0x38
#define MILLI_IDT_OFF_HANDLER_PC    0x40
#define MILLI_IDT_OFF_VSCAUSE       0x48
#define MILLI_IDT_OFF_VSTVAL        0x50
#define MILLI_IDT_OFF_HVIP_SET      0x58
#define MILLI_IDT_OFF_FLAGS         0x60
#define MILLI_IDT_OFF_OUT_RSP       0x68
#define MILLI_IDT_DESC_SIZE         0x70

/* HS-mode IDT injection flags */
#define MILLI_IDT_FLAG_HAS_ERR      (1ULL << 0)  /* Push 48B frame incl. err */
#define MILLI_IDT_FLAG_TARGET_VS    (1ULL << 1)  /* 1=VS (V=1,S), 0=VU (V=1,U) */
#define MILLI_IDT_FLAG_SET_HVIP     (1ULL << 2)  /* csrs hvip, hvip_set_mask */

/* HS-mode IDT injection error return codes (returned only on pre-SRET fault) */
#define MILLI_IDT_ERR_NULL_DESC     (-1)
#define MILLI_IDT_ERR_STACK_UNDER   (-2)
#define MILLI_IDT_ERR_STACK_OOB     (-3)
#define MILLI_IDT_ERR_STACK_ALIGN   (-4)
#define MILLI_IDT_ERR_BAD_FLAGS     (-5)

#ifndef __ASSEMBLER__

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Fixed 64-byte ROM header at offset 0x00 */
typedef struct {
    uint32_t magic;              /* 0x00: MILLICODE_MAGIC ("MCV3") */
    uint32_t version;            /* 0x04: MILLICODE_VERSION (0x00030100) */
    uint32_t size_bytes;         /* 0x08: Exact binary size (<= 16384, 8B aligned) */
    uint32_t entry_count;        /* 0x0C: MILLICODE_ENTRY_COUNT (16) */
    uint32_t crc32c;             /* 0x10: Castagnoli CRC-32C (field zeroed in hash) */
    uint32_t flags;              /* 0x14: MILLICODE_FEAT_* bitmask */
    uint32_t offset_table_off;   /* 0x18: 0x40 */
    uint32_t jump_table_off;     /* 0x1C: 0x80 */
    uint32_t code_bytes;         /* 0x20: Text section byte count */
    uint32_t rodata_bytes;       /* 0x24: Rodata/table section byte count */
    uint32_t reserved[6];        /* 0x28..0x3F: zero */
} millicode_rom_header_t;

/* 80-bit extended precision float stored in 16-byte aligned memory slot */
typedef struct {
    uint64_t mant;               /* 64-bit significand (bit 63 = explicit J-bit) */
    uint16_t sign_exp;           /* bit 15 = sign, bits [14:0] = biased exp (16383) */
    uint16_t pad[3];             /* zero padding */
} fp80_t;

/* Uniform result envelope for 1-output and 2-output FP80 millicode routines */
typedef struct {
    uint64_t mant0;
    uint64_t se0;
    uint64_t mant1;
    uint64_t se1;
    uint64_t status;             /* bits [3:0] = {C3,C2,C1,C0}, [12:8] = fflags */
} millicode_fp80_res_t;

/* HS-mode Guest IDT / Virtual Interrupt Injection descriptor */
typedef struct {
    uint64_t guest_rip;          /* +0x00 */
    uint64_t guest_cs;           /* +0x08 */
    uint64_t guest_rflags;       /* +0x10 */
    uint64_t guest_rsp;          /* +0x18 */
    uint64_t guest_ss;           /* +0x20 */
    uint64_t error_code;         /* +0x28 */
    uint64_t stack_limit_lo;     /* +0x30 */
    uint64_t stack_limit_hi;     /* +0x38 */
    uint64_t idt_handler_pc;     /* +0x40 */
    uint64_t vscause_val;        /* +0x48 */
    uint64_t vstval_val;         /* +0x50 */
    uint64_t hvip_set_mask;      /* +0x58 */
    uint64_t flags;              /* +0x60 */
    uint64_t out_guest_rsp;      /* +0x68 */
} millicode_idt_desc_t;

/* Direct RV64 ABI entry points (callable via ROM_BASE + 0x80 + 4*ID)
 *
 * FP80 1-input (fsin, fcos, fsincos, fptan, f2xm1):
 *   void fn(uint64_t a0_mant, uint64_t a1_sign_exp, millicode_fp80_res_t *a2_out)
 *
 * FP80 2-input (fpatan(y,x), fyl2x(y,x), fyl2xp1(y,x), fprem(a,b), fprem1(a,b)):
 *   void fn(uint64_t a0_m0, uint64_t a1_se0, uint64_t a2_m1, uint64_t a3_se1,
 *           millicode_fp80_res_t *a4_out)
 *
 * RVV 1.0 String Ops:
 *   milli_rep_movsb(a0=rdi, a1=rsi, a2=rcx, a3=df)
 *     -> Out: a0=final_rdi, a1=final_rsi, a2=0
 *   milli_rep_stosb(a0=rdi, a1=al,  a2=rcx, a3=df)
 *     -> Out: a0=final_rdi, a1=0
 *   milli_rep_cmpsb(a0=rsi, a1=rdi, a2=rcx, a3=df, a4=repne)
 *     -> Out: a0=final_rsi, a1=final_rdi, a2=final_rcx, a3=zf, a4=diff
 *   milli_rep_scasb(a0=rdi, a1=al,  a2=rcx, a3=df, a4=repne)
 *     -> Out: a0=final_rdi, a1=final_rcx, a2=zf, a3=diff
 *
 * HS-mode Guest IDT Injection:
 *   milli_hs_idt_inject(a0=const millicode_idt_desc_t* desc)
 *     -> On success: pushes 40B/48B frame, updates vsepc/vscause/vstval/hvip/sepc/hstatus/sstatus,
 *        executes SRET into VS/VU with a0=new_guest_rsp, a1=vscause_val!
 *     -> On fault-safe rejection: returns negative MILLI_IDT_ERR_* in a0 without SRET.
 *
 * Self-integrity CRC-32C check:
 *   milli_verify_crc32c(a0=rom_base)
 *     -> Out: a0=0 on PASS (non-zero mismatch code on FAIL), a1=computed_crc32c
 */

#ifdef __cplusplus
}
#endif

#endif /* !__ASSEMBLER__ */
#endif /* MOSAIC_W4_V31_MILLICODE_ABI_H_ */
