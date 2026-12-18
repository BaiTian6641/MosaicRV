/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * verify/arm7_vm_bench/fw_v55_arm7_vm_bench.c -- Bare-Metal ARMv7-M / Thumb-2
 * Software Interpreter VM (-O3, computed-goto) executing the EXACT SAME frozen
 * ARMv7-M Thumb-2 CoreMark 1.0 (0xE9F5E7141FD78E3A, N=1) and Dhrystone 2.2
 * (0x6B705F33111484FF, N=200) guest binaries as W1.5 Chimera-Nano HW Thumb-2
 * on Frozen W1.5 v5.5 RTL (3c8a630a, 1024-entry 24 KiB UOC, L2_LAT=5,
 * SIM_DDR_LATENCY=1) in BOTH Bare (satp=0) and Sv39 (satp.MODE=8) modes.
 * ============================================================================ */

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "thumb2_payloads.h"
#include "thumb2_sw_vm.h"

extern uint64_t arm7vm_run_smode_fn_asm(uint64_t fn_va, uint64_t arg,
                                        uint64_t *ret_out, uint64_t *tval_out);
extern uint64_t g_vm_last_mcause;
extern uint64_t g_vm_last_mtval;
extern uint64_t g_vm_last_mepc;

#define PTE_V (1ULL << 0)
#define PTE_R (1ULL << 1)
#define PTE_W (1ULL << 2)
#define PTE_X (1ULL << 3)
#define PTE_A (1ULL << 6)
#define PTE_D (1ULL << 7)
#define PBMT_PMA 0ULL
#define PBMT_IO  2ULL

#define SFENCE_VMA() __asm__ volatile("sfence.vma" ::: "memory")
#define FENCE_RW()   __asm__ volatile("fence rw, rw" ::: "memory")
#define FENCE_I()    __asm__ volatile("fence.i" ::: "memory")

#define EXP_CM_GUEST_INSNS  325194ULL
#define EXP_DH_GUEST_INSNS  159806ULL

static inline uint64_t rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, cycle" : "=r"(v));
    return v;
}
static inline uint64_t rd_instret(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, instret" : "=r"(v));
    return v;
}

/* ============================================================================
 * 1. Minimal UART Output Helpers
 * ============================================================================ */
static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) {
    while (*s) u_putc(*s++);
}
static void u_put_hex(uint64_t v, int digits) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = digits - 1; i >= 0; --i) {
        u_putc(hx[(v >> (i * 4)) & 0xFULL]);
    }
}
static void u_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v > 0ULL && n < 23) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

/* ============================================================================
 * 2. S-Mode-Safe PMU Snapshot (cycle/instret + MMIO 0x1005_00xx)
 * ============================================================================ */
typedef struct {
    uint64_t cyc;
    uint64_t instret;
    uint64_t l0_h,  l0_m;
    uint64_t l1d_h, l1d_m;
    uint64_t l1i_h, l1i_m;
    uint64_t l2_h,  l2_m, l2_wb;
    uint64_t ddr_rd, ddr_wr;
    uint64_t xip_h, xip_m, xip_pi, xip_ph;
    uint64_t tlb_h, tlb_m, tlb_w;
    uint64_t bpu_p, bpu_mp;
} bench_pmu_t;

static void snap_mmio_pmu(bench_pmu_t *s) {
    s->cyc     = rd_cycle();
    s->instret = rd_instret();
    s->l0_h    = L0_HITS;
    s->l0_m    = L0_MISSES;
    s->l1d_h   = L1D_PMU_HITS;
    s->l1d_m   = L1D_PMU_MISSES;
    s->l1i_h   = ICACHE_HITS;
    s->l1i_m   = ICACHE_MISSES;
    s->l2_h    = L2_HITS;
    s->l2_m    = L2_MISSES;
    s->l2_wb   = L2_WB_EVICTS;
    s->ddr_rd  = DDR3_RD_BURSTS;
    s->ddr_wr  = DDR3_WR_BURSTS;
    s->xip_h   = XIP_CACHE_HITS;
    s->xip_m   = XIP_CACHE_MISSES;
    s->xip_pi  = XIP_PREF_ISSUED;
    s->xip_ph  = XIP_PREF_HITS;
    s->tlb_h   = MMU_PMU_HITS;
    s->tlb_m   = MMU_PMU_MISSES;
    s->tlb_w   = MMU_PMU_WALKS;
    s->bpu_p   = 0ULL;
    s->bpu_mp  = 0ULL;
}

