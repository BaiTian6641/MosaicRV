// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Standard 4-Way Cross-ISA Benchmarks:
//   - EEMBC CoreMark 1.0 (ITERATIONS=1, seeds 0, 0, 0x66 -> 0xE9F5E7141FD78E3A)
//   - Dhrystone 2.2      (NUMBER_OF_RUNS=200, 22 checks -> 0x6B705F33111484FF)
// Engines tested on the EXACT SAME silicon:
//   1. Native RV64IMAC (gcc -O2) with L0=ON (2 KiB) & L0=OFF @ L2=64 KiB (5-cyc)
//   2. Unmodified Upstream wasm3 (MIT) executing frozen coremark_w3c.wasm / dhrystone_w3c.wasm
//   3. Chimera-Nano HW Wasm (R01==0) executing the exact same .wasm binaries
//   4. Chimera-Nano HW ARM Thumb-2 (R01==0) executing Cortex-M0 compiled binaries
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"
#include "../benchmarks/wasm_std_payloads.h"
#include "bare_include/string.h"
#include <stdarg.h>

// ============================================================================
// 1. Native RV64IMAC Port Shims for Unmodified Vendor CoreMark 1.0 & Dhrystone 2.2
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

static uint16_t g_cm_seedcrc, g_cm_crclist, g_cm_crcmatrix, g_cm_crcstate, g_cm_crcfinal;
static uint32_t g_cm_errors;
static uint64_t g_cm_last_sig;

extern int native_coremark_orig_main(void);

static int str_eq_std(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return (*a == '\0' && *b == '\0');
}
static int str_starts_std(const char *s, const char *p) {
    while (*p) { if (*s != *p) return 0; ++s; ++p; }
    return 1;
}

void     start_time(void) {}
void     stop_time(void) {}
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
        g_cm_crcfinal != 0xE714U) {
        ++g_cm_errors;
    }
    if (g_cm_errors == 0U) {
        g_cm_last_sig = ((uint64_t)g_cm_seedcrc << 48) | ((uint64_t)g_cm_crclist << 32) |
                        ((uint64_t)g_cm_crcmatrix << 16) | (uint64_t)g_cm_crcstate;
    } else {
        g_cm_last_sig = 0ULL;
    }
}

// Dhrystone 2.2 port shims (consumed by vendor dhrystone.c & dhrystone_main.c)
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

volatile int g_dhry_runs = 200;
static long g_nat_dhry_time = 0;
static uint8_t g_nat_rec_arena[512] __attribute__((section(".ddr_native"), aligned(16)));
static size_t  g_nat_rec_off = 0;

void *wasm_dhry_alloc(size_t n) {
    size_t aligned = (n + 15U) & ~(size_t)15U;
    void *p = &g_nat_rec_arena[g_nat_rec_off];
    g_nat_rec_off += aligned;
    return p;
}
long wasm_dhry_time(void) { g_nat_dhry_time += 1000L; return g_nat_dhry_time; }
void setStats(int enable) { (void)enable; }
int  wasm_noop_printf(const char *fmt, ...) { (void)fmt; return 0; }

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

static uint64_t run_native_coremark_once(uint64_t *cyc_out) {
    zero_ddr_native_bss();
    seed1_volatile = 0;
    seed2_volatile = 0;
    seed3_volatile = 0x66;
    seed4_volatile = 1;
    seed5_volatile = 0;
    default_num_contexts = 1U;
    g_cm_seedcrc = g_cm_crclist = g_cm_crcmatrix = g_cm_crcstate = g_cm_crcfinal = 0U;
    g_cm_errors  = 0U;
    g_cm_last_sig = 0ULL;

    uint64_t c0 = csr_read(mcycle);
    (void)native_coremark_orig_main();
    uint64_t c1 = csr_read(mcycle);
    if (cyc_out) *cyc_out = c1 - c0;
    return g_cm_last_sig;
}

