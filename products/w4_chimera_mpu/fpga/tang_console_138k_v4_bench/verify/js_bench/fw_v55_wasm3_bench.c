// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, MMU=1, PMP=1, L1D=1, L2_LAT=5) benchmark runner
// for UNMODIFIED upstream wasm3 (MIT) executing frozen canonical coremark_w3c.wasm
// and dhrystone_w3c.wasm (20, 50, and 200 runs) with full hardware PMUs.

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include "bare_include/stdlib.h"
#include "bare_include/string.h"
#include "../third_party/wasm3/wasm3.h"
#include "../benchmarks/wasm_std_payloads.h"

extern void   bare_heap_init(void *base, size_t size_bytes);
extern size_t bare_heap_get_peak(void);

#define WASM3_HEAP_BASE  0x40400000ULL
#define WASM3_HEAP_SIZE  (2U * 1024U * 1024U)
#define FENCE_I() __asm__ volatile("fence.i" ::: "memory")

static inline uint64_t rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}
static inline uint64_t rd_instret(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, minstret" : "=r"(v));
    return v;
}

static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) {
    while (*s) u_putc(*s++);
}
static void u_put_hex(uint64_t v, int digits) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = digits - 1; i >= 0; --i) u_putc(hx[(v >> (i * 4)) & 0xFULL]);
}
static void u_put_u64(uint64_t v) {
    char buf[24];
    int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v > 0ULL && n < 23) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

typedef struct {
    uint64_t cyc, instret;
    uint64_t l0_h, l0_m, l1d_h, l1d_m, l1i_h, l1i_m;
    uint64_t l2_h, l2_m, xip_h, xip_m;
} pmu_t;

static void snap_pmu(pmu_t *s) {
    s->cyc     = rd_cycle();
    s->instret = rd_instret();
    s->l0_h    = L0_HITS;        s->l0_m  = L0_MISSES;
    s->l1d_h   = L1D_PMU_HITS;   s->l1d_m = L1D_PMU_MISSES;
    s->l1i_h   = ICACHE_HITS;    s->l1i_m = ICACHE_MISSES;
    s->l2_h    = L2_HITS;        s->l2_m  = L2_MISSES;
    s->xip_h   = XIP_CACHE_HITS; s->xip_m = XIP_CACHE_MISSES;
}

static void diff_pmu(const pmu_t *a, const pmu_t *b, pmu_t *d) {
    d->cyc     = b->cyc     - a->cyc;
    d->instret = b->instret - a->instret;
    d->l0_h    = b->l0_h    - a->l0_h;   d->l0_m  = b->l0_m  - a->l0_m;
    d->l1d_h   = b->l1d_h   - a->l1d_h;  d->l1d_m = b->l1d_m - a->l1d_m;
    d->l1i_h   = b->l1i_h   - a->l1i_h;  d->l1i_m = b->l1i_m - a->l1i_m;
    d->l2_h    = b->l2_h    - a->l2_h;   d->l2_m  = b->l2_m  - a->l2_m;
    d->xip_h   = b->xip_h   - a->xip_h;  d->xip_m = b->xip_m - a->xip_m;
}

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

static uint64_t calc_cm_mhz_x1000(uint64_t cyc, uint32_t iters) {
    return cyc ? (((uint64_t)iters * 1000000000ULL) / cyc) : 0ULL;
}
static uint64_t calc_dmips_mhz_x1000(uint64_t cyc, uint32_t runs) {
    return cyc ? (((uint64_t)runs * 1000000000ULL) / (1757ULL * cyc)) : 0ULL;
}

static int g_pass = 0, g_fail = 0;

