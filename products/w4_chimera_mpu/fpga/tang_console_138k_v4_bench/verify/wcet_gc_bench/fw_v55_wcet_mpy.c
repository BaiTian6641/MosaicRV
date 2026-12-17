// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, L2_LAT=5) 200-tick WCET & GC Pause Benchmark
// for UNMODIFIED upstream MicroPython 1.30.0-preview (ports/embed, 32 KiB GC heap).
// Uses linker `-Wl,--wrap=gc_collect` (ZERO edits to MicroPython source!) to
// measure EXACT Stop-The-World gc_collect() invocation counts and durations.

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#include "soc_regs.h"
#include "wcet_py_payloads.h"

#include "port/micropython_embed.h"
#include "py/compile.h"
#include "py/gc.h"
#include "py/misc.h"
#include "py/mpstate.h"
#include "py/nlr.h"
#include "py/obj.h"
#include "py/qstr.h"
#include "py/runtime.h"

#define MP_GC_HEAP_BYTES (32U * 1024U)
#define FENCE_I() __asm__ volatile("fence.i" ::: "memory")

static inline uint64_t rd_cycle(void) {
    uint64_t v;
    __asm__ volatile("csrr %0, cycle" : "=r"(v));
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

// Linker wrapper (`-Wl,--wrap=gc_collect`): ZERO modification to MicroPython source!
extern void __real_gc_collect(void);
static volatile int      g_in_tick_window = 0;
static volatile uint32_t g_cur_tick_gc_cnt = 0;
static volatile uint64_t g_cur_tick_gc_cyc = 0;

void __wrap_gc_collect(void) {
    if (g_in_tick_window) {
        uint64_t t0 = rd_cycle();
        __real_gc_collect();
        uint64_t t1 = rd_cycle();
        g_cur_tick_gc_cnt++;
        g_cur_tick_gc_cyc += (t1 - t0);
    } else {
        __real_gc_collect();
    }
}

static uint8_t  g_mp_gc_heap[MP_GC_HEAP_BYTES] __attribute__((aligned(16)));
static uint64_t g_tick_cyc[WCET_N_TICKS];
static uint32_t g_tick_gc_cnt[WCET_N_TICKS];
static uint64_t g_tick_gc_cyc[WCET_N_TICKS];
static int g_pass = 0, g_fail = 0;

static void mp_exec_buf(const char *src, size_t len) {
    mp_lexer_t *lex = mp_lexer_new_from_str_len(MP_QSTR__lt_stdin_gt_, src, len, 0);
    qstr source_name = lex->source_name;
    mp_parse_tree_t parse_tree = mp_parse(lex, MP_PARSE_FILE_INPUT);
    mp_obj_t module_fun = mp_compile(&parse_tree, source_name, false);
    mp_call_function_0(module_fun);
}

static mp_obj_t mp_get_global_obj(const char *name) {
    return mp_load_global(qstr_from_str(name));
}

static void run_mpy_regime(const char *regime, const char *src, size_t slen) {
    volatile uint64_t stack_top_anchor = 0;
    memset(g_tick_cyc, 0, sizeof(g_tick_cyc));
    memset(g_tick_gc_cnt, 0, sizeof(g_tick_gc_cnt));
    memset(g_tick_gc_cyc, 0, sizeof(g_tick_gc_cyc));
    g_in_tick_window = 0;

    mp_embed_init(g_mp_gc_heap, MP_GC_HEAP_BYTES, (void *)(uintptr_t)&stack_top_anchor);
#if MICROPY_MEM_STATS
    MP_STATE_MEM(total_bytes_allocated)   = 0;
    MP_STATE_MEM(current_bytes_allocated) = 0;
    MP_STATE_MEM(peak_bytes_allocated)    = 0;
#endif

    uint64_t sig = 0ULL;
    uint64_t tot = 0ULL;
    uint64_t gc_count_tot = 0ULL;
    uint64_t gc_cyc_tot = 0ULL;
    uint64_t heap_peak = 0ULL;
    uint64_t heap_end = 0ULL;
    int py_exc = 0;

    nlr_buf_t nlr;
    if (nlr_push(&nlr) == 0) {
        uint64_t tc0 = rd_cycle();
        mp_exec_buf(src, slen);
        uint64_t tc1 = rd_cycle();
        mp_obj_t fn_init = mp_get_global_obj("ctrl_init");
        mp_obj_t fn_tick = mp_get_global_obj("ctrl_tick");
        mp_obj_t fn_lo   = mp_get_global_obj("ctrl_digest_lo");
        mp_obj_t fn_hi   = mp_get_global_obj("ctrl_digest_hi");

        mp_call_function_0(fn_init);
        gc_collect();
        gc_info_t gi_init;
        gc_info(&gi_init);

        u_puts("[MPY_INIT] regime="); u_puts(regime);
        u_puts(" compile_cyc="); u_put_u64(tc1 - tc0);
        u_puts(" heap_cfg="); u_put_u64(MP_GC_HEAP_BYTES);
        u_puts(" post_init_used="); u_put_u64(gi_init.used);
        u_puts(" post_init_free="); u_put_u64(gi_init.free);
        u_putc('\n');

        reset_caches_l2_lat5();

        for (uint32_t t = 0; t < WCET_N_TICKS; ++t) {
            g_cur_tick_gc_cnt = 0;
            g_cur_tick_gc_cyc = 0;
            g_in_tick_window = 1;
            uint64_t c0 = rd_cycle();
            (void)mp_call_function_1(fn_tick, MP_OBJ_NEW_SMALL_INT((mp_int_t)t));
            uint64_t c1 = rd_cycle();
            g_in_tick_window = 0;

            g_tick_cyc[t]    = c1 - c0;
            g_tick_gc_cnt[t] = g_cur_tick_gc_cnt;
            g_tick_gc_cyc[t] = g_cur_tick_gc_cyc;
            tot          += g_tick_cyc[t];
            gc_count_tot += (uint64_t)g_cur_tick_gc_cnt;
            gc_cyc_tot   += g_cur_tick_gc_cyc;
        }

        uint32_t lo = (uint32_t)mp_obj_int_get_uint_checked(mp_call_function_0(fn_lo));
        uint32_t hi = (uint32_t)mp_obj_int_get_uint_checked(mp_call_function_0(fn_hi));
        sig = ((uint64_t)hi << 32) | (uint64_t)lo;

        gc_info_t gi_end;
        gc_info(&gi_end);
        heap_end = gi_end.used;
#if MICROPY_MEM_STATS
        heap_peak = m_get_peak_bytes_allocated();
#else
        heap_peak = gi_end.used;
#endif
        nlr_pop();
    } else {
        g_in_tick_window = 0;
        py_exc = 1;
        u_puts("[MPY_EXC] regime="); u_puts(regime); u_putc(' ');
        mp_obj_print_exception(&mp_plat_print, (mp_obj_t)nlr.ret_val);
    }

    mp_embed_deinit();

    int ok = (!py_exc && sig == WCET_GOLDEN_DIGEST);
    if (ok) g_pass++; else g_fail++;

    u_puts("[WCET_RUN] engine=sw_micropython_embed mode=bare regime="); u_puts(regime);
    u_puts(" pack=micropython_1.30_embed heap_cfg="); u_put_u64(MP_GC_HEAP_BYTES);
    u_puts(" gc_thresh="); u_put_u64(MP_GC_HEAP_BYTES);
    u_puts(" sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(WCET_GOLDEN_DIGEST, 16);
    u_puts(" tick0_cyc="); u_put_u64(g_tick_cyc[0]);
    u_puts(" tot_cyc="); u_put_u64(tot);
    u_puts(" uoc_h=0 uoc_m=0 uoc_warm_h=0 uoc_warm_m=0 gc_count="); u_put_u64(gc_count_tot);
    u_puts(" gc_tot_cyc="); u_put_u64(gc_cyc_tot);
    u_puts(" heap_peak="); u_put_u64(heap_peak);
    u_puts(" heap_end="); u_put_u64(heap_end);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");

    u_puts("[WCET_GC_EVENTS] engine=sw_micropython_embed mode=bare regime="); u_puts(regime);
    u_puts(" events=");
    int first = 1;
    for (uint32_t t = 0; t < WCET_N_TICKS; ++t) {
        if (g_tick_gc_cnt[t] > 0U) {
            if (!first) u_putc(',');
            first = 0;
            u_put_u64(t); u_putc(':'); u_put_u64(g_tick_gc_cyc[t]);
        }
    }
    if (first) u_puts("none");
    u_putc('\n');

    for (uint32_t base = 0; base < WCET_N_TICKS; base += 20U) {
        u_puts("[WCET_TICKS] engine=sw_micropython_embed mode=bare regime="); u_puts(regime);
        u_puts(" off="); u_put_u64(base);
        u_puts(" vals=");
        for (uint32_t k = 0; k < 20U && (base + k) < WCET_N_TICKS; ++k) {
            if (k) u_putc(',');
            u_put_u64(g_tick_cyc[base + k]);
        }
        u_putc('\n');
    }
}

void main_v55_py_bench(void) {
    u_puts("\n=== W1.5 v5.5 WCET/GC BENCHMARK: SW MICROPYTHON 1.30 EMBED (32 KiB HEAP, N=200) ===\n");
    run_mpy_regime("alloc_disciplined", g_py_alloc_disciplined_src, PY_ALLOC_DISCIPLINED_LEN);
    run_mpy_regime("idiomatic_telemetry", g_py_idiomatic_telemetry_src, PY_IDIOMATIC_TELEMETRY_LEN);

    u_puts("[WCET_DONE] suite=sw_micropython pass="); u_put_u64((uint64_t)g_pass);
    u_puts(" fail="); u_put_u64((uint64_t)g_fail);
    u_putc('\n');
}
