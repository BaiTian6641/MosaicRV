/* SPDX-License-Identifier: Apache-2.0 */
/* Experiment 1A: Unmodified Upstream MicroPython 1.30.0-preview (ports/embed)
 * Dynamic IoT Edge Telemetry & Rule Engine Benchmark on Frozen 3c8a630a (Bare). */

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "soc_regs.h"
#include "iot_payloads.h"

#include "port/micropython_embed.h"
#include "py/compile.h"
#include "py/gc.h"
#include "py/misc.h"
#include "py/mpstate.h"
#include "py/nlr.h"
#include "py/obj.h"
#include "py/qstr.h"
#include "py/runtime.h"
#include "genhdr/mpversion.h"

extern volatile uint32_t g_mpy_gc_count;
extern volatile uint64_t g_mpy_gc_total_cyc;
extern volatile uint64_t g_mpy_gc_max_cyc;
extern volatile uint64_t g_mpy_gc_last_cyc;

extern uint8_t __text_start[],   __text_end[];
extern uint8_t __rodata_start[], __rodata_end[];
extern uint8_t __data_start[],   __data_end[];
extern uint8_t __bss_start[],    __bss_end[];

#define MPY_IOT_HEAP_BYTES (48U * 1024U)
static uint8_t g_mp_gc_heap[MPY_IOT_HEAP_BYTES] __attribute__((aligned(16)));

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

static void mp_exec_buf(const char *src, size_t len) {
    mp_lexer_t *lex = mp_lexer_new_from_str_len(MP_QSTR__lt_stdin_gt_, src, len, 0);
    qstr source_name = lex->source_name;
    mp_parse_tree_t parse_tree = mp_parse(lex, MP_PARSE_FILE_INPUT);
    mp_obj_t module_fun = mp_compile(&parse_tree, source_name, false);
    mp_call_function_0(module_fun);
}

typedef struct {
    uint64_t cyc;
    uint64_t instret;
    uint32_t gc_delta;
    uint64_t gc_cyc;
    uint64_t heap_used;
    uint64_t heap_peak;
    uint32_t sig;
    uint32_t ok;
} evt_rec_t;

static evt_rec_t g_evts[IOT_NUM_EVENTS];

