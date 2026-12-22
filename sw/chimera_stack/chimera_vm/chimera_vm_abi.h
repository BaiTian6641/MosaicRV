/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/chimera_stack/chimera_vm/chimera_vm_abi.h
 * W4 Chimera-Omni v3.1 Phase 6A -- Domain 1: Chimera-VM Hypervisor ABI
 *
 * 100% aligned with certified W4 v3.1 RTL (`rtl/core/backend/mosaic_csr.sv`,
 * `rtl/core/mmu/mosaic_mmu_v31.sv`, `rtl/core/mmu/mosaic_ptw.sv`) and Phase 5A
 * <= 16 KiB Write-Locked Millicode ROM (`sw/millicode/millicode_abi.h`).
 *
 * Zero hardcoded guest opcodes (R01 == 0). Zero middle-dot characters.
 * ============================================================================
 */

#ifndef MOSAIC_W4_V31_CHIMERA_VM_ABI_H_
#define MOSAIC_W4_V31_CHIMERA_VM_ABI_H_

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * 1. Canonical W4 Chimera-Omni v3.1 Custom CSR Addresses
 * ============================================================================ */

/* S/M-mode Chimera context & Pack v3 loader CSRs (V=1 -> cause=22, U -> cause=2) */
#define W4_CSR_SCFG_CHIMERA        0x5C0U
#define W4_CSR_SAUX6               0x5C1U
#define W4_CSR_SLINMEM_BASE        0x5C2U
#define W4_CSR_SLINMEM_LIMIT       0x5C3U
#define W4_CSR_SSYS_INTERCEPT      0x5C4U
#define W4_CSR_SGUEST_BASE0        0x5C5U /* x86 FS / ARM TPIDR_EL0 */
#define W4_CSR_SGUEST_BASE1        0x5C6U /* x86 GS / ARM TPIDR_EL1 */
#define W4_CSR_SGUEST_BASE1_ALT    0x5C7U /* x86 KERNEL_GS_BASE */
#define W4_CSR_SCHIMERA_V31_CFG    0x5C8U
#define W4_CSR_SCHIMERA_V31_DATA0  0x5C9U
#define W4_CSR_SCHIMERA_V31_CMD    0x5CAU

/* HS/M-mode Multi-Radix PTW2 & Split-Granule MMU CSRs (V=1 -> cause=22, U -> cause=2) */
#define W4_CSR_HCFG_MMU            0x6C0U /* HS/M delegated {g_pg16k_en, vs_pg16k_en} */
#define W4_CSR_HPTW_GUEST_FMT      0x6C1U /* Legacy 2b guest PTW format */
#define W4_CSR_HPTW_CFG            0x6C2U /* Multi-radix PTW2 descriptor [39:0] */
#define W4_CSR_HPTW_TTBR1          0x6C3U /* ARMv8 TTBR1 PPN [43:0] */
#define W4_CSR_HPTW_LA_PWC         0x6C4U /* LoongArch64 {PWCH[63:32], PWCL[31:0]} */

/* M-only MMU Granule & Write-Locked Slot-0 Escapement Hook CAM CSRs */
#define W4_CSR_MCFG_ZTSO           0x7C1U
#define W4_CSR_MCFG_MMU            0x7C2U /* {hcfg_deleg, split_en, g_16k, vs_16k, hs_16k} */
#define W4_CSR_MCFG_CHIMERA        0x7C3U /* Monotonic Pack-load lock [1:0] */
#define W4_CSR_MHOOK_MASK_MATCH    0x7C8U /* {match[31:0], mask[31:0]} */
#define W4_CSR_MHOOK_CTRL          0x7C9U /* [21]=en, [20]=sticky_lock, [19]=we_pulse */
#define W4_CSR_MHOOK_TARGET_PC     0x7CAU /* 64b millicode target PC (0=trap/packv3) */

/* U/S/M-mode Fast Exit (CHIMERA.UEXIT) & CALL_NATIVE/CHIMERA.RET CSRs */
#define W4_CSR_UCHIMERA_HANDLER    0x800U
#define W4_CSR_UCHIMERA_EXIT_PC    0x801U
#define W4_CSR_UCHIMERA_EXIT_INFO  0x802U
#define W4_CSR_UCHIMERA_SAVED_MODE 0x803U
#define W4_CSR_UCHIMERA_RET_PC     0x804U

/* S/M-mode RO Hardware Telemetry CSRs (V=1 -> cause=22, U -> cause=2) */
#define W4_CSR_SCHIMERA_V31_STAT   0xDC0U /* {uoc_hit[15:0], hook_hit[15:0], d3_elided[15:0], d3_fused[15:0]} */
#define W4_CSR_SCHIMERA_V31_SMT_T1 0xDC1U /* {t1_issue[15:0], coissue[15:0], fp_int_borrow[31:0]} */

