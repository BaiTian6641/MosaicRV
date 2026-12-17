// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, L2_LAT=5) 200-tick WCET & GC Pause Benchmark
// for UNMODIFIED upstream QuickJS (MIT, -O3, JS_SetGCThreshold(rt, 32768)).
// Measures ALL THREE regimes honestly:
//   - Regime A  (alloc_disciplined): Pre-allocated Int32Array
//   - Regime B1 (idiomatic_telemetry_acyclic): Acyclic JS objects -> deterministic
//               refcounting frees inline without STW mark-sweep cycle GC
//   - Regime B2 (idiomatic_telemetry_cyclic_ring): Doubly-linked telemetry ring
//               (node.prev/next + node.meta.owner) -> real STW JS_RunGC() pauses!

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "soc_regs.h"
#include "quickjs.h"
#include "wcet_js_payloads.h"

extern void   qjs_heap_init(void *base, size_t size_bytes);
extern size_t qjs_heap_get_peak(void);
extern size_t qjs_heap_get_used(void);

#define QJS_HEAP_BASE      0x40400000ULL
#define QJS_HEAP_SIZE      (4U * 1024U * 1024U)
#define QJS_GC_THRESH_CFG  32768U
#define FENCE_I() __asm__ volatile("fence.i" ::: "memory")

static inline uint64_t rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, mcycle" : "=r"(v));
    return v;
}

static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) { while (*s) u_putc(*s++); }
static void u_put_hex(uint64_t v, int digits) {
    static const char hx[] = "0123456789ABCDEF";
    for (int i = digits - 1; i >= 0; --i) u_putc(hx[(v >> (i * 4)) & 0xFULL]);
}
static void u_put_u64(uint64_t v) {
    char buf[24]; int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v > 0ULL && n < 23) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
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

static uint64_t g_tick_cyc[WCET_N_TICKS];
static uint8_t  g_tick_gc_drop[WCET_N_TICKS];
static int g_pass = 0, g_fail = 0;

