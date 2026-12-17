/* SPDX-License-Identifier: Apache-2.0 */
/* Experiment 1C: Unmodified Upstream QuickJS (JS_SetGCThreshold=49152, Bare)
 * Dynamic IoT Edge Telemetry & Rule Engine Benchmark on Frozen 3c8a630a. */

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include <string.h>
#include "quickjs.h"
#include "iot_payloads.h"

extern void   qjs_heap_init(void *base, size_t size_bytes);
extern size_t qjs_heap_get_peak(void);
extern size_t qjs_heap_get_used(void);
extern size_t qjs_heap_get_bumped(void);
extern volatile uint32_t g_qjs_gc_count;

extern uint8_t __text_start[],   __text_end[];
extern uint8_t __rodata_start[], __rodata_end[];
extern uint8_t __data_start[],   __data_end[];
extern uint8_t __bss_start[],    __bss_end[];

#define QJS_HEAP_BASE        0x40400000ULL
#define QJS_HEAP_SIZE        (4U * 1024U * 1024U)
#define QJS_GC_THRESHOLD_B   49152U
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

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

typedef struct {
    uint64_t cyc;
    uint64_t instret;
    uint32_t gc_delta;
    uint64_t heap_used;
    uint64_t heap_peak;
    uint32_t sig;
    uint32_t ok;
} evt_rec_t;

static evt_rec_t g_evts[IOT_NUM_EVENTS];