/* Standard PMP CSRs for 16 KiB Millicode ROM Write-Lock */
#define W4_CSR_PMPCFG0             0x3A0U
#define W4_CSR_PMPADDR0            0x3B0U
#define W4_CSR_PMPADDR1            0x3B1U

/* ============================================================================
 * 2. scfg_chimera (0x5C0) Bit Definitions
 * ============================================================================ */
#define W4_SCFG_EN                 (1ULL << 0)
#define W4_SCFG_AUX6_EN            (1ULL << 1)
#define W4_SCFG_ZTSO_EN            (1ULL << 2)
#define W4_SCFG_MODE_KEY_SHIFT     3U
#define W4_SCFG_MODE_KEY_MASK      (0xFFULL << 3)
#define W4_SCFG_UOC_DIS            (1ULL << 11)
#define W4_SCFG_OVL_FP_VEC_EN      (1ULL << 12)
#define W4_SCFG_EXT_RAT_EN         (1ULL << 13)
#define W4_SCFG_V31_PARTITION_EN   (1ULL << 14)
#define W4_SCFG_V31_D3_FUSE_DIS    (1ULL << 15)

/* ============================================================================
 * 3. mcfg_mmu (0x7C2) Split-Granule Bit Definitions & Policies
 * ============================================================================ */
#define W4_MCFG_MMU_HS_PG16K       (1ULL << 0)
#define W4_MCFG_MMU_VS_PG16K       (1ULL << 1)
#define W4_MCFG_MMU_G_PG16K        (1ULL << 2)
#define W4_MCFG_MMU_SPLIT_EN       (1ULL << 3)
#define W4_MCFG_MMU_HCFG_DELEG     (1ULL << 4)
#define W4_MCFG_MMU_VALID_MASK     0x1FULL

/* Common verified presets */
#define W4_MCFG_MMU_UNIFORM_4K     0x00ULL /* 4K HS / 4K VS / 4K G */
#define W4_MCFG_MMU_UNIFORM_16K    0x01ULL /* 16K HS / 16K VS / 16K G */
#define W4_MCFG_MMU_SPLIT_16K_4K   0x09ULL /* 16K HS / 4K VS / 4K G */
#define W4_MCFG_MMU_SPLIT_16K_4K_D 0x19ULL /* 16K HS / 4K VS / 4K G + HS hcfg_mmu deleg */

/* ============================================================================
 * 4. Multi-Radix PTW2 (0x6C1..0x6C4) Definitions
 * ============================================================================ */

/* hptw_cfg[2:0] extended guest page-table format */
typedef enum {
    W4_PTW_FMT_RV        = 0U, /* RISC-V Sv39/Sv48/Sv57 (+ optional PG16K via mcfg_mmu) */
    W4_PTW_FMT_ARMV8     = 1U, /* ARMv8-A VMSAv8-64 (4K / 16K / 64K + TTBR0/TTBR1 + MAIR) */
    W4_PTW_FMT_X86_PML4  = 2U, /* x86-64 4-level PML4 (48-bit VA) */
    W4_PTW_FMT_X86_PML5  = 3U, /* x86-64 5-level PML5 (57-bit VA) */
    W4_PTW_FMT_X86_PAE32 = 4U, /* x86-32 3-level PAE32 (2+9+9, 32-bit unsigned VA) */
    W4_PTW_FMT_LA64      = 5U  /* LoongArch64 variable-radix PWCL/PWCH + MAT */
} w4_ptw_fmt_e;

/* ARMv8 granule selector hptw_cfg[5:4] (2'd3 is WARL -> 2'd0) */
typedef enum {
    W4_ARM_GRANULE_4K  = 0U,
    W4_ARM_GRANULE_16K = 1U,
    W4_ARM_GRANULE_64K = 2U
} w4_arm_granule_e;

/* Svpbmt 2-bit attribute codes stored inside mem_attr_lut[15:0] (8 x 2b) */
#define W4_PBMT_PMA                0U /* 2'b00: Normal cacheable (PMA) */
#define W4_PBMT_NC                 1U /* 2'b01: Non-cacheable idempotent (NC / WUC) */
#define W4_PBMT_IO                 2U /* 2'b10: Device strongly-ordered (IO / SUC) */

/* Guest pointer-masking mode hptw_cfg[9:8] */
typedef enum {
    W4_PMM_RVA23 = 0U,
    W4_PMM_TBI8  = 1U,
    W4_PMM_7B    = 2U,
    W4_PMM_16B   = 3U
} w4_guest_pmm_e;

