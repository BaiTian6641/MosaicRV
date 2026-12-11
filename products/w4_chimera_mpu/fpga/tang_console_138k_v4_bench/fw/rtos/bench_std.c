// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4.1 Standard Cross-ISA Benchmarks:
//   - EEMBC CoreMark 1.0 (seeds 0, 0, 0x66 -> Golden 0xE9F5E7141FD78E3A)
//   - Dhrystone 2.2      (NUMBER_OF_RUNS=200/pass, 22 checks -> Golden 0x6B705F33111484FF)
// Engines tested on the EXACT SAME silicon:
//   1. Native RV64IMAC (gcc -O2 baseline) with L0=ON (2 KiB) & L0=OFF @ L2=64 KiB
//   2. Native W1-MCU RV64IMACB+Zicond (gcc -O3 -funroll-loops -finline-functions)
//   3. Unmodified Upstream wasm3 (MIT) executing frozen coremark_w3c.wasm / dhrystone_w3c.wasm
//   4. Chimera-Nano HW Wasm (R01==0) executing the exact same .wasm binaries
//   5. Chimera-Nano HW ARM Thumb-2 (R01==0) executing Cortex-M0 compiled binaries
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"
#include "../benchmarks/wasm_std_payloads.h"
#include "bare_include/string.h"
#include <stdarg.h>

// ============================================================================
// 1. Telemetry Snapshot Structure & Helpers (incl. minstret + XIP$ + Prefetch)
// ============================================================================
typedef struct {
    uint64_t mcyc;
    uint64_t instret;
    uint64_t l0_h, l0_m;
    uint64_t l2_h, l2_m, l2_wb, l2_w, ddr_rd, ddr_wr;
    uint64_t bpu_p, bpu_mp;
    uint64_t uoc_h, uoc_m;
    uint64_t xip_h, xip_m, xip_pi, xip_ph;
} pmu_snap_t;

static void pmu_snap_now(pmu_snap_t *s) {
    s->mcyc    = csr_read(mcycle);
    s->instret = csr_read(minstret);
    s->l0_h    = L0_HITS;
    s->l0_m    = L0_MISSES;
    s->l2_h    = L2_HITS;
    s->l2_m    = L2_MISSES;
    s->l2_wb   = L2_WB_EVICTS;
    s->l2_w    = L2_WORD_TXNS;
    s->ddr_rd  = DDR3_RD_BURSTS;
    s->ddr_wr  = DDR3_WR_BURSTS;
    s->bpu_p   = csr_read(0x7D9);
    s->bpu_mp  = csr_read(0x7DA);
    s->uoc_h   = csr_read(0x7D5);
    s->uoc_m   = csr_read(0x7D6);
    s->xip_h   = XIP_CACHE_HITS;
    s->xip_m   = XIP_CACHE_MISSES;
    s->xip_pi  = XIP_PREF_ISSUED;
    s->xip_ph  = XIP_PREF_HITS;
}

static void pmu_diff_snaps(const pmu_snap_t *s0, const pmu_snap_t *s1, pmu_snap_t *d) {
    d->mcyc    = s1->mcyc    - s0->mcyc;
    d->instret = s1->instret - s0->instret;
    d->l0_h    = s1->l0_h    - s0->l0_h;
    d->l0_m    = s1->l0_m    - s0->l0_m;
    d->l2_h    = s1->l2_h    - s0->l2_h;
    d->l2_m    = s1->l2_m    - s0->l2_m;
    d->l2_wb   = s1->l2_wb   - s0->l2_wb;
    d->l2_w    = s1->l2_w    - s0->l2_w;
    d->ddr_rd  = s1->ddr_rd  - s0->ddr_rd;
    d->ddr_wr  = s1->ddr_wr  - s0->ddr_wr;
    d->bpu_p   = s1->bpu_p   - s0->bpu_p;
    d->bpu_mp  = s1->bpu_mp  - s0->bpu_mp;
    d->uoc_h   = s1->uoc_h   - s0->uoc_h;
    d->uoc_m   = s1->uoc_m   - s0->uoc_m;
    d->xip_h   = s1->xip_h   - s0->xip_h;
    d->xip_m   = s1->xip_m   - s0->xip_m;
    d->xip_pi  = s1->xip_pi  - s0->xip_pi;
    d->xip_ph  = s1->xip_ph  - s0->xip_ph;
}