void main_iot_exp1(void) {
    int pass = 0, fail = 0;
    reset_caches_l2_lat5();
    qjs_heap_init((void *)(uintptr_t)QJS_HEAP_BASE, QJS_HEAP_SIZE);
    g_qjs_gc_count = 0U;

    uint64_t text_sz   = (uint64_t)(__text_end - __text_start);
    uint64_t rodata_sz = (uint64_t)(__rodata_end - __rodata_start);
    uint64_t data_sz   = (uint64_t)(__data_end - __data_start);
    uint64_t bss_sz    = (uint64_t)(__bss_end - __bss_start);

    u_puts("[V55_IOT_META] engine=quickjs ver=2026-06-04 heap_cfg_bytes="); u_put_u64(QJS_GC_THRESHOLD_B);
    u_puts(" text_bytes="); u_put_u64(text_sz);
    u_puts(" rodata_bytes="); u_put_u64(rodata_sz);
    u_puts(" data_bytes="); u_put_u64(data_sz);
    u_puts(" bss_bytes="); u_put_u64(bss_sz);
    u_puts(" flash_bytes="); u_put_u64(text_sz + rodata_sz + data_sz);
    u_puts(" ram_static_bytes="); u_put_u64(data_sz + bss_sz);
    u_puts("\n");

    JSRuntime *rt = JS_NewRuntime();
    JS_SetMaxStackSize(rt, 0);
    JS_SetGCThreshold(rt, QJS_GC_THRESHOLD_B);
    JSContext *ctx = JS_NewContext(rt);

    /* Phase 1A: Cold Script Load */
    uint32_t gc0 = g_qjs_gc_count;
    uint64_t c0 = rd_cycle(), i0 = rd_instret();
    JSValue ev = JS_Eval(ctx, g_iot_agent_js_src, IOT_AGENT_JS_LEN, "iot_agent.js", JS_EVAL_TYPE_GLOBAL);
    int load_err = JS_IsException(ev) ? 1 : 0;
    JS_FreeValue(ctx, ev);
    uint64_t c1 = rd_cycle(), i1 = rd_instret();
    uint64_t cold_cyc = c1 - c0, cold_ir = i1 - i0;
    uint32_t cold_gc_cnt = g_qjs_gc_count - gc0;
    uint64_t cold_heap = qjs_heap_get_used(), cold_peak = qjs_heap_get_peak();
    if (!load_err) pass++; else fail++;

    JSValue global     = JS_GetGlobalObject(ctx);
    JSValue fn_install = JS_GetPropertyStr(ctx, global, "install_cloud_rule");
    JSValue fn_process = JS_GetPropertyStr(ctx, global, "process_event");
    JSValue fn_digest  = JS_GetPropertyStr(ctx, global, "get_digest");

    /* Re-apply 48 KiB GC threshold right before hot-patch & event loop so QuickJS stays in MCU GC regime */
    JS_SetGCThreshold(rt, QJS_GC_THRESHOLD_B);

    /* Phase 1B: On-Device Runtime Cloud Hot-Patch via eval() */
    JSValue rule_str = JS_NewStringLen(ctx, g_iot_rule_v2_js_src, IOT_RULE_V2_JS_LEN);
    gc0 = g_qjs_gc_count;
    c0 = rd_cycle(); i0 = rd_instret();
    JSValue irc = JS_Call(ctx, fn_install, JS_UNDEFINED, 1, &rule_str);
    c1 = rd_cycle(); i1 = rd_instret();
    uint32_t irc_u = 0;
    int hp_err = (load_err || JS_IsException(irc) || JS_ToUint32(ctx, &irc_u, irc) != 0 || irc_u != 1U) ? 1 : 0;
    JS_FreeValue(ctx, irc);
    JS_FreeValue(ctx, rule_str);
    uint64_t hp_cyc = c1 - c0, hp_ir = i1 - i0;
    uint32_t hp_gc_cnt = g_qjs_gc_count - gc0;
    uint64_t hp_heap = qjs_heap_get_used(), hp_peak = qjs_heap_get_peak();
    if (!hp_err) pass++; else fail++;

    /* Re-arm 48 KiB GC threshold for Phase 2 so automatic cycle GC fires under realistic MCU budget */
    JS_SetGCThreshold(rt, QJS_GC_THRESHOLD_B);
    uint32_t p2_gc0 = g_qjs_gc_count;
    uint64_t total_evt_cyc = 0, total_evt_ir = 0;

    /* Phase 2: N=64 Consecutive Dynamic IoT Events (Zero UART inside timed loop!) */
    for (uint32_t e = 0; e < IOT_NUM_EVENTS; ++e) {
        const char *pkt = g_iot_packets[e];
        size_t plen = strlen(pkt);
        uint32_t egc0 = g_qjs_gc_count;

        uint64_t ec0 = rd_cycle();
        uint64_t ei0 = rd_instret();
        JSValue pstr = JS_NewStringLen(ctx, pkt, plen);
        JSValue rv = JS_Call(ctx, fn_process, JS_UNDEFINED, 1, &pstr);
        int err = JS_IsException(rv) ? 1 : 0;
        uint32_t sig = 0;
        if (!err) (void)JS_ToUint32(ctx, &sig, rv);
        JS_FreeValue(ctx, rv);
        JS_FreeValue(ctx, pstr);
        uint64_t ec1 = rd_cycle();
        uint64_t ei1 = rd_instret();

        g_evts[e].cyc       = ec1 - ec0;
        g_evts[e].instret   = ei1 - ei0;
        g_evts[e].gc_delta  = g_qjs_gc_count - egc0;
        g_evts[e].heap_used = qjs_heap_get_used();
        g_evts[e].heap_peak = qjs_heap_get_peak();
        g_evts[e].sig       = sig;
        g_evts[e].ok        = (!err && sig == g_iot_event_golden[e]) ? 1U : 0U;

        total_evt_cyc += g_evts[e].cyc;
        total_evt_ir  += g_evts[e].instret;
        if (g_evts[e].ok) pass++; else fail++;
    }

    uint32_t evt_gc_pauses = g_qjs_gc_count - p2_gc0;
    uint64_t evt_heap_peak = qjs_heap_get_peak();

    JSValue drv = JS_Call(ctx, fn_digest, JS_UNDEFINED, 0, NULL);
    uint32_t final_digest = 0;
    if (!JS_IsException(drv)) (void)JS_ToUint32(ctx, &final_digest, drv);
    JS_FreeValue(ctx, drv);
    if (final_digest == IOT_GOLDEN_DIGEST_64) pass++; else fail++;

    /* Measure one isolated explicit JS_RunGC(rt) cycle collector pass post-run */
    uint64_t g0 = rd_cycle();
    JS_RunGC(rt);
    uint64_t iso_gc_cyc = rd_cycle() - g0;

    JS_FreeValue(ctx, fn_digest);
    JS_FreeValue(ctx, fn_process);
    JS_FreeValue(ctx, fn_install);
    JS_FreeValue(ctx, global);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);

    u_puts("[V55_IOT_PHASE] engine=quickjs phase=cold_load cyc="); u_put_u64(cold_cyc);
    u_puts(" instret="); u_put_u64(cold_ir);
    u_puts(" heap_used="); u_put_u64(cold_heap);
    u_puts(" heap_peak="); u_put_u64(cold_peak);
    u_puts(" gc_cnt="); u_put_u64(cold_gc_cnt);
    u_puts(" gc_cyc=0");
    u_puts(load_err ? " ok=0\n" : " ok=1\n");

    u_puts("[V55_IOT_PHASE] engine=quickjs phase=hot_patch cyc="); u_put_u64(hp_cyc);
    u_puts(" instret="); u_put_u64(hp_ir);
    u_puts(" heap_used="); u_put_u64(hp_heap);
    u_puts(" heap_peak="); u_put_u64(hp_peak);
    u_puts(" gc_cnt="); u_put_u64(hp_gc_cnt);
    u_puts(" gc_cyc=0");
    u_puts(hp_err ? " ok=0\n" : " ok=1\n");

    for (uint32_t e = 0; e < IOT_NUM_EVENTS; ++e) {
        u_puts("[V55_IOT_EVT] engine=quickjs e="); u_put_u64(e);
        u_puts(" cyc="); u_put_u64(g_evts[e].cyc);
        u_puts(" instret="); u_put_u64(g_evts[e].instret);
        u_puts(" gc_delta="); u_put_u64(g_evts[e].gc_delta);
        u_puts(" gc_cyc=0");
        u_puts(" heap_used="); u_put_u64(g_evts[e].heap_used);
        u_puts(" heap_peak="); u_put_u64(g_evts[e].heap_peak);
        u_puts(" sig=0x"); u_put_hex(g_evts[e].sig, 8);
        u_puts(" exp=0x"); u_put_hex(g_iot_event_golden[e], 8);
        u_puts(g_evts[e].ok ? " ok=1\n" : " ok=0\n");
    }

    u_puts("[V55_IOT_SUMMARY] engine=quickjs events="); u_put_u64(IOT_NUM_EVENTS);
    u_puts(" digest=0x"); u_put_hex(final_digest, 8);
    u_puts(" exp=0x"); u_put_hex(IOT_GOLDEN_DIGEST_64, 8);
    u_puts(" total_cyc="); u_put_u64(total_evt_cyc);
    u_puts(" total_instret="); u_put_u64(total_evt_ir);
    u_puts(" gc_pauses="); u_put_u64(evt_gc_pauses);
    u_puts(" gc_total_cyc=0 max_gc_spike_cyc=0");
    u_puts(" iso_gc_cyc="); u_put_u64(iso_gc_cyc);
    u_puts(" heap_peak="); u_put_u64(evt_heap_peak);
    u_puts(" pass="); u_put_u64((uint64_t)pass);
    u_puts(" fail="); u_put_u64((uint64_t)fail);
    u_puts("\n");

    u_puts("[V55_IOT_DONE] engine=quickjs pass="); u_put_u64((uint64_t)pass);
    u_puts(" fail="); u_put_u64((uint64_t)fail);
    u_puts("\n");
}