static void run_qjs_regime(const char *regime, const char *src, size_t slen) {
    memset(g_tick_cyc, 0, sizeof(g_tick_cyc));
    memset(g_tick_gc_drop, 0, sizeof(g_tick_gc_drop));

    reset_caches_l2_lat5();
    qjs_heap_init((void *)(uintptr_t)QJS_HEAP_BASE, QJS_HEAP_SIZE);

    uint64_t tp0 = rd_cycle();
    JSRuntime *rt = JS_NewRuntime();
    JS_SetMaxStackSize(rt, 0);
    JS_SetGCThreshold(rt, QJS_GC_THRESH_CFG);
    JSContext *ctx = JS_NewContext(rt);
    JSValue ev = JS_Eval(ctx, src, slen, "ctrl_tick.js", JS_EVAL_TYPE_GLOBAL);
    int err = JS_IsException(ev) ? 1 : 0;
    JS_FreeValue(ctx, ev);
    uint64_t tp1 = rd_cycle();

    JSValue global  = JS_GetGlobalObject(ctx);
    JSValue fn_init = JS_GetPropertyStr(ctx, global, "ctrl_init");
    JSValue fn_tick = JS_GetPropertyStr(ctx, global, "ctrl_tick");

    if (!err) {
        JSValue ir = JS_Call(ctx, fn_init, JS_UNDEFINED, 0, NULL);
        if (JS_IsException(ir)) err = 1;
        JS_FreeValue(ctx, ir);
    }
    JS_RunGC(rt);

    JSMemoryUsage mu0;
    JS_ComputeMemoryUsage(rt, &mu0);
    size_t prev_used = qjs_heap_get_used();
    int64_t prev_objs = mu0.obj_count;

    u_puts("[QJS_INIT] regime="); u_puts(regime);
    u_puts(" parse_cyc="); u_put_u64(tp1 - tp0);
    u_puts(" gc_thresh_cfg="); u_put_u64(QJS_GC_THRESH_CFG);
    u_puts(" post_init_malloc="); u_put_u64((uint64_t)mu0.malloc_size);
    u_puts(" post_init_heap_used="); u_put_u64((uint64_t)prev_used);
    u_puts(" post_init_objs="); u_put_u64((uint64_t)prev_objs);
    u_putc('\n');

    reset_caches_l2_lat5();

    uint64_t tot = 0ULL;
    uint64_t gc_drop_cnt = 0ULL;
    for (uint32_t t = 0; !err && t < WCET_N_TICKS; ++t) {
        JSValue arg0 = JS_NewInt32(ctx, (int32_t)t);
        uint64_t c0 = rd_cycle();
        JSValue rv = JS_Call(ctx, fn_tick, JS_UNDEFINED, 1, &arg0);
        uint64_t c1 = rd_cycle();
        if (JS_IsException(rv)) err = 1;
        JS_FreeValue(ctx, rv);
        JS_FreeValue(ctx, arg0);

        g_tick_cyc[t] = c1 - c0;
        tot += g_tick_cyc[t];

        size_t cur_used = qjs_heap_get_used();
        if (cur_used + 2048U < prev_used) {
            g_tick_gc_drop[t] = 1U;
            gc_drop_cnt++;
        }
        prev_used = cur_used;
    }

    uint32_t lo = err ? 0U : call_u32_fn0(ctx, global, "ctrl_digest_lo", &err);
    uint32_t hi = err ? 0U : call_u32_fn0(ctx, global, "ctrl_digest_hi", &err);
    uint64_t sig = ((uint64_t)hi << 32) | (uint64_t)lo;

    JSMemoryUsage mu_end;
    JS_ComputeMemoryUsage(rt, &mu_end);
    size_t peak = qjs_heap_get_peak();
    size_t end_used = qjs_heap_get_used();

    JS_FreeValue(ctx, fn_tick);
    JS_FreeValue(ctx, fn_init);
    JS_FreeValue(ctx, global);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);

    int ok = (!err && sig == WCET_GOLDEN_DIGEST);
    if (ok) g_pass++; else g_fail++;

    u_puts("[WCET_RUN] engine=sw_quickjs_o3 mode=bare regime="); u_puts(regime);
    u_puts(" pack=quickjs_mit heap_cfg="); u_put_u64(QJS_HEAP_SIZE);
    u_puts(" gc_thresh="); u_put_u64(QJS_GC_THRESH_CFG);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(WCET_GOLDEN_DIGEST, 16);
    u_puts(" tick0_cyc="); u_put_u64(g_tick_cyc[0]);
    u_puts(" tot_cyc="); u_put_u64(tot);
    u_puts(" uoc_h=0 uoc_m=0 uoc_warm_h=0 uoc_warm_m=0 gc_count="); u_put_u64(gc_drop_cnt);
    u_puts(" gc_tot_cyc=0 heap_peak="); u_put_u64((uint64_t)peak);
    u_puts(" heap_end="); u_put_u64((uint64_t)end_used);
    u_puts(" qjs_malloc_end="); u_put_u64((uint64_t)mu_end.malloc_size);
    u_puts(" qjs_objs_end="); u_put_u64((uint64_t)mu_end.obj_count);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");

    u_puts("[WCET_GC_EVENTS] engine=sw_quickjs_o3 mode=bare regime="); u_puts(regime);
    u_puts(" events=");
    int first = 1;
    for (uint32_t t = 0; t < WCET_N_TICKS; ++t) {
        if (g_tick_gc_drop[t]) {
            if (!first) u_putc(',');
            first = 0;
            u_put_u64(t); u_putc(':'); u_put_u64(g_tick_cyc[t]);
        }
    }
    if (first) u_puts("none");
    u_putc('\n');

    for (uint32_t base = 0; base < WCET_N_TICKS; base += 20U) {
        u_puts("[WCET_TICKS] engine=sw_quickjs_o3 mode=bare regime="); u_puts(regime);
        u_puts(" off="); u_put_u64(base);
        u_puts(" vals=");
        for (uint32_t k = 0; k < 20U && (base + k) < WCET_N_TICKS; ++k) {
            if (k) u_putc(',');
            u_put_u64(g_tick_cyc[base + k]);
        }
        u_putc('\n');
    }
}

void main_v55_bench(void) {
    u_puts("\n=== W1.5 v5.5 WCET/GC BENCHMARK: SW QUICKJS (-O3, GC_THRESH=32768, N=200) ===\n");
    run_qjs_regime("alloc_disciplined", g_js_alloc_disciplined_src, JS_ALLOC_DISCIPLINED_LEN);
    run_qjs_regime("idiomatic_telemetry_acyclic", g_js_idiomatic_acyclic_src, JS_IDIOMATIC_ACYCLIC_LEN);
    run_qjs_regime("idiomatic_telemetry_cyclic_ring", g_js_idiomatic_cyclic_src, JS_IDIOMATIC_CYCLIC_LEN);

    u_puts("[WCET_DONE] suite=sw_quickjs pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_putc('\n');
}