static uint64_t run_native_dhrystone_once(uint64_t *cyc_out) {
    zero_ddr_native_bss();
    g_nat_rec_off   = 0U;
    g_nat_dhry_time = 0L;
    g_dhry_runs     = 200;

    uint64_t c0 = csr_read(mcycle);
    (void)native_dhrystone_main(0, (char **)0);
    uint64_t c1 = csr_read(mcycle);
    if (cyc_out) *cyc_out = c1 - c0;

    int failed = 0;
    if (!(Int_Glob == 5)) ++failed;
    if (!(Bool_Glob == 1)) ++failed;
    if (!(Ch_1_Glob == 'A')) ++failed;
    if (!(Ch_2_Glob == 'B')) ++failed;
    if (!(Arr_1_Glob[8] == 7)) ++failed;
    if (!(Arr_1_Glob[9] == 7)) ++failed;
    if (!(Arr_1_Glob[38] == 8)) ++failed;
    if (!(Arr_2_Glob[8][7] == 210)) ++failed;
    if (!(Arr_2_Glob[8][8] == 8)) ++failed;
    if (!(Arr_2_Glob[8][9] == 8)) ++failed;
    if (!(Arr_2_Glob[28][8] == 7)) ++failed;
    if (!(Ptr_Glob->Ptr_Comp == Next_Ptr_Glob)) ++failed;
    if (!(Next_Ptr_Glob->Ptr_Comp == Next_Ptr_Glob)) ++failed;
    if (!(Ptr_Glob->Discr == Ident_1)) ++failed;
    if (!(Ptr_Glob->variant.var_1.Enum_Comp == Ident_3)) ++failed;
    if (!(Ptr_Glob->variant.var_1.Int_Comp == 17)) ++failed;
    if (!(strcmp(Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(Next_Ptr_Glob->Discr == Ident_1)) ++failed;
    if (!(Next_Ptr_Glob->variant.var_1.Enum_Comp == Ident_2)) ++failed;
    if (!(Next_Ptr_Glob->variant.var_1.Int_Comp == 18)) ++failed;
    if (!(strcmp(Next_Ptr_Glob->variant.var_1.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") == 0)) ++failed;
    if (!(User_Time == End_Time - Begin_Time && User_Time > 0)) ++failed;

    if (failed != 0) return 0ULL;

    uint64_t h = 0xCBF29CE484222325ULL;
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Int_Glob);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Bool_Glob);
    h = fnv1a_u64(h, (uint64_t)(unsigned char)Ch_1_Glob);
    h = fnv1a_u64(h, (uint64_t)(unsigned char)Ch_2_Glob);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_1_Glob[8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_1_Glob[9]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_1_Glob[38]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_2_Glob[8][7]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_2_Glob[8][8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_2_Glob[8][9]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Arr_2_Glob[28][8]);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Ptr_Glob->Discr);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Enum_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Ptr_Glob->variant.var_1.Int_Comp);
    h = hash_str_u64(h, Ptr_Glob->variant.var_1.Str_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Next_Ptr_Glob->Discr);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Enum_Comp);
    h = fnv1a_u64(h, (uint64_t)(uint32_t)Next_Ptr_Glob->variant.var_1.Int_Comp);
    h = hash_str_u64(h, Next_Ptr_Glob->variant.var_1.Str_Comp);
    return h;
}

// ============================================================================
// 2. Telemetry Snapshot Helper & Structured Row Emitter
// ============================================================================
typedef struct {
    uint64_t l0_h, l0_m;
    uint64_t l2_h, l2_m, l2_wb, l2_w, ddr_rd, ddr_wr;
    uint64_t bpu_p, bpu_mp;
    uint64_t uoc_h, uoc_m;
} pmu_snap_t;

static void pmu_clear_and_snap(uint32_t l0_en, uint32_t l2_en, uint32_t l2_lat, pmu_snap_t *s) {
    l2_set_cfg(l2_en, l2_lat, 1U);
    uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
    L0_CTRL = l0_make_ctrl(l0_en, 1U, ddr_lat, 3U, 1U);
    for (volatile int d = 0; d < 24; ++d) {}
    s->l0_h   = L0_HITS;
    s->l0_m   = L0_MISSES;
    s->l2_h   = L2_HITS;
    s->l2_m   = L2_MISSES;
    s->l2_wb  = L2_WB_EVICTS;
    s->l2_w   = L2_WORD_TXNS;
    s->ddr_rd = DDR3_RD_BURSTS;
    s->ddr_wr = DDR3_WR_BURSTS;
    s->bpu_p  = csr_read(0x7D9);
    s->bpu_mp = csr_read(0x7DA);
    s->uoc_h  = csr_read(0x7D5);
    s->uoc_m  = csr_read(0x7D6);
}

static void pmu_diff(const pmu_snap_t *s0, pmu_snap_t *d) {
    d->l0_h   = L0_HITS        - s0->l0_h;
    d->l0_m   = L0_MISSES      - s0->l0_m;
    d->l2_h   = L2_HITS        - s0->l2_h;
    d->l2_m   = L2_MISSES      - s0->l2_m;
    d->l2_wb  = L2_WB_EVICTS   - s0->l2_wb;
    d->l2_w   = L2_WORD_TXNS   - s0->l2_w;
    d->ddr_rd = DDR3_RD_BURSTS - s0->ddr_rd;
    d->ddr_wr = DDR3_WR_BURSTS - s0->ddr_wr;
    d->bpu_p  = csr_read(0x7D9) - s0->bpu_p;
    d->bpu_mp = csr_read(0x7DA) - s0->bpu_mp;
    d->uoc_h  = csr_read(0x7D5) - s0->uoc_h;
    d->uoc_m  = csr_read(0x7D6) - s0->uoc_m;
}

static void emit_cmbench_row(const char *bench, const char *engine,
                             uint32_t l0_en, uint32_t l2_en, uint32_t l2_lat,
                             uint64_t sig, uint64_t exp,
                             uint64_t compile_cyc, uint64_t exec_cyc,
                             uint64_t score_x1000, uint32_t heap_peak,
                             const pmu_snap_t *pm, int ok) {
    con_puts("[CMBENCH_ROW] bench="); con_puts(bench);
    con_puts(" engine="); con_puts(engine);
    con_puts(" l0="); con_put_u64(l0_en);
    con_puts(" l2="); con_put_u64(l2_en);
    con_puts(" l2lat="); con_put_u64(l2_lat);
    con_puts(" sig=0x"); con_put_hex(sig, 16);
    con_puts(" exp=0x"); con_put_hex(exp, 16);
    con_puts(" compile_cyc="); con_put_u64(compile_cyc);
    con_puts(" exec_cyc="); con_put_u64(exec_cyc);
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
    con_puts(" heap_peak="); con_put_u64(heap_peak);
    con_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static uint64_t calc_cm_mhz_x1000(uint64_t exec_cyc) {
    // CoreMark/MHz = (ITERATIONS * 1e6) / exec_cyc; x1000 = 1e9 / exec_cyc (ITERATIONS=1)
    return exec_cyc ? (1000000000ULL / exec_cyc) : 0ULL;
}

static uint64_t calc_dmips_mhz_x1000(uint64_t exec_cyc) {
    // DMIPS/MHz = (200 * 1e6) / (1757 * exec_cyc); x1000 = 200e9 / (1757 * exec_cyc)
    return exec_cyc ? (200000000000ULL / (1757ULL * exec_cyc)) : 0ULL;
}

// ============================================================================
// 3. Full 4-Way CoreMark 1.0 + Dhrystone 2.2 Benchmark Suite (`cmbench`)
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

void run_cmbench_suite(void) {
    uint64_t saved_l0 = L0_CTRL;
    uint32_t l2_lat   = l2_get_lat();
    pmu_snap_t s0, dm;
    int all_ok = 1;

    con_puts("\n====================================================================\n");
    con_puts(" 4-WAY STANDARD BENCHMARKS: COREMARK 1.0 & DHRYSTONE 2.2 (L2_LAT=");
    con_put_u64(l2_lat);
    con_puts(")\n====================================================================\n");

    // ------------------------------------------------------------------------
    // PART A: EEMBC CoreMark 1.0 (ITERATIONS=1, Golden 0xE9F5E7141FD78E3A)
    // ------------------------------------------------------------------------
    // A1. Native RV64IMAC (gcc -O2) L0=ON (2 KiB) + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_coremark_once(&cyc);
        pmu_diff(&s0, &dm);
        int ok = (sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "native_l0_on", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, 0ULL, cyc, calc_cm_mhz_x1000(cyc), 0U, &dm, ok);
    }
    // A2. Native RV64IMAC (gcc -O2) L0=OFF + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(0U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_coremark_once(&cyc);
        pmu_diff(&s0, &dm);
        int ok = (sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "native_l0_off", 0U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, 0ULL, cyc, calc_cm_mhz_x1000(cyc), 0U, &dm, ok);
    }
    // A3. Unmodified Upstream wasm3 (MIT) running frozen coremark_w3c.wasm
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, ccmp = 0, cex = 0;
        uint32_t hp = 0;
        const char *err = "none";
        int rc = wasm3_run_std_bench(g_wasm_coremark_mod, WASM_COREMARK_LEN, "run_coremark",
                                     &sig, &ccmp, &cex, &hp, &err);
        pmu_diff(&s0, &dm);
        int ok = (rc == 0 && sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "wasm3_mit", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, ccmp, cex, calc_cm_mhz_x1000(cex), hp, &dm, ok);
    }
    // A4. Chimera-Nano HW Wasm running the EXACT SAME coremark_w3c.wasm!
    {
        chimera_ensure_pack(PACK_WASM);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cload = 0, cex = 0;
        uint64_t cause = chimera_run_wasm_module(g_wasm_coremark_mod, WASM_COREMARK_LEN,
                                                 DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                                 "run_coremark", 0U, NULL,
                                                 100000000ULL, &sig, &cload, &cex);
        pmu_diff(&s0, &dm);
        int ok = (cause == EXC_CHIM_GUEST_RET && sig == WASM_COREMARK_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "chimera_wasm_hw", 1U, 1U, l2_lat,
                         sig, WASM_COREMARK_GOLDEN, cload, cex, calc_cm_mhz_x1000(cex), 0U, &dm, ok);
    }
    // A5. Chimera-Nano HW ARM Thumb-2 running Cortex-M0 compiled CoreMark 1.0!
    {
        chimera_ensure_pack(PACK_THUMB2);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cex = 0;
        int rc = run_thumb2_std(g_t2_coremark_bin, T2_COREMARK_LEN, &sig, &cex);
        pmu_diff(&s0, &dm);
        int ok = (rc == 0 && sig == T2_GOLDEN_COREMARK);
        if (!ok) all_ok = 0;
        emit_cmbench_row("coremark", "chimera_thumb2_hw", 1U, 1U, l2_lat,
                         sig, T2_GOLDEN_COREMARK, 0ULL, cex, calc_cm_mhz_x1000(cex), 0U, &dm, ok);
    }

    // ------------------------------------------------------------------------
    // PART B: Dhrystone 2.2 (NUMBER_OF_RUNS=200, Golden 0x6B705F33111484FF)
    // ------------------------------------------------------------------------
    // B1. Native RV64IMAC (gcc -O2) L0=ON (2 KiB) + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_dhrystone_once(&cyc);
        pmu_diff(&s0, &dm);
        int ok = (sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "native_l0_on", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, 0ULL, cyc, calc_dmips_mhz_x1000(cyc), 0U, &dm, ok);
    }
    // B2. Native RV64IMAC (gcc -O2) L0=OFF + L2=ON (64 KiB @ l2_lat)
    {
        pmu_clear_and_snap(0U, 1U, l2_lat, &s0);
        uint64_t cyc = 0;
        uint64_t sig = run_native_dhrystone_once(&cyc);
        pmu_diff(&s0, &dm);
        int ok = (sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "native_l0_off", 0U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, 0ULL, cyc, calc_dmips_mhz_x1000(cyc), 0U, &dm, ok);
    }
    // B3. Unmodified Upstream wasm3 (MIT) running frozen dhrystone_w3c.wasm
    {
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, ccmp = 0, cex = 0;
        uint32_t hp = 0;
        const char *err = "none";
        int rc = wasm3_run_std_bench(g_wasm_dhrystone_mod, WASM_DHRYSTONE_LEN, "run_dhrystone",
                                     &sig, &ccmp, &cex, &hp, &err);
        pmu_diff(&s0, &dm);
        int ok = (rc == 0 && sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "wasm3_mit", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, ccmp, cex, calc_dmips_mhz_x1000(cex), hp, &dm, ok);
    }
    // B4. Chimera-Nano HW Wasm running the EXACT SAME dhrystone_w3c.wasm!
    {
        chimera_ensure_pack(PACK_WASM);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cload = 0, cex = 0;
        uint64_t cause = chimera_run_wasm_module(g_wasm_dhrystone_mod, WASM_DHRYSTONE_LEN,
                                                 DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                                 "run_dhrystone", 0U, NULL,
                                                 100000000ULL, &sig, &cload, &cex);
        pmu_diff(&s0, &dm);
        int ok = (cause == EXC_CHIM_GUEST_RET && sig == WASM_DHRYSTONE_GOLDEN);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "chimera_wasm_hw", 1U, 1U, l2_lat,
                         sig, WASM_DHRYSTONE_GOLDEN, cload, cex, calc_dmips_mhz_x1000(cex), 0U, &dm, ok);
    }
    // B5. Chimera-Nano HW ARM Thumb-2 running Cortex-M0 compiled Dhrystone 2.2!
    {
        chimera_ensure_pack(PACK_THUMB2);
        pmu_clear_and_snap(1U, 1U, l2_lat, &s0);
        uint64_t sig = 0, cex = 0;
        int rc = run_thumb2_std(g_t2_dhrystone_bin, T2_DHRYSTONE_LEN, &sig, &cex);
        pmu_diff(&s0, &dm);
        int ok = (rc == 0 && sig == T2_GOLDEN_DHRYSTONE);
        if (!ok) all_ok = 0;
        emit_cmbench_row("dhrystone", "chimera_thumb2_hw", 1U, 1U, l2_lat,
                         sig, T2_GOLDEN_DHRYSTONE, 0ULL, cex, calc_dmips_mhz_x1000(cex), 0U, &dm, ok);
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
