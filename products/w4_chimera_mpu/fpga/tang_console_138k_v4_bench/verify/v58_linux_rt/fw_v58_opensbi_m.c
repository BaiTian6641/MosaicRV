/* SPDX-License-Identifier: Apache-2.0 */
/* OpenSBI-style M-Mode Firmware for Lake Wingra v5.8 Suite C:
 *   - Verifies MISA (`D==0`, `V==0`), MVENDORID/MARCHID/MIMPID/MHARTID
 *   - Copies S-mode Linux-RT kernel from Flash `0x2001_0000` -> RAM `0x4000_0000`
 *   - Builds canonical high-half `Sv39` Page Tables (`2 MiB` megapage for
 *     `0xFFFF_FFFF_8000_0000 -> 0x4000_0000`, `4 KiB` RAM/guard/U-mode pages,
 *     and `Svpbmt=IO` `4 KiB` MMIO mappings for CLINT/PLIC/NS16550A/HyperPIO)
 *   - Configures `medeleg`/`mideleg`, `mcounteren`, `menvcfg.PBMTE=1`, PMP
 *   - Services OpenSBI ECALLs (`SET_TIMER`, `CHIM_LOAD_PACK`, `CHIM_ARM_MODE`,
 *     `CHIM_READ_UOC`, `CHIM_LOCK_UHELPER`) and drops into S-mode!
 */

#include <stdint.h>
#include <stddef.h>
#include "v58_rt_packs.h"

#define CLINT_BASE       0x02000000ULL
#define PLIC_BASE        0x0C000000ULL
#define UART16550_BASE   0x10001000ULL
#define GPIO_BASE        0x10020000ULL
#define HPIO_BASE        0x10060000ULL
#define FLASH_KERN_PA    0x20010000ULL
#define RAM_KERN_PA      0x40000000ULL
#define PT_POOL_PA       0x40200000ULL

/* Canonical High-Half Kernel & Svpbmt=IO Virtual Addresses */
#define KERN_HI_VA       0xFFFFFFFF80000000ULL
#define KERN_DATA_VA     0xFFFFFFFF80210000ULL /* 4 KiB RW cacheable RAM (LR/SC + M3 DMA) */
#define KERN_RO_VA       0xFFFFFFFF80211000ULL /* 4 KiB RO guard (W=0 -> SC fault 15) */
#define KERN_UNMAP_VA    0xFFFFFFFF80212000ULL /* 4 KiB unmapped (V=0 -> SC fault 15) */

#define MMIO_UART_VA     0xFFFFFFFF90000000ULL /* -> 0x1000_1000 (Svpbmt=IO) */
#define MMIO_GPIO_VA     0xFFFFFFFF90020000ULL /* -> 0x1002_0000 (Svpbmt=IO) */
#define MMIO_HPIO_VA     0xFFFFFFFF90060000ULL /* -> 0x1006_0000 (Svpbmt=IO) */
#define MMIO_CLINT_VA    0xFFFFFFFF9200B000ULL /* -> 0x0200_B000 (Svpbmt=IO) */
#define MMIO_PLIC_P_VA   0xFFFFFFFF9C000000ULL /* -> 0x0C00_0000 (prio +0x000) */
#define MMIO_PLIC_E_VA   0xFFFFFFFF9C002000ULL /* -> 0x0C00_2000 (en ctx1 +0x080) */
#define MMIO_PLIC_C_VA   0xFFFFFFFF9C201000ULL /* -> 0x0C20_1000 (ctx1 thresh/claim) */

/* User-space fixed VAs across ASIDs 1 (VPU), 2 (eBPF), 3 (Wasm) */
#define USER_CODE_VA     0x0000000000010000ULL
#define USER_DATA_VA     0x0000000000011000ULL
#define USER_STACK_VA    0x0000000000012000ULL
#define USER_SONLY_VA    0x0000000000020000ULL /* S-only (U=0) guard page */

/* Physical backing pages for U-mode tasks */
#define PA_DATA_RW       0x40210000ULL
#define PA_DATA_RO       0x40211000ULL
#define PA_U1_CODE       0x40220000ULL
#define PA_U1_DATA       0x40221000ULL
#define PA_U1_STACK      0x40222000ULL
#define PA_U2_CODE       0x40230000ULL
#define PA_U2_DATA       0x40231000ULL
#define PA_U2_STACK      0x40232000ULL
#define PA_U3_CODE       0x40240000ULL
#define PA_U3_DATA       0x40241000ULL
#define PA_U3_STACK      0x40242000ULL
#define PA_SONLY_PAGE    0x40250000ULL