void main_iot_exp1(void) {
    volatile uint64_t stack_top_anchor = 0;
    int pass = 0, fail = 0;

    reset_caches_l2_lat5();

    uint64_t text_sz   = (uint64_t)(__text_end - __text_start);
    uint64_t rodata_sz = (uint64_t)(__rodata_end - __rodata_start);
    uint64_t data_sz   = (uint64_t)(__data_end - __data_start);
    uint64_t bss_sz    = (uint64_t)(__bss_end - __bss_start);

    u_puts("[V55_IOT_META] engine=micropython ver="); u_puts(MICROPY_GIT_TAG);
    u_puts(" heap_cfg_bytes="); u_put_u64(MPY_IOT_HEAP_BYTES);
    u_puts(" text_bytes="); u_put_u64(text_sz);
    u_puts(" rodata_bytes="); u_put_u64(rodata_sz);
    u_puts(" data_bytes="); u_put_u64(data_sz);
    u_puts(" bss_bytes="); u_put_u64(bss_sz);
    u_puts(" flash_bytes="); u_put_u64(text_sz + rodata_sz + data_sz);
    u_puts(" ram_static_bytes="); u_put_u64(data_sz + bss_sz);
    u_puts("\n");

    g_mpy_gc_count = 0U;
    g_mpy_gc_total_cyc = 0ULL;
    g_mpy_gc_max_cyc = 0ULL;
    g_mpy_gc_last_cyc = 0ULL;

    mp_embed_init(g_mp_gc_heap, MPY_IOT_HEAP_BYTES, (void *)(uintptr_t)&stack_top_anchor);
#if MICROPY_MEM_STATS
    MP_STATE_MEM(total_bytes_allocated)   = 0;
    MP_STATE_MEM(current_bytes_allocated) = 0;
    MP_STATE_MEM(peak_bytes_allocated)    = 0;
#endif

    uint64_t cold_cyc = 0, cold_ir = 0, cold_gc_cyc = 0;
    uint32_t cold_gc_cnt = 0;
    uint64_t hp_cyc = 0, hp_ir = 0, hp_gc_cyc = 0;
    uint32_t hp_gc_cnt = 0;
    uint64_t cold_heap = 0, cold_peak = 0, hp_heap = 0, hp_peak = 0;
    uint32_t final_digest = 0;
    uint64_t total_evt_cyc = 0, total_evt_ir = 0;
    uint32_t evt_gc_pauses = 0;
    uint64_t evt_gc_total_cyc = 0, evt_gc_max_cyc = 0;
    uint64_t evt_heap_peak = 0;
    int py_exc = 0;

    nlr_buf_t nlr;
    if (nlr_push(&nlr) == 0) {
        /* Phase 1A: Cold Script Load */
        uint32_t gc0 = g_mpy_gc_count;
        uint64_t gct0 = g_mpy_gc_total_cyc;
        uint64_t c0 = rd_cycle(), i0 = rd_instret();
        mp_exec_buf(g_iot_agent_py_src, IOT_AGENT_PY_LEN);
        uint64_t c1 = rd_cycle(), i1 = rd_instret();
        cold_cyc = c1 - c0;
        cold_ir  = i1 - i0;
        cold_gc_cnt = g_mpy_gc_count - gc0;
        cold_gc_cyc = g_mpy_gc_total_cyc - gct0;
        gc_info_t gi;
        gc_info(&gi);
        cold_heap = gi.used;
        cold_peak = m_get_peak_bytes_allocated();

        mp_obj_t fn_install = mp_load_global(qstr_from_str("install_cloud_rule"));
        mp_obj_t fn_process = mp_load_global(qstr_from_str("process_event"));
        mp_obj_t fn_digest  = mp_load_global(qstr_from_str("get_digest"));
        mp_obj_t rule_str   = mp_obj_new_str(g_iot_rule_v2_py_src, IOT_RULE_V2_PY_LEN);

        /* Phase 1B: On-Device Runtime Cloud Hot-Patch via exec() */
        gc0 = g_mpy_gc_count;
        gct0 = g_mpy_gc_total_cyc;
        c0 = rd_cycle(); i0 = rd_instret();
        mp_obj_t irc = mp_call_function_1(fn_install, rule_str);
        c1 = rd_cycle(); i1 = rd_instret();
        hp_cyc = c1 - c0;
        hp_ir  = i1 - i0;
        hp_gc_cnt = g_mpy_gc_count - gc0;
        hp_gc_cyc = g_mpy_gc_total_cyc - gct0;
        gc_info(&gi);
        hp_heap = gi.used;
        hp_peak = m_get_peak_bytes_allocated();
        int hp_ok = (mp_obj_get_int(irc) == 1);
        if (hp_ok) pass++; else fail++;

        /* Reset GC peak/max trackers strictly for Phase 2 (N=64 dynamic events) */
        uint32_t p2_gc0 = g_mpy_gc_count;
        uint64_t p2_gct0 = g_mpy_gc_total_cyc;
        g_mpy_gc_max_cyc = 0ULL;

        /* Phase 2: N=64 Consecutive Dynamic IoT Events (Zero UART inside timed loop!) */
        for (uint32_t e = 0; e < IOT_NUM_EVENTS; ++e) {
            const char *pkt = g_iot_packets[e];
            size_t plen = strlen(pkt);
            uint32_t egc0 = g_mpy_gc_count;
            uint64_t egct0 = g_mpy_gc_total_cyc;

            uint64_t ec0 = rd_cycle();
            uint64_t ei0 = rd_instret();
            mp_obj_t pstr = mp_obj_new_str(pkt, plen);
            mp_obj_t res = mp_call_function_1(fn_process, pstr);
            uint32_t sig = (uint32_t)mp_obj_int_get_uint_checked(res);
            uint64_t ec1 = rd_cycle();
            uint64_t ei1 = rd_instret();

            gc_info(&gi);
            uint64_t pk = m_get_peak_bytes_allocated();
            if (pk > evt_heap_peak) evt_heap_peak = pk;

            g_evts[e].cyc       = ec1 - ec0;
            g_evts[e].instret   = ei1 - ei0;
            g_evts[e].gc_delta  = g_mpy_gc_count - egc0;
            g_evts[e].gc_cyc    = g_mpy_gc_total_cyc - egct0;
            g_evts[e].heap_used = gi.used;
            g_evts[e].heap_peak = pk;
            g_evts[e].sig       = sig;
            g_evts[e].ok        = (sig == g_iot_event_golden[e]) ? 1U : 0U;

            total_evt_cyc += g_evts[e].cyc;
            total_evt_ir  += g_evts[e].instret;
            if (g_evts[e].ok) pass++; else fail++;
        }

        evt_gc_pauses    = g_mpy_gc_count - p2_gc0;
        evt_gc_total_cyc = g_mpy_gc_total_cyc - p2_gct0;
        evt_gc_max_cyc   = g_mpy_gc_max_cyc;

        mp_obj_t dobj = mp_call_function_0(fn_digest);
        final_digest = (uint32_t)mp_obj_int_get_uint_checked(dobj);
        if (final_digest == IOT_GOLDEN_DIGEST_64) pass++; else fail++;

        nlr_pop();
    } else {
        py_exc = 1;
        fail++;
        u_puts("[PY_EXC] ");
        mp_obj_print_exception(&mp_plat_print, (mp_obj_t)nlr.ret_val);
    }

    /* Measure one isolated explicit gc_collect() post-run for reference */
    uint64_t iso_gc_cyc = 0ULL;
    if (!py_exc) {
        g_mpy_gc_last_cyc = 0ULL;
        gc_collect();
        iso_gc_cyc = g_mpy_gc_last_cyc;
    }

    mp_embed_deinit();

    u_puts("[V55_IOT_PHASE] engine=micropython phase=cold_load cyc="); u_put_u64(cold_cyc);
    u_puts(" instret="); u_put_u64(cold_ir);
    u_puts(" heap_used="); u_put_u64(cold_heap);
    u_puts(" heap_peak="); u_put_u64(cold_peak);
    u_puts(" gc_cnt="); u_put_u64(cold_gc_cnt);
    u_puts(" gc_cyc="); u_put_u64(cold_gc_cyc);
    u_puts(py_exc ? " ok=0\n" : " ok=1\n");

    u_puts("[V55_IOT_PHASE] engine=micropython phase=hot_patch cyc="); u_put_u64(hp_cyc);
    u_puts(" instret="); u_put_u64(hp_ir);
    u_puts(" heap_used="); u_put_u64(hp_heap);
    u_puts(" heap_peak="); u_put_u64(hp_peak);
    u_puts(" gc_cnt="); u_put_u64(hp_gc_cnt);
    u_puts(" gc_cyc="); u_put_u64(hp_gc_cyc);
    u_puts(py_exc ? " ok=0\n" : " ok=1\n");

    for (uint32_t e = 0; e < IOT_NUM_EVENTS; ++e) {
        u_puts("[V55_IOT_EVT] engine=micropython e="); u_put_u64(e);
        u_puts(" cyc="); u_put_u64(g_evts[e].cyc);
        u_puts(" instret="); u_put_u64(g_evts[e].instret);
        u_puts(" gc_delta="); u_put_u64(g_evts[e].gc_delta);
        u_puts(" gc_cyc="); u_put_u64(g_evts[e].gc_cyc);
        u_puts(" heap_used="); u_put_u64(g_evts[e].heap_used);
        u_puts(" heap_peak="); u_put_u64(g_evts[e].heap_peak);
        u_puts(" sig=0x"); u_put_hex(g_evts[e].sig, 8);
        u_puts(" exp=0x"); u_put_hex(g_iot_event_golden[e], 8);
        u_puts(g_evts[e].ok ? " ok=1\n" : " ok=0\n");
    }

    u_puts("[V55_IOT_SUMMARY] engine=micropython events="); u_put_u64(IOT_NUM_EVENTS);
    u_puts(" digest=0x"); u_put_hex(final_digest, 8);
    u_puts(" exp=0x"); u_put_hex(IOT_GOLDEN_DIGEST_64, 8);
    u_puts(" total_cyc="); u_put_u64(total_evt_cyc);
    u_puts(" total_instret="); u_put_u64(total_evt_ir);
    u_puts(" gc_pauses="); u_put_u64(evt_gc_pauses);
    u_puts(" gc_total_cyc="); u_put_u64(evt_gc_total_cyc);
    u_puts(" max_gc_spike_cyc="); u_put_u64(evt_gc_max_cyc);
    u_puts(" iso_gc_cyc="); u_put_u64(iso_gc_cyc);
    u_puts(" heap_peak="); u_put_u64(evt_heap_peak);
    u_puts(" pass="); u_put_u64((uint64_t)pass);
    u_puts(" fail="); u_put_u64((uint64_t)fail);
    u_puts("\n");

    u_puts("[V55_IOT_DONE] engine=micropython pass="); u_put_u64((uint64_t)pass);
    u_puts(" fail="); u_put_u64((uint64_t)fail);
    u_puts("\n");
}