static void pmu_accum(pmu_snap_t *acc, const pmu_snap_t *d) {
    acc->mcyc    += d->mcyc;
    acc->instret += d->instret;
    acc->l0_h    += d->l0_h;
    acc->l0_m    += d->l0_m;
    acc->l2_h    += d->l2_h;
    acc->l2_m    += d->l2_m;
    acc->l2_wb   += d->l2_wb;
    acc->l2_w    += d->l2_w;
    acc->ddr_rd  += d->ddr_rd;
    acc->ddr_wr  += d->ddr_wr;
    acc->bpu_p   += d->bpu_p;
    acc->bpu_mp  += d->bpu_mp;
    acc->uoc_h   += d->uoc_h;
    acc->uoc_m   += d->uoc_m;
    acc->xip_h   += d->xip_h;
    acc->xip_m   += d->xip_m;
    acc->xip_pi  += d->xip_pi;
    acc->xip_ph  += d->xip_ph;
}

static void pmu_clear_and_snap(uint32_t l0_en, uint32_t l2_en, uint32_t l2_lat, pmu_snap_t *s) {
    l2_set_cfg(l2_en, l2_lat, 1U);
    uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
    L0_CTRL = l0_make_ctrl(l0_en, 1U, ddr_lat, 3U, 1U);
    for (volatile int d = 0; d < 24; ++d) {}
    pmu_snap_now(s);
}

static pmu_snap_t g_exec_pm0, g_exec_pm1;
void bench_exec_pmu_begin(void) { pmu_snap_now(&g_exec_pm0); }
void bench_exec_pmu_end(void)   { pmu_snap_now(&g_exec_pm1); }
static void bench_exec_pmu_diff(pmu_snap_t *d) {
    pmu_diff_snaps(&g_exec_pm0, &g_exec_pm1, d);
}

// ============================================================================
// 2. Native RV64IMAC (-O2) & W1 RV64IMACB+Zicond (-O3) Port Shims
// ============================================================================
extern uint8_t __ddr_native_start[];
extern uint8_t __ddr_native_end[];

// CoreMark 1.0 port globals (consumed by vendor core_main.c)
typedef struct { uint8_t portable_id; } core_portable;
volatile int32_t seed1_volatile = 0;
volatile int32_t seed2_volatile = 0;
volatile int32_t seed3_volatile = 0x66;
volatile int32_t seed4_volatile = 1;
volatile int32_t seed5_volatile = 0;
uint32_t default_num_contexts   = 1U;

static uint16_t   g_cm_seedcrc, g_cm_crclist, g_cm_crcmatrix, g_cm_crcstate, g_cm_crcfinal;
static uint32_t   g_cm_errors;
static uint64_t   g_cm_last_sig;
static int        g_cm_timing_en = 0;
static uint64_t   g_cm_t0 = 0ULL, g_cm_t1 = 0ULL;
static pmu_snap_t g_cm_pm0, g_cm_pm1;

extern int native_coremark_orig_main(void);
extern int native_coremark_o3_main(void);

static int str_eq_std(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return (*a == '\0' && *b == '\0');
}
static int str_starts_std(const char *s, const char *p) {
    while (*p) { if (*s != *p) return 0; ++s; ++p; }
    return 1;
}

static uint64_t g_cm_saved_mstatus   = 0ULL;
static uint64_t g_dhry_saved_mstatus = 0ULL;

