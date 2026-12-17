// SPDX-License-Identifier: Apache-2.0
// Bare-metal W1.5 v5.5 (1024-UOC, L2_LAT=5) 200-tick WCET & Jitter runner for
// UNMODIFIED upstream wasm3 (MIT, -O3) executing exact `ctrl_tick_c.wasm`.

#include <stdint.h>
#include <stddef.h>
#include "soc_regs.h"
#include "bare_include/stdlib.h"
#include "bare_include/string.h"
#include "../third_party/wasm3/wasm3.h"
#include "wcet_chimera_payloads.h"

extern void   bare_heap_init(void *base, size_t size_bytes);
extern size_t bare_heap_get_peak(void);

#define WASM3_HEAP_BASE  0x40400000ULL
#define WASM3_HEAP_SIZE  (2U * 1024U * 1024U)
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

static uint64_t g_tick_cyc[WCET_N_TICKS];

void main_v55_bench(void) {
    u_puts("\n=== W1.5 v5.5 WCET/GC BENCHMARK: SW WASM3 (-O3, BARE, N=200) ===\n");
    reset_caches_l2_lat5();
    bare_heap_init((void *)(uintptr_t)WASM3_HEAP_BASE, WASM3_HEAP_SIZE);

    uint64_t tc0 = rd_cycle();
    IM3Environment env = m3_NewEnvironment();
    IM3Runtime rt = m3_NewRuntime(env, 16384U, NULL);
    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, g_ctrl_c_wasm, CTRL_C_WASM_LEN);
    if (!r) r = m3_LoadModule(rt, mod);
    IM3Function fn_tick = NULL;
    if (!r) r = m3_FindFunction(&fn_tick, rt, "ctrl_tick");
    if (!r) r = m3_CompileModule(mod);
    uint64_t tc1 = rd_cycle();

    u_puts("[WASM3_INIT] compile_cyc="); u_put_u64(tc1 - tc0);
    u_puts(" err="); u_puts(r ? r : "none"); u_putc('\n');

    reset_caches_l2_lat5();

    uint64_t sig = 0ULL;
    uint64_t tot = 0ULL;
    int ok = (r == NULL);
    for (uint32_t t = 0; ok && t < WCET_N_TICKS; ++t) {
        int32_t arg0 = (int32_t)t;
        const void *argptrs[1] = { &arg0 };
        uint64_t c0 = rd_cycle();
        M3Result er = m3_Call(fn_tick, 1U, argptrs);
        uint64_t c1 = rd_cycle();
        g_tick_cyc[t] = c1 - c0;
        tot += g_tick_cyc[t];
        if (er) {
            ok = 0;
            u_puts("[WASM3_ERR] t="); u_put_u64(t); u_puts(" err="); u_puts(er); u_putc('\n');
        } else if (t == WCET_N_TICKS - 1U) {
            const void *rp[1] = { &sig };
            m3_GetResults(fn_tick, 1U, rp);
        }
    }

    ok = (ok && sig == WCET_GOLDEN_DIGEST);
    size_t peak = bare_heap_get_peak();

    u_puts("[WCET_RUN] engine=sw_wasm3_o3 mode=bare regime=zero_gc_sw_interp pack=wasm3_mit");
    u_puts(" heap_cfg="); u_put_u64(WASM3_HEAP_SIZE);
    u_puts(" gc_thresh=0 sig=0x"); u_put_hex(sig, 16);
    u_puts(" exp=0x"); u_put_hex(WCET_GOLDEN_DIGEST, 16);
    u_puts(" tick0_cyc="); u_put_u64(g_tick_cyc[0]);
    u_puts(" tot_cyc="); u_put_u64(tot);
    u_puts(" uoc_h=0 uoc_m=0 uoc_warm_h=0 uoc_warm_m=0 gc_count=0 gc_tot_cyc=0 heap_peak=");
    u_put_u64((uint64_t)peak);
    u_puts(" heap_end="); u_put_u64((uint64_t)peak);
    u_puts(ok ? " status=PASS\n" : " status=FAIL\n");

    for (uint32_t base = 0; base < WCET_N_TICKS; base += 20U) {
        u_puts("[WCET_TICKS] engine=sw_wasm3_o3 mode=bare regime=zero_gc_sw_interp off=");
        u_put_u64(base);
        u_puts(" vals=");
        for (uint32_t k = 0; k < 20U && (base + k) < WCET_N_TICKS; ++k) {
            if (k) u_putc(',');
            u_put_u64(g_tick_cyc[base + k]);
        }
        u_putc('\n');
    }

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);

    u_puts("[WCET_DONE] suite=sw_wasm3 pass="); u_put_u64(ok ? 1ULL : 0ULL);
    u_puts(" fail="); u_put_u64(ok ? 0ULL : 1ULL);
    u_putc('\n');
}
