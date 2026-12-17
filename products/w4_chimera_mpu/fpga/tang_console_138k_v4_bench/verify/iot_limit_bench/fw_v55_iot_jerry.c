/* SPDX-License-Identifier: Apache-2.0 */
/* Experiment 1B: Unmodified Upstream JerryScript (48 KiB Heap, Bare)
 * Dynamic IoT Edge Telemetry & Rule Engine Benchmark on Frozen 3c8a630a. */

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include "soc_regs.h"
#include "bare_include/string.h"
#include "jerryscript.h"
#include "iot_payloads.h"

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

/* Minimal Bare-Metal JerryScript Port */
static uint32_t g_prng_state = 1U;
void srand(unsigned int seed) { g_prng_state = seed ? seed : 1U; }
int rand(void) {
    g_prng_state = g_prng_state * 1103515245U + 12345U;
    return (int)((g_prng_state >> 16) & 0x7FFFU);
}
void jerry_port_init(void) {}
void JERRY_ATTR_NORETURN jerry_port_fatal(jerry_fatal_code_t code) {
    u_puts("[JERRY_FATAL] code="); u_put_u64((uint64_t)code);
    u_puts("\n[V55_IOT_DONE] engine=jerryscript pass=0 fail=99\n");
    while (1) { __asm__ volatile("wfi"); }
}
void jerry_port_log(const char *message_p) { if (message_p) u_puts(message_p); }
double jerry_port_current_time(void) { return 0.0; }
int32_t jerry_port_local_tza(double unix_ms) { (void)unix_ms; return 0; }
jerry_char_t *jerry_port_path_normalize(const jerry_char_t *p, jerry_size_t sz) { (void)p; (void)sz; return NULL; }
void jerry_port_path_free(jerry_char_t *p) { (void)p; }
jerry_size_t jerry_port_path_base(const jerry_char_t *p) { (void)p; return 0; }
jerry_char_t *jerry_port_source_read(const char *f, jerry_size_t *out) { (void)f; if (out) *out = 0; return NULL; }
void jerry_port_source_free(jerry_char_t *b) { (void)b; }