/* SBI Extension IDs */
#define SBI_EXT_TIME         0x54494D45ULL
#define SBI_EXT_CHIM_LOAD    0x0A000001ULL /* a0: 0=ebpf, 1=wasm -> returns patch_stat */
#define SBI_EXT_CHIM_SET     0x0A000002ULL /* a0=mode, a1=lin_base, a2=lin_lim, a3=helper_base, a4=ustate */
#define SBI_EXT_CHIM_STAT    0x0A000003ULL /* returns a0=uoc_hits64, a1=chim_mode */
#define SBI_EXT_CHIM_LOCK    0x0A000004ULL /* a0=lock_mode_val -> writes CSR_CHIM_MODE with lock */
#define SBI_EXT_GET_INFO     0x0A000005ULL /* returns a0=root_pa1, a1=root_pa2, a2=root_pa3 (via ptr) */
#define SBI_EXT_CHIM_LAUNCH  0x0A000006ULL /* atomically drop to U-mode Chimera container via MRET */

/* Sv39 PTE Bits */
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

static inline void wr32(uint64_t a, uint32_t v) { *(volatile uint32_t *)a = v; }
static inline uint32_t rd32(uint64_t a) { return *(volatile uint32_t *)a; }
static inline void wr64(uint64_t a, uint64_t v) { *(volatile uint64_t *)a = v; }
static inline uint64_t rd64(uint64_t a) { return *(volatile uint64_t *)a; }

static void sbi_putc(char c) {
    while ((rd32(UART16550_BASE + 0x14U) & 0x20U) == 0U) { }
    wr32(UART16550_BASE + 0x00U, (uint32_t)(uint8_t)c);
}
static void sbi_puts(const char *s) {
    while (*s) sbi_putc(*s++);
}
static void sbi_hex64(uint64_t v) {
    static const char h[] = "0123456789abcdef";
    sbi_puts("0x");
    for (int i = 60; i >= 0; i -= 4) sbi_putc(h[(v >> i) & 0xFU]);
}

/* ==========================================================================
 * Sv39 Page-Table Builder (4 KiB & 2 MiB Megapages + Svpbmt=IO)
 * ========================================================================== */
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
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = alloc_pt_page();
        l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)l1_pa;
    l1[vpn1] = make_pte(pa & ~0x1FFFFFULL, flags, pbmt);
}

