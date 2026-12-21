/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/chimera_stack/chimera_vm/chimera_vm_ctl.c
 * W4 Chimera-Omni v3.1 Phase 6A -- Domain 1: Chimera-VM Controller
 *
 * Implements:
 *   1. Multi-Radix PTW2 descriptor builders (0x6C1..0x6C4) for RV Sv39/48/57,
 *      x86 PML4/PML5/PAE32, ARMv8 4K/16K/64K TTBR0/1 + MAIR, LA64 PWCL/PWCH.
 *   2. Split-granule mcfg_mmu (0x7C2) policy validator.
 *   3. 16 KiB Millicode ROM Castagnoli CRC-32C validator, PMP NAPOT R+X W=0
 *      lock encoder/installer, Slot-0 Hook CAM M-mode write-lock installer,
 *      and HS-mode IDT injection wrapper calling milli_hs_idt_inject.
 *
 * Compiles cleanly both freestanding on RV64 (`riscv64-elf-gcc`) and on host
 * C99/C11 (`clang`/`gcc`) for cross-verification.
 * ============================================================================
 */

#include "chimera_vm_abi.h"

/* Millicode ROM binary header constants (matching sw/millicode/millicode_abi.h) */
#define VM_MILLI_MAGIC            0x4D435633U /* "MCV3" */
#define VM_MILLI_VERSION          0x00030100U /* v3.1.0 */
#define VM_MILLI_MAX_BYTES        16384U
#define VM_MILLI_ENTRY_COUNT      16U
#define VM_MILLI_JUMP_TABLE_OFF   0x80U
#define VM_MILLI_ID_HS_IDT_INJECT 14U
#define VM_MILLI_ID_VERIFY_CRC32C 15U

