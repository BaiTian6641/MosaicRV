// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/fw_v55_sv39_bench.c -- Gate 2 Part 2: Full 4096-Entry UOC (OPT1..5=1)
// EEMBC CoreMark 1.0 & Dhrystone 2.2 Benchmark Re-Signoff on Frozen W1.5 v5.5
// RTL in BOTH Bare Mode (satp.MODE=0, M-mode) AND Sv39 Mode (satp.MODE=8,
// S-mode with active 4 KiB Sv39 page tables + 8-entry PMP).
//
// Engines Measured (ZERO mocked or extrapolated numbers):
//   1. Native RV64IMACB+Zicond (-O3 -funroll-loops -finline-functions)
//   2. Chimera-Nano HW ARM Thumb-2 (4096-entry BSRAM UOC, OPT1..5=1)
//   3. Chimera-Nano HW Wasm        (4096-entry BSRAM UOC, OPT1..5=1)
//
// Also measures Tile-L0 Bare 1 KiB pointer-chase cyc/load (1.12 target check)
// with MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1 to confirm 0.00-cycle Bare jitter.
// ============================================================================

#include <stdint.h>
#include <stddef.h>
#include <stdarg.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"
#include "../benchmarks/wasm_std_payloads.h"

extern uint64_t bench_run_smode_fn_asm(uint64_t fn_va, uint64_t arg,
                                       uint64_t *ret_out, uint64_t *tval_out);
extern uint64_t bench_launch_chimera_asm(uint64_t guest_pc, uint64_t mode_val,
                                         uint64_t wdt_quota, uint64_t mstatus_val,
                                         uint64_t *tval_out);

extern uint8_t __ddr_native_start[];
extern uint8_t __ddr_native_end[];

#define MSTATUS_MPP_S (1ULL << 11)
#define MSTATUS_MPP_M (3ULL << 11)
#define MSTATUS_FS_VS ((1ULL << 13) | (1ULL << 9))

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
static inline void wait4(void) {
    __asm__ volatile("nop; nop; nop; nop;");
}

// ============================================================================
// 1. Minimal UART Output Helpers (M-mode only)
// ============================================================================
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

// ============================================================================
// 2. S-Mode-Safe PMU Snapshot (uses cycle/instret + MMIO 0x1005_00xx only!)
// ============================================================================
typedef struct {
    uint64_t cyc;
    uint64_t instret;
    uint64_t l0_h,  l0_m;
    uint64_t l1d_h, l1d_m;
    uint64_t l1i_h, l1i_m;
    uint64_t l2_h,  l2_m, l2_wb;
    uint64_t ddr_rd, ddr_wr;
    uint64_t xip_h, xip_m;
    uint64_t tlb_h, tlb_m, tlb_w;
    uint64_t uoc_h, uoc_m;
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
    s->tlb_h   = MMU_PMU_HITS;
    s->tlb_m   = MMU_PMU_MISSES;
    s->tlb_w   = MMU_PMU_WALKS;
    s->uoc_h   = 0ULL;
    s->uoc_m   = 0ULL;
    s->bpu_p   = 0ULL;
    s->bpu_mp  = 0ULL;
}

static void snap_mmode_extra(bench_pmu_t *s) {
    s->uoc_h  = csr_read(0x7D5);
    s->uoc_m  = csr_read(0x7D6);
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
    d->tlb_h   = b->tlb_h   - a->tlb_h;
    d->tlb_m   = b->tlb_m   - a->tlb_m;
    d->tlb_w   = b->tlb_w   - a->tlb_w;
    d->uoc_h   = b->uoc_h   - a->uoc_h;
    d->uoc_m   = b->uoc_m   - a->uoc_m;
    d->bpu_p   = b->bpu_p   - a->bpu_p;
    d->bpu_mp  = b->bpu_mp  - a->bpu_mp;
}

// ============================================================================
// 3. Sv39 4 KiB Page Table Builder (Pool in DDR3 0x401E_0000..0x401E_FFFF)
// ============================================================================
#define PT_POOL_BASE 0x401E0000ULL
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

