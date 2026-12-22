/* SPDX-License-Identifier: Apache-2.0 */
/* OpenSBI-style M-Mode Firmware for ELF 4 (`w15_v58_linux_rt_silicon.elf`)
 * Runs from C2 DDR4 `0x4000_0000`, stages S-mode Linux-RT kernel to 2 MiB-aligned
 * `0x4020_0000`, builds Sv39 page tables at `0x4040_0000` (with `PA_DATA_RW=0x4041_0000`
 * matching hardware M3 Write-DMA Coherence Injector + `Svpbmt=IO` MMIO including L0/SYSMON),
 * and drops cleanly into canonical high-half `0xFFFF_FFFF_8000_0000`! */

#include "w15_silicon_common.h"
#include "v58_rt_packs.h"
#include "linux_rt_s_blob.h"

#define RAM_KERN_PA      0x40200000ULL /* 2 MiB aligned! */
#define PT_POOL_PA       0x40400000ULL

#define KERN_HI_VA       0xFFFFFFFF80000000ULL
#define KERN_DATA_VA     0xFFFFFFFF80210000ULL
#define KERN_RO_VA       0xFFFFFFFF80211000ULL

#define MMIO_UART_VA     0xFFFFFFFF90000000ULL
#define MMIO_GPIO_VA     0xFFFFFFFF90020000ULL
#define MMIO_L0_VA       0xFFFFFFFF90050000ULL
#define MMIO_HPIO_VA     0xFFFFFFFF90060000ULL
#define MMIO_CLINT_VA    0xFFFFFFFF9200B000ULL
#define MMIO_PLIC_P_VA   0xFFFFFFFF9C000000ULL
#define MMIO_PLIC_E_VA   0xFFFFFFFF9C002000ULL
#define MMIO_PLIC_C_VA   0xFFFFFFFF9C201000ULL

#define USER_CODE_VA     0x0000000000010000ULL
#define USER_DATA_VA     0x0000000000011000ULL
#define USER_STACK_VA    0x0000000000012000ULL
#define USER_SONLY_VA    0x0000000000020000ULL

#define PA_DATA_RW       0x40410000ULL
#define PA_DATA_RO       0x40411000ULL
#define PA_U1_CODE       0x40420000ULL
#define PA_U1_DATA       0x40421000ULL
#define PA_U1_STACK      0x40422000ULL
#define PA_U2_CODE       0x40430000ULL
#define PA_U2_DATA       0x40431000ULL
#define PA_U2_STACK      0x40432000ULL
#define PA_U3_CODE       0x40440000ULL
#define PA_U3_DATA       0x40441000ULL
#define PA_U3_STACK      0x40442000ULL
#define PA_SONLY_PAGE    0x40450000ULL

#define SBI_EXT_TIME         0x54494D45ULL
#define SBI_EXT_CHIM_LOAD    0x0A000001ULL
#define SBI_EXT_CHIM_SET     0x0A000002ULL
#define SBI_EXT_CHIM_STAT    0x0A000003ULL
#define SBI_EXT_CHIM_LOCK    0x0A000004ULL
#define SBI_EXT_GET_INFO     0x0A000005ULL
#define SBI_EXT_CHIM_LAUNCH  0x0A000006ULL

#define PTE_V (1ULL << 0)
#define PTE_R (1ULL << 1)
#define PTE_W (1ULL << 2)
#define PTE_X (1ULL << 3)
#define PTE_U (1ULL << 4)
#define PTE_G (1ULL << 5)
#define PTE_A (1ULL << 6)
#define PTE_D (1ULL << 7)
#define PBMT_PMA 0ULL
#define PBMT_IO  2ULL

extern void sbi_drop_to_smode(uint64_t satp_val, uint64_t entry_va, uint64_t arg0);

static uint64_t g_pt_next = PT_POOL_PA;
static uint64_t alloc_pt_page(void) {
    uint64_t pa = g_pt_next;
    g_pt_next += 4096ULL;
    volatile uint64_t *p = (volatile uint64_t *)pa;
    for (uint32_t i = 0U; i < 512U; ++i) p[i] = 0ULL;
    return pa;
}

static inline uint64_t make_pte(uint64_t pa, uint64_t flags, uint64_t pbmt) {
    return ((pbmt & 3ULL) << 61) | (((pa >> 12) & ((1ULL << 44) - 1ULL)) << 10) | flags;
}

static void sv39_map_2m(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)root_pa;
    uint64_t l1_pa = ((l2[vpn2] & PTE_V) == 0ULL) ? alloc_pt_page() : (((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12);
    if ((l2[vpn2] & PTE_V) == 0ULL) l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL);
    ((volatile uint64_t *)l1_pa)[vpn1] = make_pte(pa & ~0x1FFFFFULL, flags, pbmt);
}