static uint32_t read_le32(const uint8_t *p) {
    return ((uint32_t)p[0]) |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static uint8_t arm_mair_byte_to_pbmt(uint8_t attr) {
    /* ARMv8 MAIR_EL1 byte encoding:
     *   0x00..0x0F (upper nibble 0): Device-nGnRnE / nGnRE / nGRE / GRE -> IO (2)
     *   0x44 (Outer NC, Inner NC): Non-Cacheable -> NC (1)
     *   0xFF / Write-Back cacheable: Normal Cacheable -> PMA (0)
     */
    if ((attr & 0xF0U) == 0x00U) {
        return W4_PBMT_IO;
    }
    if (attr == 0x44U) {
        return W4_PBMT_NC;
    }
    return W4_PBMT_PMA;
}

uint16_t w4_vm_mair_to_pbmt_lut(uint64_t mair_el1) {
    uint16_t lut = 0U;
    for (unsigned i = 0U; i < 8U; ++i) {
        uint8_t attr = (uint8_t)((mair_el1 >> (i * 8U)) & 0xFFU);
        uint8_t pbmt = arm_mair_byte_to_pbmt(attr) & 0x3U;
        lut |= (uint16_t)((uint16_t)pbmt << (i * 2U));
    }
    return lut;
}

uint16_t w4_vm_la64_default_mat_lut(void) {
    /* LoongArch64 MAT[1:0]:
     *   0 -> SUC (Strongly-Ordered Uncached) -> IO (2)
     *   1 -> CC  (Coherent Cached)           -> PMA (0)
     *   2 -> WUC (Weakly-Ordered Uncached)   -> NC (1)
     *   3 -> Reserved                        -> PMA (0)
     */
    return (uint16_t)((W4_PBMT_IO  << 0) |
                      (W4_PBMT_PMA << 2) |
                      (W4_PBMT_NC  << 4) |
                      (W4_PBMT_PMA << 6));
}

int w4_vm_build_ptw2_rv(uint32_t va_bits, int pg16k_guest, int pg16k_host,
                        int split_granule, w4_ptw2_desc_t *out) {
    if (!out) {
        return W4_VM_ERR_NULL;
    }
    if (va_bits != 39U && va_bits != 48U && va_bits != 57U) {
        return W4_VM_ERR_BAD_RANGE;
    }
    uint64_t mcfg = 0ULL;
    if (split_granule) {
        mcfg |= W4_MCFG_MMU_SPLIT_EN;
        if (pg16k_host) {
            mcfg |= W4_MCFG_MMU_HS_PG16K;
        }
        if (pg16k_guest) {
            mcfg |= W4_MCFG_MMU_VS_PG16K;
        }
    } else {
        if (pg16k_host != pg16k_guest) {
            return W4_VM_ERR_BAD_POLICY;
        }
        if (pg16k_host) {
            mcfg |= W4_MCFG_MMU_HS_PG16K;
        }
    }

    out->hptw_guest_fmt = 0ULL;
    out->hptw_cfg       = 0ULL; /* hptw_fmt_ext=0 -> RV */
    out->hptw_ttbr1     = 0ULL;
    out->hptw_la_pwc    = 0ULL;
    out->mcfg_mmu       = mcfg;
    out->va_bits        = va_bits;
    out->page_bytes     = pg16k_guest ? 16384U : 4096U;
    return W4_VM_OK;
}

int w4_vm_build_ptw2_x86(w4_ptw_fmt_e x86_fmt, int cr0_wp_en,
                         uint16_t pat_pbmt_lut, int lut_en,
                         int pg16k_host, w4_ptw2_desc_t *out) {
    if (!out) {
        return W4_VM_ERR_NULL;
    }
    uint32_t va_bits = 48U;
    if (x86_fmt == W4_PTW_FMT_X86_PML4) {
        va_bits = 48U;
    } else if (x86_fmt == W4_PTW_FMT_X86_PML5) {
        va_bits = 57U;
    } else if (x86_fmt == W4_PTW_FMT_X86_PAE32) {
        va_bits = 32U;
    } else {
        return W4_VM_ERR_BAD_FMT;
    }

    uint64_t cfg = ((uint64_t)x86_fmt & 0x7ULL) << W4_HPTW_CFG_FMT_SHIFT;
    if (!cr0_wp_en) {
        cfg |= W4_HPTW_CFG_WP_DIS_BIT;
    }
    if (lut_en) {
        cfg |= W4_HPTW_CFG_ATTR_LUT_BIT;
        cfg |= ((uint64_t)pat_pbmt_lut) << W4_HPTW_CFG_ATTR_LUT_SHIFT;
    }

    /* x86 always uses 4 KiB base pages: if host uses 16 KiB, split-granule is required */
    uint64_t mcfg = pg16k_host ? W4_MCFG_MMU_SPLIT_16K_4K : W4_MCFG_MMU_UNIFORM_4K;

    out->hptw_guest_fmt = (x86_fmt == W4_PTW_FMT_X86_PML4) ? 2ULL : 0ULL;
    out->hptw_cfg       = cfg;
    out->hptw_ttbr1     = 0ULL;
    out->hptw_la_pwc    = 0ULL;
    out->mcfg_mmu       = mcfg;
    out->va_bits        = va_bits;
    out->page_bytes     = 4096U;
    return W4_VM_OK;
}

int w4_vm_build_ptw2_armv8(w4_arm_granule_e granule, int ttbr1_en,
                           uint64_t ttbr1_pa, uint8_t t0sz, uint8_t t1sz,
                           uint64_t mair_el1, w4_guest_pmm_e pmm,
                           int pg16k_host, w4_ptw2_desc_t *out) {
    if (!out) {
        return W4_VM_ERR_NULL;
    }
    uint32_t pg_bytes = 4096U;
    if (granule == W4_ARM_GRANULE_4K) {
        pg_bytes = 4096U;
    } else if (granule == W4_ARM_GRANULE_16K) {
        pg_bytes = 16384U;
    } else if (granule == W4_ARM_GRANULE_64K) {
        pg_bytes = 65536U;
    } else {
        return W4_VM_ERR_BAD_GRANULE;
    }
    if (t0sz > 39U || t1sz > 39U) {
        return W4_VM_ERR_BAD_RANGE;
    }
    if (ttbr1_en) {
        if ((ttbr1_pa & 0xFFFULL) != 0ULL) {
            return W4_VM_ERR_BAD_ALIGN;
        }
        /* Hardware hptw_ttbr1 holds 44-bit PPN -> physical address must be < 2^56 */
        if (ttbr1_pa >= (1ULL << 56)) {
            return W4_VM_ERR_BAD_RANGE;
        }
    }

    uint16_t lut = w4_vm_mair_to_pbmt_lut(mair_el1);
    uint64_t cfg = ((uint64_t)W4_PTW_FMT_ARMV8 << W4_HPTW_CFG_FMT_SHIFT) |
                   (((uint64_t)granule & 0x3ULL) << W4_HPTW_CFG_ARM_GRAN_SHIFT) |
                   W4_HPTW_CFG_ATTR_LUT_BIT |
                   (((uint64_t)pmm & 0x3ULL) << W4_HPTW_CFG_PMM_SHIFT) |
                   (((uint64_t)(t0sz & 0x3FU)) << W4_HPTW_CFG_T0SZ_SHIFT) |
                   (((uint64_t)(t1sz & 0x3FU)) << W4_HPTW_CFG_T1SZ_SHIFT) |
                   (((uint64_t)lut) << W4_HPTW_CFG_ATTR_LUT_SHIFT);
    if (ttbr1_en) {
        cfg |= W4_HPTW_CFG_TTBR1_EN_BIT;
    }

    uint64_t mcfg = 0ULL;
    if (pg16k_host) {
        mcfg = W4_MCFG_MMU_SPLIT_EN | W4_MCFG_MMU_HS_PG16K |
               ((granule == W4_ARM_GRANULE_16K) ? W4_MCFG_MMU_VS_PG16K : 0ULL);
    } else if (granule == W4_ARM_GRANULE_16K) {
        mcfg = W4_MCFG_MMU_SPLIT_EN | W4_MCFG_MMU_VS_PG16K;
    }

    out->hptw_guest_fmt = 1ULL;
    out->hptw_cfg       = cfg;
    out->hptw_ttbr1     = ttbr1_en ? ((ttbr1_pa >> 12) & 0xFFFFFFFFFFFULL) : 0ULL;
    out->hptw_la_pwc    = 0ULL;
    out->mcfg_mmu       = mcfg;
    out->va_bits        = ttbr1_en ? 57U : 48U;
    out->page_bytes     = pg_bytes;
    return W4_VM_OK;
}

int w4_vm_build_ptw2_la64(const w4_la64_pwc_geom_t *geom, uint16_t mat_lut,
                          int lut_en, int pg16k_host, w4_ptw2_desc_t *out) {
    if (!geom || !out) {
        return W4_VM_ERR_NULL;
    }
    if (geom->pt_base != 12U && geom->pt_base != 14U && geom->pt_base != 16U) {
        return W4_VM_ERR_BAD_GRANULE;
    }
    if (geom->pt_width == 0U || geom->pt_width > 13U) {
        return W4_VM_ERR_BAD_RANGE;
    }
    if (geom->dir1_width > 13U || geom->dir2_width > 13U ||
        geom->dir3_width > 13U || geom->dir4_width > 13U) {
        return W4_VM_ERR_BAD_RANGE;
    }

    uint32_t pwcl = ((uint32_t)(geom->pt_base & 0x1FU) << 0) |
                    ((uint32_t)(geom->pt_width & 0x1FU) << 5) |
                    ((uint32_t)(geom->dir1_base & 0x1FU) << 10) |
                    ((uint32_t)(geom->dir1_width & 0x1FU) << 15) |
                    ((uint32_t)(geom->dir2_base & 0x1FU) << 20) |
                    ((uint32_t)(geom->dir2_width & 0x1FU) << 25) |
                    ((uint32_t)(geom->pte_width & 0x3U) << 30);
    uint32_t pwch = ((uint32_t)(geom->dir3_base & 0x3FU) << 0) |
                    ((uint32_t)(geom->dir3_width & 0x3FU) << 6) |
                    ((uint32_t)(geom->dir4_base & 0x3FU) << 12) |
                    ((uint32_t)(geom->dir4_width & 0x3FU) << 18);

    uint32_t top_bit = (uint32_t)geom->pt_base + (uint32_t)geom->pt_width;
    if (geom->dir4_width)      top_bit = (uint32_t)geom->dir4_base + (uint32_t)geom->dir4_width;
    else if (geom->dir3_width) top_bit = (uint32_t)geom->dir3_base + (uint32_t)geom->dir3_width;
    else if (geom->dir2_width) top_bit = (uint32_t)geom->dir2_base + (uint32_t)geom->dir2_width;
    else if (geom->dir1_width) top_bit = (uint32_t)geom->dir1_base + (uint32_t)geom->dir1_width;

    if (top_bit < 30U || top_bit > 57U) {
        return W4_VM_ERR_BAD_RANGE;
    }

    uint64_t cfg = ((uint64_t)W4_PTW_FMT_LA64 << W4_HPTW_CFG_FMT_SHIFT);
    if (lut_en) {
        cfg |= W4_HPTW_CFG_ATTR_LUT_BIT | (((uint64_t)mat_lut) << W4_HPTW_CFG_ATTR_LUT_SHIFT);
    }

    uint32_t pg_bytes = 1U << geom->pt_base;
    uint64_t mcfg = 0ULL;
    if (pg16k_host) {
        mcfg = W4_MCFG_MMU_SPLIT_EN | W4_MCFG_MMU_HS_PG16K |
               ((geom->pt_base == 14U) ? W4_MCFG_MMU_VS_PG16K : 0ULL);
    }

    out->hptw_guest_fmt = 0ULL;
    out->hptw_cfg       = cfg;
    out->hptw_ttbr1     = 0ULL;
    out->hptw_la_pwc    = ((uint64_t)pwch << 32) | (uint64_t)pwcl;
    out->mcfg_mmu       = mcfg;
    out->va_bits        = (top_bit <= 39U) ? 39U : ((top_bit <= 48U) ? 48U : 57U);
    out->page_bytes     = pg_bytes;
    return W4_VM_OK;
}

int w4_vm_validate_mcfg_mmu(uint64_t mcfg_mmu, const w4_ptw2_desc_t *ptw_desc) {
    /* Reject any reserved upper bits above bit 4 */
    if ((mcfg_mmu & ~W4_MCFG_MMU_VALID_MASK) != 0ULL) {
        return W4_VM_ERR_BAD_POLICY;
    }
    int hs_16k   = (mcfg_mmu & W4_MCFG_MMU_HS_PG16K) != 0ULL;
    int vs_16k   = (mcfg_mmu & W4_MCFG_MMU_VS_PG16K) != 0ULL;
    int g_16k    = (mcfg_mmu & W4_MCFG_MMU_G_PG16K) != 0ULL;
    int split_en = (mcfg_mmu & W4_MCFG_MMU_SPLIT_EN) != 0ULL;

    /* When split_en == 0, hardware mirrors hs_pg16k_en to VS and G stages;
     * non-zero vs_16k or g_16k bits without split_en is ambiguous policy -> reject. */
    if (!split_en && (vs_16k || g_16k)) {
        return W4_VM_ERR_BAD_POLICY;
    }
    if (ptw_desc) {
        uint32_t fmt_ext = (uint32_t)(ptw_desc->hptw_cfg & 0x7ULL);
        int eff_g_16k = split_en ? g_16k : hs_16k;
        /* Non-RV guests with non-16 KiB page tables (x86 4K, ARMv8 4K/64K, LA64 4K/64K):
         *   - On 16 KiB host, MUST enable split_en=1
         *   - G-stage MUST remain 4 KiB (eff_g_16k == 0) so 4 KiB / non-16K guest
         *     page tables are not misaligned in G-stage translation! */
        if (fmt_ext == W4_PTW_FMT_X86_PML4 || fmt_ext == W4_PTW_FMT_X86_PML5 ||
            fmt_ext == W4_PTW_FMT_X86_PAE32 ||
            ((fmt_ext == W4_PTW_FMT_ARMV8 || fmt_ext == W4_PTW_FMT_LA64) &&
             ptw_desc->page_bytes != 16384U)) {
            if ((hs_16k && !split_en) || eff_g_16k) {
                return W4_VM_ERR_BAD_POLICY;
            }
        }
    }
    return W4_VM_OK;
}

int w4_vm_encode_pmp_napot(uint64_t base_pa, uint64_t size_bytes, uint64_t *pmpaddr_out) {
    if (!pmpaddr_out) {
        return W4_VM_ERR_NULL;
    }
    /* NAPOT requires power-of-two size >= 8 bytes and natural alignment */
    if (size_bytes < 8ULL || (size_bytes & (size_bytes - 1ULL)) != 0ULL) {
        return W4_VM_ERR_BAD_RANGE;
    }
    if ((base_pa & (size_bytes - 1ULL)) != 0ULL) {
        return W4_VM_ERR_BAD_ALIGN;
    }
    uint64_t napot_mask = (size_bytes >> 3) - 1ULL;
    *pmpaddr_out = (base_pa >> 2) | napot_mask;
    return W4_VM_OK;
}

int w4_vm_pack_hook_entry(const w4_hook_entry_t *ent,
                          uint64_t *mask_match_out,
                          uint64_t *ctrl_out,
                          uint64_t *target_pc_out) {
    if (!ent || !mask_match_out || !ctrl_out || !target_pc_out) {
        return W4_VM_ERR_NULL;
    }
    if (ent->idx >= W4_MHOOK_MAX_ENTRIES || ent->target_slot > 3U || ent->rule_tag > 0x3FFU) {
        return W4_VM_ERR_BAD_RANGE;
    }
    if ((ent->target_pc & 1ULL) != 0ULL) {
        return W4_VM_ERR_BAD_ALIGN;
    }
    *mask_match_out = ((uint64_t)ent->mask) | (((uint64_t)ent->match) << 32);
    *ctrl_out = ((uint64_t)(ent->idx & 0xFU)) |
                (ent->valid ? W4_MHOOK_CTRL_VALID_BIT : 0ULL) |
                (((uint64_t)(ent->target_slot & 0x3U)) << W4_MHOOK_CTRL_SLOT_SHIFT) |
                (((uint64_t)(ent->rule_tag & 0x3FFU)) << W4_MHOOK_CTRL_TAG_SHIFT) |
                (ent->allow_u ? W4_MHOOK_CTRL_ALLOW_U_BIT : 0ULL) |
                (ent->allow_s ? W4_MHOOK_CTRL_ALLOW_S_BIT : 0ULL) |
                W4_MHOOK_CTRL_WE_PULSE_BIT |
                (ent->sticky_lock ? W4_MHOOK_CTRL_LOCK_BIT : 0ULL) |
                (ent->enable_cam ? W4_MHOOK_CTRL_EN_BIT : 0ULL);
    *target_pc_out = ent->target_pc;
    return W4_VM_OK;
}

uint32_t w4_vm_crc32c_rom(const uint8_t *rom_bytes, size_t len) {
    if (!rom_bytes) {
        return 0U;
    }
    uint32_t crc = 0xFFFFFFFFU;
    for (size_t i = 0; i < len; ++i) {
        uint8_t b = (i >= 16U && i < 20U) ? 0U : rom_bytes[i];
        crc ^= b;
        for (int k = 0; k < 8; ++k) {
            crc = (crc >> 1) ^ ((crc & 1U) ? 0x82F63B78U : 0U);
        }
    }
    return ~crc;
}

int w4_vm_validate_millicode_rom(const uint8_t *rom_bytes, size_t len, uint32_t *crc_out) {
    if (!rom_bytes || len < 0xC8U || len > VM_MILLI_MAX_BYTES) {
        return W4_VM_ERR_BAD_RANGE;
    }
    uint32_t magic       = read_le32(rom_bytes + 0x00U);
    uint32_t version     = read_le32(rom_bytes + 0x04U);
    uint32_t size_bytes  = read_le32(rom_bytes + 0x08U);
    uint32_t entry_count = read_le32(rom_bytes + 0x0CU);
    uint32_t header_crc  = read_le32(rom_bytes + 0x10U);
    uint32_t off_tbl     = read_le32(rom_bytes + 0x18U);
    uint32_t jmp_tbl     = read_le32(rom_bytes + 0x1CU);

    if (magic != VM_MILLI_MAGIC || version != VM_MILLI_VERSION ||
        entry_count != VM_MILLI_ENTRY_COUNT || off_tbl != 0x40U || jmp_tbl != 0x80U) {
        return W4_VM_ERR_BAD_FMT;
    }
    if (size_bytes != (uint32_t)len || (size_bytes & 7U) != 0U) {
        return W4_VM_ERR_BAD_ALIGN;
    }
    uint32_t computed = w4_vm_crc32c_rom(rom_bytes, len);
    if (crc_out) {
        *crc_out = computed;
    }
    if (computed != header_crc) {
        return W4_VM_ERR_CRC_MISMATCH;
    }
    return W4_VM_OK;
}

#if defined(__riscv) && (__riscv_xlen == 64)

static inline void csr_write_imm(uint32_t csr_id, uint64_t val) {
    /* Dispatch only the exact Chimera-VM CSRs needed at runtime */
    switch (csr_id) {
        case W4_CSR_HPTW_GUEST_FMT:   __asm__ volatile("csrw 0x6C1, %0" :: "r"(val)); break;
        case W4_CSR_HPTW_CFG:         __asm__ volatile("csrw 0x6C2, %0" :: "r"(val)); break;
        case W4_CSR_HPTW_TTBR1:       __asm__ volatile("csrw 0x6C3, %0" :: "r"(val)); break;
        case W4_CSR_HPTW_LA_PWC:      __asm__ volatile("csrw 0x6C4, %0" :: "r"(val)); break;
        case W4_CSR_MCFG_MMU:         __asm__ volatile("csrw 0x7C2, %0" :: "r"(val)); break;
        case W4_CSR_MHOOK_MASK_MATCH: __asm__ volatile("csrw 0x7C8, %0" :: "r"(val)); break;
        case W4_CSR_MHOOK_CTRL:       __asm__ volatile("csrw 0x7C9, %0" :: "r"(val)); break;
        case W4_CSR_MHOOK_TARGET_PC:  __asm__ volatile("csrw 0x7CA, %0" :: "r"(val)); break;
        case W4_CSR_PMPCFG0:          __asm__ volatile("csrw 0x3A0, %0" :: "r"(val)); break;
        case W4_CSR_PMPADDR0:         __asm__ volatile("csrw 0x3B0, %0" :: "r"(val)); break;
        case W4_CSR_PMPADDR1:         __asm__ volatile("csrw 0x3B1, %0" :: "r"(val)); break;
        default: break;
    }
}

static inline uint64_t csr_read_mhook_ctrl(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, 0x7C9" : "=r"(v));
    return v;
}

int w4_vm_hw_apply_ptw2(const w4_ptw2_desc_t *desc, int write_mcfg_mmu) {
    if (!desc) {
        return W4_VM_ERR_NULL;
    }
    int rc = w4_vm_validate_mcfg_mmu(desc->mcfg_mmu, desc);
    if (rc != W4_VM_OK) {
        return rc;
    }
    if (write_mcfg_mmu) {
        csr_write_imm(W4_CSR_MCFG_MMU, desc->mcfg_mmu);
    }
    csr_write_imm(W4_CSR_HPTW_GUEST_FMT, desc->hptw_guest_fmt);
    csr_write_imm(W4_CSR_HPTW_TTBR1,     desc->hptw_ttbr1);
    csr_write_imm(W4_CSR_HPTW_LA_PWC,    desc->hptw_la_pwc);
    csr_write_imm(W4_CSR_HPTW_CFG,       desc->hptw_cfg);
    __asm__ volatile("sfence.vma" ::: "memory");
    return W4_VM_OK;
}

int w4_vm_hw_install_hook_and_lock(const w4_hook_entry_t *ent) {
    uint64_t mm = 0ULL, ctrl = 0ULL, tpc = 0ULL;
    int rc = w4_vm_pack_hook_entry(ent, &mm, &ctrl, &tpc);
    if (rc != W4_VM_OK) {
        return rc;
    }
    if ((csr_read_mhook_ctrl() & W4_MHOOK_CTRL_LOCK_BIT) != 0ULL) {
        return W4_VM_ERR_LOCKED;
    }
    csr_write_imm(W4_CSR_MHOOK_TARGET_PC,  tpc);
    csr_write_imm(W4_CSR_MHOOK_MASK_MATCH, mm);
    csr_write_imm(W4_CSR_MHOOK_CTRL,       ctrl);
    return W4_VM_OK;
}

static inline uint64_t csr_read_pmpcfg0(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, 0x3A0" : "=r"(v));
    return v;
}

int w4_vm_hw_lock_millicode_pmp(uint64_t rom_base_pa, int hard_lock_l_bit) {
    uint64_t pmp0 = 0ULL;
    int rc = w4_vm_encode_pmp_napot(rom_base_pa, VM_MILLI_MAX_BYTES, &pmp0);
    if (rc != W4_VM_OK) {
        return rc;
    }
    uint64_t cur_cfg = csr_read_pmpcfg0();
    /* Never silently overwrite an already-locked PMP0 entry */
    if ((cur_cfg & (uint64_t)W4_PMP_L) != 0ULL) {
        return W4_VM_ERR_LOCKED;
    }
    uint64_t cfg0 = hard_lock_l_bit ? (uint64_t)W4_PMP_CFG_MILLI_RX_LOCK
                                    : (uint64_t)W4_PMP_CFG_MILLI_RX;
    /* Read-modify-write pmpcfg0 preserving pmp2..pmp7 (and pmp1 if already locked) */
    uint64_t new_cfg;
    if ((cur_cfg & ((uint64_t)W4_PMP_L << 8)) != 0ULL) {
        new_cfg = (cur_cfg & ~0xFFULL) | cfg0;
    } else {
        csr_write_imm(W4_CSR_PMPADDR1, 0x3FFFFFFFFFFFFFULL);
        new_cfg = (cur_cfg & ~0xFFFFULL) | cfg0 | ((uint64_t)W4_PMP_CFG_ALL_RWX << 8);
    }
    csr_write_imm(W4_CSR_PMPADDR0, pmp0);
    csr_write_imm(W4_CSR_PMPCFG0,  new_cfg);
    __asm__ volatile("sfence.vma" ::: "memory");
    return W4_VM_OK;
}

int w4_vm_hw_verify_millicode_oncore(uint64_t rom_base_pa, uint32_t *crc_out) {
    uint64_t target = rom_base_pa + VM_MILLI_JUMP_TABLE_OFF + 4ULL * VM_MILLI_ID_VERIFY_CRC32C;
    register uint64_t a0 __asm__("a0") = rom_base_pa;
    register uint64_t a1 __asm__("a1");
    __asm__ volatile("jalr ra, %2, 0"
                     : "+r"(a0), "=r"(a1)
                     : "r"(target)
                     : "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
                       "a2", "a3", "a4", "a5", "a6", "a7", "memory");
    if (crc_out) {
        *crc_out = (uint32_t)a1;
    }
    return (a0 == 0ULL) ? W4_VM_OK : W4_VM_ERR_CRC_MISMATCH;
}

int64_t w4_vm_hw_hs_idt_inject(uint64_t rom_base_pa, const void *idt_desc) {
    uint64_t target = rom_base_pa + VM_MILLI_JUMP_TABLE_OFF + 4ULL * VM_MILLI_ID_HS_IDT_INJECT;
    register uint64_t a0 __asm__("a0") = (uint64_t)(uintptr_t)idt_desc;
    __asm__ volatile("jalr ra, %1, 0"
                     : "+r"(a0)
                     : "r"(target)
                     : "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6",
                       "a1", "a2", "a3", "a4", "a5", "a6", "a7", "memory");
    return (int64_t)a0;
}

#endif /* __riscv && __riscv_xlen == 64 */