static void snap_mmode_bpu(bench_pmu_t *s) {
    s->bpu_p  = csr_read(0x7D9);
    s->bpu_mp = csr_read(0x7DA);
}

static void diff_pmu(const bench_pmu_t *a, const bench_pmu_t *b, bench_pmu_t *d) {
    d->cyc     = b->cyc     - a->cyc;
    d->instret = b->instret - a->instret;
    d->l0_h    = b->l0_h    - a->l0_h;
    d->l0_m    = b->l0_m    - a->l0_m;
    d->l1d_h   = b->l1d_h   - a->l1d_h;
    d->l1d_m   = b->l1d_m   - a->l1d_m;
    d->l1i_h   = b->l1i_h   - a->l1i_h;
    d->l1i_m   = b->l1i_m   - a->l1i_m;
    d->l2_h    = b->l2_h    - a->l2_h;
    d->l2_m    = b->l2_m    - a->l2_m;
    d->l2_wb   = b->l2_wb   - a->l2_wb;
    d->ddr_rd  = b->ddr_rd  - a->ddr_rd;
    d->ddr_wr  = b->ddr_wr  - a->ddr_wr;
    d->xip_h   = b->xip_h   - a->xip_h;
    d->xip_m   = b->xip_m   - a->xip_m;
    d->xip_pi  = b->xip_pi  - a->xip_pi;
    d->xip_ph  = b->xip_ph  - a->xip_ph;
    d->tlb_h   = b->tlb_h   - a->tlb_h;
    d->tlb_m   = b->tlb_m   - a->tlb_m;
    d->tlb_w   = b->tlb_w   - a->tlb_w;
    d->bpu_p   = b->bpu_p   - a->bpu_p;
    d->bpu_mp  = b->bpu_mp  - a->bpu_mp;
}

/* ============================================================================
 * 3. Sv39 4 KiB Page Table Builder (Pool in DDR3 0x4038_0000..0x403F_FFFF)
 * ============================================================================ */
#define PT_POOL_BASE 0x40380000ULL
static uint32_t g_pt_next = 0;

static uint64_t pt_alloc(void) {
    uint64_t pa = PT_POOL_BASE + ((uint64_t)g_pt_next << 12);
    g_pt_next++;
    volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)pa;
    for (int i = 0; i < 512; ++i) p[i] = 0ULL;
    return pa;
}

static void pt_map_4k(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    uint64_t vpn0 = (va >> 12) & 0x1FFULL;

    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = pt_alloc();
        l2[vpn2] = ((l1_pa >> 12) << 10) | PTE_V;
    } else {
        l1_pa = ((l2[vpn2] >> 10) & 0xFFFFFFFFFFFULL) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    uint64_t l0_pa;
    if ((l1[vpn1] & PTE_V) == 0ULL) {
        l0_pa = pt_alloc();
        l1[vpn1] = ((l0_pa >> 12) << 10) | PTE_V;
    } else {
        l0_pa = ((l1[vpn1] >> 10) & 0xFFFFFFFFFFFULL) << 12;
    }
    volatile uint64_t *l0 = (volatile uint64_t *)(uintptr_t)l0_pa;
    l0[vpn0] = ((pa >> 12) << 10) | flags | (pbmt << 61);
}

