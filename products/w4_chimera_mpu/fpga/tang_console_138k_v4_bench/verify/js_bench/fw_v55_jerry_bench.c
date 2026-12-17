// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, MMU=1, PMP=1, L1D=1, L2_LAT=5) benchmark runner
// for UNMODIFIED upstream JerryScript (Apache-2.0, IoT MCU JS Engine)
// executing bit-exact EEMBC CoreMark 1.0 (0xE9F5E7141FD78E3A) & Dhrystone 2.2 (0x6B705F33111484FF).

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "jerryscript.h"
#include "js_payloads.h"

extern uint8_t __text_start[],   __text_end[];
extern uint8_t __rodata_start[], __rodata_end[];
extern uint8_t __data_start[],   __data_end[];
extern uint8_t __bss_start[],    __bss_end[];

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

// ============================================================================
// Minimal Bare-Metal JerryScript Port + Deterministic PRNG (Zero POSIX deps)
// ============================================================================
static uint32_t g_prng_state = 1U;
void srand(unsigned int seed) { g_prng_state = seed ? seed : 1U; }
int rand(void) {
    g_prng_state = g_prng_state * 1103515245U + 12345U;
    return (int)((g_prng_state >> 16) & 0x7FFFU);
}

void jerry_port_init(void) {}
void JERRY_ATTR_NORETURN jerry_port_fatal(jerry_fatal_code_t code) {
    u_puts("[JERRY_FATAL] code=");
    u_put_u64((uint64_t)code);
    u_puts("\n[V55_JS_BENCH_DONE] engine=jerryscript pass=0 fail=99\n");
    while (1) { __asm__ volatile("wfi"); }
}
void jerry_port_log(const char *message_p) {
    if (message_p) u_puts(message_p);
}
double jerry_port_current_time(void) { return 0.0; }
int32_t jerry_port_local_tza(double unix_ms) { (void)unix_ms; return 0; }
jerry_char_t *jerry_port_path_normalize(const jerry_char_t *path_p, jerry_size_t path_size) {
    (void)path_p; (void)path_size; return NULL;
}
void jerry_port_path_free(jerry_char_t *path_p) { (void)path_p; }
jerry_size_t jerry_port_path_base(const jerry_char_t *path_p) { (void)path_p; return 0; }
jerry_char_t *jerry_port_source_read(const char *file_name_p, jerry_size_t *out_size_p) {
    (void)file_name_p; if (out_size_p) *out_size_p = 0; return NULL;
}
void jerry_port_source_free(jerry_char_t *buffer_p) { (void)buffer_p; }

// ============================================================================
// PMU Helpers
// ============================================================================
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