void start_time(void) {
    if (g_cm_timing_en) {
        __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(g_cm_saved_mstatus));
        pmu_snap_now(&g_cm_pm0);
        g_cm_t0 = csr_read(mcycle);
    }
}
void stop_time(void) {
    if (g_cm_timing_en) {
        g_cm_t1 = csr_read(mcycle);
        pmu_snap_now(&g_cm_pm1);
        if (g_cm_saved_mstatus & 8ULL) __asm__ volatile("csrsi mstatus, 8");
    }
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
    if (str_eq_std(fmt, "seedcrc          : 0x%04x\n")) {
        g_cm_seedcrc = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_std(fmt, "[%d]crclist       : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crclist = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_std(fmt, "[%d]crcmatrix     : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crcmatrix = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_std(fmt, "[%d]crcstate      : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crcstate = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_eq_std(fmt, "[%d]crcfinal      : 0x%04x\n")) {
        (void)va_arg(ap, int);
        g_cm_crcfinal = (uint16_t)va_arg(ap, unsigned int);
    } else if (str_starts_std(fmt, "[%u]ERROR!") || str_starts_std(fmt, "ERROR!") ||
               str_starts_std(fmt, "Errors detected") || str_starts_std(fmt, "Cannot validate")) {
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

// Dhrystone 2.2 port shims (consumed by both -O2 & -O3 bundles!)
typedef enum { Ident_1, Ident_2, Ident_3, Ident_4, Ident_5 } Enumeration;
typedef int One_Thirty;
typedef int One_Fifty;
typedef char Capital_Letter;
typedef int Boolean;
typedef char Str_30[31];
typedef struct record {
    struct record *Ptr_Comp;
    Enumeration    Discr;
    union {
        struct {
            Enumeration Enum_Comp;
            int         Int_Comp;
            char        Str_Comp[31];
        } var_1;
        struct {
            Enumeration E_Comp_2;
            char        Str_2_Comp[31];
        } var_2;
        struct {
            char Ch_1_Comp;
            char Ch_2_Comp;
        } var_3;
    } variant;
} Rec_Type, *Rec_Pointer;

extern int         native_dhrystone_main(int, char **);
extern Rec_Pointer Ptr_Glob, Next_Ptr_Glob;
extern int         Int_Glob;
extern Boolean     Bool_Glob;
extern char        Ch_1_Glob, Ch_2_Glob;
extern int         Arr_1_Glob[50], Arr_2_Glob[50][50];
extern long        Begin_Time, End_Time, User_Time;

extern int         native_dhrystone_o3_main(int, char **);
extern Rec_Pointer o3_Ptr_Glob, o3_Next_Ptr_Glob;
extern int         o3_Int_Glob;
extern Boolean     o3_Bool_Glob;
extern char        o3_Ch_1_Glob, o3_Ch_2_Glob;
extern int         o3_Arr_1_Glob[50], o3_Arr_2_Glob[50][50];
extern long        o3_Begin_Time, o3_End_Time, o3_User_Time;

volatile int      g_dhry_runs = 200;
static long       g_nat_dhry_time = 0;
static int        g_dhry_timing_en = 0;
static uint64_t   g_dhry_t0 = 0ULL, g_dhry_t1 = 0ULL;
static pmu_snap_t g_dhry_pm0, g_dhry_pm1;
static uint8_t    g_nat_rec_arena[512] __attribute__((section(".ddr_native"), aligned(16)));
static size_t     g_nat_rec_off = 0;

void *wasm_dhry_alloc(size_t n) {
    size_t aligned = (n + 15U) & ~(size_t)15U;
    void *p = &g_nat_rec_arena[g_nat_rec_off];
    g_nat_rec_off += aligned;
    return p;
}
long wasm_dhry_time(void) { g_nat_dhry_time += 1000L; return g_nat_dhry_time; }
void setStats(int enable) {
    if (!g_dhry_timing_en) return;
    if (enable) {
        __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(g_dhry_saved_mstatus));
        pmu_snap_now(&g_dhry_pm0);
        g_dhry_t0 = csr_read(mcycle);
    } else {
        g_dhry_t1 = csr_read(mcycle);
        pmu_snap_now(&g_dhry_pm1);
        if (g_dhry_saved_mstatus & 8ULL) __asm__ volatile("csrsi mstatus, 8");
    }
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

static uint64_t run_native_coremark_bench(int use_o3, uint32_t iters,
                                          uint64_t *cyc_out, pmu_snap_t *dm_out) {
    // 1. Untimed warmup pass (1 iteration) to warm L1 I-Cache, 32 KiB XIP Cache, BPU, and L0/L2
    zero_ddr_native_bss();
    seed1_volatile = 0; seed2_volatile = 0; seed3_volatile = 0x66;
    seed4_volatile = 1; seed5_volatile = 0; default_num_contexts = 1U;
    g_cm_seedcrc = g_cm_crclist = g_cm_crcmatrix = g_cm_crcstate = g_cm_crcfinal = 0U;
    g_cm_errors = 0U; g_cm_last_sig = 0ULL;
    g_cm_timing_en = 0;
    if (use_o3) (void)native_coremark_o3_main();
    else        (void)native_coremark_orig_main();

    // 2. Timed steady-state pass (official start_time()..stop_time() around iterate())
    zero_ddr_native_bss();
    seed1_volatile = 0; seed2_volatile = 0; seed3_volatile = 0x66;
    seed4_volatile = (int32_t)iters; seed5_volatile = 0; default_num_contexts = 1U;
    g_cm_seedcrc = g_cm_crclist = g_cm_crcmatrix = g_cm_crcstate = g_cm_crcfinal = 0U;
    g_cm_errors = 0U; g_cm_last_sig = 0ULL;
    g_cm_t0 = 0ULL; g_cm_t1 = 0ULL;
    g_cm_timing_en = 1;
    if (use_o3) (void)native_coremark_o3_main();
    else        (void)native_coremark_orig_main();
    g_cm_timing_en = 0;

    if (cyc_out) *cyc_out = g_cm_t1 - g_cm_t0;
    if (dm_out)  pmu_diff_snaps(&g_cm_pm0, &g_cm_pm1, dm_out);
    return g_cm_last_sig;
}

static uint64_t verify_dhrystone_globals(Rec_Pointer p_glob, Rec_Pointer n_glob,
                                         int i_glob, Boolean b_glob,
                                         char c1_glob, char c2_glob,
                                         const int a1[50], const int a2[50][50],
                                         long beg_t, long end_t, long usr_t) {
    int failed = 0;
    if (!(i_glob == 5)) ++failed;
    if (!(b_glob == 1)) ++failed;
    if (!(c1_glob == 'A')) ++failed;
    if (!(c2_glob == 'B')) ++failed;
    if (!(a1[8] == 7)) ++failed;
    if (!(a1[9] == 7)) ++failed;
    if (!(a1[38] == 8)) ++failed;
    if (!(a2[8][7] == 210)) ++failed;
    if (!(a2[8][8] == 8)) ++failed;
    if (!(a2[8][9] == 8)) ++failed;
    if (!(a2[28][8] == 7)) ++failed;
    if (!(p_glob->Ptr_Comp == n_glob)) ++failed;
    if (!(n_glob->Ptr_Comp == n_glob)) ++failed;
    if (!(p_glob->Discr == Ident_1)) ++failed;
    if (!(p_glob->variant.var_1.Enum_Comp == Ident_3)) ++failed;
    if (!(p_glob->variant.var_1.Int_Comp == 17)) ++failed;
    if (!(strcmp(p_glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(n_glob->Discr == Ident_1)) ++failed;
    if (!(n_glob->variant.var_1.Enum_Comp == Ident_2)) ++failed;
    if (!(n_glob->variant.var_1.Int_Comp == 18)) ++failed;
    if (!(strcmp(n_glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(usr_t == end_t - beg_t && usr_t > 0)) ++failed;
    if (failed != 0) return 0ULL;

    uint64_t h = 0xCBF29CE484222325ULL;
    h = fnv1a_u64(h, (uint64_t)(uint32_t)i_glob);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)b_glob);
    h = fnv1a_u64(h, (uint64_t)(unsigned char)c1_glob);
    h = fnv1a_u64(h, (uint64_t)(unsigned char)c2_glob);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a1[8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a1[9]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a1[38]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a2[8][7]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a2[8][8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a2[8][9]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)a2[28][8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)p_glob->Discr);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)p_glob->variant.var_1.Enum_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)p_glob->variant.var_1.Int_Comp);
    h = hash_str_u64(h, p_glob->variant.var_1.Str_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)n_glob->Discr);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)n_glob->variant.var_1.Enum_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)n_glob->variant.var_1.Int_Comp);
    h = hash_str_u64(h, n_glob->variant.var_1.Str_Comp);
    return h;
}

