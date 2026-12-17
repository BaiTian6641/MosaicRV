// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, L2_LAT=5) 200-tick WCET & GC Pause Benchmark
// for UNMODIFIED upstream JerryScript (Apache-2.0, -O3, 32 KiB heap).
// Measures BOTH Regime A (alloc_disciplined) and Regime B (idiomatic_telemetry).

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "jerryscript.h"
#include "wcet_js_payloads.h"

#define JERRY_HEAP_BYTES (32U * 1024U)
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

// Minimal Bare-Metal JerryScript Port (Zero POSIX deps)
static uint32_t g_prng_state = 1U;
void srand(unsigned int seed) { g_prng_state = seed ? seed : 1U; }
int rand(void) {
    g_prng_state = g_prng_state * 1103515245U + 12345U;
    return (int)((g_prng_state >> 16) & 0x7FFFU);
}
void jerry_port_init(void) {}
void JERRY_ATTR_NORETURN jerry_port_fatal(jerry_fatal_code_t code) {
    u_puts("[JERRY_FATAL] code="); u_put_u64((uint64_t)code);
    u_puts("\n[WCET_DONE] suite=sw_jerryscript pass=0 fail=99\n");
    while (1) { __asm__ volatile("wfi"); }
}
void jerry_port_log(const char *message_p) { if (message_p) u_puts(message_p); }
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

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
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

static uint64_t g_tick_cyc[WCET_N_TICKS];
static uint32_t g_tick_heap[WCET_N_TICKS];
static uint8_t  g_tick_gc_drop[WCET_N_TICKS];
static int g_pass = 0, g_fail = 0;

static void run_jerry_regime(const char *regime, const char *src, size_t slen) {
    memset(g_tick_cyc, 0, sizeof(g_tick_cyc));
    memset(g_tick_heap, 0, sizeof(g_tick_heap));
    memset(g_tick_gc_drop, 0, sizeof(g_tick_gc_drop));

    reset_caches_l2_lat5();
    jerry_init(JERRY_INIT_EMPTY);

    uint64_t tp0 = rd_cycle();
    jerry_value_t parsed = jerry_parse((const jerry_char_t *)src, slen, NULL);
    int err = jerry_value_is_exception(parsed) ? 1 : 0;
    jerry_value_t eval_res = err ? jerry_undefined() : jerry_run(parsed);
    if (jerry_value_is_exception(eval_res)) err = 1;
    uint64_t tp1 = rd_cycle();
    jerry_value_free(eval_res);
    jerry_value_free(parsed);

    jerry_value_t realm = jerry_current_realm();
    jerry_value_t fn_init = jerry_object_get_sz(realm, "ctrl_init");
    jerry_value_t fn_tick = jerry_object_get_sz(realm, "ctrl_tick");

    if (!err) {
        jerry_value_t ir = jerry_call(fn_init, jerry_undefined(), NULL, 0U);
        if (jerry_value_is_exception(ir)) err = 1;
        jerry_value_free(ir);
    }
    jerry_heap_gc(JERRY_GC_PRESSURE_HIGH);

    jerry_heap_stats_t hs0;
    memset(&hs0, 0, sizeof(hs0));
    jerry_heap_stats(&hs0);
    u_puts("[JERRY_INIT] regime="); u_puts(regime);
    u_puts(" parse_cyc="); u_put_u64(tp1 - tp0);
    u_puts(" heap_sz="); u_put_u64((uint64_t)hs0.size);
    u_puts(" post_init_alloc="); u_put_u64((uint64_t)hs0.allocated_bytes);
    u_putc('\n');

    reset_caches_l2_lat5();

    uint64_t tot = 0ULL;
    uint64_t gc_drop_cnt = 0ULL;
    size_t prev_alloc = hs0.allocated_bytes;

    for (uint32_t t = 0; !err && t < WCET_N_TICKS; ++t) {
        jerry_value_t arg0 = jerry_number((double)t);
        uint64_t c0 = rd_cycle();
        jerry_value_t rv = jerry_call(fn_tick, jerry_undefined(), &arg0, 1U);
        uint64_t c1 = rd_cycle();
        if (jerry_value_is_exception(rv)) err = 1;
        jerry_value_free(rv);
        jerry_value_free(arg0);

        g_tick_cyc[t] = c1 - c0;
        tot += g_tick_cyc[t];

        jerry_heap_stats_t hs;
        memset(&hs, 0, sizeof(hs));
        jerry_heap_stats(&hs);
        g_tick_heap[t] = (uint32_t)hs.allocated_bytes;
        if (hs.allocated_bytes < prev_alloc) {
            g_tick_gc_drop[t] = 1U;
            gc_drop_cnt++;
        }
        prev_alloc = hs.allocated_bytes;
        if (t == 0U || (t % 50U) == 49U) {
            u_puts("[JERRY_PROG] regime="); u_puts(regime);
            u_puts(" t="); u_put_u64(t);
            u_puts(" cyc="); u_put_u64(g_tick_cyc[t]);
            u_puts(" alloc="); u_put_u64((uint64_t)hs.allocated_bytes);
            u_putc('\n');
        }
    }

    uint32_t lo = err ? 0U : call_u32_fn0(realm, "ctrl_digest_lo", &err);
    uint32_t hi = err ? 0U : call_u32_fn0(realm, "ctrl_digest_hi", &err);
    uint64_t sig = ((uint64_t)hi << 32) | (uint64_t)lo;

    jerry_heap_stats_t hs_end;
    memset(&hs_end, 0, sizeof(hs_end));
    jerry_heap_stats(&hs_end);

    jerry_value_free(fn_tick);
    jerry_value_free(fn_init);
    jerry_value_free(realm);
    jerry_cleanup();

    int ok = (!err && sig == WCET_GOLDEN_DIGEST);
    if (ok) g_pass++; else g_fail++;

    u_puts("[WCET_RUN] engine=sw_jerryscript_o3 mode=bare regime="); u_puts(regime);
    u_puts(" pack=jerryscript_32k heap_cfg="); u_put_u64((uint64_t)hs_end.size);
    u_puts(" gc_thresh="); u_put_u64((uint64_t)hs_end.size);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(WCET_GOLDEN_DIGEST, 16);
    u_puts(" tick0_cyc="); u_put_u64(g_tick_cyc[0]);
    u_puts(" tot_cyc="); u_put_u64(tot);
    u_puts(" uoc_h=0 uoc_m=0 uoc_warm_h=0 uoc_warm_m=0 gc_count="); u_put_u64(gc_drop_cnt);
    u_puts(" gc_tot_cyc=0 heap_peak="); u_put_u64((uint64_t)hs_end.peak_allocated_bytes);
    u_puts(" heap_end="); u_put_u64((uint64_t)hs_end.allocated_bytes);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");

    u_puts("[WCET_GC_EVENTS] engine=sw_jerryscript_o3 mode=bare regime="); u_puts(regime);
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
        u_puts("[WCET_TICKS] engine=sw_jerryscript_o3 mode=bare regime="); u_puts(regime);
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
    u_puts("\n=== W1.5 v5.5 WCET/GC BENCHMARK: SW JERRYSCRIPT (-O3, 32 KiB HEAP, N=200) ===\n");
    run_jerry_regime("alloc_disciplined", g_js_alloc_disciplined_src, JS_ALLOC_DISCIPLINED_LEN);
    run_jerry_regime("idiomatic_telemetry", g_js_idiomatic_acyclic_src, JS_IDIOMATIC_ACYCLIC_LEN);

    u_puts("[WCET_DONE] suite=sw_jerryscript pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_putc('\n');
}