static void reset_caches_l2_lat5(void) {
    l2_set_cfg(1U, 5U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    FENCE_I();
    for (volatile int d = 0; d < 24; ++d) {}
}

typedef struct {
    uint64_t cyc;
    uint64_t instret;
    uint32_t gc_detected;
    uint64_t heap_used;
    uint64_t heap_peak;
    uint32_t sig;
    uint32_t ok;
} evt_rec_t;

static evt_rec_t g_evts[IOT_NUM_EVENTS];

void main_iot_exp1(void) {
    int pass = 0, fail = 0;
    reset_caches_l2_lat5();

    jerry_init(JERRY_INIT_EMPTY);
    jerry_heap_stats_t hs;
    memset(&hs, 0, sizeof(hs));
    jerry_heap_stats(&hs);

    uint64_t text_sz   = (uint64_t)(__text_end - __text_start);
    uint64_t rodata_sz = (uint64_t)(__rodata_end - __rodata_start);
    uint64_t data_sz   = (uint64_t)(__data_end - __data_start);
    uint64_t bss_sz    = (uint64_t)(__bss_end - __bss_start);

    u_puts("[V55_IOT_META] engine=jerryscript ver=3.0.0 heap_cfg_bytes="); u_put_u64((uint64_t)hs.size);
    u_puts(" text_bytes="); u_put_u64(text_sz);
    u_puts(" rodata_bytes="); u_put_u64(rodata_sz);
    u_puts(" data_bytes="); u_put_u64(data_sz);
    u_puts(" bss_bytes="); u_put_u64(bss_sz);
    u_puts(" flash_bytes="); u_put_u64(text_sz + rodata_sz + data_sz);
    u_puts(" ram_static_bytes="); u_put_u64(data_sz + bss_sz);
    u_puts("\n");

    /* Phase 1A: Cold Script Load */
    uint64_t c0 = rd_cycle(), i0 = rd_instret();
    jerry_value_t parsed = jerry_parse((const jerry_char_t *)g_iot_agent_js_src, IOT_AGENT_JS_LEN, NULL);
    int load_err = jerry_value_is_exception(parsed) ? 1 : 0;
    jerry_value_t eval_res = load_err ? jerry_undefined() : jerry_run(parsed);
    if (jerry_value_is_exception(eval_res)) load_err = 1;
    uint64_t c1 = rd_cycle(), i1 = rd_instret();
    jerry_value_free(eval_res);
    jerry_value_free(parsed);
    jerry_heap_stats(&hs);
    uint64_t cold_cyc = c1 - c0, cold_ir = i1 - i0;
    uint64_t cold_heap = hs.allocated_bytes, cold_peak = hs.peak_allocated_bytes;
    if (!load_err) pass++; else fail++;

    jerry_value_t realm = jerry_current_realm();
    jerry_value_t fn_install = jerry_object_get_sz(realm, "install_cloud_rule");
    jerry_value_t fn_process = jerry_object_get_sz(realm, "process_event");
    jerry_value_t fn_digest  = jerry_object_get_sz(realm, "get_digest");

    /* Phase 1B: On-Device Runtime Cloud Hot-Patch via eval() */
    jerry_value_t rule_str = jerry_string_sz(g_iot_rule_v2_js_src);
    c0 = rd_cycle(); i0 = rd_instret();
    jerry_value_t irc = jerry_call(fn_install, jerry_undefined(), &rule_str, 1U);
    c1 = rd_cycle(); i1 = rd_instret();
    int hp_err = (load_err || jerry_value_is_exception(irc) || jerry_value_as_uint32(irc) != 1U) ? 1 : 0;
    jerry_value_free(irc);
    jerry_value_free(rule_str);
    jerry_heap_stats(&hs);
    uint64_t hp_cyc = c1 - c0, hp_ir = i1 - i0;
    uint64_t hp_heap = hs.allocated_bytes, hp_peak = hs.peak_allocated_bytes;
    if (!hp_err) pass++; else fail++;

    /* Phase 2: N=64 Consecutive Dynamic IoT Events (Zero UART inside timed loop!) */
    uint64_t total_evt_cyc = 0, total_evt_ir = 0;
    uint64_t prev_heap_used = hs.allocated_bytes;
    uint32_t gc_drop_pauses = 0;
    uint64_t evt_heap_peak = hs.peak_allocated_bytes;

    for (uint32_t e = 0; e < IOT_NUM_EVENTS; ++e) {
        const char *pkt = g_iot_packets[e];
        uint64_t ec0 = rd_cycle();
        uint64_t ei0 = rd_instret();
        jerry_value_t pstr = jerry_string_sz(pkt);
        jerry_value_t rv = jerry_call(fn_process, jerry_undefined(), &pstr, 1U);
        int err = jerry_value_is_exception(rv) ? 1 : 0;
        uint32_t sig = err ? 0U : jerry_value_as_uint32(rv);
        jerry_value_free(rv);
        jerry_value_free(pstr);
        uint64_t ec1 = rd_cycle();
        uint64_t ei1 = rd_instret();

        jerry_heap_stats(&hs);
        uint32_t gc_hit = (hs.allocated_bytes < prev_heap_used) ? 1U : 0U;
        if (gc_hit) gc_drop_pauses++;
        prev_heap_used = hs.allocated_bytes;
        if (hs.peak_allocated_bytes > evt_heap_peak) evt_heap_peak = hs.peak_allocated_bytes;

        g_evts[e].cyc         = ec1 - ec0;
        g_evts[e].instret     = ei1 - ei0;
        g_evts[e].gc_detected = gc_hit;
        g_evts[e].heap_used   = hs.allocated_bytes;
        g_evts[e].heap_peak   = hs.peak_allocated_bytes;
        g_evts[e].sig         = sig;
        g_evts[e].ok          = (!err && sig == g_iot_event_golden[e]) ? 1U : 0U;

        total_evt_cyc += g_evts[e].cyc;
        total_evt_ir  += g_evts[e].instret;
        if (g_evts[e].ok) pass++; else fail++;
    }

    jerry_value_t drv = jerry_call(fn_digest, jerry_undefined(), NULL, 0U);
    uint32_t final_digest = jerry_value_is_exception(drv) ? 0U : jerry_value_as_uint32(drv);
    jerry_value_free(drv);
    if (final_digest == IOT_GOLDEN_DIGEST_64) pass++; else fail++;

    /* Measure one isolated explicit Stop-The-World ecma_gc_run() for exact cycle reference */
    uint64_t g0 = rd_cycle();
    jerry_heap_gc(JERRY_GC_PRESSURE_LOW);
    uint64_t iso_gc_cyc = rd_cycle() - g0;

    jerry_value_free(fn_digest);
    jerry_value_free(fn_process);
    jerry_value_free(fn_install);
    jerry_value_free(realm);
    jerry_cleanup();

    u_puts("[V55_IOT_PHASE] engine=jerryscript phase=cold_load cyc="); u_put_u64(cold_cyc);
    u_puts(" instret="); u_put_u64(cold_ir);
    u_puts(" heap_used="); u_put_u64(cold_heap);
    u_puts(" heap_peak="); u_put_u64(cold_peak);
    u_puts(" gc_cnt=0 gc_cyc=0");
    u_puts(load_err ? " ok=0\n" : " ok=1\n");

    u_puts("[V55_IOT_PHASE] engine=jerryscript phase=hot_patch cyc="); u_put_u64(hp_cyc);
    u_puts(" instret="); u_put_u64(hp_ir);
    u_puts(" heap_used="); u_put_u64(hp_heap);
    u_puts(" heap_peak="); u_put_u64(hp_peak);
    u_puts(" gc_cnt=0 gc_cyc=0");
    u_puts(hp_err ? " ok=0\n" : " ok=1\n");

    for (uint32_t e = 0; e < IOT_NUM_EVENTS; ++e) {
        u_puts("[V55_IOT_EVT] engine=jerryscript e="); u_put_u64(e);
        u_puts(" cyc="); u_put_u64(g_evts[e].cyc);
        u_puts(" instret="); u_put_u64(g_evts[e].instret);
        u_puts(" gc_delta="); u_put_u64(g_evts[e].gc_detected);
        u_puts(" gc_cyc=0");
        u_puts(" heap_used="); u_put_u64(g_evts[e].heap_used);
        u_puts(" heap_peak="); u_put_u64(g_evts[e].heap_peak);
        u_puts(" sig=0x"); u_put_hex(g_evts[e].sig, 8);
        u_puts(" exp=0x"); u_put_hex(g_iot_event_golden[e], 8);
        u_puts(g_evts[e].ok ? " ok=1\n" : " ok=0\n");
    }

    u_puts("[V55_IOT_SUMMARY] engine=jerryscript events="); u_put_u64(IOT_NUM_EVENTS);
    u_puts(" digest=0x"); u_put_hex(final_digest, 8);
    u_puts(" exp=0x"); u_put_hex(IOT_GOLDEN_DIGEST_64, 8);
    u_puts(" total_cyc="); u_put_u64(total_evt_cyc);
    u_puts(" total_instret="); u_put_u64(total_evt_ir);
    u_puts(" gc_pauses="); u_put_u64(gc_drop_pauses);
    u_puts(" gc_total_cyc=0 max_gc_spike_cyc=0");
    u_puts(" iso_gc_cyc="); u_put_u64(iso_gc_cyc);
    u_puts(" heap_peak="); u_put_u64(evt_heap_peak);
    u_puts(" pass="); u_put_u64((uint64_t)pass);
    u_puts(" fail="); u_put_u64((uint64_t)fail);
    u_puts("\n");

    u_puts("[V55_IOT_DONE] engine=jerryscript pass="); u_put_u64((uint64_t)pass);
    u_puts(" fail="); u_put_u64((uint64_t)fail);
    u_puts("\n");
}