static void emit_row(const char *bench, const char *variant, uint32_t runs,
                     uint64_t sig, uint64_t exp, uint64_t compile_cyc,
                     uint64_t score_x1000, size_t heap_peak, const pmu_t *dm, int ok) {
    if (ok) g_pass++; else g_fail++;
    uint64_t ipc_x1000 = dm->cyc ? ((dm->instret * 1000ULL) / dm->cyc) : 0ULL;
    u_puts("[V55_WASM3_ROW] mode=bare bench="); u_puts(bench);
    u_puts(" engine=wasm3_mit variant="); u_puts(variant);
    u_puts(" runs="); u_put_u64(runs);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(exp, 16);
    u_puts(" compile_cyc="); u_put_u64(compile_cyc);
    u_puts(" cyc="); u_put_u64(dm->cyc);
    u_puts(" instret="); u_put_u64(dm->instret);
    u_puts(" ipc_x1000="); u_put_u64(ipc_x1000);
    u_puts(" score_x1000="); u_put_u64(score_x1000);
    u_puts(" heap_peak="); u_put_u64((uint64_t)heap_peak);
    u_puts(" l0_h="); u_put_u64(dm->l0_h);   u_puts(" l0_m="); u_put_u64(dm->l0_m);
    u_puts(" l1d_h="); u_put_u64(dm->l1d_h); u_puts(" l1d_m="); u_put_u64(dm->l1d_m);
    u_puts(" l1i_h="); u_put_u64(dm->l1i_h); u_puts(" l1i_m="); u_put_u64(dm->l1i_m);
    u_puts(" l2_h="); u_put_u64(dm->l2_h);   u_puts(" l2_m="); u_put_u64(dm->l2_m);
    u_puts(" xip_h="); u_put_u64(dm->xip_h); u_puts(" xip_m="); u_put_u64(dm->xip_m);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static void run_wasm3_coremark(void) {
    reset_caches_l2_lat5();
    bare_heap_init((void *)(uintptr_t)WASM3_HEAP_BASE, WASM3_HEAP_SIZE);

    uint64_t tc0 = rd_cycle();
    IM3Environment env = m3_NewEnvironment();
    IM3Runtime rt = m3_NewRuntime(env, 16384U, NULL);
    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, g_wasm_coremark_mod, WASM_COREMARK_LEN);
    if (!r) r = m3_LoadModule(rt, mod);
    IM3Function fn_run = NULL, fn_setup = NULL, fn_timed = NULL;
    if (!r) r = m3_FindFunction(&fn_run, rt, "run_coremark");
    if (!r) r = m3_FindFunction(&fn_setup, rt, "coremark_setup");
    if (!r) r = m3_FindFunction(&fn_timed, rt, "coremark_timed");
    if (!r) r = m3_CompileModule(mod);
    uint64_t tc1 = rd_cycle();

    // 1. Full run_coremark (matching bench_std.c & chimera_wasm_hw)
    {
        pmu_t p0, p1, dm;
        snap_pmu(&p0);
        M3Result er = r ? r : m3_Call(fn_run, 0U, NULL);
        snap_pmu(&p1);
        diff_pmu(&p0, &p1, &dm);
        uint64_t sig = 0ULL;
        if (!er) { const void *rp[1] = { &sig }; m3_GetResults(fn_run, 1U, rp); }
        int ok = (!er && sig == WASM_COREMARK_GOLDEN);
        emit_row("coremark", "run_coremark_1iter", 1U, sig, WASM_COREMARK_GOLDEN,
                 tc1 - tc0, calc_cm_mhz_x1000(dm.cyc, 1U), bare_heap_get_peak(), &dm, ok);
    }

    // 2. Steady-state coremark_timed (strictly around iterate(1) after coremark_setup)
    {
        M3Result sr = r ? r : m3_Call(fn_setup, 0U, NULL);
        pmu_t p0, p1, dm;
        snap_pmu(&p0);
        M3Result er = sr ? sr : m3_Call(fn_timed, 0U, NULL);
        snap_pmu(&p1);
        diff_pmu(&p0, &p1, &dm);
        uint64_t sig = 0ULL;
        if (!er) { const void *rp[1] = { &sig }; m3_GetResults(fn_timed, 1U, rp); }
        int ok = (!er && sig == WASM_COREMARK_GOLDEN);
        emit_row("coremark", "coremark_timed_1iter", 1U, sig, WASM_COREMARK_GOLDEN,
                 0ULL, calc_cm_mhz_x1000(dm.cyc, 1U), bare_heap_get_peak(), &dm, ok);
    }

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
}

static void run_wasm3_dhrystone_case(const char *variant, uint32_t runs, uint64_t exp_sig) {
    reset_caches_l2_lat5();
    bare_heap_init((void *)(uintptr_t)WASM3_HEAP_BASE, WASM3_HEAP_SIZE);

    uint64_t tc0 = rd_cycle();
    IM3Environment env = m3_NewEnvironment();
    IM3Runtime rt = m3_NewRuntime(env, 16384U, NULL);
    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, g_wasm_dhrystone_mod, WASM_DHRYSTONE_LEN);
    if (!r) r = m3_LoadModule(rt, mod);
    IM3Function fn = NULL;
    if (!r) r = m3_FindFunction(&fn, rt, (runs == 200U) ? "run_dhrystone" : "run_dhrystone_n");
    if (!r) r = m3_CompileModule(mod);
    uint64_t tc1 = rd_cycle();

    uint32_t arg0 = runs;
    const void *argptrs[1] = { &arg0 };
    pmu_t p0, p1, dm;
    snap_pmu(&p0);
    M3Result er = r ? r : m3_Call(fn, (runs == 200U) ? 0U : 1U, (runs == 200U) ? NULL : argptrs);
    snap_pmu(&p1);
    diff_pmu(&p0, &p1, &dm);

    uint64_t sig = 0ULL;
    if (!er) { const void *rp[1] = { &sig }; m3_GetResults(fn, 1U, rp); }
    int ok = (!er && ((exp_sig != 0ULL) ? (sig == exp_sig) : (sig != 0ULL)));
    emit_row("dhrystone", variant, runs, sig, exp_sig,
             tc1 - tc0, calc_dmips_mhz_x1000(dm.cyc, runs), bare_heap_get_peak(), &dm, ok);

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
}

void main_v55_bench(void) {
    uint64_t cfg = SOC_MEM_CFG;
    u_puts("\n=== W1.5 v5.5 1024-UOC UNMODIFIED WASM3 (-O3 RV64IMACB+Zicond) BENCHMARK ===\n");
    u_puts("[WASM3_CFG] mmu="); u_put_u64(cfg & 1ULL);
    u_puts(" pmp="); u_put_u64((cfg >> 1) & 1ULL);
    u_puts(" l1d="); u_put_u64((cfg >> 2) & 1ULL);
    u_puts(" l2_lat=5 uoc_entries=1024\n");

    run_wasm3_coremark();
    run_wasm3_dhrystone_case("dhry_20runs",  20U,  0ULL);
    run_wasm3_dhrystone_case("dhry_50runs",  50U,  0ULL);
    run_wasm3_dhrystone_case("dhry_200runs", 200U, WASM_DHRYSTONE_GOLDEN);

    u_puts("[V55_WASM3_DONE] pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
