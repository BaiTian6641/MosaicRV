// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, MMU=1, PMP=1, L1D=1, L2_LAT=5) benchmark runner
// for UNMODIFIED upstream QuickJS (MIT, Fabrice Bellard, ES2023 bytecode VM)
// executing bit-exact EEMBC CoreMark 1.0 (0xE9F5E7141FD78E3A) & Dhrystone 2.2 (0x6B705F33111484FF).

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include <string.h>
#include "quickjs.h"
#include "js_payloads.h"

extern void   qjs_heap_init(void *base, size_t size_bytes);
extern size_t qjs_heap_get_peak(void);
extern size_t qjs_heap_get_used(void);
extern size_t qjs_heap_get_bumped(void);

extern uint8_t __text_start[],   __text_end[];
extern uint8_t __rodata_start[], __rodata_end[];
extern uint8_t __data_start[],   __data_end[];
extern uint8_t __bss_start[],    __bss_end[];

#define QJS_HEAP_BASE  0x40400000ULL
#define QJS_HEAP_SIZE  (4U * 1024U * 1024U)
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

static void emit_js_row(const char *bench, const char *phase, uint32_t runs,
                        uint64_t sig, uint64_t exp, uint64_t parse_cyc,
                        uint64_t score_x1000, size_t heap_used, size_t heap_peak,
                        size_t heap_bumped, const pmu_t *dm, int ok) {
    if (ok) g_pass++; else g_fail++;
    uint64_t ipc_x1000 = dm->cyc ? ((dm->instret * 1000ULL) / dm->cyc) : 0ULL;
    u_puts("[V55_JS_ROW] engine=quickjs mode=bare bench="); u_puts(bench);
    u_puts(" phase="); u_puts(phase);
    u_puts(" runs="); u_put_u64(runs);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(exp, 16);
    u_puts(" parse_cyc="); u_put_u64(parse_cyc);
    u_puts(" cyc="); u_put_u64(dm->cyc);
    u_puts(" instret="); u_put_u64(dm->instret);
    u_puts(" ipc_x1000="); u_put_u64(ipc_x1000);
    u_puts(" score_x1000="); u_put_u64(score_x1000);
    u_puts(" heap_alloc="); u_put_u64((uint64_t)heap_used);
    u_puts(" heap_peak="); u_put_u64((uint64_t)heap_peak);
    u_puts(" heap_bumped="); u_put_u64((uint64_t)heap_bumped);
    u_puts(" l0_h="); u_put_u64(dm->l0_h);   u_puts(" l0_m="); u_put_u64(dm->l0_m);
    u_puts(" l1d_h="); u_put_u64(dm->l1d_h); u_puts(" l1d_m="); u_put_u64(dm->l1d_m);
    u_puts(" l1i_h="); u_put_u64(dm->l1i_h); u_puts(" l1i_m="); u_put_u64(dm->l1i_m);
    u_puts(" l2_h="); u_put_u64(dm->l2_h);   u_puts(" l2_m="); u_put_u64(dm->l2_m);
    u_puts(" xip_h="); u_put_u64(dm->xip_h); u_puts(" xip_m="); u_put_u64(dm->xip_m);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static uint32_t call_u32_fn0(JSContext *ctx, JSValue global, const char *name, int *err_out) {
    JSValue fn = JS_GetPropertyStr(ctx, global, name);
    JSValue rv = JS_Call(ctx, fn, JS_UNDEFINED, 0, NULL);
    uint32_t out = 0U;
    if (JS_IsException(rv)) {
        if (err_out) *err_out = 1;
    } else {
        (void)JS_ToUint32(ctx, &out, rv);
    }
    JS_FreeValue(ctx, rv);
    JS_FreeValue(ctx, fn);
    return out;
}

static uint64_t run_qjs_dhry_pass(JSContext *ctx, JSValue global,
                                  JSValue fn_setup, JSValue fn_loop, JSValue fn_verify,
                                  const char *phase, uint32_t runs, uint64_t parse_cyc) {
    JSValue sres = JS_Call(ctx, fn_setup, JS_UNDEFINED, 0, NULL);
    int err = JS_IsException(sres) ? 1 : 0;
    JS_FreeValue(ctx, sres);

    JSValue arg_runs = JS_NewInt32(ctx, (int32_t)runs);
    pmu_t p0, p1, dm;
    snap_pmu(&p0);
    JSValue lres = err ? JS_UNDEFINED : JS_Call(ctx, fn_loop, JS_UNDEFINED, 1, &arg_runs);
    snap_pmu(&p1);
    diff_pmu(&p0, &p1, &dm);
    if (JS_IsException(lres)) err = 1;
    JS_FreeValue(ctx, lres);

    JSValue vargs[2] = { arg_runs, JS_NewInt32(ctx, (runs != 200U) ? 1 : 0) };
    JSValue vres = err ? JS_UNDEFINED : JS_Call(ctx, fn_verify, JS_UNDEFINED, 2, vargs);
    if (JS_IsException(vres)) err = 1;
    JS_FreeValue(ctx, vres);
    JS_FreeValue(ctx, vargs[1]);
    JS_FreeValue(ctx, arg_runs);

    uint32_t hi = err ? 0U : call_u32_fn0(ctx, global, "dhrystone_sig_hi", &err);
    uint32_t lo = err ? 0U : call_u32_fn0(ctx, global, "dhrystone_sig_lo", &err);
    uint64_t sig = ((uint64_t)hi << 32) | (uint64_t)lo;

    int ok = (!err && sig == JS_DHRYSTONE_GOLDEN);
    emit_js_row("dhrystone", phase, runs, sig, JS_DHRYSTONE_GOLDEN,
                parse_cyc, calc_dmips_mhz_x1000(dm.cyc, runs),
                qjs_heap_get_used(), qjs_heap_get_peak(), qjs_heap_get_bumped(), &dm, ok);
    return dm.cyc;
}

static void run_qjs_dhrystone(void) {
    reset_caches_l2_lat5();
    qjs_heap_init((void *)(uintptr_t)QJS_HEAP_BASE, QJS_HEAP_SIZE);

    pmu_t pp0, pp1, dparse;
    snap_pmu(&pp0);
    JSRuntime *rt = JS_NewRuntime();
    JS_SetMaxStackSize(rt, 0);
    JSContext *ctx = JS_NewContext(rt);
    JSValue ev = JS_Eval(ctx, (const char *)g_js_dhrystone_src, JS_DHRYSTONE_LEN,
                         "dhrystone.js", JS_EVAL_TYPE_GLOBAL);
    int parse_err = JS_IsException(ev) ? 1 : 0;
    JS_FreeValue(ctx, ev);
    snap_pmu(&pp1);
    diff_pmu(&pp0, &pp1, &dparse);

    emit_js_row("dhrystone", "cold_parse_eval", 0U, 0ULL, 0ULL, dparse.cyc, 0ULL,
                qjs_heap_get_used(), qjs_heap_get_peak(), qjs_heap_get_bumped(), &dparse, !parse_err);

    if (!parse_err) {
        JSValue global    = JS_GetGlobalObject(ctx);
        JSValue fn_setup  = JS_GetPropertyStr(ctx, global, "dhrystone_setup");
        JSValue fn_loop   = JS_GetPropertyStr(ctx, global, "dhrystone_loop");
        JSValue fn_verify = JS_GetPropertyStr(ctx, global, "dhrystone_verify");

        // Warmup (2 runs)
        {
            JSValue sres = JS_Call(ctx, fn_setup, JS_UNDEFINED, 0, NULL);
            JS_FreeValue(ctx, sres);
            JSValue w = JS_NewInt32(ctx, 2);
            JSValue lres = JS_Call(ctx, fn_loop, JS_UNDEFINED, 1, &w);
            JS_FreeValue(ctx, lres);
            JS_FreeValue(ctx, w);
        }

        uint64_t cyc10 = run_qjs_dhry_pass(ctx, global, fn_setup, fn_loop, fn_verify, "steady_n10", 10U, dparse.cyc);
        (void)run_qjs_dhry_pass(ctx, global, fn_setup, fn_loop, fn_verify, "steady_n20", 20U, dparse.cyc);
        if (cyc10 > 0ULL && cyc10 <= 4000000ULL) {
            (void)run_qjs_dhry_pass(ctx, global, fn_setup, fn_loop, fn_verify, "steady_n50", 50U, dparse.cyc);
        }
        if (cyc10 > 0ULL && cyc10 <= 2500000ULL) {
            (void)run_qjs_dhry_pass(ctx, global, fn_setup, fn_loop, fn_verify, "steady_n200_exact", 200U, dparse.cyc);
        }

        JS_FreeValue(ctx, fn_verify);
        JS_FreeValue(ctx, fn_loop);
        JS_FreeValue(ctx, fn_setup);
        JS_FreeValue(ctx, global);
    }

    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
}

static void run_qjs_coremark(void) {
    reset_caches_l2_lat5();
    qjs_heap_init((void *)(uintptr_t)QJS_HEAP_BASE, QJS_HEAP_SIZE);

    pmu_t pp0, pp1, dparse;
    snap_pmu(&pp0);
    JSRuntime *rt = JS_NewRuntime();
    JS_SetMaxStackSize(rt, 0);
    JSContext *ctx = JS_NewContext(rt);
    JSValue ev = JS_Eval(ctx, (const char *)g_js_coremark_src, JS_COREMARK_LEN,
                         "coremark.js", JS_EVAL_TYPE_GLOBAL);
    int parse_err = JS_IsException(ev) ? 1 : 0;
    JS_FreeValue(ctx, ev);
    snap_pmu(&pp1);
    diff_pmu(&pp0, &pp1, &dparse);

    emit_js_row("coremark", "cold_parse_eval", 1U, 0ULL, 0ULL, dparse.cyc, 0ULL,
                qjs_heap_get_used(), qjs_heap_get_peak(), qjs_heap_get_bumped(), &dparse, !parse_err);

    if (!parse_err) {
        JSValue global   = JS_GetGlobalObject(ctx);
        JSValue fn_setup = JS_GetPropertyStr(ctx, global, "coremark_setup");
        JSValue fn_iter  = JS_GetPropertyStr(ctx, global, "coremark_iterate");
        JSValue arg1     = JS_NewInt32(ctx, 1);

        pmu_t ps0, ps1, dsetup;
        snap_pmu(&ps0);
        JSValue sres = JS_Call(ctx, fn_setup, JS_UNDEFINED, 1, &arg1);
        snap_pmu(&ps1);
        diff_pmu(&ps0, &ps1, &dsetup);
        int serr = JS_IsException(sres) ? 1 : 0;
        JS_FreeValue(ctx, sres);

        pmu_t p0, p1, dm;
        snap_pmu(&p0);
        JSValue ires = serr ? JS_UNDEFINED : JS_Call(ctx, fn_iter, JS_UNDEFINED, 0, NULL);
        snap_pmu(&p1);
        diff_pmu(&p0, &p1, &dm);
        int ierr = (serr || JS_IsException(ires)) ? 1 : 0;
        JS_FreeValue(ctx, ires);

        int verr = ierr;
        uint32_t hi = ierr ? 0U : call_u32_fn0(ctx, global, "coremark_sig_hi", &verr);
        uint32_t lo = ierr ? 0U : call_u32_fn0(ctx, global, "coremark_sig_lo", &verr);
        uint64_t sig = ((uint64_t)hi << 32) | (uint64_t)lo;

        int ok = (!verr && sig == JS_COREMARK_GOLDEN);
        u_puts("[QJS_CM_SETUP] setup_cyc="); u_put_u64(dsetup.cyc); u_puts("\n");
        emit_js_row("coremark", "steady_iterate_1", 1U, sig, JS_COREMARK_GOLDEN,
                    dparse.cyc, calc_cm_mhz_x1000(dm.cyc, 1U),
                    qjs_heap_get_used(), qjs_heap_get_peak(), qjs_heap_get_bumped(), &dm, ok);

        JS_FreeValue(ctx, arg1);
        JS_FreeValue(ctx, fn_iter);
        JS_FreeValue(ctx, fn_setup);
        JS_FreeValue(ctx, global);
    }

    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
}

void main_v55_bench(void) {
    uint64_t cfg = SOC_MEM_CFG;
    u_puts("\n=== W1.5 v5.5 1024-UOC UNMODIFIED QUICKJS (-O3 RV64IMACB+Zicond) BENCHMARK ===\n");
    u_puts("[JS_CFG] engine=quickjs mmu="); u_put_u64(cfg & 1ULL);
    u_puts(" pmp="); u_put_u64((cfg >> 1) & 1ULL);
    u_puts(" l1d="); u_put_u64((cfg >> 2) & 1ULL);
    u_puts(" l2_lat=5 uoc_entries=1024");
    u_puts(" text=");   u_put_u64((uint64_t)(__text_end   - __text_start));
    u_puts(" rodata="); u_put_u64((uint64_t)(__rodata_end - __rodata_start));
    u_puts(" data=");   u_put_u64((uint64_t)(__data_end   - __data_start));
    u_puts(" bss=");    u_put_u64((uint64_t)(__bss_end    - __bss_start));
    u_puts("\n");

    run_qjs_dhrystone();
    run_qjs_coremark();

    u_puts("[V55_JS_BENCH_DONE] engine=quickjs pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_puts("\n");
}