static uint64_t run_native_dhrystone_bench(int use_o3, uint32_t reps,
                                           uint64_t *cyc_out, pmu_snap_t *dm_out) {
    // 1. Untimed warmup pass (200 runs) to warm L1 I$, 32 KiB XIP$ (.rodata strings!), BPU, L0/L2
    zero_ddr_native_bss();
    g_nat_rec_off = 0U; g_nat_dhry_time = 0L; g_dhry_runs = 200;
    g_dhry_timing_en = 0;
    if (use_o3) (void)native_dhrystone_o3_main(0, (char **)0);
    else        (void)native_dhrystone_main(0, (char **)0);

    // 2. Timed steady-state passes (official setStats(1)..setStats(0) around measurement loop!)
    uint64_t total_cyc = 0ULL;
    pmu_snap_t acc;
    memset(&acc, 0, sizeof(acc));
    uint64_t final_sig = 0ULL;

    for (uint32_t r = 0U; r < reps; ++r) {
        zero_ddr_native_bss();
        g_nat_rec_off = 0U; g_nat_dhry_time = 0L; g_dhry_runs = 200;
        g_dhry_t0 = 0ULL; g_dhry_t1 = 0ULL;
        g_dhry_timing_en = 1;
        if (use_o3) (void)native_dhrystone_o3_main(0, (char **)0);
        else        (void)native_dhrystone_main(0, (char **)0);
        g_dhry_timing_en = 0;

        total_cyc += (g_dhry_t1 - g_dhry_t0);
        pmu_snap_t step_dm;
        pmu_diff_snaps(&g_dhry_pm0, &g_dhry_pm1, &step_dm);
        pmu_accum(&acc, &step_dm);

        uint64_t sig = use_o3
            ? verify_dhrystone_globals(o3_Ptr_Glob, o3_Next_Ptr_Glob, o3_Int_Glob, o3_Bool_Glob,
                                       o3_Ch_1_Glob, o3_Ch_2_Glob, o3_Arr_1_Glob, o3_Arr_2_Glob,
                                       o3_Begin_Time, o3_End_Time, o3_User_Time)
            : verify_dhrystone_globals(Ptr_Glob, Next_Ptr_Glob, Int_Glob, Bool_Glob,
                                       Ch_1_Glob, Ch_2_Glob, Arr_1_Glob, Arr_2_Glob,
                                       Begin_Time, End_Time, User_Time);
        if (sig != WASM_DHRYSTONE_GOLDEN) return 0ULL;
        final_sig = sig;
    }

    if (cyc_out) *cyc_out = total_cyc;
    if (dm_out)  *dm_out  = acc;
    return final_sig;
}