static void sv39_map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) { l1_pa = alloc_pt_page(); l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL); }
    else l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    volatile uint64_t *l1 = (volatile uint64_t *)l1_pa;
    uint64_t l0_pa;
    if ((l1[vpn1] & PTE_V) == 0ULL) { l0_pa = alloc_pt_page(); l1[vpn1] = make_pte(l0_pa, PTE_V, 0ULL); }
    else l0_pa = ((l1[vpn1] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    ((volatile uint64_t *)l0_pa)[vpn0] = make_pte(pa & ~0xFFFULL, flags, pbmt);
}

static uint64_t g_root_asid1 = 0ULL, g_root_asid2 = 0ULL, g_root_asid3 = 0ULL;

static uint64_t build_user_asid_root(uint64_t kern_root, uint64_t pa_code,
                                     uint64_t pa_data, uint64_t pa_stack) {
    uint64_t r = alloc_pt_page();
    volatile uint64_t *dst = (volatile uint64_t *)r;
    volatile uint64_t *src = (volatile uint64_t *)kern_root;
    for (uint32_t i = 256U; i < 512U; ++i) dst[i] = src[i];
    sv39_map_4k(r, USER_CODE_VA,  pa_code,       PTE_V|PTE_R|PTE_W|PTE_X|PTE_U|PTE_A|PTE_D, PBMT_PMA);
    sv39_map_4k(r, USER_DATA_VA,  pa_data,       PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D,       PBMT_PMA);
    sv39_map_4k(r, USER_STACK_VA, pa_stack,      PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D,       PBMT_PMA);
    sv39_map_4k(r, USER_SONLY_VA, PA_SONLY_PAGE, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D,             PBMT_PMA);
    return r;
}

typedef struct { uint8_t op; uint8_t p0; uint16_t idx; uint32_t p1; uint64_t data; } cp32_rec_t;
static uint64_t sbi_load_pack(const uint8_t *blob) {
    uint32_t pay_len = *(const uint32_t *)(blob + 20U);
    uint32_t cfg_off = 192U;
    uint32_t cfg_cnt = (pay_len > cfg_off) ? ((pay_len - cfg_off) / 16U) : 0U;
    uint64_t v = 6ULL; __asm__ volatile("csrw 0x7C1, %0" :: "r"(v));
    v = 1ULL; __asm__ volatile("csrw 0x7C1, %0" :: "r"(v));
    for (uint32_t w = 0U; w < 8U; ++w) {
        uint64_t a = ((uint64_t)w << 8) | 0ULL;
        uint64_t d = *(const uint64_t *)(blob + w * 8U);
        __asm__ volatile("csrw 0x7C2, %0" :: "r"(a));
        __asm__ volatile("csrw 0x7C3, %0" :: "r"(d));
    }
    const cp32_rec_t *recs = (const cp32_rec_t *)(blob + cfg_off);
    for (uint32_t i = 0U; i < cfg_cnt; ++i) {
        uint64_t a = ((uint64_t)recs[i].idx << 8) | (uint64_t)(recs[i].op & 0x1FU);
        uint64_t d = recs[i].data;
        __asm__ volatile("csrw 0x7C2, %0" :: "r"(a));
        __asm__ volatile("csrw 0x7C3, %0" :: "r"(d));
    }
    v = 2ULL; __asm__ volatile("csrw 0x7C1, %0" :: "r"(v));
    v = 3ULL; __asm__ volatile("csrw 0x7C1, %0" :: "r"(v));
    uint64_t st;
    __asm__ volatile("csrr %0, 0xFC1" : "=r"(st));
    return st;
}

typedef struct {
    uint64_t ra, t0, t1, t2, t3, t4, t5, t6;
    uint64_t a0, a1, a2, a3, a4, a5, a6, a7;
} sbi_frame_t;

void opensbi_trap_c(sbi_frame_t *f, uint64_t mcause) {
    if (mcause == 9ULL) {
        uint64_t mepc;
        __asm__ volatile("csrr %0, mepc" : "=r"(mepc));
        mepc += 4ULL;
        __asm__ volatile("csrw mepc, %0" :: "r"(mepc));

        if (f->a7 == SBI_EXT_TIME) {
            wr64(CLINT_BASE + 0x4000ULL, f->a0);
            uint64_t stip = (1ULL << 5), mtie = (1ULL << 7);
            __asm__ volatile("csrc mip, %0" :: "r"(stip));
            __asm__ volatile("csrs mie, %0" :: "r"(mtie));
            f->a0 = 0ULL; f->a1 = 0ULL;
        } else if (f->a7 == SBI_EXT_CHIM_LOAD) {
            const uint8_t *blob = (f->a0 == 0ULL) ? kV58RtEbpfPack : kV58RtWasmPack;
            f->a0 = 0ULL; f->a1 = sbi_load_pack(blob);
        } else if (f->a7 == SBI_EXT_CHIM_SET) {
            __asm__ volatile("csrw 0x7C4, %0" :: "r"(f->a1));
            __asm__ volatile("csrw 0x7C5, %0" :: "r"(f->a2));
            __asm__ volatile("csrw 0x7CA, %0" :: "r"(f->a3));
            __asm__ volatile("csrw 0x7C7, %0" :: "r"(f->a4));
            __asm__ volatile("csrw 0x7C0, %0" :: "r"(f->a0));
            f->a0 = 0ULL; f->a1 = 0ULL;
        } else if (f->a7 == SBI_EXT_CHIM_LAUNCH) {
            uint64_t sp_lo  = USER_STACK_VA;
            uint64_t sp_hi  = USER_STACK_VA + 0x1000ULL;
            uint64_t vm_ctx = (f->a0 >> 8) & 0xFFULL;
            __asm__ volatile("csrw 0x7C4, %0" :: "r"(f->a1));
            __asm__ volatile("csrw 0x7C5, %0" :: "r"(f->a2));
            __asm__ volatile("csrw 0x7CA, %0" :: "r"(f->a3));
            __asm__ volatile("csrw 0x7C8, %0" :: "r"(sp_lo));
            __asm__ volatile("csrw 0x7D3, %0" :: "r"(sp_hi));
            __asm__ volatile("csrw 0x7C9, %0" :: "r"(vm_ctx));
            __asm__ volatile("csrw 0x7C7, zero");
            __asm__ volatile("csrw 0x7C0, %0" :: "r"(f->a0));
            __asm__ volatile("csrw mepc, %0" :: "r"(f->a4));
            uint64_t ms;
            __asm__ volatile("csrr %0, mstatus" : "=r"(ms));
            ms = (ms & ~(3ULL << 11)) | (1ULL << 7);
            __asm__ volatile("csrw mstatus, %0" :: "r"(ms));
            f->a0 = 0ULL; f->a1 = 0ULL; f->a4 = 0ULL; f->a5 = 0ULL;
        } else if (f->a7 == SBI_EXT_CHIM_STAT) {
            uint64_t uoc_h, mode_v;
            __asm__ volatile("csrr %0, 0x7D5" : "=r"(uoc_h));
            __asm__ volatile("csrr %0, 0x7C0" : "=r"(mode_v));
            f->a0 = uoc_h; f->a1 = mode_v;
        } else if (f->a7 == SBI_EXT_CHIM_LOCK) {
            __asm__ volatile("csrw 0x7C0, %0" :: "r"(f->a0));
            f->a0 = 0ULL;
        } else if (f->a7 == SBI_EXT_GET_INFO) {
            if (f->a0 == 1ULL) f->a1 = g_root_asid1;
            else if (f->a0 == 2ULL) f->a1 = g_root_asid2;
            else if (f->a0 == 3ULL) f->a1 = g_root_asid3;
            else f->a1 = 0ULL;
            f->a0 = 0ULL;
        } else {
            f->a0 = (uint64_t)-2;
        }
        return;
    }

    uint64_t mepc, mtval;
    __asm__ volatile("csrr %0, mepc"  : "=r"(mepc));
    __asm__ volatile("csrr %0, mtval" : "=r"(mtval));
    uart_puts("[OpenSBI_ERR] mcause="); uart_put_hex64(mcause);
    uart_puts(" mepc="); uart_put_hex64(mepc);
    uart_puts(" mtval="); uart_put_hex64(mtval);
    uart_putc('\n');
    silicon_finish(0x5804EEEE00000000ULL | (mcause & 0xFFFFULL));
}

void opensbi_main_c(void) {
    wr64(L0_PMU_BASE + 0x00ULL, 1ULL);
    wr64(L0_PMU_BASE + 0x40ULL, 1ULL);
    /* Explicitly program M3 DMA target PA = PA_DATA_RW (0x4041_0000) */
    wr64(REG_M3_DMA_PA,   PA_DATA_RW);
    wr64(REG_M3_DMA_DATA, 0xDEADBEEFCAFEBABEULL);

    uint64_t misa, mvid, maid, mimp, mhid;
    __asm__ volatile("csrr %0, misa"      : "=r"(misa));
    __asm__ volatile("csrr %0, mvendorid" : "=r"(mvid));
    __asm__ volatile("csrr %0, marchid"   : "=r"(maid));
    __asm__ volatile("csrr %0, mimpid"    : "=r"(mimp));
    __asm__ volatile("csrr %0, mhartid"   : "=r"(mhid));

    uart_puts("[OpenSBI] Lake Wingra v5.8 VCU1525 M-mode boot misa=");
    uart_put_hex64(misa); uart_putc('\n');
    print_sysmon_line("BOOT");

    int misa_ok = (((misa >> 3) & 1ULL) == 0ULL) && (((misa >> 21) & 1ULL) == 0ULL) &&
                  (mvid == 0x4D535256ULL) && (maid == 4ULL) &&
                  (mimp == 0x4E414E34ULL) && (mhid == 0ULL);
    uart_puts("[E4_CHK] C0_OPENSBI_MISA_IDS ");
    uart_puts(misa_ok ? "PASS val=" : "FAIL val=");
    uart_put_hex64(misa); uart_putc('\n');

    /* Copy embedded S-mode Linux-RT kernel binary to 2 MiB-aligned RAM_KERN_PA (0x4020_0000) */
    const uint64_t *ksrc = (const uint64_t *)kLinuxRtSBin;
    volatile uint64_t *kdst = (volatile uint64_t *)RAM_KERN_PA;
    for (uint32_t i = 0U; i < (LINUX_RT_S_BIN_LEN / 8U); ++i) kdst[i] = ksrc[i];
    __asm__ volatile("fence rw, rw; fence.i");

    /* Build kernel Sv39 page tables */
    uint64_t kern_root = alloc_pt_page();
    sv39_map_2m(kern_root, KERN_HI_VA,    RAM_KERN_PA,    PTE_V|PTE_R|PTE_W|PTE_X|PTE_G|PTE_A|PTE_D, PBMT_PMA);
    sv39_map_4k(kern_root, KERN_DATA_VA,  PA_DATA_RW,     PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_PMA);
    sv39_map_4k(kern_root, KERN_RO_VA,    PA_DATA_RO,     PTE_V|PTE_R|PTE_G|PTE_A|PTE_D,             PBMT_PMA);
    sv39_map_4k(kern_root, MMIO_UART_VA,  UART16550_BASE, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_GPIO_VA,  GPIO_BASE,      PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_L0_VA,    L0_PMU_BASE,    PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_HPIO_VA,  HPIO_BASE,      PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_CLINT_VA, CLINT_BASE + 0xB000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);
    sv39_map_4k(kern_root, MMIO_PLIC_P_VA, PLIC_BASE + 0x000000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);
    sv39_map_4k(kern_root, MMIO_PLIC_E_VA, PLIC_BASE + 0x002000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);
    sv39_map_4k(kern_root, MMIO_PLIC_C_VA, PLIC_BASE + 0x201000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);

    g_root_asid1 = build_user_asid_root(kern_root, PA_U1_CODE, PA_U1_DATA, PA_U1_STACK);
    g_root_asid2 = build_user_asid_root(kern_root, PA_U2_CODE, PA_U2_DATA, PA_U2_STACK);
    g_root_asid3 = build_user_asid_root(kern_root, PA_U3_CODE, PA_U3_DATA, PA_U3_STACK);

    uint64_t upages[12] = {
        PA_DATA_RW, PA_DATA_RO, PA_U1_CODE, PA_U1_DATA, PA_U1_STACK,
        PA_U2_CODE, PA_U2_DATA, PA_U2_STACK, PA_U3_CODE, PA_U3_DATA, PA_U3_STACK, PA_SONLY_PAGE
    };
    for (uint32_t p = 0U; p < 12U; ++p) {
        volatile uint64_t *z = (volatile uint64_t *)upages[p];
        for (uint32_t i = 0U; i < 512U; ++i) z[i] = 0ULL;
    }

    uint64_t pmp_addr = 0x1FFFFFFFFFFFFFFFULL, pmp_cfg = 0x1FULL;
    __asm__ volatile("csrw pmpaddr0, %0" :: "r"(pmp_addr));
    __asm__ volatile("csrw pmpcfg0,  %0" :: "r"(pmp_cfg));
    uint64_t mcnt = 7ULL, menv = (1ULL << 62);
    __asm__ volatile("csrw mcounteren, %0" :: "r"(mcnt));
    __asm__ volatile("csrw menvcfg,    %0" :: "r"(menv));

    uint64_t medeleg = (1ULL<<2)|(1ULL<<3)|(1ULL<<7)|(1ULL<<8)|(1ULL<<12)|(1ULL<<13)|(1ULL<<15);
    uint64_t mideleg = (1ULL<<1)|(1ULL<<5)|(1ULL<<9);
    __asm__ volatile("csrw medeleg, %0" :: "r"(medeleg));
    __asm__ volatile("csrw mideleg, %0" :: "r"(mideleg));

    uint64_t satp_v = (8ULL << 60) | ((kern_root >> 12) & ((1ULL << 44) - 1ULL));
    uart_puts("[OpenSBI] Dropping to S-mode Linux-RT VA=0xffffffff80000000 (Sv39 2MiB megapage)\n");
    sbi_drop_to_smode(satp_v, KERN_HI_VA, kern_root);
}