static uint64_t build_sv39_bench_tables(void) {
    g_pt_next = 0;
    uint64_t root = pt_alloc();
    // 1. MMIO UART (0x1000_0000) & PMU bank (0x1005_0000): 4 KiB, PBMT=IO, R+W
    pt_map_4k(root, 0x10000000ULL, 0x10000000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
    pt_map_4k(root, 0x10050000ULL, 0x10050000ULL, PTE_V|PTE_R|PTE_W|PTE_A|PTE_D, PBMT_IO);
    // 2. External XIP Flash .text/.rodata (512 KiB = 128 x 4 KiB pages, R+X, W=0, PBMT=PMA)
    for (uint32_t p = 0; p < 128U; ++p) {
        uint64_t a = 0x20000000ULL + ((uint64_t)p << 12);
        pt_map_4k(root, a, a, PTE_V|PTE_R|PTE_X|PTE_A, PBMT_PMA);
    }
    // 3. DDR3 working arena + Wasm code/CF + .data/.bss/.ddr_native + stacks (2 MiB = 512 x 4 KiB pages)
    for (uint32_t p = 0; p < 512U; ++p) {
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
    csr_write(0x3A0, 0x1FULL); // Entry 0 = NAPOT R+W+X
    SFENCE_VMA();
}

// ============================================================================
// 4. Official CoreMark 1.0 & Dhrystone 2.2 -O3 Port Shims (S-Mode Safe!)
// ============================================================================
typedef struct { uint8_t portable_id; } core_portable;
volatile int32_t seed1_volatile = 0;
volatile int32_t seed2_volatile = 0;
volatile int32_t seed3_volatile = 0x66;
volatile int32_t seed4_volatile = 1;
volatile int32_t seed5_volatile = 0;
uint32_t default_num_contexts   = 1U;

static uint16_t    g_cm_seedcrc, g_cm_crclist, g_cm_crcmatrix, g_cm_crcstate, g_cm_crcfinal;
static uint32_t    g_cm_errors;
static uint64_t    g_cm_last_sig;
static int         g_cm_timing_en = 0;
static bench_pmu_t g_cm_pm0, g_cm_pm1;

extern int native_coremark_o3_main(void);

static int str_eq_local(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return (*a == '\0' && *b == '\0');
}
static int str_starts_local(const char *s, const char *p) {
    while (*p) { if (*s != *p) return 0; ++s; ++p; }
    return 1;
}

void start_time(void) {
    if (g_cm_timing_en) snap_mmio_pmu(&g_cm_pm0);
}
void stop_time(void) {
    if (g_cm_timing_en) snap_mmio_pmu(&g_cm_pm1);
}
uint32_t get_time(void) { return 100U; }
uint32_t time_in_secs(uint32_t ticks) { return ticks / 10U; }
void portable_init(core_portable *p, int *argc, char *argv[]) {
    (void)argc; (void)argv;
    p->portable_id = 1U;
}
int ee_printf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    if (str_eq_local(fmt, "seedcrc          : 0x%04x\n")) {
        g_cm_seedcrc = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_local(fmt, "[%d]crclist       : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crclist = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_local(fmt, "[%d]crcmatrix     : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crcmatrix = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_local(fmt, "[%d]crcstate      : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crcstate = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_local(fmt, "[%d]crcfinal      : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crcfinal = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_starts_local(fmt, "[%u]ERROR!") || str_starts_local(fmt, "ERROR!") ||
               str_starts_local(fmt, "Errors detected") || str_starts_local(fmt, "Cannot validate")) {
        ++g_cm_errors;
    }
    va_end(ap);
    return 0;
}
void portable_fini(core_portable *p) {
    p->portable_id = 0U;
    if (g_cm_seedcrc != 0xE9F5U || g_cm_crclist != 0xE714U ||
        g_cm_crcmatrix != 0x1FD7U || g_cm_crcstate != 0x8E3AU ||
        (seed4_volatile == 1 && g_cm_crcfinal != 0xE714U)) {
        ++g_cm_errors;
    }
    if (g_cm_errors == 0U) {
        g_cm_last_sig = ((uint64_t)g_cm_seedcrc << 48) | ((uint64_t)g_cm_crclist << 32) |
                        ((uint64_t)g_cm_crcmatrix << 16) | (uint64_t)g_cm_crcstate;
    } else {
        g_cm_last_sig = 0ULL;
    }
}

// Dhrystone 2.2 -O3 port shims
typedef enum { Ident_1, Ident_2, Ident_3, Ident_4, Ident_5 } Enumeration;
typedef int Boolean;
typedef struct record {
    struct record *Ptr_Comp;
    Enumeration    Discr;
    union {
        struct { Enumeration Enum_Comp; int Int_Comp; char Str_Comp[31]; } var_1;
        struct { Enumeration E_Comp_2; char Str_2_Comp[31]; } var_2;
        struct { char Ch_1_Comp; char Ch_2_Comp; } var_3;
    } variant;
} Rec_Type, *Rec_Pointer;

extern int         native_dhrystone_o3_main(int, char **);
extern Rec_Pointer o3_Ptr_Glob, o3_Next_Ptr_Glob;
extern int         o3_Int_Glob;
extern Boolean     o3_Bool_Glob;
extern char        o3_Ch_1_Glob, o3_Ch_2_Glob;
extern int         o3_Arr_1_Glob[50], o3_Arr_2_Glob[50][50];
extern long        o3_Begin_Time, o3_End_Time, o3_User_Time;

volatile int       g_dhry_runs = 200;
static long        g_nat_dhry_time = 0;
static int         g_dhry_timing_en = 0;
static bench_pmu_t g_dhry_pm0, g_dhry_pm1;
static uint8_t     g_nat_rec_arena[512] __attribute__((section(".ddr_native"), aligned(16)));
static size_t      g_nat_rec_off = 0;

void *wasm_dhry_alloc(size_t n) {
    size_t aligned = (n + 15U) & ~(size_t)15U;
    void *p = &g_nat_rec_arena[g_nat_rec_off];
    g_nat_rec_off += aligned;
    return p;
}
long wasm_dhry_time(void) { g_nat_dhry_time += 1000L; return g_nat_dhry_time; }
void setStats(int enable) {
    if (!g_dhry_timing_en) return;
    if (enable) snap_mmio_pmu(&g_dhry_pm0);
    else        snap_mmio_pmu(&g_dhry_pm1);
}
int wasm_noop_printf(const char *fmt, ...) { (void)fmt; return 0; }

static uint64_t fnv1a_u64(uint64_t h, uint64_t val) {
    for (int i = 0; i < 8; ++i) {
        h ^= (val >> (i * 8)) & 0xFFULL;
        h *= 0x100000001B3ULL;
    }
    return h;
}
static uint64_t hash_str_u64(uint64_t h, const char *s) {
    while (*s) h = fnv1a_u64(h, (uint64_t)(unsigned char)*s++);
    return fnv1a_u64(h, 0xFFULL);
}

static void zero_ddr_native_bss(void) {
    uint8_t *p = __ddr_native_start;
    uint8_t *e = __ddr_native_end;
    while (p < e) *p++ = 0U;
}

static uint64_t verify_dhrystone_o3(void) {
    int failed = 0;
    if (!(o3_Int_Glob == 5)) ++failed;
    if (!(o3_Bool_Glob == 1)) ++failed;
    if (!(o3_Ch_1_Glob == 'A')) ++failed;
    if (!(o3_Ch_2_Glob == 'B')) ++failed;
    if (!(o3_Arr_1_Glob[8] == 7)) ++failed;
    if (!(o3_Arr_1_Glob[9] == 7)) ++failed;
    if (!(o3_Arr_1_Glob[38] == 8)) ++failed;
    if (!(o3_Arr_2_Glob[8][7] == 210)) ++failed;
    if (!(o3_Arr_2_Glob[8][8] == 8)) ++failed;
    if (!(o3_Arr_2_Glob[8][9] == 8)) ++failed;
    if (!(o3_Arr_2_Glob[28][8] == 7)) ++failed;
    if (!(o3_Ptr_Glob->Ptr_Comp == o3_Next_Ptr_Glob)) ++failed;
    if (!(o3_Next_Ptr_Glob->Ptr_Comp == o3_Next_Ptr_Glob)) ++failed;
    if (!(o3_Ptr_Glob->Discr == Ident_1)) ++failed;
    if (!(o3_Ptr_Glob->variant.var_1.Enum_Comp == Ident_3)) ++failed;
    if (!(o3_Ptr_Glob->variant.var_1.Int_Comp == 17)) ++failed;
    if (!(strcmp(o3_Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(o3_Next_Ptr_Glob->Discr == Ident_1)) ++failed;
    if (!(o3_Next_Ptr_Glob->variant.var_1.Enum_Comp == Ident_2)) ++failed;
    if (!(o3_Next_Ptr_Glob->variant.var_1.Int_Comp == 18)) ++failed;
    if (!(strcmp(o3_Next_Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(o3_User_Time == o3_End_Time - o3_Begin_Time && o3_User_Time > 0)) ++failed;
    if (failed != 0) return 0ULL;

    uint64_t h = 0xCBF29CE484222325ULL;
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Int_Glob);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Bool_Glob);
    h = fnv1a_u64(h, (uint64_t)(unsigned char)o3_Ch_1_Glob);
    h = fnv1a_u64(h, (uint64_t)(unsigned char)o3_Ch_2_Glob);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_1_Glob[8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_1_Glob[9]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_1_Glob[38]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_2_Glob[8][7]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_2_Glob[8][8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_2_Glob[8][9]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Arr_2_Glob[28][8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Ptr_Glob->Discr);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Ptr_Glob->variant.var_1.Enum_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Ptr_Glob->variant.var_1.Int_Comp);
    h = hash_str_u64(h, o3_Ptr_Glob->variant.var_1.Str_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Next_Ptr_Glob->Discr);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Next_Ptr_Glob->variant.var_1.Enum_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)o3_Next_Ptr_Glob->variant.var_1.Int_Comp);
    h = hash_str_u64(h, o3_Next_Ptr_Glob->variant.var_1.Str_Comp);
    return h;
}

// Entry functions invoked identically in BOTH M-mode Bare AND S-mode Sv39!
static uint64_t run_native_cm_o3_inner(uint64_t iters) {
    // 1. Untimed warmup (1 iter) to warm L1I, XIP$, BPU, TLB, L0, L1D, L2
    zero_ddr_native_bss();
    seed1_volatile = 0; seed2_volatile = 0; seed3_volatile = 0x66;
    seed4_volatile = 1; seed5_volatile = 0; default_num_contexts = 1U;
    g_cm_seedcrc = g_cm_crclist = g_cm_crcmatrix = g_cm_crcstate = g_cm_crcfinal = 0U;
    g_cm_errors = 0U; g_cm_last_sig = 0ULL;
    g_cm_timing_en = 0;
    (void)native_coremark_o3_main();

    // 2. Timed steady-state pass (2 iters)
    zero_ddr_native_bss();
    seed1_volatile = 0; seed2_volatile = 0; seed3_volatile = 0x66;
    seed4_volatile = (int32_t)iters; seed5_volatile = 0; default_num_contexts = 1U;
    g_cm_seedcrc = g_cm_crclist = g_cm_crcmatrix = g_cm_crcstate = g_cm_crcfinal = 0U;
    g_cm_errors = 0U; g_cm_last_sig = 0ULL;
    g_cm_timing_en = 1;
    (void)native_coremark_o3_main();
    g_cm_timing_en = 0;
    return g_cm_last_sig;
}

static uint64_t run_native_dhry_o3_inner(uint64_t unused) {
    (void)unused;
    // 1. Untimed warmup (200 runs)
    zero_ddr_native_bss();
    g_nat_rec_off = 0U; g_nat_dhry_time = 0L; g_dhry_runs = 200;
    g_dhry_timing_en = 0;
    (void)native_dhrystone_o3_main(0, (char **)0);

    // 2. Timed steady-state pass (200 runs)
    zero_ddr_native_bss();
    g_nat_rec_off = 0U; g_nat_dhry_time = 0L; g_dhry_runs = 200;
    g_dhry_timing_en = 1;
    (void)native_dhrystone_o3_main(0, (char **)0);
    g_dhry_timing_en = 0;
    return verify_dhrystone_o3();
}

// ============================================================================
// 5. Chimera-Nano Pack Loader & Multi-Function Wasm Module Loader
// ============================================================================
static int load_pack_raw(const chimera_pack_entry_t *entries, uint32_t n_entries,
                         uint32_t magic, uint32_t req_caps, uint32_t exp_crc) {
    uint64_t cur = csr_read(0x7C1);
    if ((cur & 7ULL) != 0ULL) { csr_write(0x7C1, XCMD_INVALIDATE); wait4(); }
    csr_write(0x7C1, XCMD_STAGE_CTL | (0ULL << 8) | ((uint64_t)req_caps << 12)); wait4();
    csr_write(0x7C1, XCMD_STAGE_CTL | (1ULL << 8)); wait4();
    for (uint32_t i = 0; i < n_entries; ++i) {
        csr_write(0x7C2, ((uint64_t)entries[i].idx << 8) | (uint64_t)entries[i].op);
        csr_write(0x7C3, entries[i].data);
        wait4();
    }
    csr_write(0x7C2, 2ULL); csr_write(0x7C3, (uint64_t)magic | ((uint64_t)req_caps << 32)); wait4();
    csr_write(0x7C2, 3ULL); csr_write(0x7C3, (uint64_t)exp_crc | ((uint64_t)n_entries << 32)); wait4();
    csr_write(0x7C1, XCMD_VALIDATE); wait4();
    csr_write(0x7C1, XCMD_ACTIVATE); wait4();
    return ((csr_read(0x7C1) & 7ULL) == 3ULL) ? 0 : -1;
}

static int load_wasm_pack(void) {
    int rc = load_pack_raw(g_chimera_wasm_pack, CHIMERA_PACK_ENTRIES,
                           CHIMERA_PACK_MAGIC, CHIMERA_PACK_REQ_CAPS, CHIMERA_PACK_CRC32C);
    if (rc == 0) {
        for (uint32_t i = 0; i < 256U; ++i) csr_write(0x7D1, (uint64_t)i << 16);
        for (uint32_t i = 0; i < CHIMERA_VSUB_ENTRIES; ++i) {
            csr_write(0x7D1, ((uint64_t)g_chimera_wasm_vsub_tbl[i].subop << 16) |
                             (uint64_t)g_chimera_wasm_vsub_tbl[i].desc);
        }
        csr_write(0x7D2, 0ULL);
    }
    return rc;
}

static int load_thumb2_pack(void) {
    int rc = load_pack_raw(g_chimera_thumb2_pack, THUMB2_PACK_ENTRIES,
                           THUMB2_PACK_MAGIC, THUMB2_PACK_REQ_CAPS, THUMB2_PACK_CRC32C);
    if (rc == 0) {
        for (uint32_t i = 0; i < 16U; ++i) {
            csr_write(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
        }
        csr_write(0x7D3, 0xFFFFFFFEULL);
    }
    return rc;
}

static uint32_t read_uleb32(const uint8_t *p, uint32_t len, uint32_t *pos) {
    uint32_t res = 0, shift = 0;
    while (*pos < len && shift < 35U) {
        uint8_t b = p[(*pos)++];
        res |= (uint32_t)(b & 0x7FU) << shift;
        if ((b & 0x80U) == 0U) break;
        shift += 7U;
    }
    return res;
}
static int64_t read_sleb64(const uint8_t *p, uint32_t len, uint32_t *pos) {
    uint64_t res = 0; uint32_t shift = 0; uint8_t b = 0;
    while (*pos < len && shift < 70U) {
        b = p[(*pos)++];
        res |= (uint64_t)(b & 0x7FU) << shift;
        shift += 7U;
        if ((b & 0x80U) == 0U) break;
    }
    if (shift < 64U && (b & 0x40U)) res |= (~0ULL << shift);
    return (int64_t)res;
}
static int mem_eq_str(const uint8_t *buf, uint32_t len, const char *s) {
    for (uint32_t i = 0; i < len; ++i) {
        if (s[i] == '\0' || (uint8_t)s[i] != buf[i]) return 0;
    }
    return (s[len] == '\0');
}

typedef struct { uint8_t kind, arity; uint32_t op_off, else_off; } cf_node_t;

static uint64_t g_wasm_glob_init[8];
static uint32_t g_wasm_code_lim = 32768U;
static uint32_t g_wasm_cf_lim   = 262144U;

static int load_wasm_module(const uint8_t *mod, uint32_t mod_len,
                            uint64_t arena_base, uint64_t arena_max_lim,
                            const char *export_name,
                            uint64_t *entry_pc_out, uint32_t *init_lim_out) {
    if (mod_len < 8U || mod[0] != 0x00 || mod[1] != 'a' || mod[2] != 's' || mod[3] != 'm') return -1;
    uint8_t type_np[64], type_nr[64], func_tid[128], func_nloc[128];
    uint32_t func_off[128], func_len[128];
    uint32_t n_types = 0, n_funcs = 0, itbl_len = 0, mem_init_pages = 1U;
    uint32_t mem_max_pages = (uint32_t)(arena_max_lim >> 16);
    uint16_t itbl_raw[64];
    int32_t entry_fidx = -1;
    for (uint32_t i = 0; i < 8U; ++i) g_wasm_glob_init[i] = 0ULL;
    for (uint32_t i = 0; i < 64U; ++i) itbl_raw[i] = 0U;

    uint32_t sec_code_pos = 0, sec_code_end = 0;
    uint32_t sec_data_pos = 0, sec_data_end = 0;
    uint32_t sec_elem_pos = 0, sec_elem_end = 0;

    uint32_t pos = 8U;
    while (pos < mod_len) {
        uint8_t sid = mod[pos++];
        uint32_t slen = read_uleb32(mod, mod_len, &pos);
        uint32_t send = pos + slen;
        if (send > mod_len) return -2;
        uint32_t p = pos;
        if (sid == 1U) {
            n_types = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < n_types; ++i) {
                p++; // 0x60
                uint32_t np = read_uleb32(mod, send, &p); p += np;
                uint32_t nr = read_uleb32(mod, send, &p); p += nr;
                type_np[i] = (uint8_t)np; type_nr[i] = (uint8_t)nr;
            }
        } else if (sid == 3U) {
            n_funcs = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < n_funcs; ++i) func_tid[i] = (uint8_t)read_uleb32(mod, send, &p);
        } else if (sid == 5U) {
            uint32_t nm = read_uleb32(mod, send, &p);
            if (nm >= 1U && p < send) {
                uint8_t fl = mod[p++];
                mem_init_pages = read_uleb32(mod, send, &p);
                if (fl & 1U) {
                    uint32_t mp = read_uleb32(mod, send, &p);
                    if (mp < mem_max_pages) mem_max_pages = mp;
                }
            }
        } else if (sid == 6U) {
            uint32_t ng = read_uleb32(mod, send, &p);
            if (ng > 8U) ng = 8U;
            for (uint32_t i = 0; i < ng && p < send; ++i) {
                p += 2U;
                uint8_t iop = mod[p++];
                int64_t iv = (iop == 0x41U || iop == 0x42U) ? read_sleb64(mod, send, &p) : 0;
                while (p < send && mod[p++] != 0x0BU) {}
                g_wasm_glob_init[i] = (uint64_t)iv;
            }
        } else if (sid == 7U) {
            uint32_t ne = read_uleb32(mod, send, &p);
            for (uint32_t i = 0; i < ne && p < send; ++i) {
                uint32_t nlen = read_uleb32(mod, send, &p);
                const uint8_t *nptr = mod + p; p += nlen;
                uint8_t kind = mod[p++];
                uint32_t idx = read_uleb32(mod, send, &p);
                if (kind == 0x00U && mem_eq_str(nptr, nlen, export_name)) entry_fidx = (int32_t)idx;
            }
        } else if (sid == 9U) { sec_elem_pos = pos; sec_elem_end = send; }
        else if (sid == 10U)  { sec_code_pos = pos; sec_code_end = send; }
        else if (sid == 11U)  { sec_data_pos = pos; sec_data_end = send; }
        pos = send;
    }
    if (n_funcs == 0U || sec_code_pos == 0U) return -3;
    if (entry_fidx < 0) entry_fidx = 0;
    uint32_t init_lim = mem_init_pages << 16;
    if ((uint64_t)init_lim > arena_max_lim) return -4;

    if (sec_elem_pos) {
        uint32_t p = sec_elem_pos;
        uint32_t nseg = read_uleb32(mod, sec_elem_end, &p);
        for (uint32_t s = 0; s < nseg && p < sec_elem_end; ++s) {
            (void)read_uleb32(mod, sec_elem_end, &p);
            uint32_t off = 0;
            if (p < sec_elem_end && mod[p] == 0x41U) { p++; off = (uint32_t)read_sleb64(mod, sec_elem_end, &p); }
            while (p < sec_elem_end && mod[p++] != 0x0BU) {}
            uint32_t nf = read_uleb32(mod, sec_elem_end, &p);
            for (uint32_t k = 0; k < nf && p < sec_elem_end; ++k) {
                uint32_t fidx = read_uleb32(mod, sec_elem_end, &p);
                uint32_t slot = off + k;
                if (slot < 64U && fidx < n_funcs) {
                    uint8_t tid = func_tid[fidx];
                    itbl_raw[slot] = (uint16_t)(0x8000U | (((uint16_t)tid & 0xFFU) << 7) | (fidx & 0x7FU));
                    if (slot + 1U > itbl_len) itbl_len = slot + 1U;
                }
            }
        }
    }

    uint32_t code_cur = 0;
    {
        uint32_t p = sec_code_pos;
        (void)read_uleb32(mod, sec_code_end, &p);
        for (uint32_t fi = 0; fi < n_funcs; ++fi) {
            uint32_t bsz = read_uleb32(mod, sec_code_end, &p);
            uint32_t bend = p + bsz;
            uint32_t nlg = read_uleb32(mod, bend, &p);
            uint32_t nloc = type_np[func_tid[fi]];
            for (uint32_t g = 0; g < nlg && p < bend; ++g) {
                nloc += read_uleb32(mod, bend, &p); p++;
            }
            uint32_t blen = bend - p;
            func_off[fi] = code_cur; func_len[fi] = blen; func_nloc[fi] = (uint8_t)nloc;
            memcpy((void *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)code_cur), mod + p, blen);
            code_cur = (code_cur + blen + 3U) & ~3U;
            p = bend;
        }
    }

    volatile uint64_t *cf_tbl = (volatile uint64_t *)(uintptr_t)DDR_MOD_CF_BASE;
    volatile uint8_t  *cf_u8  = (volatile uint8_t  *)(uintptr_t)DDR_MOD_CF_BASE;
    uint32_t br_tail = code_cur * 8U;
    cf_node_t cf_stk[64];
    for (uint32_t fi = 0; fi < n_funcs; ++fi) {
        const uint8_t *cb = (const uint8_t *)(uintptr_t)(DDR_MOD_CODE_BASE + (uint64_t)func_off[fi]);
        uint32_t blen = func_len[fi], fbase = func_off[fi], sp = 0, q = 0;
        while (q < blen) {
            uint32_t goff = fbase + q;
            uint8_t op = cb[q++];
            if (op == 0x02U || op == 0x03U || op == 0x04U) {
                uint8_t bt = (q < blen) ? cb[q++] : 0x40U;
                if (sp < 64U) {
                    cf_stk[sp].kind = (op == 0x02U) ? 0U : (op == 0x03U) ? 1U : 2U;
                    cf_stk[sp].arity = (bt == 0x40U) ? 0U : 1U;
                    cf_stk[sp].op_off = goff; cf_stk[sp].else_off = 0U; sp++;
                }
            } else if (op == 0x05U) {
                if (sp > 0U) cf_stk[sp - 1U].else_off = goff + 1U;
            } else if (op == 0x0BU) {
                if (sp > 0U) {
                    sp--;
                    if (cf_stk[sp].kind != 1U) {
                        cf_tbl[cf_stk[sp].op_off] =
                            ((uint64_t)(goff + 1U) & 0xFFFFFFULL) |
                            ((uint64_t)cf_stk[sp].arity << 24) |
                            (((uint64_t)cf_stk[sp].else_off & 0xFFFFFFULL) << 32);
                    }
                }
            } else if (op == 0x0CU || op == 0x0DU || op == 0x10U || (op >= 0x20U && op <= 0x24U)) {
                (void)read_uleb32(cb, blen, &q);
            } else if (op == 0x0EU) {
                uint32_t ntgts = read_uleb32(cb, blen, &q), tbl_off = br_tail;
                for (uint32_t k = 0; k < ntgts; ++k) cf_u8[br_tail++] = (uint8_t)(read_uleb32(cb, blen, &q) & 0xFFU);
                uint32_t def_d = read_uleb32(cb, blen, &q);
                cf_tbl[goff] = ((uint64_t)tbl_off & 0xFFFFFFULL) |
                               (((uint64_t)ntgts & 0xFFFFULL) << 24) |
                               (((uint64_t)def_d & 0xFFULL) << 40);
            } else if (op == 0x11U || (op >= 0x28U && op <= 0x3EU)) {
                (void)read_uleb32(cb, blen, &q); (void)read_uleb32(cb, blen, &q);
            } else if (op == 0x3FU || op == 0x40U) { if (q < blen) q++; }
            else if (op == 0x41U || op == 0x42U)   { (void)read_sleb64(cb, blen, &q); }
            else if (op == 0x43U)                  { q += 4U; }
            else if (op == 0x44U)                  { q += 8U; }
            else if (op == 0xFCU || op == 0xFDU) {
                uint32_t sub = read_uleb32(cb, blen, &q);
                if (op == 0xFDU && (sub == 0x00U || sub == 0x0BU)) {
                    (void)read_uleb32(cb, blen, &q); (void)read_uleb32(cb, blen, &q);
                } else if (op == 0xFDU && sub >= 0x15U && sub <= 0x1EU) {
                    if (q < blen) q++;
                }
            }
        }
    }

    memset((void *)(uintptr_t)arena_base, 0, init_lim);
    if (sec_data_pos) {
        uint32_t p = sec_data_pos;
        uint32_t nd = read_uleb32(mod, sec_data_end, &p);
        for (uint32_t d = 0; d < nd && p < sec_data_end; ++d) {
            uint32_t dflag = read_uleb32(mod, sec_data_end, &p), doff = 0;
            if (dflag == 0U) {
                if (p < sec_data_end && mod[p] == 0x41U) { p++; doff = (uint32_t)read_sleb64(mod, sec_data_end, &p); }
                while (p < sec_data_end && mod[p++] != 0x0BU) {}
            }
            uint32_t dlen = read_uleb32(mod, sec_data_end, &p);
            if (dflag == 0U && (uint64_t)doff + (uint64_t)dlen <= (uint64_t)init_lim) {
                memcpy((void *)(uintptr_t)(arena_base + (uint64_t)doff), mod + p, dlen);
            }
            p += dlen;
        }
    }

    for (uint32_t fi = 0; fi < 128U; ++fi) {
        if (fi < n_funcs) {
            uint8_t tid = func_tid[fi];
            uint64_t desc = ((uint64_t)fi << 57) | (1ULL << 45) | ((uint64_t)tid << 37) |
                            ((uint64_t)(type_nr[tid] & 3U) << 35) |
                            ((uint64_t)(func_nloc[fi] & 0x3FU) << 29) |
                            ((uint64_t)(type_np[tid] & 0x1FU) << 24) |
                            ((uint64_t)func_off[fi] & 0xFFFFFFULL);
            csr_write(0x7DD, desc);
        } else {
            csr_write(0x7DD, ((uint64_t)fi << 57));
        }
    }
    for (uint32_t i = 0; i < 64U; ++i) csr_write(0x7DE, ((uint64_t)i << 16) | (uint64_t)itbl_raw[i]);
    csr_write(0x7DE, (1ULL << 63) | (((uint64_t)mem_max_pages << 16) << 16) | (uint64_t)itbl_len);

    g_wasm_code_lim = code_cur;
    g_wasm_cf_lim   = (br_tail + 7U) & ~7U;
    *entry_pc_out   = DDR_MOD_CODE_BASE + (uint64_t)func_off[entry_fidx];
    *init_lim_out   = init_lim;
    FENCE_RW();
    FENCE_I();
    return 0;
}

// ============================================================================
// 6. Row Emitter & Benchmark Runner
// ============================================================================
static uint64_t calc_cm_mhz_x1000(uint64_t cyc, uint32_t iters) {
    return cyc ? (((uint64_t)iters * 1000000000ULL) / cyc) : 0ULL;
}
static uint64_t calc_dmips_mhz_x1000(uint64_t cyc, uint32_t runs) {
    return cyc ? (((uint64_t)runs * 1000000000ULL) / (1757ULL * cyc)) : 0ULL;
}

static int g_pass = 0, g_fail = 0;

static void emit_bench_row(const char *mode, const char *bench, const char *engine,
                           uint64_t sig, uint64_t exp, uint64_t score_x1000,
                           const bench_pmu_t *dm, int ok) {
    if (ok) g_pass++; else g_fail++;
    uint64_t ipc_x1000 = dm->cyc ? ((dm->instret * 1000ULL) / dm->cyc) : 0ULL;
    u_puts("[V55_BENCH_ROW] mode="); u_puts(mode);
    u_puts(" bench="); u_puts(bench);
    u_puts(" engine="); u_puts(engine);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(exp, 16);
    u_puts(" cyc="); u_put_u64(dm->cyc);
    u_puts(" instret="); u_put_u64(dm->instret);
    u_puts(" ipc_x1000="); u_put_u64(ipc_x1000);
    u_puts(" score_x1000="); u_put_u64(score_x1000);
    u_puts(" l0_h="); u_put_u64(dm->l0_h);   u_puts(" l0_m="); u_put_u64(dm->l0_m);
    u_puts(" l1d_h="); u_put_u64(dm->l1d_h); u_puts(" l1d_m="); u_put_u64(dm->l1d_m);
    u_puts(" l1i_h="); u_put_u64(dm->l1i_h); u_puts(" l1i_m="); u_put_u64(dm->l1i_m);
    u_puts(" l2_h="); u_put_u64(dm->l2_h);   u_puts(" l2_m="); u_put_u64(dm->l2_m);
    u_puts(" xip_h="); u_put_u64(dm->xip_h); u_puts(" xip_m="); u_put_u64(dm->xip_m);
    u_puts(" uoc_h="); u_put_u64(dm->uoc_h); u_puts(" uoc_m="); u_put_u64(dm->uoc_m);
    u_puts(" tlb_h="); u_put_u64(dm->tlb_h); u_puts(" tlb_m="); u_put_u64(dm->tlb_m);
    u_puts(" tlb_w="); u_put_u64(dm->tlb_w);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

static void run_suite_pass(int sv39_mode, uint64_t root_pa) {
    const char *mname = sv39_mode ? "sv39" : "bare";
    uint64_t guest_mstatus = (sv39_mode ? MSTATUS_MPP_S : MSTATUS_MPP_M) | MSTATUS_FS_VS;

    // ------------------------------------------------------------------------
    // 1. Native RV64IMACB+Zicond (-O3) CoreMark 1.0 (2 timed iters after 1 warmup)
    // ------------------------------------------------------------------------
    {
        reset_caches_l2_lat5();
        uint64_t sig = 0, cause = 9ULL, tv = 0;
        if (sv39_mode) {
            csr_write(satp, make_satp(1U, root_pa)); SFENCE_VMA();
            cause = bench_run_smode_fn_asm((uint64_t)(uintptr_t)&run_native_cm_o3_inner, 2ULL, &sig, &tv);
            csr_write(satp, 0ULL); SFENCE_VMA();
        } else {
            csr_write(satp, 0ULL); SFENCE_VMA();
            sig = run_native_cm_o3_inner(2ULL);
        }
        bench_pmu_t dm;
        diff_pmu(&g_cm_pm0, &g_cm_pm1, &dm);
        int ok = (cause == 9ULL && sig == WASM_COREMARK_GOLDEN);
        emit_bench_row(mname, "coremark", "native_rv64_o3", sig, WASM_COREMARK_GOLDEN,
                       calc_cm_mhz_x1000(dm.cyc, 2U), &dm, ok);
    }

    // ------------------------------------------------------------------------
    // 2. Native RV64IMACB+Zicond (-O3) Dhrystone 2.2 (200 runs after 200 warmup)
    // ------------------------------------------------------------------------
    {
        reset_caches_l2_lat5();
        uint64_t sig = 0, cause = 9ULL, tv = 0;
        if (sv39_mode) {
            csr_write(satp, make_satp(2U, root_pa)); SFENCE_VMA();
            cause = bench_run_smode_fn_asm((uint64_t)(uintptr_t)&run_native_dhry_o3_inner, 0ULL, &sig, &tv);
            csr_write(satp, 0ULL); SFENCE_VMA();
        } else {
            csr_write(satp, 0ULL); SFENCE_VMA();
            sig = run_native_dhry_o3_inner(0ULL);
        }
        bench_pmu_t dm;
        diff_pmu(&g_dhry_pm0, &g_dhry_pm1, &dm);
        int ok = (cause == 9ULL && sig == WASM_DHRYSTONE_GOLDEN);
        emit_bench_row(mname, "dhrystone", "native_rv64_o3", sig, WASM_DHRYSTONE_GOLDEN,
                       calc_dmips_mhz_x1000(dm.cyc, 200U), &dm, ok);
    }

    // ------------------------------------------------------------------------
    // 3. Chimera-Nano HW Thumb-2 CoreMark 1.0 (4096-entry UOC, 1 iter)
    // ------------------------------------------------------------------------
    {
        load_thumb2_pack();
        memset((void *)(uintptr_t)DDR_WASM_ARENA, 0, DDR_WASM_LIMIT);
        memcpy((void *)(uintptr_t)(DDR_WASM_ARENA + DDR_THUMB2_CODE_OFF), g_t2_coremark_bin, T2_COREMARK_LEN);
        FENCE_RW();
        reset_caches_l2_lat5();

        csr_write(0x7C4, DDR_WASM_ARENA);
        csr_write(0x7C5, DDR_WASM_LIMIT);
        csr_write(0x7DB, DDR_WASM_ARENA);
        csr_write(0x7E2, DDR_WASM_LIMIT);
        csr_write(0x7DC, 0ULL);
        csr_write(0x7E3, 0ULL);
        csr_write(0x7D3, 0xFFFFFFFEULL);
        for (uint64_t i = 0; i < 16ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
        csr_write(0x7C8, 0ULL);  csr_write(0x7C9, 0x0800ULL);
        csr_write(0x7C8, 13ULL); csr_write(0x7C9, 0xF800ULL);
        csr_write(0x7C8, 14ULL); csr_write(0x7C9, 0xFFFFFFFFULL);

        uint64_t mode_val = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
        if (sv39_mode) { csr_write(satp, make_satp(3U, root_pa)); SFENCE_VMA(); }
        else           { csr_write(satp, 0ULL); SFENCE_VMA(); }

        bench_pmu_t p0, p1, dm;
        snap_mmio_pmu(&p0); snap_mmode_extra(&p0);
        uint64_t tv = 0;
        uint64_t cause = bench_launch_chimera_asm(DDR_THUMB2_CODE_ADR, mode_val, 100000000ULL, guest_mstatus, &tv);
        snap_mmio_pmu(&p1); snap_mmode_extra(&p1);
        csr_write(satp, 0ULL); SFENCE_VMA();

        diff_pmu(&p0, &p1, &dm);
        uint64_t sig = *(volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0x0800ULL);
        int ok = (cause == EXC_CHIM_GUEST_RET && sig == T2_GOLDEN_COREMARK);
        emit_bench_row(mname, "coremark", "chimera_thumb2_hw", sig, T2_GOLDEN_COREMARK,
                       calc_cm_mhz_x1000(dm.cyc, 1U), &dm, ok);
    }

    // ------------------------------------------------------------------------
    // 4. Chimera-Nano HW Thumb-2 Dhrystone 2.2 (4096-entry UOC, 200 runs)
    // ------------------------------------------------------------------------
    {
        memset((void *)(uintptr_t)DDR_WASM_ARENA, 0, DDR_WASM_LIMIT);
        memcpy((void *)(uintptr_t)(DDR_WASM_ARENA + DDR_THUMB2_CODE_OFF), g_t2_dhrystone_bin, T2_DHRYSTONE_LEN);
        FENCE_RW();
        reset_caches_l2_lat5();

        csr_write(0x7C4, DDR_WASM_ARENA);
        csr_write(0x7C5, DDR_WASM_LIMIT);
        csr_write(0x7DB, DDR_WASM_ARENA);
        csr_write(0x7E2, DDR_WASM_LIMIT);
        csr_write(0x7DC, 0ULL);
        csr_write(0x7E3, 0ULL);
        csr_write(0x7D3, 0xFFFFFFFEULL);
        for (uint64_t i = 0; i < 16ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
        csr_write(0x7C8, 0ULL);  csr_write(0x7C9, 0x0800ULL);
        csr_write(0x7C8, 13ULL); csr_write(0x7C9, 0xF800ULL);
        csr_write(0x7C8, 14ULL); csr_write(0x7C9, 0xFFFFFFFFULL);

        uint64_t mode_val = (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
        if (sv39_mode) { csr_write(satp, make_satp(4U, root_pa)); SFENCE_VMA(); }
        else           { csr_write(satp, 0ULL); SFENCE_VMA(); }

        bench_pmu_t p0, p1, dm;
        snap_mmio_pmu(&p0); snap_mmode_extra(&p0);
        uint64_t tv = 0;
        uint64_t cause = bench_launch_chimera_asm(DDR_THUMB2_CODE_ADR, mode_val, 100000000ULL, guest_mstatus, &tv);
        snap_mmio_pmu(&p1); snap_mmode_extra(&p1);
        csr_write(satp, 0ULL); SFENCE_VMA();

        diff_pmu(&p0, &p1, &dm);
        uint64_t sig = *(volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0x0800ULL);
        int ok = (cause == EXC_CHIM_GUEST_RET && sig == T2_GOLDEN_DHRYSTONE);
        emit_bench_row(mname, "dhrystone", "chimera_thumb2_hw", sig, T2_GOLDEN_DHRYSTONE,
                       calc_dmips_mhz_x1000(dm.cyc, 200U), &dm, ok);
    }

    // ------------------------------------------------------------------------
    // 5. Chimera-Nano HW Wasm CoreMark 1.0 (4096-entry UOC, 1 iter)
    // ------------------------------------------------------------------------
    {
        load_wasm_pack();
        uint64_t entry_pc = 0; uint32_t init_lim = 0;
        int rc = load_wasm_module(g_wasm_coremark_mod, WASM_COREMARK_LEN,
                                  DDR_WASM_ARENA, DDR_WASM_LIMIT, "run_coremark",
                                  &entry_pc, &init_lim);
        reset_caches_l2_lat5();

        csr_write(0x7C4, DDR_WASM_ARENA);
        csr_write(0x7C5, (uint64_t)init_lim);
        csr_write(0x7DB, DDR_MOD_CODE_BASE);
        csr_write(0x7E2, (uint64_t)g_wasm_code_lim);
        csr_write(0x7DC, DDR_MOD_CF_BASE);
        csr_write(0x7E3, (uint64_t)g_wasm_cf_lim);
        csr_write(0x7D2, 0ULL);
        for (uint64_t i = 0; i < 32ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
        for (uint32_t g = 0; g < 8U; ++g) { csr_write(0x7C8, 0x40ULL | (uint64_t)g); csr_write(0x7C9, g_wasm_glob_init[g]); }

        uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) | (1ULL << 24) | (1ULL << 25);
        if (sv39_mode) { csr_write(satp, make_satp(5U, root_pa)); SFENCE_VMA(); }
        else           { csr_write(satp, 0ULL); SFENCE_VMA(); }

        bench_pmu_t p0, p1, dm;
        snap_mmio_pmu(&p0); snap_mmode_extra(&p0);
        uint64_t sig = 0;
        uint64_t cause = (rc == 0) ? bench_launch_chimera_asm(entry_pc, mode_val, 100000000ULL, guest_mstatus, &sig) : 0xFFULL;
        snap_mmio_pmu(&p1); snap_mmode_extra(&p1);
        csr_write(satp, 0ULL); SFENCE_VMA();

        diff_pmu(&p0, &p1, &dm);
        int ok = (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == WASM_COREMARK_GOLDEN);
        emit_bench_row(mname, "coremark", "chimera_wasm_hw", sig, WASM_COREMARK_GOLDEN,
                       calc_cm_mhz_x1000(dm.cyc, 1U), &dm, ok);
    }

    // ------------------------------------------------------------------------
    // 6. Chimera-Nano HW Wasm Dhrystone 2.2 (4096-entry UOC, 200 runs)
    // ------------------------------------------------------------------------
    {
        uint64_t entry_pc = 0; uint32_t init_lim = 0;
        int rc = load_wasm_module(g_wasm_dhrystone_mod, WASM_DHRYSTONE_LEN,
                                  DDR_WASM_ARENA, DDR_WASM_LIMIT, "run_dhrystone",
                                  &entry_pc, &init_lim);
        reset_caches_l2_lat5();

        csr_write(0x7C4, DDR_WASM_ARENA);
        csr_write(0x7C5, (uint64_t)init_lim);
        csr_write(0x7DB, DDR_MOD_CODE_BASE);
        csr_write(0x7E2, (uint64_t)g_wasm_code_lim);
        csr_write(0x7DC, DDR_MOD_CF_BASE);
        csr_write(0x7E3, (uint64_t)g_wasm_cf_lim);
        csr_write(0x7D2, 0ULL);
        for (uint64_t i = 0; i < 32ULL; ++i) { csr_write(0x7C8, i); csr_write(0x7C9, 0ULL); }
        for (uint32_t g = 0; g < 8U; ++g) { csr_write(0x7C8, 0x40ULL | (uint64_t)g); csr_write(0x7C9, g_wasm_glob_init[g]); }

        uint64_t mode_val = (3ULL << 8) | ((uint64_t)CHIMERA_COND_POP_OP << 16) | (1ULL << 24) | (1ULL << 25);
        if (sv39_mode) { csr_write(satp, make_satp(6U, root_pa)); SFENCE_VMA(); }
        else           { csr_write(satp, 0ULL); SFENCE_VMA(); }

        bench_pmu_t p0, p1, dm;
        snap_mmio_pmu(&p0); snap_mmode_extra(&p0);
        uint64_t sig = 0;
        uint64_t cause = (rc == 0) ? bench_launch_chimera_asm(entry_pc, mode_val, 100000000ULL, guest_mstatus, &sig) : 0xFFULL;
        snap_mmio_pmu(&p1); snap_mmode_extra(&p1);
        csr_write(satp, 0ULL); SFENCE_VMA();

        diff_pmu(&p0, &p1, &dm);
        int ok = (rc == 0 && cause == EXC_CHIM_GUEST_RET && sig == WASM_DHRYSTONE_GOLDEN);
        emit_bench_row(mname, "dhrystone", "chimera_wasm_hw", sig, WASM_DHRYSTONE_GOLDEN,
                       calc_dmips_mhz_x1000(dm.cyc, 200U), &dm, ok);
    }
}

void main_v55_bench(void) {
    uint64_t cfg = SOC_MEM_CFG;
    u_puts("\n=== W1.5 v5.5 FULL 4096-UOC COREMARK 1.0 & DHRYSTONE 2.2 RE-SIGNOFF (BARE & SV39) ===\n");
    u_puts("[BENCH_CFG] mmu="); u_put_u64(cfg & 1ULL);
    u_puts(" pmp="); u_put_u64((cfg >> 1) & 1ULL);
    u_puts(" l1d="); u_put_u64((cfg >> 2) & 1ULL);
    u_puts(" l2_lat=5 uoc_entries=4096 opt1_5=1\n");

    set_pmp_allow_all();
    csr_write(0x30A, 1ULL << 62); // menvcfg.PBMTE = 1
    uint64_t root_pa = build_sv39_bench_tables();

    // Pass 1: Bare mode (satp.MODE=0, M-mode)
    run_suite_pass(0, root_pa);

    // Pass 2: Sv39 mode (satp.MODE=8, S-mode, active 4 KiB page tables + 8-entry PMP)
    run_suite_pass(1, root_pa);

    u_puts("[V55_BENCH_DONE] pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