static uint64_t build_sv39_tables(void) {
    g_pt_next = 0;
    uint64_t root = pt_alloc();
    /* 1. MMIO UART (0x1000_0000) & PMU bank (0x1005_0000): 4 KiB, PBMT=IO, R+W */
    pt_map_4k(root, 0x10000000ULL, 0x10000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
    pt_map_4k(root, 0x10050000ULL, 0x10050000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
    /* 2. External XIP Flash .text/.rodata (1 MiB = 256 x 4 KiB pages, R+X, W=0, PBMT=PMA) */
    for (uint32_t p = 0; p < 256U; ++p) {
        uint64_t a = 0x20000000ULL + ((uint64_t)p << 12);
        pt_map_4k(root, a, a, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
    }
    /* 3. DDR3 4 MiB (.data, .bss, guest RAM arena, stacks, page tables: 1024 x 4 KiB pages) */
    for (uint32_t p = 0; p < 1024U; ++p) {
        uint64_t a = 0x40000000ULL + ((uint64_t)p << 12);
        pt_map_4k(root, a, a, PTE_V|PTE_R|PTE_W|PTE_X|PTE_A|PTE_D, PBMT_PMA);
    }
    FENCE_RW();
    return root;
}

static inline uint64_t make_satp(uint16_t asid, uint64_t root_pa) {
    return (8ULL << 60) | ((uint64_t)asid << 44) | (root_pa >> 12);
}

static void set_pmp_allow_all(void) {
    csr_write(0x3A0, 0ULL);
    csr_write(0x3B0, 0x003FFFFFFFFFFFFFULL);
    csr_write(0x3A0, 0x1FULL);
    SFENCE_VMA();
}

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

/* ============================================================================
 * 4. Guest 64 KiB Linear RAM Arena & Execution Runner
 * ============================================================================ */
static uint8_t g_vm_arena[THUMB2_VM_DEFAULT_MEMSZ + THUMB2_VM_GUARD_PAD]
    __attribute__((aligned(16)));

typedef struct {
    uint64_t    sig_mem;
    uint64_t    sig_reg;
    uint64_t    guest_insns;
    bench_pmu_t exec_pmu;
    uint32_t    n_iters;
    int         vm_status;
    uint32_t    fault_pc;
    uint32_t    fault_hw0;
    uint32_t    fault_hw1;
} arm7_vm_run_result_t;

static arm7_vm_run_result_t g_vm_res;
static int                  g_cur_in_mmode = 1;

static void prepare_guest_arena(int is_dhry) {
    memset(g_vm_arena, 0, sizeof(g_vm_arena));
    if (is_dhry) {
        memcpy(g_vm_arena + DDR_THUMB2_CODE_OFF, g_t2_dhrystone_bin, T2_DHRYSTONE_LEN);
    } else {
        memcpy(g_vm_arena + DDR_THUMB2_CODE_OFF, g_t2_coremark_bin, T2_COREMARK_LEN);
    }
    FENCE_RW();
}

/* Executed identically in M-mode (Bare) and S-mode (Sv39) */
static uint64_t run_arm7_vm_inner(uint64_t arg) {
    int is_dhry = (int)(arg & 1ULL);
    memset(&g_vm_res, 0, sizeof(g_vm_res));
    g_vm_res.n_iters = is_dhry ? 200U : 1U;

    thumb2_vm_t vm;
    thumb2_vm_init(&vm, g_vm_arena, THUMB2_VM_DEFAULT_MEMSZ);
    vm.r[0]  = 0x0800U;
    vm.r[13] = 0xF800U;
    vm.r[14] = THUMB2_VM_LR_INIT;
    vm.pc    = (uint32_t)DDR_THUMB2_CODE_OFF;

    bench_pmu_t p0, p1;
    snap_mmio_pmu(&p0);
    if (g_cur_in_mmode) snap_mmode_bpu(&p0);

    thumb2_vm_status_t st = thumb2_vm_run(&vm, 10000000ULL);

    snap_mmio_pmu(&p1);
    if (g_cur_in_mmode) snap_mmode_bpu(&p1);
    diff_pmu(&p0, &p1, &g_vm_res.exec_pmu);

    uint64_t mem_sig = *(const volatile uint64_t *)(const void *)(g_vm_arena + 0x0800U);
    uint64_t reg_sig = ((uint64_t)vm.r[1] << 32) | (uint64_t)vm.r[0];

    g_vm_res.sig_mem     = mem_sig;
    g_vm_res.sig_reg     = reg_sig;
    g_vm_res.guest_insns = vm.guest_insns;
    g_vm_res.vm_status   = (int)st;
    g_vm_res.fault_pc    = vm.fault_pc;
    g_vm_res.fault_hw0   = vm.fault_hw0;
    g_vm_res.fault_hw1   = vm.fault_hw1;
    return mem_sig;
}

/* ============================================================================
 * 5. Structured UART Reporter & Suite Driver
 * ============================================================================ */
static uint64_t calc_cm_mhz_x1e6(uint64_t cyc, uint32_t iters) {
    return cyc ? (((uint64_t)iters * 1000000000000ULL) / cyc) : 0ULL;
}
static uint64_t calc_dmips_mhz_x1e6(uint64_t cyc, uint32_t runs) {
    return cyc ? (((uint64_t)runs * 1000000000000ULL) / (1757ULL * cyc)) : 0ULL;
}

static int g_pass = 0, g_fail = 0;

static void emit_vm_row(const char *mode, const char *bench, uint64_t exp_sig,
                        uint64_t exp_insns, uint64_t score_x1e6, uint64_t cause, int ok) {
    if (ok) g_pass++; else g_fail++;
    const bench_pmu_t *dm = &g_vm_res.exec_pmu;
    uint64_t ipc_x1000 = dm->cyc ? ((dm->instret * 1000ULL) / dm->cyc) : 0ULL;
    uint64_t cyc_per_guest_x1000 = g_vm_res.guest_insns
        ? ((dm->cyc * 1000ULL) / g_vm_res.guest_insns) : 0ULL;
    uint64_t host_per_guest_x1000 = g_vm_res.guest_insns
        ? ((dm->instret * 1000ULL) / g_vm_res.guest_insns) : 0ULL;

    u_puts("[V55_ARM7_VM_ROW] mode="); u_puts(mode);
    u_puts(" bench="); u_puts(bench);
    u_puts(" engine=arm7_thumb2_sw_vm");
    u_puts(" n_iters="); u_put_u64(g_vm_res.n_iters);
    u_puts(" sig=0x"); u_put_hex(g_vm_res.sig_mem, 16);
    u_puts(" sig_reg=0x"); u_put_hex(g_vm_res.sig_reg, 16);
    u_puts(" exp=0x"); u_put_hex(exp_sig, 16);
    u_puts(" guest_insns="); u_put_u64(g_vm_res.guest_insns);
    u_puts(" exp_guest_insns="); u_put_u64(exp_insns);
    u_puts(" cyc="); u_put_u64(dm->cyc);
    u_puts(" instret="); u_put_u64(dm->instret);
    u_puts(" ipc_x1000="); u_put_u64(ipc_x1000);
    u_puts(" cyc_per_guest_x1000="); u_put_u64(cyc_per_guest_x1000);
    u_puts(" host_per_guest_x1000="); u_put_u64(host_per_guest_x1000);
    u_puts(" score_x1e6="); u_put_u64(score_x1e6);
    u_puts(" l0_h="); u_put_u64(dm->l0_h);   u_puts(" l0_m="); u_put_u64(dm->l0_m);
    u_puts(" l1d_h="); u_put_u64(dm->l1d_h); u_puts(" l1d_m="); u_put_u64(dm->l1d_m);
    u_puts(" l1i_h="); u_put_u64(dm->l1i_h); u_puts(" l1i_m="); u_put_u64(dm->l1i_m);
    u_puts(" l2_h="); u_put_u64(dm->l2_h);   u_puts(" l2_m="); u_put_u64(dm->l2_m);
    u_puts(" l2_wb="); u_put_u64(dm->l2_wb);
    u_puts(" ddr_rd="); u_put_u64(dm->ddr_rd); u_puts(" ddr_wr="); u_put_u64(dm->ddr_wr);
    u_puts(" xip_h="); u_put_u64(dm->xip_h); u_puts(" xip_m="); u_put_u64(dm->xip_m);
    u_puts(" xip_pi="); u_put_u64(dm->xip_pi); u_puts(" xip_ph="); u_put_u64(dm->xip_ph);
    u_puts(" bpu_p="); u_put_u64(dm->bpu_p); u_puts(" bpu_mp="); u_put_u64(dm->bpu_mp);
    u_puts(" tlb_h="); u_put_u64(dm->tlb_h); u_puts(" tlb_m="); u_put_u64(dm->tlb_m);
    u_puts(" tlb_w="); u_put_u64(dm->tlb_w);
    if (!ok) {
        u_puts(" vm_st="); u_put_u64((uint64_t)g_vm_res.vm_status);
        u_puts(" fpc=0x"); u_put_hex(g_vm_res.fault_pc, 8);
        u_puts(" cause="); u_put_u64(cause);
        u_puts(" mepc=0x"); u_put_hex(g_vm_last_mepc, 16);
        u_puts(" mtval=0x"); u_put_hex(g_vm_last_mtval, 16);
    }
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static void run_mode_suite(int sv39_mode, uint64_t root_pa) {
    const char *mname = sv39_mode ? "sv39" : "bare";

    /* 1. CoreMark 1.0 (N=1, exact g_t2_coremark_bin -> Golden 0xE9F5E7141FD78E3A) */
    {
        prepare_guest_arena(0);
        reset_caches_l2_lat5();
        uint64_t sig = 0, cause = 9ULL, tv = 0;
        if (sv39_mode) {
            g_cur_in_mmode = 0;
            csr_write(satp, make_satp(1U, root_pa)); SFENCE_VMA();
            cause = arm7vm_run_smode_fn_asm((uint64_t)(uintptr_t)&run_arm7_vm_inner, 0ULL, &sig, &tv);
            csr_write(satp, 0ULL); SFENCE_VMA();
        } else {
            g_cur_in_mmode = 1;
            csr_write(satp, 0ULL); SFENCE_VMA();
            sig = run_arm7_vm_inner(0ULL);
        }
        int ok = (cause == 9ULL &&
                  g_vm_res.vm_status == THUMB2_VM_OK &&
                  g_vm_res.sig_mem == T2_GOLDEN_COREMARK &&
                  g_vm_res.sig_reg == T2_GOLDEN_COREMARK &&
                  g_vm_res.guest_insns == EXP_CM_GUEST_INSNS);
        emit_vm_row(mname, "coremark", T2_GOLDEN_COREMARK, EXP_CM_GUEST_INSNS,
                    calc_cm_mhz_x1e6(g_vm_res.exec_pmu.cyc, 1U), cause, ok);
    }

    /* 2. Dhrystone 2.2 (N=200, exact g_t2_dhrystone_bin -> Golden 0x6B705F33111484FF) */
    {
        prepare_guest_arena(1);
        reset_caches_l2_lat5();
        uint64_t sig = 0, cause = 9ULL, tv = 0;
        if (sv39_mode) {
            g_cur_in_mmode = 0;
            csr_write(satp, make_satp(2U, root_pa)); SFENCE_VMA();
            cause = arm7vm_run_smode_fn_asm((uint64_t)(uintptr_t)&run_arm7_vm_inner, 1ULL, &sig, &tv);
            csr_write(satp, 0ULL); SFENCE_VMA();
        } else {
            g_cur_in_mmode = 1;
            csr_write(satp, 0ULL); SFENCE_VMA();
            sig = run_arm7_vm_inner(1ULL);
        }
        int ok = (cause == 9ULL &&
                  g_vm_res.vm_status == THUMB2_VM_OK &&
                  g_vm_res.sig_mem == T2_GOLDEN_DHRYSTONE &&
                  g_vm_res.sig_reg == T2_GOLDEN_DHRYSTONE &&
                  g_vm_res.guest_insns == EXP_DH_GUEST_INSNS);
        emit_vm_row(mname, "dhrystone", T2_GOLDEN_DHRYSTONE, EXP_DH_GUEST_INSNS,
                    calc_dmips_mhz_x1e6(g_vm_res.exec_pmu.cyc, 200U), cause, ok);
    }
}

void main_v55_arm7_vm_bench(void) {
    uint64_t cfg = SOC_MEM_CFG;
    u_puts("\n====================================================================\n");
    u_puts(" W1.5 v5.5 (3c8a630a, 1024-UOC) ARMv7-M / Thumb-2 SW Interpreter VM\n");
    u_puts(" CoreMark 1.0 (0xE9F5E7141FD78E3A) & Dhrystone 2.2 (0x6B705F33111484FF)\n");
    u_puts("====================================================================\n");
    u_puts("[ARM7_VM_CFG] mmu="); u_put_u64(cfg & 1ULL);
    u_puts(" pmp="); u_put_u64((cfg >> 1) & 1ULL);
    u_puts(" l1d="); u_put_u64((cfg >> 2) & 1ULL);
    u_puts(" l2_lat=5 uoc_entries=1024 opt1_5=1 arena_bytes=");
    u_put_u64((uint64_t)THUMB2_VM_DEFAULT_MEMSZ);
    u_puts("\n");

    set_pmp_allow_all();
    csr_write(0x30A, 1ULL << 62); /* menvcfg.PBMTE = 1 */
    uint64_t root_pa = build_sv39_tables();

    /* Pass 1: Bare mode (M-mode, satp=0) */
    run_mode_suite(0, root_pa);

    /* Pass 2: Sv39 mode (S-mode, satp.MODE=8, 4 KiB pages + PMP) */
    run_mode_suite(1, root_pa);

    u_puts("[V55_ARM7_VM_DONE] pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