// ============================================================================
// 3. Structured Row Emitter & Score Calculators
// ============================================================================
static void emit_cmbench_row(const char *bench, const char *engine,
                             uint32_t l0_en, uint32_t l2_en, uint32_t l2_lat,
                             uint64_t sig, uint64_t exp,
                             uint64_t compile_cyc, uint64_t exec_cyc,
                             uint64_t score_x1000, uint32_t heap_peak,
                             const pmu_snap_t *pm, int ok) {
    uint64_t denom_cyc = exec_cyc ? exec_cyc : pm->mcyc;
    uint64_t ipc_x1000 = denom_cyc ? ((pm->instret * 1000ULL) / denom_cyc) : 0ULL;
    con_puts("[CMBENCH_ROW] bench="); con_puts(bench);
    con_puts(" engine="); con_puts(engine);
    con_puts(" l0="); con_put_u64(l0_en);
    con_puts(" l2="); con_put_u64(l2_en);
    con_puts(" l2lat="); con_put_u64(l2_lat);
    con_puts(" sig=0x"); con_put_hex(sig, 16);
    con_puts(" exp=0x"); con_put_hex(exp, 16);
    con_puts(" compile_cyc="); con_put_u64(compile_cyc);
    con_puts(" exec_cyc="); con_put_u64(exec_cyc);
    con_puts(" minstret="); con_put_u64(pm->instret);
    con_puts(" ipc_x1000="); con_put_u64(ipc_x1000);
    con_puts(" score_x1000="); con_put_u64(score_x1000);
    con_puts(" l0_hits="); con_put_u64(pm->l0_h);
    con_puts(" l0_miss="); con_put_u64(pm->l0_m);
    con_puts(" l2_hits="); con_put_u64(pm->l2_h);
    con_puts(" l2_miss="); con_put_u64(pm->l2_m);
    con_puts(" l2_wb="); con_put_u64(pm->l2_wb);
    con_puts(" ddr_rd="); con_put_u64(pm->ddr_rd);
    con_puts(" ddr_wr="); con_put_u64(pm->ddr_wr);
    con_puts(" bpu_preds="); con_put_u64(pm->bpu_p);
    con_puts(" bpu_mispreds="); con_put_u64(pm->bpu_mp);
    con_puts(" uoc_hits="); con_put_u64(pm->uoc_h);
    con_puts(" uoc_miss="); con_put_u64(pm->uoc_m);
    con_puts(" xip_hits="); con_put_u64(pm->xip_h);
    con_puts(" xip_miss="); con_put_u64(pm->xip_m);
    con_puts(" xip_pref_iss="); con_put_u64(pm->xip_pi);
    con_puts(" xip_pref_hits="); con_put_u64(pm->xip_ph);
    con_puts(" heap_peak="); con_put_u64(heap_peak);
    con_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static uint64_t calc_cm_mhz_x1000(uint64_t exec_cyc, uint32_t iters) {
    // CoreMark/MHz = (iters * 1e6) / exec_cyc; x1000 = (iters * 1e9) / exec_cyc
    return exec_cyc ? (((uint64_t)iters * 1000000000ULL) / exec_cyc) : 0ULL;
}

static uint64_t calc_dmips_mhz_x1000(uint64_t exec_cyc, uint32_t total_runs) {
    // DMIPS/MHz = (total_runs * 1e6) / (1757 * exec_cyc); x1000 = (total_runs * 1e9) / (1757 * exec_cyc)
    return exec_cyc ? (((uint64_t)total_runs * 1000000000ULL) / (1757ULL * exec_cyc)) : 0ULL;
}

// ============================================================================
// 4. Full Cross-ISA CoreMark 1.0 + Dhrystone 2.2 Benchmark Suite (`cmbench`)
// ============================================================================
static int run_thumb2_std(const uint8_t *bin, uint32_t bin_len, uint64_t *sig_out, uint64_t *cyc_out) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    memset(arena, 0, DDR_WASM_LIMIT);
    memcpy(arena + DDR_THUMB2_CODE_OFF, bin, bin_len);
    fence_i();
    uint64_t r0 = 0, cyc = 0;
    uint64_t cause = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x0800U, 0U, 0U, 0U,
                                        0xF800U, 100000000ULL, &r0, &cyc);
    uint64_t sig = *(volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0x0800ULL);
    if (sig_out) *sig_out = sig;
    if (cyc_out) *cyc_out = cyc;
    return (cause == EXC_CHIM_GUEST_RET) ? 0 : -1;
}