/* hptw_cfg (0x6C2) field shifts */
#define W4_HPTW_CFG_FMT_SHIFT      0U
#define W4_HPTW_CFG_WP_DIS_BIT     (1ULL << 3)
#define W4_HPTW_CFG_ARM_GRAN_SHIFT 4U
#define W4_HPTW_CFG_TTBR1_EN_BIT   (1ULL << 6)
#define W4_HPTW_CFG_ATTR_LUT_BIT   (1ULL << 7)
#define W4_HPTW_CFG_PMM_SHIFT      8U
#define W4_HPTW_CFG_TVAL_TAG_BIT   (1ULL << 10)
#define W4_HPTW_CFG_T0SZ_SHIFT     11U
#define W4_HPTW_CFG_T1SZ_SHIFT     17U
#define W4_HPTW_CFG_ATTR_LUT_SHIFT 24U

/* Result bundle for programming 0x6C1..0x6C4 + 0x7C2 */
typedef struct {
    uint64_t hptw_guest_fmt; /* CSR 0x6C1 */
    uint64_t hptw_cfg;       /* CSR 0x6C2 */
    uint64_t hptw_ttbr1;     /* CSR 0x6C3 */
    uint64_t hptw_la_pwc;    /* CSR 0x6C4 */
    uint64_t mcfg_mmu;       /* CSR 0x7C2 recommended policy */
    uint32_t va_bits;        /* Effective guest VA width (32/39/48/57) */
    uint32_t page_bytes;     /* Effective guest base page size (4096/16384/65536) */
} w4_ptw2_desc_t;

/* LoongArch64 PWCL/PWCH geometry descriptor */
typedef struct {
    uint8_t pt_base;    /* [4:0]   base bit of leaf PTE index (12=4K, 14=16K, 16=64K) */
    uint8_t pt_width;   /* [9:5]   width in bits */
    uint8_t dir1_base;  /* [14:10] */
    uint8_t dir1_width; /* [19:15] */
    uint8_t dir2_base;  /* [24:20] */
    uint8_t dir2_width; /* [29:25] */
    uint8_t pte_width;  /* [31:30] 0=8B */
    uint8_t dir3_base;  /* PWCH[5:0] */
    uint8_t dir3_width; /* PWCH[11:6] */
    uint8_t dir4_base;  /* PWCH[17:12] */
    uint8_t dir4_width; /* PWCH[23:18] */
} w4_la64_pwc_geom_t;

/* ============================================================================
 * 5. M-Mode Slot-0 Escapement Hook CAM & PMP Write-Lock Descriptors
 * ============================================================================ */
#define W4_MHOOK_MAX_ENTRIES       16U
#define W4_MHOOK_CTRL_VALID_BIT    (1ULL << 4)
#define W4_MHOOK_CTRL_SLOT_SHIFT   5U
#define W4_MHOOK_CTRL_TAG_SHIFT    7U
#define W4_MHOOK_CTRL_ALLOW_U_BIT  (1ULL << 17)
#define W4_MHOOK_CTRL_ALLOW_S_BIT  (1ULL << 18)
#define W4_MHOOK_CTRL_WE_PULSE_BIT (1ULL << 19)
#define W4_MHOOK_CTRL_LOCK_BIT     (1ULL << 20)
#define W4_MHOOK_CTRL_EN_BIT       (1ULL << 21)

typedef struct {
    uint8_t  idx;         /* Hook CAM entry 0..15 */
    uint8_t  valid;       /* 1=entry active */
    uint8_t  target_slot; /* Pack v3 target slot 0..3 */
    uint8_t  allow_u;     /* 1=active in U/VU */
    uint8_t  allow_s;     /* 1=active in S/VS */
    uint8_t  enable_cam;  /* Global CAM enable (bit 21) */
    uint8_t  sticky_lock; /* M-mode sticky write-lock until reset (bit 20) */
    uint16_t rule_tag;    /* 10-bit rule tag */
    uint32_t mask;        /* 32-bit opcode bitmask */
    uint32_t match;       /* 32-bit opcode match value */
    uint64_t target_pc;   /* Millicode target PC (0=precise trap / Pack v3 inline) */
} w4_hook_entry_t;