static void sv39_map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = alloc_pt_page();
        l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)l1_pa;
    uint64_t l0_pa;
    if ((l1[vpn1] & PTE_V) == 0ULL) {
        l0_pa = alloc_pt_page();
        l1[vpn1] = make_pte(l0_pa, PTE_V, 0ULL);
    } else {
        l0_pa = ((l1[vpn1] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l0 = (volatile uint64_t *)l0_pa;
    l0[vpn0] = make_pte(pa & ~0xFFFULL, flags, pbmt);
}

static uint64_t g_root_asid1 = 0ULL;
static uint64_t g_root_asid2 = 0ULL;
static uint64_t g_root_asid3 = 0ULL;

static uint64_t build_user_asid_root(uint64_t kern_root, uint64_t pa_code,
                                     uint64_t pa_data, uint64_t pa_stack) {
    uint64_t r = alloc_pt_page();
    /* Share high-half kernel L2 slots (256..511) */
    volatile uint64_t *dst = (volatile uint64_t *)r;
    volatile uint64_t *src = (volatile uint64_t *)kern_root;
    for (uint32_t i = 256U; i < 512U; ++i) dst[i] = src[i];

    sv39_map_4k(r, USER_CODE_VA,  pa_code,       PTE_V|PTE_R|PTE_W|PTE_X|PTE_U|PTE_A|PTE_D, PBMT_PMA);
    sv39_map_4k(r, USER_DATA_VA,  pa_data,       PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D,       PBMT_PMA);
    sv39_map_4k(r, USER_STACK_VA, pa_stack,      PTE_V|PTE_R|PTE_W|PTE_U|PTE_A|PTE_D,       PBMT_PMA);
    /* S-only guard page (U=0) inside user low-half to test U-mode sc.d page fault */
    sv39_map_4k(r, USER_SONLY_VA, PA_SONLY_PAGE, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D,             PBMT_PMA);
    return r;
}

/* ==========================================================================
 * Chimera-Nano v3.2 Pack Loader (M-mode SBI service)
 * ========================================================================== */
typedef struct {
    uint8_t  op;
    uint8_t  pad0;
    uint16_t idx;
    uint32_t pad1;
    uint64_t data;
} cp32_rec_t;

static uint64_t sbi_load_pack(const uint8_t *blob) {
    uint32_t pay_len = *(const uint32_t *)(blob + 20U);
    uint32_t cfg_off = 64U + 128U;
    uint32_t cfg_cnt = (pay_len > cfg_off) ? ((pay_len - cfg_off) / 16U) : 0U;
    uint64_t v;
    v = 6ULL; __asm__ volatile("csrw 0x7C1, %0" :: "r"(v));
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

/* M-mode Trap Frame matching fw_v58_opensbi_m.S stack layout */
typedef struct {
    uint64_t ra, t0, t1, t2, t3, t4, t5, t6;
    uint64_t a0, a1, a2, a3, a4, a5, a6, a7;
} sbi_frame_t;

__attribute__((section(".ramtext"), noinline))
void opensbi_trap_c(sbi_frame_t *f, uint64_t mcause) {
    if (mcause == 9ULL) {
        /* S-mode ECALL (OpenSBI ABI: eid=a7, args=a0..a4, ret=a0/a1) */
        uint64_t mepc;
        __asm__ volatile("csrr %0, mepc" : "=r"(mepc));
        mepc += 4ULL;
        __asm__ volatile("csrw mepc, %0" :: "r"(mepc));

        if (f->a7 == SBI_EXT_TIME) {
            /* Set CLINT mtimecmp = a0, clear mip.STIP, re-enable mie.MTIE */
            wr64(CLINT_BASE + 0x4000ULL, f->a0);
            uint64_t stip = (1ULL << 5);
            uint64_t mtie = (1ULL << 7);
            __asm__ volatile("csrc mip, %0" :: "r"(stip));
            __asm__ volatile("csrs mie, %0" :: "r"(mtie));
            f->a0 = 0ULL;
            f->a1 = 0ULL;
        } else if (f->a7 == SBI_EXT_CHIM_LOAD) {
            const uint8_t *blob = (f->a0 == 0ULL) ? kV58RtEbpfPack : kV58RtWasmPack;
            f->a0 = 0ULL;
            f->a1 = sbi_load_pack(blob);
        } else if (f->a7 == SBI_EXT_CHIM_SET) {
            /* Clear/reset Chimera CSRs safely while staying in S-mode (saved_id must be 0!) */
            __asm__ volatile("csrw 0x7C4, %0" :: "r"(f->a1));
            __asm__ volatile("csrw 0x7C5, %0" :: "r"(f->a2));
            __asm__ volatile("csrw 0x7CA, %0" :: "r"(f->a3));
            __asm__ volatile("csrw 0x7C7, %0" :: "r"(f->a4));
            __asm__ volatile("csrw 0x7C0, %0" :: "r"(f->a0));
            f->a0 = 0ULL;
            f->a1 = 0ULL;
        } else if (f->a7 == SBI_EXT_CHIM_LAUNCH) {
            /* Atomically drop directly into U-mode Chimera-Nano v3.2 container via MRET!
             * a0=mode (pack_id=0, saved_id=7/3), a1=lin_base, a2=lin_lim,
             * a3=helper_base, a4=u_pc, a5=u_sp */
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
            ms = (ms & ~(3ULL << 11)) | (1ULL << 7); /* MPP=U (0), MPIE=1 */
            __asm__ volatile("csrw mstatus, %0" :: "r"(ms));
            f->a0 = 0ULL;
            f->a1 = 0ULL;
            f->a4 = 0ULL; /* eBPF R0 = 0 */
            f->a5 = 0ULL; /* eBPF R1 = 0 */
        } else if (f->a7 == SBI_EXT_CHIM_STAT) {
            uint64_t uoc_h, mode_v;
            __asm__ volatile("csrr %0, 0x7D5" : "=r"(uoc_h));
            __asm__ volatile("csrr %0, 0x7C0" : "=r"(mode_v));
            f->a0 = uoc_h;
            f->a1 = mode_v;
        } else if (f->a7 == SBI_EXT_CHIM_LOCK) {
            /* Write CSR_CHIM_MODE with bit[26] lock (non-v32 lock or v32 mode) */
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

    /* Unexpected M-mode trap: print diagnostic and halt */
    uint64_t mepc, mtval;
    __asm__ volatile("csrr %0, mepc" : "=r"(mepc));
    __asm__ volatile("csrr %0, mtval" : "=r"(mtval));
    sbi_puts("[OpenSBI_ERR] mcause="); sbi_hex64(mcause);
    sbi_puts(" mepc="); sbi_hex64(mepc);
    sbi_puts(" mtval="); sbi_hex64(mtval);
    sbi_putc('\n');
    for (;;) __asm__ volatile("wfi");
}

void opensbi_main_c(void) {
    /* Enable Tile-L0 (0x1005_0000) and 64 KiB L2 Cache (0x1005_0040) for production Linux-RT speed */
    wr64(0x10050000ULL, 1ULL);
    wr64(0x10050040ULL, 1ULL);

    uint64_t misa, mvid, maid, mimp, mhid;
    __asm__ volatile("csrr %0, misa"      : "=r"(misa));
    __asm__ volatile("csrr %0, mvendorid" : "=r"(mvid));
    __asm__ volatile("csrr %0, marchid"   : "=r"(maid));
    __asm__ volatile("csrr %0, mimpid"    : "=r"(mimp));
    __asm__ volatile("csrr %0, mhartid"   : "=r"(mhid));

    sbi_puts("[OpenSBI] Lake Wingra v5.8 M-mode boot misa=");
    sbi_hex64(misa);
    sbi_puts(" mvid="); sbi_hex64(mvid);
    sbi_puts(" mhid="); sbi_hex64(mhid);
    sbi_putc('\n');

    /* Verify strict W1.5 ISA rule: D (bit 3) == 0, V (bit 21) == 0, expected MISA */
    int misa_ok = (((misa >> 3) & 1ULL) == 0ULL) &&
                  (((misa >> 21) & 1ULL) == 0ULL) &&
                  (mvid == 0x4D535256ULL) && (maid == 4ULL) &&
                  (mimp == 0x4E414E34ULL) && (mhid == 0ULL);
    sbi_puts("[V58_C_CHK] name=C0_OPENSBI_MISA_IDS status=");
    sbi_puts(misa_ok ? "PASS" : "FAIL");
    sbi_puts(" val="); sbi_hex64(misa); sbi_putc('\n');

    /* Copy S-mode Linux-RT kernel binary (64 KiB) from Flash 0x2001_0000 -> RAM 0x4000_0000 */
    const volatile uint64_t *ksrc = (const volatile uint64_t *)FLASH_KERN_PA;
    volatile uint64_t       *kdst = (volatile uint64_t *)RAM_KERN_PA;
    for (uint32_t i = 0U; i < (65536U / 8U); ++i) {
        kdst[i] = ksrc[i];
    }
    __asm__ volatile("fence rw, rw; fence.i");

    /* Build kernel Sv39 page table:
     *   - 2 MiB Megapage at canonical high-half VA 0xFFFF_FFFF_8000_0000 -> PA 0x4000_0000
     *   - 4 KiB RW cacheable data page at 0xFFFF_FFFF_8021_0000 -> PA 0x4021_0000
     *   - 4 KiB RO guard page          at 0xFFFF_FFFF_8021_1000 -> PA 0x4021_1000
     *   - 4 KiB Svpbmt=IO MMIO pages for NS16550A, GPIO, HyperPIO, CLINT, PLIC */
    uint64_t kern_root = alloc_pt_page();
    sv39_map_2m(kern_root, KERN_HI_VA,    RAM_KERN_PA,    PTE_V|PTE_R|PTE_W|PTE_X|PTE_G|PTE_A|PTE_D, PBMT_PMA);
    sv39_map_4k(kern_root, KERN_DATA_VA,  PA_DATA_RW,     PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_PMA);
    sv39_map_4k(kern_root, KERN_RO_VA,    PA_DATA_RO,     PTE_V|PTE_R|PTE_G|PTE_A|PTE_D,             PBMT_PMA);
    sv39_map_4k(kern_root, MMIO_UART_VA,  UART16550_BASE, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_GPIO_VA,  GPIO_BASE,      PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_HPIO_VA,  HPIO_BASE,      PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D,       PBMT_IO);
    sv39_map_4k(kern_root, MMIO_CLINT_VA, CLINT_BASE + 0xB000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);
    sv39_map_4k(kern_root, MMIO_PLIC_P_VA, PLIC_BASE + 0x000000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);
    sv39_map_4k(kern_root, MMIO_PLIC_E_VA, PLIC_BASE + 0x002000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);
    sv39_map_4k(kern_root, MMIO_PLIC_C_VA, PLIC_BASE + 0x201000ULL, PTE_V|PTE_R|PTE_W|PTE_G|PTE_A|PTE_D, PBMT_IO);

    /* Build 3 U-mode ASID roots (ASID 1=VPU, 2=eBPF, 3=Wasm) sharing high-half kernel */
    g_root_asid1 = build_user_asid_root(kern_root, PA_U1_CODE, PA_U1_DATA, PA_U1_STACK);
    g_root_asid2 = build_user_asid_root(kern_root, PA_U2_CODE, PA_U2_DATA, PA_U2_STACK);
    g_root_asid3 = build_user_asid_root(kern_root, PA_U3_CODE, PA_U3_DATA, PA_U3_STACK);

    /* Zero user backing pages */
    uint64_t upages[10] = {
        PA_DATA_RW, PA_DATA_RO, PA_U1_CODE, PA_U1_DATA, PA_U1_STACK,
        PA_U2_CODE, PA_U2_DATA, PA_U2_STACK, PA_U3_CODE, PA_SONLY_PAGE
    };
    for (uint32_t p = 0U; p < 10U; ++p) {
        volatile uint64_t *z = (volatile uint64_t *)upages[p];
        for (uint32_t i = 0U; i < 512U; ++i) z[i] = 0ULL;
    }
    for (uint32_t i = 0U; i < 512U; ++i) ((volatile uint64_t *)PA_U3_DATA)[i] = 0ULL;
    for (uint32_t i = 0U; i < 512U; ++i) ((volatile uint64_t *)PA_U3_STACK)[i] = 0ULL;

    /* Configure PMP0 full NAPOT RWX so S/U mode can access mapped pages */
    uint64_t pmp_addr = 0x1FFFFFFFFFFFFFFFULL;
    uint64_t pmp_cfg  = 0x1FULL; /* NAPOT | R | W | X */
    __asm__ volatile("csrw pmpaddr0, %0" :: "r"(pmp_addr));
    __asm__ volatile("csrw pmpcfg0,  %0" :: "r"(pmp_cfg));

    /* Enable mcounteren (CY|TM|IR), menvcfg.PBMTE (bit 62, ADUE=0 for Svade) */
    uint64_t mcnt = 7ULL;
    uint64_t menv = (1ULL << 62);
    __asm__ volatile("csrw mcounteren, %0" :: "r"(mcnt));
    __asm__ volatile("csrw menvcfg,    %0" :: "r"(menv));

    /* Delegate traps to S-mode:
     *   medeleg: illegal(2), break(3), store-access(7), u-ecall(8), inst/load/store-pf(12,13,15)
     *   mideleg: SSIP(1), STIP(5), SEIP(9) */
    uint64_t medeleg = (1ULL << 2) | (1ULL << 3) | (1ULL << 7) | (1ULL << 8) |
                       (1ULL << 12) | (1ULL << 13) | (1ULL << 15);
    uint64_t mideleg = (1ULL << 1) | (1ULL << 5) | (1ULL << 9);
    __asm__ volatile("csrw medeleg, %0" :: "r"(medeleg));
    __asm__ volatile("csrw mideleg, %0" :: "r"(mideleg));

    /* satp = Sv39 (mode=8) | ASID=0 | kern_root PPN */
    uint64_t satp_v = (8ULL << 60) | ((kern_root >> 12) & ((1ULL << 44) - 1ULL));
    sbi_puts("[OpenSBI] Dropping to S-mode Linux-RT at VA=0xffffffff80000000 (Sv39 2MiB megapage)\n");
    sbi_drop_to_smode(satp_v, KERN_HI_VA, kern_root);
}