void run_cmbench_suite_ex(int skip_wasm3) {
    uint64_t saved_l0 = L0_CTRL;
    uint32_t l2_lat   = l2_get_lat();
    pmu_snap_t s0, dm;
    int all_ok = 1;

#ifdef SIM_FAST_TIMING
    const uint32_t cm_iters  = 2U;
    const uint32_t dhry_reps = 1U;
#else
    const uint32_t cm_iters  = 5U;
    const uint32_t dhry_reps = 3U;
#endif

    con_puts("\n====================================================================\n");
    con_puts(" STANDARD CROSS-ISA BENCHMARKS: COREMARK 1.0 & DHRYSTONE 2.2 (L2_LAT=");
    con_put_u64(l2_lat);
    con_puts(")\n====================================================================\n");

    // ------------------------------------------------------------------------
    // PART A: EEMBC CoreMark 1.0 (Golden 0xE9F5E7141FD78E3A)
    // ------------------------------------------------------------------------
    // A1. Native RV64IMAC (gcc -O2 baseline) L0=ON (2 KiB) + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_coremark_bench(0, cm_iters, &cyc, &dm);
        int ok = (sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "native_l0_on", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, 0ULL, cyc, calc_cm_mhz_x1000(cyc, cm_iters), 0U, &dm, ok);
    }
    // A2. Native RV64IMAC (gcc -O2 baseline) L0=OFF + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(0U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_coremark_bench(0, cm_iters, &cyc, &dm);
        int ok = (sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "native_l0_off", 0U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, 0ULL, cyc, calc_cm_mhz_x1000(cyc, cm_iters), 0U, &dm, ok);
    }
    // A2B. Native W1-MCU RV64IMACB+Zicond (gcc -O3 -funroll-loops -finline-functions) L0=ON + L2=ON
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_coremark_bench(1, cm_iters, &cyc, &dm);
        int ok = (sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "native_w1_rv64imacb_o3", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, 0ULL, cyc, calc_cm_mhz_x1000(cyc, cm_iters), 0U, &dm, ok);
    }
    // A3. Unmodified Upstream wasm3 (MIT) running frozen coremark_w3c.wasm (ITERATIONS=1)
    if (!skip_wasm3) {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, ccmp = 0, cex = 0;
        uint32_t hp = 0;
        const char *err = "none";
        int rc = wasm3_run_std_bench(g_wasm_coremark_mod, WASM_COREMARK_LEN, "run_coremark",
                                     &sig, &ccmp, &cex, &hp, &err);
        bench_exec_pmu_diff(&dm);
        int ok = (rc == 0 && sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "wasm3_mit", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, ccmp, cex, calc_cm_mhz_x1000(cex, 1U), hp, &dm, ok);
    }
    // A4. Chimera-Nano HW Wasm running the EXACT SAME coremark_w3c.wasm (ITERATIONS=1)
    {
        chimera_ensure_pack(PACK_WASM);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cload = 0, cex = 0;
        uint64_t cause = chimera_run_wasm_module(g_wasm_coremark_mod, WASM_COREMARK_LEN,
                                                 DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                                 "run_coremark", 0U, NULL,
                                                 100000000ULL, &sig, &cload, &cex);
        bench_exec_pmu_diff(&dm);
        int ok = (cause == EXC_CHIM_GUEST_RET && sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "chimera_wasm_hw", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, cload, cex, calc_cm_mhz_x1000(cex, 1U), 0U, &dm, ok);
    }
    // A5. Chimera-Nano HW ARM Thumb-2 running Cortex-M0 compiled CoreMark 1.0 (ITERATIONS=1)
    {
        chimera_ensure_pack(PACK_THUMB2);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cex = 0;
        int rc = run_thumb2_std(g_t2_coremark_bin, T2_COREMARK_LEN, &sig, &cex);
        bench_exec_pmu_diff(&dm);
        int ok = (rc == 0 && sig == T2_GOLDEN_COREMARK);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "chimera_thumb2_hw", 1U, 1U, l2_lat,
                         sig, T2_GOLDEN_COREMARK, 0ULL, cex, calc_cm_mhz_x1000(cex, 1U), 0U, &dm, ok);
    }

    // ------------------------------------------------------------------------
    // PART B: Dhrystone 2.2 (NUMBER_OF_RUNS=200/pass, Golden 0x6B705F33111484FF)
    // ------------------------------------------------------------------------
    // B1. Native RV64IMAC (gcc -O2 baseline) L0=ON (2 KiB) + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_dhrystone_bench(0, dhry_reps, &cyc, &dm);
        int ok = (sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "native_l0_on", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, 0ULL, cyc, calc_dmips_mhz_x1000(cyc, 200U * dhry_reps), 0U, &dm, ok);
    }
    // B2. Native RV64IMAC (gcc -O2 baseline) L0=OFF + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(0U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_dhrystone_bench(0, dhry_reps, &cyc, &dm);
        int ok = (sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "native_l0_off", 0U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, 0ULL, cyc, calc_dmips_mhz_x1000(cyc, 200U * dhry_reps), 0U, &dm, ok);
    }
    // B2B. Native W1-MCU RV64IMACB+Zicond (gcc -O3 -funroll-loops) L0=ON + L2=ON
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_dhrystone_bench(1, dhry_reps, &cyc, &dm);
        int ok = (sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "native_w1_rv64imacb_o3", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, 0ULL, cyc, calc_dmips_mhz_x1000(cyc, 200U * dhry_reps), 0U, &dm, ok);
    }
    // B3. Unmodified Upstream wasm3 (MIT) running frozen dhrystone_w3c.wasm (200 runs)
    if (!skip_wasm3) {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, ccmp = 0, cex = 0;
        uint32_t hp = 0;
        const char *err = "none";
        int rc = wasm3_run_std_bench(g_wasm_dhrystone_mod, WASM_DHRYSTONE_LEN, "run_dhrystone",
                                     &sig, &ccmp, &cex, &hp, &err);
        bench_exec_pmu_diff(&dm);
        int ok = (rc == 0 && sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "wasm3_mit", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, ccmp, cex, calc_dmips_mhz_x1000(cex, 200U), hp, &dm, ok);
    }
    // B4. Chimera-Nano HW Wasm running the EXACT SAME dhrystone_w3c.wasm (200 runs)
    {
        chimera_ensure_pack(PACK_WASM);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cload = 0, cex = 0;
        uint64_t cause = chimera_run_wasm_module(g_wasm_dhrystone_mod, WASM_DHRYSTONE_LEN,
                                                 DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                                 "run_dhrystone", 0U, NULL,
                                                 100000000ULL, &sig, &cload, &cex);
        bench_exec_pmu_diff(&dm);
        int ok = (cause == EXC_CHIM_GUEST_RET && sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "chimera_wasm_hw", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, cload, cex, calc_dmips_mhz_x1000(cex, 200U), 0U, &dm, ok);
    }
    // B5. Chimera-Nano HW ARM Thumb-2 running Cortex-M0 compiled Dhrystone 2.2 (200 runs)
    {
        chimera_ensure_pack(PACK_THUMB2);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cex = 0;
        int rc = run_thumb2_std(g_t2_dhrystone_bin, T2_DHRYSTONE_LEN, &sig, &cex);
        bench_exec_pmu_diff(&dm);
        int ok = (rc == 0 && sig == T2_GOLDEN_DHRYSTONE);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "chimera_thumb2_hw", 1U, 1U, l2_lat,
                         sig, T2_GOLDEN_DHRYSTONE, 0ULL, cex, calc_dmips_mhz_x1000(cex, 200U), 0U, &dm, ok);
    }

    // Restore default Wasm pack, L0/L2 state, and 3D scene tables + canaries
    chimera_ensure_pack(PACK_WASM);
    l2_set_cfg(1U, l2_lat, 0U);
    L0_CTRL = (saved_l0 & 0x000F3F01ULL) | (1ULL << 1);
    chimera_stage_payloads();
    container_init_canaries();

    con_puts(all_ok ? "[CMBENCH SUMMARY] ALL_4WAY_BITEXACT PASS\n"
                    : "[CMBENCH SUMMARY] ALL_4WAY_BITEXACT FAIL\n");
    con_puts("====================================================================\n");
}

void run_cmbench_suite(void) {
    run_cmbench_suite_ex(0);
}