/* PMP NAPOT R+X, W=0 permissions */
#define W4_PMP_R                   0x01U
#define W4_PMP_W                   0x02U
#define W4_PMP_X                   0x04U
#define W4_PMP_A_NAPOT             0x18U
#define W4_PMP_L                   0x80U
#define W4_PMP_CFG_MILLI_RX        (W4_PMP_A_NAPOT | W4_PMP_R | W4_PMP_X)          /* 0x1D */
#define W4_PMP_CFG_MILLI_RX_LOCK   (W4_PMP_L | W4_PMP_A_NAPOT | W4_PMP_R | W4_PMP_X) /* 0x9D */
#define W4_PMP_CFG_ALL_RWX         (W4_PMP_A_NAPOT | W4_PMP_R | W4_PMP_W | W4_PMP_X) /* 0x1F */

/* Error codes returned by Chimera-VM builders & validators */
#define W4_VM_OK                   0
#define W4_VM_ERR_NULL             (-1)
#define W4_VM_ERR_BAD_FMT          (-2)
#define W4_VM_ERR_BAD_GRANULE      (-3)
#define W4_VM_ERR_BAD_POLICY       (-4)
#define W4_VM_ERR_BAD_ALIGN        (-5)
#define W4_VM_ERR_BAD_RANGE        (-6)
#define W4_VM_ERR_CRC_MISMATCH     (-7)
#define W4_VM_ERR_LOCKED           (-8)

/* ============================================================================
 * 6. Chimera-VM Control API (`chimera_vm_ctl.c`)
 * ============================================================================ */

/* Pack 8x 2-bit PBMT codes from ARMv8 MAIR_EL1 (64-bit) into 16-bit mem_attr_lut */
uint16_t w4_vm_mair_to_pbmt_lut(uint64_t mair_el1);

/* Pack 4x 2-bit PBMT codes for LoongArch64 MAT (0=SUC->IO, 1=CC->PMA, 2=WUC->NC) */
uint16_t w4_vm_la64_default_mat_lut(void);

/* Multi-Radix PTW2 descriptor builders (0x6C1..0x6C4) */
int w4_vm_build_ptw2_rv(uint32_t va_bits, int pg16k_guest, int pg16k_host,
                        int split_granule, w4_ptw2_desc_t *out);
int w4_vm_build_ptw2_x86(w4_ptw_fmt_e x86_fmt, int cr0_wp_en,
                         uint16_t pat_pbmt_lut, int lut_en,
                         int pg16k_host, w4_ptw2_desc_t *out);
int w4_vm_build_ptw2_armv8(w4_arm_granule_e granule, int ttbr1_en,
                           uint64_t ttbr1_pa, uint8_t t0sz, uint8_t t1sz,
                           uint64_t mair_el1, w4_guest_pmm_e pmm,
                           int pg16k_host, w4_ptw2_desc_t *out);
int w4_vm_build_ptw2_la64(const w4_la64_pwc_geom_t *geom, uint16_t mat_lut,
                          int lut_en, int pg16k_host, w4_ptw2_desc_t *out);

/* Split-granule mcfg_mmu (0x7C2) policy validator */
int w4_vm_validate_mcfg_mmu(uint64_t mcfg_mmu, const w4_ptw2_desc_t *ptw_desc);

/* PMP NAPOT address encoder: base must be aligned to size_bytes (power of 2 >= 8) */
int w4_vm_encode_pmp_napot(uint64_t base_pa, uint64_t size_bytes, uint64_t *pmpaddr_out);

/* Slot-0 Hook CAM register word packer (0x7C8..0x7CA) */
int w4_vm_pack_hook_entry(const w4_hook_entry_t *ent,
                          uint64_t *mask_match_out,
                          uint64_t *ctrl_out,
                          uint64_t *target_pc_out);

/* Castagnoli CRC-32C verifier for <= 16 KiB Millicode ROM header & payload */
uint32_t w4_vm_crc32c_rom(const uint8_t *rom_bytes, size_t len);
int w4_vm_validate_millicode_rom(const uint8_t *rom_bytes, size_t len, uint32_t *crc_out);

#if defined(__riscv) && (__riscv_xlen == 64)
/* Direct RV64 hardware programming helpers (M-mode / HS-mode) */
int w4_vm_hw_apply_ptw2(const w4_ptw2_desc_t *desc, int write_mcfg_mmu);
int w4_vm_hw_install_hook_and_lock(const w4_hook_entry_t *ent);
int w4_vm_hw_lock_millicode_pmp(uint64_t rom_base_pa, int hard_lock_l_bit);
int w4_vm_hw_verify_millicode_oncore(uint64_t rom_base_pa, uint32_t *crc_out);
/* Invokes certified millicode entry 14 (milli_hs_idt_inject) from HS-mode */
int64_t w4_vm_hw_hs_idt_inject(uint64_t rom_base_pa, const void *idt_desc);
#endif

#ifdef __cplusplus
}
#endif

#endif /* MOSAIC_W4_V31_CHIMERA_VM_ABI_H_ */