static void emit_js_row(const char *bench, const char *phase, uint32_t runs,
                        uint64_t sig, uint64_t exp, uint64_t parse_cyc,
                        uint64_t score_x1000, const jerry_heap_stats_t *hs,
                        const pmu_t *dm, int ok) {
    if (ok) g_pass++; else g_fail++;
    uint64_t ipc_x1000 = dm->cyc ? ((dm->instret * 1000ULL) / dm->cyc) : 0ULL;
    u_puts("[V55_JS_ROW] engine=jerryscript mode=bare bench="); u_puts(bench);
    u_puts(" phase="); u_puts(phase);
    u_puts(" runs="); u_put_u64(runs);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(exp, 16);
    u_puts(" parse_cyc="); u_put_u64(parse_cyc);
    u_puts(" cyc="); u_put_u64(dm->cyc);
    u_puts(" instret="); u_put_u64(dm->instret);
    u_puts(" ipc_x1000="); u_put_u64(ipc_x1000);
    u_puts(" score_x1000="); u_put_u64(score_x1000);
    u_puts(" heap_sz="); u_put_u64((uint64_t)hs->size);
    u_puts(" heap_alloc="); u_put_u64((uint64_t)hs->allocated_bytes);
    u_puts(" heap_peak="); u_put_u64((uint64_t)hs->peak_allocated_bytes);
    u_puts(" l0_h="); u_put_u64(dm->l0_h);   u_puts(" l0_m="); u_put_u64(dm->l0_m);
    u_puts(" l1d_h="); u_put_u64(dm->l1d_h); u_puts(" l1d_m="); u_put_u64(dm->l1d_m);
    u_puts(" l1i_h="); u_put_u64(dm->l1i_h); u_puts(" l1i_m="); u_put_u64(dm->l1i_m);
    u_puts(" l2_h="); u_put_u64(dm->l2_h);   u_puts(" l2_m="); u_put_u64(dm->l2_m);
    u_puts(" xip_h="); u_put_u64(dm->xip_h); u_puts(" xip_m="); u_put_u64(dm->xip_m);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static uint32_t call_u32_fn0(jerry_value_t realm, const char *name, int *err_out) {
    jerry_value_t fn = jerry_object_get_sz(realm, name);
    jerry_value_t rv = jerry_call(fn, jerry_undefined(), NULL, 0U);
    uint32_t out = 0U;
    if (jerry_value_is_exception(rv)) {
        if (err_out) *err_out = 1;
    } else {
        out = jerry_value_as_uint32(rv);
    }
    jerry_value_free(rv);
    jerry_value_free(fn);
    return out;
}

static void run_jerry_coremark(void) {
    reset_caches_l2_lat5();
    jerry_init(JERRY_INIT_EMPTY);

    pmu_t pp0, pp1, dparse;
    snap_pmu(&pp0);
    jerry_value_t parsed = jerry_parse(g_js_coremark_src, JS_COREMARK_LEN, NULL);
    int parse_err = jerry_value_is_exception(parsed) ? 1 : 0;
    jerry_value_t eval_res = parse_err ? jerry_undefined() : jerry_run(parsed);
    if (jerry_value_is_exception(eval_res)) parse_err = 1;
    snap_pmu(&pp1);
    diff_pmu(&pp0, &pp1, &dparse);
    jerry_value_free(eval_res);
    jerry_value_free(parsed);

    jerry_value_t realm = jerry_current_realm();
    jerry_heap_stats_t hs;
    memset(&hs, 0, sizeof(hs));
    jerry_heap_stats(&hs);
    emit_js_row("coremark", "cold_parse_eval", 1U, 0ULL, 0ULL, dparse.cyc, 0ULL, &hs, &dparse, !parse_err);

    if (!parse_err) {
        jerry_value_t fn_setup = jerry_object_get_sz(realm, "coremark_setup");
        jerry_value_t fn_iter  = jerry_object_get_sz(realm, "coremark_iterate");
        jerry_value_t arg1     = jerry_number(1.0);

        pmu_t ps0, ps1, dsetup;
        snap_pmu(&ps0);
        jerry_value_t sres = jerry_call(fn_setup, jerry_undefined(), &arg1, 1U);
        snap_pmu(&ps1);
        diff_pmu(&ps0, &ps1, &dsetup);
        int serr = jerry_value_is_exception(sres) ? 1 : 0;
        jerry_value_free(sres);

        // Steady-state timed CoreMark 1.0 iterate(1)
        pmu_t p0, p1, dm;
        snap_pmu(&p0);
        jerry_value_t ires = serr ? jerry_undefined() : jerry_call(fn_iter, jerry_undefined(), NULL, 0U);
        snap_pmu(&p1);
        diff_pmu(&p0, &p1, &dm);
        int ierr = (serr || jerry_value_is_exception(ires)) ? 1 : 0;
        jerry_value_free(ires);

        int verr = ierr;
        uint32_t hi = ierr ? 0U : call_u32_fn0(realm, "coremark_sig_hi", &verr);
        uint32_t lo = ierr ? 0U : call_u32_fn0(realm, "coremark_sig_lo", &verr);
        uint64_t sig = ((uint64_t)hi << 32) | (uint64_t)lo;

        memset(&hs, 0, sizeof(hs));
        jerry_heap_stats(&hs);
        int ok = (!verr && sig == JS_COREMARK_GOLDEN);
        u_puts("[JERRY_CM_SETUP] setup_cyc="); u_put_u64(dsetup.cyc); u_puts("\n");
        emit_js_row("coremark", "steady_iterate_1", 1U, sig, JS_COREMARK_GOLDEN,
                    dparse.cyc, calc_cm_mhz_x1000(dm.cyc, 1U), &hs, &dm, ok);

        jerry_value_free(arg1);
        jerry_value_free(fn_iter);
        jerry_value_free(fn_setup);
    }

    jerry_value_free(realm);
    jerry_cleanup();
}

static uint64_t run_jerry_dhry_pass(jerry_value_t realm,
                                    jerry_value_t fn_setup,
                                    jerry_value_t fn_loop,
                                    jerry_value_t fn_verify,
                                    const char *phase,
                                    uint32_t runs,
                                    uint64_t parse_cyc) {
    jerry_value_t sres = jerry_call(fn_setup, jerry_undefined(), NULL, 0U);
    int err = jerry_value_is_exception(sres) ? 1 : 0;
    jerry_value_free(sres);

    jerry_value_t arg_runs = jerry_number((double)runs);
    pmu_t p0, p1, dm;
    snap_pmu(&p0);
    jerry_value_t lres = err ? jerry_undefined() : jerry_call(fn_loop, jerry_undefined(), &arg_runs, 1U);
    snap_pmu(&p1);
    diff_pmu(&p0, &p1, &dm);
    if (jerry_value_is_exception(lres)) err = 1;
    jerry_value_free(lres);

    jerry_value_t vargs[2] = { arg_runs, jerry_boolean(runs != 200U) };
    jerry_value_t vres = err ? jerry_undefined() : jerry_call(fn_verify, jerry_undefined(), vargs, 2U);
    if (jerry_value_is_exception(vres)) err = 1;
    jerry_value_free(vres);
    jerry_value_free(vargs[1]);
    jerry_value_free(arg_runs);

    uint32_t hi = err ? 0U : call_u32_fn0(realm, "dhrystone_sig_hi", &err);
    uint32_t lo = err ? 0U : call_u32_fn0(realm, "dhrystone_sig_lo", &err);
    uint64_t sig = ((uint64_t)hi << 32) | (uint64_t)lo;

    jerry_heap_stats_t hs;
    memset(&hs, 0, sizeof(hs));
    jerry_heap_stats(&hs);
    int ok = (!err && sig == JS_DHRYSTONE_GOLDEN);
    emit_js_row("dhrystone", phase, runs, sig, JS_DHRYSTONE_GOLDEN,
                parse_cyc, calc_dmips_mhz_x1000(dm.cyc, runs), &hs, &dm, ok);
    return dm.cyc;
}

static void run_jerry_dhrystone(void) {
    reset_caches_l2_lat5();
    jerry_init(JERRY_INIT_EMPTY);

    pmu_t pp0, pp1, dparse;
    snap_pmu(&pp0);
    jerry_value_t parsed = jerry_parse(g_js_dhrystone_src, JS_DHRYSTONE_LEN, NULL);
    int parse_err = jerry_value_is_exception(parsed) ? 1 : 0;
    jerry_value_t eval_res = parse_err ? jerry_undefined() : jerry_run(parsed);
    if (jerry_value_is_exception(eval_res)) parse_err = 1;
    snap_pmu(&pp1);
    diff_pmu(&pp0, &pp1, &dparse);
    jerry_value_free(eval_res);
    jerry_value_free(parsed);

    jerry_value_t realm = jerry_current_realm();
    jerry_heap_stats_t hs;
    memset(&hs, 0, sizeof(hs));
    jerry_heap_stats(&hs);
    emit_js_row("dhrystone", "cold_parse_eval", 0U, 0ULL, 0ULL, dparse.cyc, 0ULL, &hs, &dparse, !parse_err);

    if (!parse_err) {
        jerry_value_t fn_setup  = jerry_object_get_sz(realm, "dhrystone_setup");
        jerry_value_t fn_loop   = jerry_object_get_sz(realm, "dhrystone_loop");
        jerry_value_t fn_verify = jerry_object_get_sz(realm, "dhrystone_verify");

        // Short untimed warmup (2 runs) to warm L1I / XIP$ / L0 / L1D / L2
        {
            jerry_value_t sres = jerry_call(fn_setup, jerry_undefined(), NULL, 0U);
            jerry_value_free(sres);
            jerry_value_t w = jerry_number(2.0);
            jerry_value_t lres = jerry_call(fn_loop, jerry_undefined(), &w, 1U);
            jerry_value_free(lres);
            jerry_value_free(w);
        }

        uint64_t cyc10 = run_jerry_dhry_pass(realm, fn_setup, fn_loop, fn_verify, "steady_n10", 10U, dparse.cyc);
        (void)run_jerry_dhry_pass(realm, fn_setup, fn_loop, fn_verify, "steady_n20", 20U, dparse.cyc);
        if (cyc10 > 0ULL && cyc10 <= 4000000ULL) {
            (void)run_jerry_dhry_pass(realm, fn_setup, fn_loop, fn_verify, "steady_n50", 50U, dparse.cyc);
        }
        if (cyc10 > 0ULL && cyc10 <= 2500000ULL) {
            (void)run_jerry_dhry_pass(realm, fn_setup, fn_loop, fn_verify, "steady_n200_exact", 200U, dparse.cyc);
        }

        jerry_value_free(fn_verify);
        jerry_value_free(fn_loop);
        jerry_value_free(fn_setup);
    }

    jerry_value_free(realm);
    jerry_cleanup();
}

void main_v55_bench(void) {
    uint64_t cfg = SOC_MEM_CFG;
    u_puts("\n=== W1.5 v5.5 1024-UOC UNMODIFIED JERRYSCRIPT (-O3 RV64IMACB+Zicond) BENCHMARK ===\n");
    u_puts("[JS_CFG] engine=jerryscript mmu="); u_put_u64(cfg & 1ULL);
    u_puts(" pmp="); u_put_u64((cfg >> 1) & 1ULL);
    u_puts(" l1d="); u_put_u64((cfg >> 2) & 1ULL);
    u_puts(" l2_lat=5 uoc_entries=1024");
    u_puts(" text=");   u_put_u64((uint64_t)(__text_end   - __text_start));
    u_puts(" rodata="); u_put_u64((uint64_t)(__rodata_end - __rodata_start));
    u_puts(" data=");   u_put_u64((uint64_t)(__data_end   - __data_start));
    u_puts(" bss=");    u_put_u64((uint64_t)(__bss_end    - __bss_start));
    u_puts("\n");

    run_jerry_dhrystone();
    run_jerry_coremark();

    u_puts("[V55_JS_BENCH_DONE] engine=jerryscript pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
