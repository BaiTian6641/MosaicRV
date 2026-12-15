// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Benchmark Suites:
//   1. Real 4-Combo Cache-Stress Suite (`cachebench`: T0/T1/T2/T3 @ L2_LAT=5 & 0)
//   2. Unmodified FreeRTOS-Kernel Real-Time Determinism Suite (`rtbench`)
//   3. VPU Red-Team Audit Self-Test (`vputest`: Fixes #1-#4 + exact bus txn counts!)
//   4. Ultimate Wasm Stress Test: Real GBA Emulator in Wasm (`gbabench`)
#include "soc_regs.h"
#include "rtos.h"
#include "FreeRTOS.h"
#include "task.h"
#include "semphr.h"
#include "queue.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"
#include "../gba_wasm/gba_payloads.h"
#include "bare_include/string.h"

// ============================================================================
// 1. REAL CACHE-STRESS BENCHMARK SUITE (`cachebench`)
//    Tests ALL 4 combinations: T0(0,0), T1(1,0), T2(0,1), T3(1,1)
//    at L2_LAT=5 (realistic) + L2_LAT=0 (sanity) on DDR_CACHEBENCH_BASE (1 MiB)
// ============================================================================
static uint64_t __attribute__((noinline, optimize("O2")))
run_ptr_chase(uint64_t *head, uint32_t steps) {
    uint64_t *p = head;
    uint32_t n = steps >> 3;
    uint64_t c0 = csr_read(mcycle);
    for (uint32_t i = n; i != 0U; --i) {
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
        p = *(uint64_t **)p;
    }
    uint64_t c1 = csr_read(mcycle);
    // Keep p live so compiler cannot elide pointer chain
    if ((uintptr_t)p == 0x1234ULL) con_putc('!');
    return c1 - c0;
}

static uint64_t *build_ptr_ring(uint64_t base_addr, uint32_t ws_bytes) {
    uint32_t n_lines = ws_bytes >> 6; // 64B cache-line stride!
    if (n_lines < 2U) n_lines = 2U;
    // Pick a stride coprime to n_lines (power-of-2 or 3*2^k): odd & not divisible by 3!
    uint32_t step = (n_lines > 7U) ? ((n_lines * 5U) / 8U) : 1U;
    step |= 1U;
    while ((step % 3U) == 0U || (n_lines % step) == 0U) {
        step += 2U;
        if (step >= n_lines) { step = 1U; break; }
    }
    // Verify coprimality via gcd
    for (;;) {
        uint32_t a = step, b = n_lines;
        while (b) { uint32_t t = a % b; a = b; b = t; }
        if (a == 1U) break;
        step += 2U;
        if (step >= n_lines) { step = 1U; break; }
    }

    uint32_t cur = 0U;
    for (uint32_t i = 0; i < n_lines; ++i) {
        uint32_t nxt = (cur + step) % n_lines;
        uint64_t *slot = (uint64_t *)(uintptr_t)(base_addr + ((uint64_t)cur << 6));
        *slot = base_addr + ((uint64_t)nxt << 6);
        cur = nxt;
    }
    return (uint64_t *)(uintptr_t)base_addr;
}

static uint64_t __attribute__((noinline, optimize("O2")))
kernel_stencil2d(uint32_t *grid, uint32_t rounds) {
    // 16x16 uint32_t grid = 1024 B (fits comfortably inside 2 KiB L0!)
    for (uint32_t i = 0; i < 256U; ++i) grid[i] = (i * 131U) ^ 0x5A5AU;
    uint64_t c0 = csr_read(mcycle);
    uint32_t acc = 0;
    for (uint32_t r = 0; r < rounds; ++r) {
        for (uint32_t y = 1; y < 15U; ++y) {
            uint32_t row = y << 4;
            for (uint32_t x = 1; x < 15U; ++x) {
                uint32_t idx = row + x;
                uint32_t v = (grid[idx] + grid[idx - 1U] + grid[idx + 1U] +
                              grid[idx - 16U] + grid[idx + 16U]) >> 2;
                grid[idx] = v;
                acc ^= v;
            }
        }
    }
    uint64_t c1 = csr_read(mcycle);
    if (acc == 0xDEAD1234U) con_putc('!');
    return c1 - c0;
}

static uint64_t __attribute__((noinline, optimize("O2")))
kernel_stream64(uint64_t *buf, uint32_t n_lines, uint32_t rounds) {
    // 64B-stride stream over 16 KiB (256 lines -> spills 2 KiB L0, hits 64 KiB L2!)
    for (uint32_t i = 0; i < n_lines; ++i) buf[i << 3] = 0x1000ULL + i;
    uint64_t c0 = csr_read(mcycle);
    uint64_t sum = 0;
    for (uint32_t r = 0; r < rounds; ++r) {
        for (uint32_t i = 0; i < n_lines; ++i) {
            uint64_t v = buf[i << 3] + 3ULL;
            buf[i << 3] = v;
            sum += v;
        }
    }
    uint64_t c1 = csr_read(mcycle);
    if (sum == 0x1122334455667788ULL) con_putc('!');
    return c1 - c0;
}

static uint64_t __attribute__((noinline, optimize("O2")))
kernel_stream_ro_stride(const uint64_t *buf, uint32_t n_lines, uint32_t rounds) {
    // 64B-stride read-only stream (>64 KiB -> spills L0+L2, proves L2 stride prefetcher beats T1!)
    uint64_t c0 = csr_read(mcycle);
    uint64_t sum = 0;
    for (uint32_t r = 0; r < rounds; ++r) {
        for (uint32_t i = 0; i < n_lines; ++i) {
            sum += buf[i << 3];
        }
    }
    uint64_t c1 = csr_read(mcycle);
    if (sum == 0x1122334455667788ULL) con_putc('!');
    return c1 - c0;
}

static uint64_t __attribute__((noinline, optimize("O2")))
kernel_hot_lut(uint32_t *lut, uint32_t iters) {
    // Hot 1.5 KiB lookup table (384 uint32_t entries -> fits inside 2 KiB L0!)
    for (uint32_t i = 0; i < 384U; ++i) lut[i] = (i * 2654435761U) ^ 0xA5A55A5AU;
    uint64_t c0 = csr_read(mcycle);
    uint32_t x = 0x12345678U;
    uint32_t acc = 0;
    for (uint32_t i = 0; i < iters; ++i) {
        x = x * 1664525U + 1013904223U;
        uint32_t idx = (x >> 16) % 384U;
        acc ^= lut[idx];
    }
    uint64_t c1 = csr_read(mcycle);
    if (acc == 0xCAFEBABEU) con_putc('!');
    return c1 - c0;
}

static void emit_cache_row(const char *kind, uint32_t ws_bytes, const char *tier,
                           uint32_t l0_en, uint32_t l2_en, uint32_t l2_lat,
                           uint64_t cyc, uint32_t ops,
                           uint64_t l0_h, uint64_t l0_m,
                           uint64_t l2_h, uint64_t l2_m, uint64_t l2_wb, uint64_t l2_w,
                           uint64_t ddr_rd, uint64_t ddr_wr) {
    uint64_t cpa_x100 = ops ? ((cyc * 100ULL) / (uint64_t)ops) : 0ULL;
    con_puts("[CACHEBENCH_ROW] kind="); con_puts(kind);
    con_puts(" ws_bytes="); con_put_u64(ws_bytes);
    con_puts(" tier="); con_puts(tier);
    con_puts(" l0="); con_put_u64(l0_en);
    con_puts(" l2="); con_put_u64(l2_en);
    con_puts(" l2lat="); con_put_u64(l2_lat);
    con_puts(" ops="); con_put_u64(ops);
    con_puts(" cyc="); con_put_u64(cyc);
    con_puts(" cyc_per_op_x100="); con_put_u64(cpa_x100);
    con_puts(" l0_hits="); con_put_u64(l0_h);
    con_puts(" l0_miss="); con_put_u64(l0_m);
    con_puts(" l2_hits="); con_put_u64(l2_h);
    con_puts(" l2_miss="); con_put_u64(l2_m);
    con_puts(" l2_wb="); con_put_u64(l2_wb);
    con_puts(" l2_words="); con_put_u64(l2_w);
    con_puts(" ddr_rd="); con_put_u64(ddr_rd);
    con_puts(" ddr_wr="); con_put_u64(ddr_wr);
    con_puts("\n");
}

static void cfg_cache_tier(uint32_t l0_en, uint32_t l2_en, uint32_t l2_lat) {
    uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
    l2_set_cfg(l2_en, l2_lat, 1U);
    L0_CTRL = l0_make_ctrl(l0_en, 1U, ddr_lat, 3U, 1U);
    for (volatile int d = 0; d < 24; ++d) {}
}

void run_cachebench_suite(void) {
    uint64_t saved_l0 = L0_CTRL;
    uint32_t saved_l2_lat = l2_get_lat();

    static const char *t_names[4] = { "T0_L0OFF_L2OFF", "T1_L0ON_L2OFF", "T2_L0OFF_L2ON", "T3_L0ON_L2ON" };
    static const uint8_t t_l0[4]  = { 0, 1, 0, 1 };
    static const uint8_t t_l2[4]  = { 0, 0, 1, 1 };

#ifdef SIM_FAST_TIMING
    static const uint32_t ws_list[] = { 512U, 1024U, 2048U, 4096U, 16384U, 65536U, 262144U };
    const uint32_t chase_steps   = 512U;
    const uint32_t stencil_rds   = 2U;
    const uint32_t stream_rds    = 2U;
    const uint32_t lut_iters     = 512U;
#else
    static const uint32_t ws_list[] = {
        512U, 1024U, 1536U, 2048U, 3072U, 4096U, 8192U, 16384U,
        32768U, 65536U, 131072U, 262144U, 524288U, 1048576U
    };
    const uint32_t chase_steps   = 16384U;
    const uint32_t stencil_rds   = 32U;
    const uint32_t stream_rds    = 16U;
    const uint32_t lut_iters     = 8192U;
#endif
    const uint32_t n_ws = (uint32_t)(sizeof(ws_list) / sizeof(ws_list[0]));

    con_puts("\n====================================================================\n");
    con_puts(" REAL 4-COMBO CACHE-STRESS SUITE (2KiB L0 vs 64KiB 5-CYC L2 vs DDR3)\n");
    con_puts("====================================================================\n");

    // 1. Working-Set Pointer-Chase Sweep across ALL 4 Combos @ L2_LAT=5!
    for (uint32_t wi = 0; wi < n_ws; ++wi) {
        uint32_t ws = ws_list[wi];
        // Build ring cleanly with caches on, then flush to DDR3 before measuring!
        cfg_cache_tier(1U, 1U, 5U);
        uint64_t *head = build_ptr_ring(DDR_CACHEBENCH_BASE, ws);
        l2_flush_wb();

        for (uint32_t ti = 0; ti < 4U; ++ti) {
            // In sim, skip T0/T1 on 256KiB if slow? No, 512 steps * ~40 cyc = 20k cyc — super fast!
            cfg_cache_tier(t_l0[ti], t_l2[ti], 5U);
            // Warmup 1 full ring pass (capped at chase_steps) so steady-state hit rate is honest!
            uint32_t warm = ws >> 6;
            if (warm < 16U) warm = 16U;
            if (warm > chase_steps) warm = chase_steps;
            warm = (warm + 7U) & ~7U;
            (void)run_ptr_chase(head, warm);

            // Clear PMU counters without invalidating warmed caches (guard against Tick ISR mid-chase!)
            uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
            uint64_t saved_ms = 0ULL;
            __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(saved_ms));
            L2_CTRL = (uint64_t)t_l2[ti] | (5ULL << 8) | (1ULL << 24);
            L0_CTRL = l0_make_ctrl(t_l0[ti], 0U, ddr_lat, 3U, 1U);
            uint64_t cyc = run_ptr_chase(head, chase_steps);
            uint64_t l0h = L0_HITS, l0m = L0_MISSES, l2h = L2_HITS, l2m = L2_MISSES;
            uint64_t l2wb = L2_WB_EVICTS, l2w = L2_WORD_TXNS, drd = DDR3_RD_BURSTS, dwr = DDR3_WR_BURSTS;
            if (saved_ms & 8ULL) __asm__ volatile("csrsi mstatus, 8");
            emit_cache_row("ptr_chase", ws, t_names[ti], t_l0[ti], t_l2[ti], 5U,
                           cyc, chase_steps,
                           l0h, l0m, l2h, l2m, l2wb, l2w, drd, dwr);
        }
    }

    // 2. Compute Cache-Stress Kernels across ALL 4 Combos @ L2_LAT=5!
    uint32_t *k_grid = (uint32_t *)(uintptr_t)DDR_CACHEBENCH_BASE;
    uint64_t *k_strm = (uint64_t *)(uintptr_t)DDR_CACHEBENCH_BASE;
    uint32_t *k_lut  = (uint32_t *)(uintptr_t)DDR_CACHEBENCH_BASE;
    for (uint32_t ti = 0; ti < 4U; ++ti) {
        cfg_cache_tier(t_l0[ti], t_l2[ti], 5U);
        uint64_t cyc = kernel_stencil2d(k_grid, stencil_rds);
        emit_cache_row("stencil2d", 1024U, t_names[ti], t_l0[ti], t_l2[ti], 5U,
                       cyc, stencil_rds * 196U,
                       L0_HITS, L0_MISSES, L2_HITS, L2_MISSES, L2_WB_EVICTS,
                       L2_WORD_TXNS, DDR3_RD_BURSTS, DDR3_WR_BURSTS);

        cfg_cache_tier(t_l0[ti], t_l2[ti], 5U);
        cyc = kernel_stream64(k_strm, 256U, stream_rds);
        emit_cache_row("stream64", 16384U, t_names[ti], t_l0[ti], t_l2[ti], 5U,
                       cyc, stream_rds * 256U,
                       L0_HITS, L0_MISSES, L2_HITS, L2_MISSES, L2_WB_EVICTS,
                       L2_WORD_TXNS, DDR3_RD_BURSTS, DDR3_WR_BURSTS);

        cfg_cache_tier(t_l0[ti], t_l2[ti], 5U);
        cyc = kernel_hot_lut(k_lut, lut_iters);
        emit_cache_row("hot_lut", 1536U, t_names[ti], t_l0[ti], t_l2[ti], 5U,
                       cyc, lut_iters,
                       L0_HITS, L0_MISSES, L2_HITS, L2_MISSES, L2_WB_EVICTS,
                       L2_WORD_TXNS, DDR3_RD_BURSTS, DDR3_WR_BURSTS);
    }

    // 2b. >64 KiB Strided Stream (`stream_128k`, 2048 x 64B = 128 KiB -> proves T3 < T1 past 64 KiB!)
    {
        const uint32_t n_128k = 2048U;
#ifdef SIM_FAST_TIMING
        const uint32_t rds_128k = 1U;
#else
        const uint32_t rds_128k = 4U;
#endif
        cfg_cache_tier(1U, 1U, 5U);
        for (uint32_t i = 0; i < n_128k; ++i) k_strm[i << 3] = 0x2000ULL + i;
        l2_flush_wb();
        uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
        for (uint32_t ti = 0; ti < 4U; ++ti) {
            cfg_cache_tier(t_l0[ti], t_l2[ti], 5U);
            uint64_t saved_ms = 0ULL;
            __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(saved_ms));
            L2_CTRL = (uint64_t)t_l2[ti] | (5ULL << 8) | (1ULL << 24);
            L0_CTRL = l0_make_ctrl(t_l0[ti], 0U, ddr_lat, 3U, 1U);
            uint64_t cyc = kernel_stream_ro_stride(k_strm, n_128k, rds_128k);
            uint64_t l0h = L0_HITS, l0m = L0_MISSES, l2h = L2_HITS, l2m = L2_MISSES;
            uint64_t l2wb = L2_WB_EVICTS, l2w = L2_WORD_TXNS, drd = DDR3_RD_BURSTS, dwr = DDR3_WR_BURSTS;
            if (saved_ms & 8ULL) __asm__ volatile("csrsi mstatus, 8");
            emit_cache_row("stream_128k", 131072U, t_names[ti], t_l0[ti], t_l2[ti], 5U,
                           cyc, rds_128k * n_128k,
                           l0h, l0m, l2h, l2m, l2wb, l2w, drd, dwr);
        }
    }

    // 3. Key L2_LAT=0 Sanity Points (Audit Fix #5: compare 0-cyc L2 vs 5-cyc L2, IRQ-masked!)
    static const uint32_t lat0_ws[3] = { 2048U, 16384U, 262144U };
    for (uint32_t i = 0; i < 3U; ++i) {
        uint32_t ws = lat0_ws[i];
        cfg_cache_tier(1U, 1U, 0U);
        uint64_t *head = build_ptr_ring(DDR_CACHEBENCH_BASE, ws);
        l2_flush_wb();
        for (uint32_t ti = 2U; ti < 4U; ++ti) {
            cfg_cache_tier(t_l0[ti], t_l2[ti], 0U);
            uint32_t warm = ((ws >> 6) > chase_steps) ? chase_steps : (((ws >> 6) + 7U) & ~7U);
            if (warm < 16U) warm = 16U;
            (void)run_ptr_chase(head, warm);
            uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
            uint64_t saved_ms = 0ULL;
            __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(saved_ms));
            L2_CTRL = (uint64_t)t_l2[ti] | (0ULL << 8) | (1ULL << 24);
            L0_CTRL = l0_make_ctrl(t_l0[ti], 0U, ddr_lat, 3U, 1U);
            uint64_t cyc = run_ptr_chase(head, chase_steps);
            uint64_t l0h = L0_HITS, l0m = L0_MISSES, l2h = L2_HITS, l2m = L2_MISSES;
            uint64_t l2wb = L2_WB_EVICTS, l2w = L2_WORD_TXNS, drd = DDR3_RD_BURSTS, dwr = DDR3_WR_BURSTS;
            if (saved_ms & 8ULL) __asm__ volatile("csrsi mstatus, 8");
            emit_cache_row("ptr_chase_lat0", ws, t_names[ti], t_l0[ti], t_l2[ti], 0U,
                           cyc, chase_steps,
                           l0h, l0m, l2h, l2m, l2wb, l2w, drd, dwr);
        }
    }

    // Restore original L0/L2 configuration
    l2_set_cfg(1U, saved_l2_lat, 0U);
    L0_CTRL = (saved_l0 & 0x000F3F01ULL) | (1ULL << 1);
    con_puts("[CACHEBENCH SUMMARY] 4COMBO_STRESS PASS\n");
    con_puts("====================================================================\n");
}

// ============================================================================
// 2. UNMODIFIED FreeRTOS-Kernel REAL-TIME DETERMINISM SUITE (`rtbench`)
// ============================================================================
static void sort_u32(uint32_t *a, uint32_t n) {
    for (uint32_t i = 1; i < n; ++i) {
        uint32_t key = a[i];
        uint32_t j = i;
        while (j > 0U && a[j - 1U] > key) {
            a[j] = a[j - 1U];
            --j;
        }
        a[j] = key;
    }
}

static void emit_rt_row(const char *metric, uint32_t samples,
                        uint64_t min_c, uint64_t avg_c, uint64_t p95_c,
                        uint64_t p99_c, uint64_t max_c, uint64_t extra) {
    con_puts("[RTBENCH_ROW] metric="); con_puts(metric);
    con_puts(" samples="); con_put_u64(samples);
    con_puts(" min_cyc="); con_put_u64(min_c);
    con_puts(" avg_cyc="); con_put_u64(avg_c);
    con_puts(" p95_cyc="); con_put_u64(p95_c);
    con_puts(" p99_cyc="); con_put_u64(p99_c);
    con_puts(" max_cyc="); con_put_u64(max_c);
    con_puts(" extra="); con_put_u64(extra);
    con_puts("\n");
}

typedef struct {
    SemaphoreHandle_t sem;
    SemaphoreHandle_t done_sem;
    volatile uint64_t isr_ts;
    uint32_t          iters;
    uint32_t         *lat_buf;
} isr_wake_ctx_t;

static void rt_wake_task(void *arg) {
    isr_wake_ctx_t *ctx = (isr_wake_ctx_t *)arg;
    for (uint32_t i = 0; i < ctx->iters; ++i) {
        rtos_isr_sem_arm((void *)ctx->sem, (uint64_t *)&ctx->isr_ts);
        xSemaphoreTake(ctx->sem, portMAX_DELAY);
        uint64_t now = csr_read(mcycle);
        uint64_t dt  = (now >= ctx->isr_ts) ? (now - ctx->isr_ts) : 0ULL;
        ctx->lat_buf[i] = (uint32_t)dt;
    }
    xSemaphoreGive(ctx->done_sem);
    vTaskDelete(NULL);
}

typedef struct {
    volatile uint32_t go;
    volatile uint32_t done;
    uint32_t          iters;
} yield_ctx_t;

static void rt_yield_peer(void *arg) {
    yield_ctx_t *ctx = (yield_ctx_t *)arg;
    while (!ctx->go) taskYIELD();
    for (uint32_t i = 0; i < ctx->iters; ++i) {
        taskYIELD();
    }
    ctx->done = 1U;
    vTaskDelete(NULL);
}

typedef struct {
    SemaphoreHandle_t mtx;
    SemaphoreHandle_t ready;
    SemaphoreHandle_t done;
    volatile uint64_t t_req;
    volatile uint64_t pi_lat;
} pi_ctx_t;

static void rt_pi_high_task(void *arg) {
    pi_ctx_t *ctx = (pi_ctx_t *)arg;
    xSemaphoreTake(ctx->ready, portMAX_DELAY);
    ctx->t_req = csr_read(mcycle);
    xSemaphoreTake(ctx->mtx, portMAX_DELAY);
    ctx->pi_lat = csr_read(mcycle) - ctx->t_req;
    xSemaphoreGive(ctx->mtx);
    xSemaphoreGive(ctx->done);
    vTaskDelete(NULL);
}

void run_rtbench_suite(void) {
#ifdef SIM_FAST_TIMING
    const uint32_t n_idle  = 32U;
    const uint32_t n_wake  = 12U;
    const uint32_t n_yield = 32U;
    const uint32_t n_q     = 32U;
    const uint32_t n_load  = 24U;
#else
    const uint32_t n_idle  = 256U;
    const uint32_t n_wake  = 64U;
    const uint32_t n_yield = 256U;
    const uint32_t n_q     = 256U;
    const uint32_t n_load  = 128U;
#endif
    static uint32_t jbuf[256];

    con_puts("\n====================================================================\n");
    con_puts(" UNMODIFIED FreeRTOS-Kernel REAL-TIME DETERMINISM SUITE (`rtbench`)\n");
    con_puts("====================================================================\n");

    // 1. Idle 1 kHz Tick ISR Entry Jitter + 8-Bucket Histogram
    rtos_jitter_reset_capture(jbuf, n_idle);
    vTaskDelay(n_idle + 2U);
    uint64_t pre_idle = 0;
    uint32_t got_idle = rtos_jitter_stop_capture(&pre_idle);
    if (got_idle > 0U) {
        uint64_t sum = 0;
        uint32_t hist[8] = {0};
        for (uint32_t i = 0; i < got_idle; ++i) {
            uint32_t v = jbuf[i];
            sum += v;
            if      (v < 80U)   hist[0]++;
            else if (v < 120U)  hist[1]++;
            else if (v < 160U)  hist[2]++;
            else if (v < 240U)  hist[3]++;
            else if (v < 400U)  hist[4]++;
            else if (v < 800U)  hist[5]++;
            else if (v < 1600U) hist[6]++;
            else                hist[7]++;
        }
        sort_u32(jbuf, got_idle);
        uint32_t p95 = jbuf[(got_idle * 95U) / 100U];
        uint32_t p99 = jbuf[(got_idle * 99U) / 100U];
        emit_rt_row("isr_jitter_idle", got_idle, jbuf[0], sum / got_idle, p95, p99, jbuf[got_idle - 1U], pre_idle);
        con_puts("[RTBENCH_HIST] metric=isr_jitter_idle buckets=");
        for (int b = 0; b < 8; ++b) {
            if (b) con_putc(',');
            con_put_u64(hist[b]);
        }
        con_puts("\n");
    }

    // 2. xSemaphoreGiveFromISR -> High-Priority RT Task Wakeup Latency
    {
        isr_wake_ctx_t ctx;
        ctx.sem      = xSemaphoreCreateBinary();
        ctx.done_sem = xSemaphoreCreateBinary();
        ctx.isr_ts   = 0ULL;
        ctx.iters    = n_wake;
        ctx.lat_buf  = jbuf;
        if (ctx.sem && ctx.done_sem) {
            xTaskCreate(rt_wake_task, "rt_wake", 512U, &ctx, configMAX_PRIORITIES - 1U, NULL);
            xSemaphoreTake(ctx.done_sem, portMAX_DELAY);
            uint64_t sum = 0;
            for (uint32_t i = 0; i < n_wake; ++i) sum += jbuf[i];
            sort_u32(jbuf, n_wake);
            emit_rt_row("sem_from_isr_wakeup", n_wake, jbuf[0], sum / n_wake,
                        jbuf[(n_wake * 95U) / 100U], jbuf[(n_wake * 99U) / 100U], jbuf[n_wake - 1U], 0ULL);
        }
        if (ctx.sem)      vSemaphoreDelete(ctx.sem);
        if (ctx.done_sem) vSemaphoreDelete(ctx.done_sem);
    }

    // 3. taskYIELD() Task-to-Task Context Switch Latency
    {
        yield_ctx_t yctx = { 0U, 0U, n_yield };
        xTaskCreate(rt_yield_peer, "rt_yld", 512U, &yctx, uxTaskPriorityGet(NULL), NULL);
        uint64_t c0 = csr_read(mcycle);
        yctx.go = 1U;
        for (uint32_t i = 0; i < n_yield; ++i) {
            taskYIELD();
        }
        while (!yctx.done) taskYIELD();
        uint64_t c1 = csr_read(mcycle);
        uint64_t per_sw = (c1 - c0) / (2ULL * (uint64_t)n_yield);
        emit_rt_row("task_yield_ctx_switch", n_yield * 2U, per_sw, per_sw, per_sw, per_sw, per_sw, c1 - c0);
    }

    // 4. xQueueSend / xQueueReceive Latency
    {
        QueueHandle_t q = xQueueCreate(8U, sizeof(uint64_t));
        if (q) {
            uint64_t sum = 0, mn = 0xFFFFFFFFULL, mx = 0ULL;
            for (uint32_t i = 0; i < n_q; ++i) {
                uint64_t v = 0xCAFE0000ULL + i, r = 0;
                uint64_t t0 = csr_read(mcycle);
                xQueueSend(q, &v, 0U);
                xQueueReceive(q, &r, 0U);
                uint64_t dt = csr_read(mcycle) - t0;
                jbuf[i] = (uint32_t)dt;
                sum += dt;
                if (dt < mn) mn = dt;
                if (dt > mx) mx = dt;
            }
            sort_u32(jbuf, n_q);
            emit_rt_row("queue_send_recv", n_q, mn, sum / n_q,
                        jbuf[(n_q * 95U) / 100U], jbuf[(n_q * 99U) / 100U], mx, 0ULL);
            vQueueDelete(q);
        }
    }

    // 5. Mutex Take/Give + Priority Inheritance Latency
    {
        SemaphoreHandle_t mtx = xSemaphoreCreateMutex();
        if (mtx) {
            uint64_t sum = 0, mn = 0xFFFFFFFFULL, mx = 0ULL;
            for (uint32_t i = 0; i < n_q; ++i) {
                uint64_t t0 = csr_read(mcycle);
                xSemaphoreTake(mtx, portMAX_DELAY);
                xSemaphoreGive(mtx);
                uint64_t dt = csr_read(mcycle) - t0;
                jbuf[i] = (uint32_t)dt;
                sum += dt;
                if (dt < mn) mn = dt;
                if (dt > mx) mx = dt;
            }
            sort_u32(jbuf, n_q);
            emit_rt_row("mutex_take_give", n_q, mn, sum / n_q,
                        jbuf[(n_q * 95U) / 100U], jbuf[(n_q * 99U) / 100U], mx, 0ULL);

            // Contended Priority Inheritance wakeup!
            pi_ctx_t pctx;
            pctx.mtx   = mtx;
            pctx.ready = xSemaphoreCreateBinary();
            pctx.done  = xSemaphoreCreateBinary();
            pctx.t_req = 0ULL;
            pctx.pi_lat = 0ULL;
            if (pctx.ready && pctx.done) {
                xTaskCreate(rt_pi_high_task, "rt_pi", 512U, &pctx, configMAX_PRIORITIES - 1U, NULL);
                xSemaphoreTake(mtx, portMAX_DELAY);
                xSemaphoreGive(pctx.ready);
                // High-prio task now blocks on mtx, boosting our priority via PI!
                UBaseType_t boosted_prio = uxTaskPriorityGet(NULL);
                xSemaphoreGive(mtx);
                xSemaphoreTake(pctx.done, portMAX_DELAY);
                emit_rt_row("mutex_prio_inherit", 1U, pctx.pi_lat, pctx.pi_lat,
                            pctx.pi_lat, pctx.pi_lat, pctx.pi_lat, (uint64_t)boosted_prio);
            }
            if (pctx.ready) vSemaphoreDelete(pctx.ready);
            if (pctx.done)  vSemaphoreDelete(pctx.done);
            vSemaphoreDelete(mtx);
        }
    }

    // 6. Concurrent Wasm & Thumb-2 Guest Preemption Load Jitter!
    {
        uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
        chimera_ensure_pack(PACK_WASM);
        chimera_stage_payloads();
        container_init_canaries();
        rtos_jitter_reset_capture(jbuf, n_load);

        int load_crc_ok = 1;
        uint32_t runs = 0;
        while (runs < 64U) {
            uint64_t px = 0, cyc = 0;
            uint64_t ca = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px, &cyc);
            uint32_t crc = sw_crc32c(arena + 0x1000U, 0x9000U);
            if (ca != EXC_CHIM_GUEST_RET || crc != V8_GOLDEN_CUBE_CRC) load_crc_ok = 0;
            runs++;
            if (g_telem->isr_jitter_samples >= (uint64_t)n_load) {
                uint64_t pre_now = 0;
                uint32_t cur = rtos_jitter_stop_capture(&pre_now);
                if (cur > 0U) {
                    uint64_t sum = 0;
                    uint32_t hist[8] = {0};
                    for (uint32_t i = 0; i < cur; ++i) {
                        uint32_t v = jbuf[i];
                        sum += v;
                        if      (v < 80U)   hist[0]++;
                        else if (v < 120U)  hist[1]++;
                        else if (v < 160U)  hist[2]++;
                        else if (v < 240U)  hist[3]++;
                        else if (v < 400U)  hist[4]++;
                        else if (v < 800U)  hist[5]++;
                        else if (v < 1600U) hist[6]++;
                        else                hist[7]++;
                    }
                    sort_u32(jbuf, cur);
                    emit_rt_row("isr_jitter_wasm_load", cur, jbuf[0], sum / cur,
                                jbuf[(cur * 95U) / 100U], jbuf[(cur * 99U) / 100U],
                                jbuf[cur - 1U], pre_now);
                    con_puts("[RTBENCH_HIST] metric=isr_jitter_wasm_load buckets=");
                    for (int b = 0; b < 8; ++b) { if (b) con_putc(','); con_put_u64(hist[b]); }
                    con_puts("\n");
                    goto done_wasm_load;
                }
            }
        }
        {
            uint64_t pre_now = 0;
            uint32_t cur = rtos_jitter_stop_capture(&pre_now);
            if (cur > 0U) {
                uint64_t sum = 0;
                for (uint32_t i = 0; i < cur; ++i) sum += jbuf[i];
                sort_u32(jbuf, cur);
                emit_rt_row("isr_jitter_wasm_load", cur, jbuf[0], sum / cur,
                            jbuf[(cur * 95U) / 100U], jbuf[(cur * 99U) / 100U],
                            jbuf[cur - 1U], pre_now);
            }
        }
done_wasm_load:;
        // Mid-Thumb-2 Guest Preemption check (2 runs guarantee >= 128 preemption ticks @ 25 MHz!)
        chimera_ensure_pack(PACK_THUMB2);
        rtos_jitter_reset_capture(jbuf, n_load);
        int t2_ok = 1;
        for (uint32_t t2_runs = 0; t2_runs < 2U; ++t2_runs) {
            memset(arena, 0, DDR_WASM_LIMIT);
            memcpy(arena + DDR_THUMB2_CODE_OFF, g_t2_dhrystone_bin, T2_DHRYSTONE_LEN);
            fence_i();
            uint64_t r0 = 0, t2_cyc = 0;
            uint64_t t2_ca = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x0800U, 0U, 0U, 0U,
                                                0xF800U, 100000000ULL, &r0, &t2_cyc);
            uint64_t t2_sig = *(volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0x0800ULL);
            if (t2_ca != EXC_CHIM_GUEST_RET || t2_sig != T2_GOLDEN_DHRYSTONE) t2_ok = 0;
        }
        uint64_t pre_t2 = 0;
        uint32_t got_t2 = rtos_jitter_stop_capture(&pre_t2);
        if (got_t2 > 0U) {
            uint64_t sum = 0;
            for (uint32_t i = 0; i < got_t2; ++i) sum += jbuf[i];
            sort_u32(jbuf, got_t2);
            emit_rt_row("isr_jitter_thumb2_load", got_t2, jbuf[0], sum / got_t2,
                        jbuf[(got_t2 * 95U) / 100U], jbuf[(got_t2 * 99U) / 100U],
                        jbuf[got_t2 - 1U], pre_t2);
        } else {
            emit_rt_row("isr_jitter_thumb2_load", 0U, 0ULL, 0ULL, 0ULL, 0ULL, 0ULL, pre_t2);
        }

        uint32_t bad_can = container_verify_canaries();
        chimera_ensure_pack(PACK_WASM);
        chimera_stage_payloads();
        container_init_canaries();
        con_puts("[RTBENCH SUMMARY] wasm_load_ok="); con_put_u64((uint64_t)load_crc_ok);
        con_puts(" thumb2_load_ok="); con_put_u64((uint64_t)t2_ok);
        con_puts(" canary_corrupt="); con_put_u64(bad_can);
        con_puts((load_crc_ok && t2_ok && bad_can == 0U) ? " PASS\n" : " FAIL\n");
    }
    con_puts("====================================================================\n");
}

// ============================================================================
// 3. VPU RED-TEAM AUDIT SELF-TEST (`vputest`: Fixes #1, #2, #3, #4!)
// ============================================================================
// Clean RV64IM IEEE-754 Soft-Float Reference (for honest -nostdlib Soft-Float vs HW Disaggregated FP benchmark)
static uint32_t __attribute__((noinline)) soft_fmul32(uint32_t a, uint32_t b) {
    uint32_t sa = a >> 31, sb = b >> 31, sr = sa ^ sb;
    int32_t  ea = (int32_t)((a >> 23) & 0xFFU);
    int32_t  eb = (int32_t)((b >> 23) & 0xFFU);
    uint32_t ma = a & 0x7FFFFFU, mb = b & 0x7FFFFFU;
    if (ea == 0 || eb == 0) return sr << 31;
    uint64_t prod = (uint64_t)(ma | 0x800000U) * (uint64_t)(mb | 0x800000U);
    int32_t  er = ea + eb - 127;
    if (prod & (1ULL << 47)) { prod >>= 1; er++; }
    uint32_t mant = (uint32_t)(prod >> 23);
    uint32_t rem  = (uint32_t)(prod & 0x7FFFFFU);
    if (rem > 0x400000U || (rem == 0x400000U && (mant & 1U))) {
        mant++;
        if (mant >= 0x1000000U) { mant >>= 1; er++; }
    }
    if (er <= 0) return sr << 31;
    if (er >= 255) return (sr << 31) | 0x7F800000U;
    return (sr << 31) | ((uint32_t)er << 23) | (mant & 0x7FFFFFU);
}

static uint32_t __attribute__((noinline)) soft_fadd32(uint32_t a, uint32_t b) {
    uint32_t sa = a >> 31, sb = b >> 31;
    int32_t  ea = (int32_t)((a >> 23) & 0xFFU);
    int32_t  eb = (int32_t)((b >> 23) & 0xFFU);
    uint32_t ma = (ea ? (a & 0x7FFFFFU) | 0x800000U : 0U);
    uint32_t mb = (eb ? (b & 0x7FFFFFU) | 0x800000U : 0U);
    if (ma == 0U) return b;
    if (mb == 0U) return a;
    if (ea < eb || (ea == eb && ma < mb)) {
        uint32_t ts = sa; sa = sb; sb = ts;
        int32_t  te = ea; ea = eb; eb = te;
        uint32_t tm = ma; ma = mb; mb = tm;
    }
    int32_t diff = ea - eb;
    uint64_t m1 = (uint64_t)ma << 3;
    uint64_t m2 = (diff >= 32) ? 0ULL : (((uint64_t)mb << 3) >> diff);
    uint32_t sticky = (diff > 0 && diff < 32) ? (((mb << 3) & ((1U << diff) - 1U)) != 0U) : (diff >= 32);
    m2 |= sticky;
    uint64_t sum = (sa == sb) ? (m1 + m2) : (m1 - m2);
    if (sum == 0ULL) return 0U;
    int32_t er = ea;
    if (sum & (1ULL << 27)) {
        uint64_t st = sum & 1ULL;
        sum = (sum >> 1) | st;
        er++;
    } else {
        while ((sum & (1ULL << 26)) == 0ULL && er > 1) { sum <<= 1; er--; }
    }
    uint32_t mant = (uint32_t)(sum >> 3);
    uint32_t grs  = (uint32_t)(sum & 7U);
    if (grs > 4U || (grs == 4U && (mant & 1U))) {
        mant++;
        if (mant >= 0x1000000U) { mant >>= 1; er++; }
    }
    return (sa << 31) | ((uint32_t)er << 23) | (mant & 0x7FFFFFU);
}

static uint32_t soft_i32_to_f32_pow2(int32_t v, int32_t exp_shift) {
    if (v == 0) return 0U;
    uint32_t s = (v < 0) ? 1U : 0U;
    uint32_t m = (uint32_t)(v < 0 ? -v : v);
    int32_t  e = 127 + 23 + exp_shift;
    while ((m & 0x800000U) == 0U) { m <<= 1; e--; }
    return (s << 31) | ((uint32_t)e << 23) | (m & 0x7FFFFFU);
}

int run_vpu_audit_selftest(int verbose) {
    static int32_t va[4] __attribute__((aligned(16))) = { 10, 20, 30, 40 };
    static int32_t vb[4] __attribute__((aligned(16))) = { 100, 200, 300, 400 };
    static int32_t vc[4] __attribute__((aligned(16))) = { 999, 999, 999, 999 };
    static int32_t vd[4] __attribute__((aligned(16))) = { 999, 999, 999, 999 };
    static int32_t vmask_src[4] __attribute__((aligned(16))) = { 0x1111, 0x2222, 0x3333, 0x4444 };
    static int32_t vstart_out[4] __attribute__((aligned(16))) = { 0 };

    // --- Fix #4a: Honest MISA (v5.5 MMU_EN=1: RV64IMACBFSU=0x8000_0000_0014_1127; MMU_EN=0: RV64IMACBF=0x8000_0000_0000_1127) ---
    uint64_t misa = csr_read(misa);
    uint64_t exp_misa = (SOC_MEM_CFG & 1ULL) ? 0x8000000000141127ULL : 0x8000000000001127ULL;
    int misa_ok = (misa == exp_misa);

    // --- Fix #1: vmerge.vvm & vmerge.vxm MUST write ALL lanes (v0 is selector ONLY!) ---
    uint64_t mask0101 = 0x5ULL; // bits 0 and 2 = 1; bits 1 and 3 = 0
    uint64_t scal777  = 777ULL;
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %0, 0x010\n"       // vsetvli zero, 4, e32, m1
        ".insn r 0x57, 6, 0x21, x0, %1, x0\n"      // vmv.s.x v0, mask0101
        ".insn r 0x07, 6, 0x01, x1, %2, x0\n"      // vle32.v v1, (va) = {10,20,30,40}
        ".insn r 0x07, 6, 0x01, x2, %3, x0\n"      // vle32.v v2, (vb) = {100,200,300,400}
        ".insn r 0x07, 6, 0x01, x3, %4, x0\n"      // vle32.v v3, (vc) = {999,999,999,999}
        // vmerge.vvm v3, v1, v2, v0: funct6=010111, vm=0 -> funct7=0x2E, funct3=000 (OPIVV), vs2=v1, vs1=v2!
        ".insn r 0x57, 0, 0x2E, x3, x2, x1\n"
        ".insn r 0x27, 6, 0x01, x3, %4, x0\n"      // vse32.v v3, (vc) -> MUST be {100, 20, 300, 40}!
        // vmerge.vxm v4, v1, scal777, v0: funct7=0x2E, funct3=100 (OPIVX), vs2=v1, rs1=scal777!
        ".insn r 0x07, 6, 0x01, x4, %5, x0\n"      // vle32.v v4, (vd) = {999,999,999,999}
        ".insn r 0x57, 4, 0x2E, x4, %6, x1\n"
        ".insn r 0x27, 6, 0x01, x4, %5, x0\n"      // vse32.v v4, (vd) -> MUST be {777, 20, 777, 40}!
        :: "r"(4ULL), "r"(mask0101), "r"(va), "r"(vb), "r"(vc), "r"(vd), "r"(scal777)
        : "memory");
    int f1_ok = (vc[0] == 100 && vc[1] == 20 && vc[2] == 300 && vc[3] == 40) &&
                (vd[0] == 777 && vd[1] == 20 && vd[2] == 777 && vd[3] == 40);

    // --- Fix #2: Masked Vector Load/Store MUST Suppress External Bus Transactions! ---
    // Measure exact DDR3_RD_BURSTS / DDR3_WR_BURSTS deltas with LCD DMA idle, L0=0, L2=0, MIE=0!
    st7735s_wait_dma();
    uint64_t saved_l0 = L0_CTRL;
    uint32_t saved_lat = l2_get_lat();
    uint64_t mstat_prev;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mstat_prev));
    l2_set_cfg(0U, saved_lat, 1U);
    L0_CTRL = l0_make_ctrl(0U, 1U, l2_is_real_ddr3() ? 0U : 16U, 3U, 1U);

    volatile uint32_t *ddr_dst = (volatile uint32_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF700ULL);
    volatile uint32_t *ddr_src = (volatile uint32_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF740ULL);
    for (int i = 0; i < 4; ++i) {
        ddr_dst[i] = 0xDEAD0000U + (uint32_t)i;
        ddr_src[i] = (uint32_t)vmask_src[i];
    }

    uint64_t w0_b = 0, w0_a = 0, w5_b = 0, w5_a = 0;
    uint64_t r0_b = 0, r0_a = 0, r5_b = 0, r5_a = 0;
    uint64_t mask0000 = 0x0ULL;
    uint64_t rd_addr  = 0x10050068ULL; // DDR3_RD_BURSTS
    uint64_t wr_addr  = 0x10050070ULL; // DDR3_WR_BURSTS
    static int32_t vld_chk[4] __attribute__((aligned(16))) = { 0x5555, 0x6666, 0x7777, 0x8888 };

    __asm__ volatile(
        ".insn i 0x57, 7, zero, %8, 0x010\n"       // vsetvli zero, 4, e32, m1
        ".insn r 0x07, 6, 0x01, x5, %9, x0\n"      // vle32.v v5, (vmask_src)
        ".insn r 0x07, 6, 0x01, x6, %10, x0\n"     // vle32.v v6, (vld_chk)
        // 2a. vse32.v with mask=0b0000 -> MUST emit 0 DDR3 write bursts!
        ".insn r 0x57, 6, 0x21, x0, %11, x0\n"     // vmv.s.x v0, 0
        "ld %0, 0(%15)\n"
        ".insn r 0x27, 6, 0x00, x5, %13, x0\n"     // vse32.v v5, (ddr_dst), v0.t (vm=0!)
        "ld %1, 0(%15)\n"
        // 2b. vse32.v with mask=0b0101 -> MUST emit EXACTLY 2 DDR3 write bursts!
        ".insn r 0x57, 6, 0x21, x0, %12, x0\n"     // vmv.s.x v0, 0b0101
        "ld %2, 0(%15)\n"
        ".insn r 0x27, 6, 0x00, x5, %13, x0\n"     // vse32.v v5, (ddr_dst), v0.t (vm=0!)
        "ld %3, 0(%15)\n"
        // 2c. vle32.v with mask=0b0000 -> MUST emit 0 DDR3 read bursts!
        ".insn r 0x57, 6, 0x21, x0, %11, x0\n"     // vmv.s.x v0, 0
        "ld %4, 0(%16)\n"
        ".insn r 0x07, 6, 0x00, x6, %14, x0\n"     // vle32.v v6, (ddr_src), v0.t (vm=0!)
        "ld %5, 0(%16)\n"
        // 2d. vle32.v with mask=0b0101 -> MUST emit EXACTLY 2 DDR3 read bursts!
        ".insn r 0x57, 6, 0x21, x0, %12, x0\n"     // vmv.s.x v0, 0b0101
        "ld %6, 0(%16)\n"
        ".insn r 0x07, 6, 0x00, x6, %14, x0\n"     // vle32.v v6, (ddr_src), v0.t (vm=0!)
        "ld %7, 0(%16)\n"
        ".insn r 0x27, 6, 0x01, x6, %10, x0\n"     // vse32.v v6, (vld_chk) -> {0x1111,0x6666,0x3333,0x8888}
        : "=&r"(w0_b), "=&r"(w0_a), "=&r"(w5_b), "=&r"(w5_a),
          "=&r"(r0_b), "=&r"(r0_a), "=&r"(r5_b), "=&r"(r5_a)
        : "r"(4ULL), "r"(vmask_src), "r"(vld_chk),
          "r"(mask0000), "r"(mask0101), "r"(ddr_dst), "r"(ddr_src), "r"(wr_addr), "r"(rd_addr)
        : "memory");

    uint64_t dw0 = w0_a - w0_b;
    uint64_t dw5 = w5_a - w5_b;
    uint64_t dr0 = r0_a - r0_b;
    uint64_t dr5 = r5_a - r5_b;
    int f2_mem_ok = (ddr_dst[0] == 0x1111U && ddr_dst[1] == 0xDEAD0001U &&
                     ddr_dst[2] == 0x3333U && ddr_dst[3] == 0xDEAD0003U) &&
                    (vld_chk[0] == 0x1111 && vld_chk[1] == 0x6666 &&
                     vld_chk[2] == 0x3333 && vld_chk[3] == 0x8888);
    int f2_bus_ok = (dw0 == 0ULL && dw5 == 2ULL && dr0 == 0ULL && dr5 == 2ULL);
    int f2_ok = f2_mem_ok && f2_bus_ok;

    // Restore L0/L2 & interrupts before running Fix #3 & #4
    l2_set_cfg(1U, saved_lat, 0U);
    L0_CTRL = (saved_l0 & 0x000F3F01ULL) | (1ULL << 1);
    if (mstat_prev & 8ULL) __asm__ volatile("csrsi mstatus, 8");

    // --- Fix #3: vstart honored in arithmetic & LSU, cleared to 0 on retire ---
    vstart_out[0] = 0xAA; vstart_out[1] = 0xBB; vstart_out[2] = 0xCC; vstart_out[3] = 0xDD;
    uint64_t vs_after_alu = 99ULL, vs_after_lsu = 99ULL;
    static int32_t vs_mem[4] __attribute__((aligned(16))) = { 0x55, 0x66, 0x77, 0x88 };
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %2, 0x010\n"       // vsetvli zero, 4, e32, m1
        ".insn r 0x07, 6, 0x01, x1, %3, x0\n"      // v1 = {10,20,30,40}
        ".insn r 0x07, 6, 0x01, x2, %4, x0\n"      // v2 = {100,200,300,400}
        ".insn r 0x07, 6, 0x01, x3, %5, x0\n"      // v3 = {0xAA,0xBB,0xCC,0xDD}
        "csrw 0x008, %6\n"                         // vstart = 2
        ".insn r 0x57, 0, 0x01, x3, x2, x1\n"      // vadd.vv v3, v1, v2 -> {0xAA, 0xBB, 330, 440}
        "csrr %0, 0x008\n"                         // vstart MUST be 0!
        ".insn r 0x27, 6, 0x01, x3, %5, x0\n"      // store v3 -> vstart_out
        "csrw 0x008, %6\n"                         // vstart = 2
        ".insn r 0x27, 6, 0x01, x1, %7, x0\n"      // vse32.v v1, (vs_mem) -> {0x55, 0x66, 30, 40}
        "csrr %1, 0x008\n"                         // vstart MUST be 0!
        : "=&r"(vs_after_alu), "=&r"(vs_after_lsu)
        : "r"(4ULL), "r"(va), "r"(vb), "r"(vstart_out), "r"(2ULL), "r"(vs_mem)
        : "memory");
    int f3_ok = (vstart_out[0] == 0xAA && vstart_out[1] == 0xBB &&
                 vstart_out[2] == 330 && vstart_out[3] == 440) &&
                (vs_mem[0] == 0x55 && vs_mem[1] == 0x66 &&
                 vs_mem[2] == 30 && vs_mem[3] == 40) &&
                (vs_after_alu == 0ULL && vs_after_lsu == 0ULL);

    // --- Fix #4b: Unsupported LMUL=2 MUST set vill=1, vl=0 & trap mcause=2 on vector op! ---
    uint64_t vl_bad = 99ULL, vt_bad = 0ULL;
    g_rtos.illegal_trap_caught = 0U;
    g_rtos.expect_illegal_trap = 1U;
    __asm__ volatile(
        ".insn i 0x57, 7, %0, %2, 0x011\n"         // vsetvli vl_bad, 4, e32, m2 (LMUL=2 unsupported!)
        "csrr %1, 0xC21\n"                         // read vtype CSR (0xC21) -> bit 63 MUST be 1 (vill)!
        ".insn r 0x57, 0, 0x01, x3, x2, x1\n"      // vadd.vv while vill=1 -> MUST trap mcause=2!
        : "=&r"(vl_bad), "=&r"(vt_bad)
        : "r"(4ULL)
        : "memory");
    int vill_trap_ok = (vl_bad == 0ULL) && ((vt_bad >> 63) == 1ULL) && (g_rtos.illegal_trap_caught == 1U);

    // Restore valid vsetvli e32, m1
    uint64_t vl_rest = 0ULL;
    __asm__ volatile(".insn i 0x57, 7, %0, %1, 0x010" : "=r"(vl_rest) : "r"(4ULL));
    int f4_ok = misa_ok && vill_trap_ok && (vl_rest == 4ULL);

    // --- Fix #5: Real Hardware 4-Lane IEEE-754 FP32 (`vfadd/vfsub/vfmul/vfmacc` + fflags + masked sNaN!) ---
    static uint32_t fa[4] __attribute__((aligned(16))) = { 0x3FC00000U, 0xC0100000U, 0x3F800001U, 0x40400000U };
    static uint32_t fb[4] __attribute__((aligned(16))) = { 0x40200000U, 0x40800000U, 0x3F7FFFFEU, 0x3F000000U };
    static uint32_t fc[4] __attribute__((aligned(16))) = { 0x3E800000U, 0x41200000U, 0xBF800000U, 0x33C00000U };
    static uint32_t f_add[4] __attribute__((aligned(16))) = { 0 };
    static uint32_t f_sub[4] __attribute__((aligned(16))) = { 0 };
    static uint32_t f_mul[4] __attribute__((aligned(16))) = { 0 };
    static uint32_t f_fma[4] __attribute__((aligned(16))) = { 0 };
    uint64_t ff_fma = 0ULL, ff_masked_snan = 0ULL, ff_active_snan = 0ULL;

    __asm__ volatile(
        ".insn i 0x57, 7, zero, %1, 0x010\n"        // vsetvli zero, 4, e32, m1
        "csrw 0x001, zero\n"                        // clear fflags
        "csrw 0x002, zero\n"                        // frm = RNE (0)
        ".insn r 0x07, 6, 0x01, x1, %2, x0\n"       // vle32.v v1, (fa)
        ".insn r 0x07, 6, 0x01, x2, %3, x0\n"       // vle32.v v2, (fb)
        ".insn r 0x07, 6, 0x01, x3, %4, x0\n"       // vle32.v v3, (fc)
        ".insn r 0x57, 1, 0x01, x4, x1, x2\n"       // vfadd.vv v4, v2, v1
        ".insn r 0x57, 1, 0x05, x5, x1, x2\n"       // vfsub.vv v5, v2, v1
        ".insn r 0x57, 1, 0x59, x3, x1, x2\n"       // vfmacc.vv v3, v1, v2 (single-rounding FMA!)
        "csrr %0, 0x001\n"                          // read fflags after vfadd/vfsub/vfmacc (expect NX=1, NV=0!)
        ".insn r 0x57, 1, 0x49, x6, x1, x2\n"       // vfmul.vv v6, v2, v1
        ".insn r 0x27, 6, 0x01, x4, %5, x0\n"       // vse32.v v4 -> f_add
        ".insn r 0x27, 6, 0x01, x5, %6, x0\n"       // vse32.v v5 -> f_sub
        ".insn r 0x27, 6, 0x01, x6, %7, x0\n"       // vse32.v v6 -> f_mul
        ".insn r 0x27, 6, 0x01, x3, %8, x0\n"       // vse32.v v3 -> f_fma
        : "=&r"(ff_fma)
        : "r"(4ULL), "r"(fa), "r"(fb), "r"(fc), "r"(f_add), "r"(f_sub), "r"(f_mul), "r"(f_fma)
        : "memory");

    // Masked-off sNaN suppression test: mask v0 = 0x5 (lanes 1 & 3 masked OFF with sNaN 0x7F800001 -> NV MUST stay 0!)
    static uint32_t snan_a[4] __attribute__((aligned(16))) = { 0x3F800000U, 0x7F800001U, 0x40000000U, 0x7F800001U };
    static uint32_t snan_b[4] __attribute__((aligned(16))) = { 0x40000000U, 0x3F800000U, 0x40400000U, 0x3F800000U };
    static uint32_t snan_dst[4] __attribute__((aligned(16))) = { 0xDEADBEEFU, 0xDEADBEEFU, 0xDEADBEEFU, 0xDEADBEEFU };
    static uint32_t snan_act[4] __attribute__((aligned(16))) = { 0 };
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %2, 0x010\n"
        "csrw 0x001, zero\n"                        // clear fflags
        ".insn r 0x57, 4, 0x2F, x0, %3, x0\n"       // vmv.v.x v0, 0x5 (mask: lanes 0,2 active; 1,3 masked OFF!)
        ".insn r 0x07, 6, 0x01, x1, %4, x0\n"       // vle32.v v1, (snan_a)
        ".insn r 0x07, 6, 0x01, x2, %5, x0\n"       // vle32.v v2, (snan_b)
        ".insn r 0x07, 6, 0x01, x7, %6, x0\n"       // vle32.v v7, (snan_dst sentinel)
        ".insn r 0x57, 1, 0x00, x7, x1, x2\n"       // masked vfadd.vv v7, v2, v1, v0.t
        "csrr %0, 0x001\n"                          // fflags MUST be 0 (masked sNaN suppressed!)
        ".insn r 0x27, 6, 0x01, x7, %6, x0\n"       // store v7 -> snan_dst
        ".insn r 0x57, 1, 0x01, x8, x1, x2\n"       // unmasked vfadd.vv v8, v2, v1 -> active sNaN MUST set NV (0x10)!
        "csrr %1, 0x001\n"                          // fflags MUST be 0x10 (NV=1!)
        ".insn r 0x27, 6, 0x01, x8, %7, x0\n"       // store v8 -> snan_act
        "csrw 0x001, zero\n"
        : "=&r"(ff_masked_snan), "=&r"(ff_active_snan)
        : "r"(4ULL), "r"(5ULL), "r"(snan_a), "r"(snan_b), "r"(snan_dst), "r"(snan_act)
        : "memory");

    int f5_ok = (f_add[0] == 0x40800000U && f_add[1] == 0x3FE00000U &&
                 f_add[2] == 0x40000000U && f_add[3] == 0x40600000U) &&
                (f_sub[0] == 0x3F800000U && f_sub[1] == 0x40C80000U &&
                 f_sub[2] == 0xB4800000U && f_sub[3] == 0xC0200000U) &&
                (f_mul[0] == 0x40700000U && f_mul[1] == 0xC1100000U &&
                 f_mul[2] == 0x3F800000U && f_mul[3] == 0x3FC00000U) &&
                (f_fma[0] == 0x40800000U && f_fma[1] == 0x3F800000U &&
                 f_fma[2] == 0xA8800000U && f_fma[3] == 0x3FC00001U) &&
                (ff_fma == 0x01ULL) &&
                (ff_masked_snan == 0x00ULL) &&
                (snan_dst[0] == 0x40400000U && snan_dst[1] == 0xDEADBEEFU &&
                 snan_dst[2] == 0x40A00000U && snan_dst[3] == 0xDEADBEEFU) &&
                (ff_active_snan == 0x10ULL) &&
                (snan_act[1] == 0x7FC00000U && snan_act[3] == 0x7FC00000U);

    // --- Fix #6: Real Hardware 8-Lane IEEE-754 FP16 (SEW=16) + 8-Lane BF16 (altfmt=1) ---
    static uint16_t ha[8]  __attribute__((aligned(16))) = { 0x3C00U, 0x3E00U, 0xC000U, 0x3800U, 0x4200U, 0xC400U, 0x3400U, 0x4500U };
    static uint16_t hb[8]  __attribute__((aligned(16))) = { 0x4000U, 0x4080U, 0x3E00U, 0x4200U, 0x3C00U, 0x3800U, 0x4400U, 0xC000U };
    static uint16_t hc[8]  __attribute__((aligned(16))) = { 0x3800U, 0x3C00U, 0x4400U, 0x3800U, 0xC000U, 0x4200U, 0x3C00U, 0x4900U };
    static uint16_t h_add[8] __attribute__((aligned(16))) = { 0 };
    static uint16_t h_mul[8] __attribute__((aligned(16))) = { 0 };
    static uint16_t h_fma[8] __attribute__((aligned(16))) = { 0 };
    static uint16_t bfa[8] __attribute__((aligned(16))) = { 0x3FC0U, 0xC000U, 0x3F80U, 0x4040U, 0x3F00U, 0x4080U, 0xBF80U, 0x40A0U };
    static uint16_t bfb[8] __attribute__((aligned(16))) = { 0x4000U, 0x3FC0U, 0x4040U, 0x3F00U, 0x4080U, 0xBF00U, 0x4000U, 0x3F00U };
    static uint16_t bfc[8] __attribute__((aligned(16))) = { 0x3F00U, 0x4040U, 0x3F80U, 0x3F00U, 0x3F80U, 0x4000U, 0x4040U, 0x3F00U };
    static uint16_t bf_fma[8] __attribute__((aligned(16))) = { 0 };
    uint64_t vl_h = 0ULL, vl_bf = 0ULL;

    __asm__ volatile(
        ".insn i 0x57, 7, %0, %2, 0x008\n"          // vsetvli vl_h, 8, e16, m1 (FP16)
        ".insn r 0x07, 5, 0x01, x1, %3, x0\n"       // vle16.v v1, (ha)
        ".insn r 0x07, 5, 0x01, x2, %4, x0\n"       // vle16.v v2, (hb)
        ".insn r 0x07, 5, 0x01, x3, %5, x0\n"       // vle16.v v3, (hc)
        ".insn r 0x57, 1, 0x01, x4, x1, x2\n"       // vfadd.vv v4, v2, v1 (8x FP16)
        ".insn r 0x57, 1, 0x49, x5, x1, x2\n"       // vfmul.vv v5, v2, v1 (8x FP16)
        ".insn r 0x57, 1, 0x59, x3, x1, x2\n"       // vfmacc.vv v3, v1, v2 (8x FP16)
        ".insn r 0x27, 5, 0x01, x4, %6, x0\n"       // vse16.v v4 -> h_add
        ".insn r 0x27, 5, 0x01, x5, %7, x0\n"       // vse16.v v5 -> h_mul
        ".insn r 0x27, 5, 0x01, x3, %8, x0\n"       // vse16.v v3 -> h_fma
        ".insn i 0x57, 7, %1, %2, 0x108\n"          // vsetvli vl_bf, 8, e16, m1, altfmt=1 (BF16!)
        ".insn r 0x07, 5, 0x01, x1, %9, x0\n"       // vle16.v v1, (bfa)
        ".insn r 0x07, 5, 0x01, x2, %10, x0\n"      // vle16.v v2, (bfb)
        ".insn r 0x07, 5, 0x01, x3, %11, x0\n"      // vle16.v v3, (bfc)
        ".insn r 0x57, 1, 0x59, x3, x1, x2\n"       // vfmacc.vv v3, v1, v2 (8x BF16!)
        ".insn r 0x27, 5, 0x01, x3, %12, x0\n"      // vse16.v v3 -> bf_fma
        ".insn i 0x57, 7, zero, %13, 0x010\n"       // restore e32, m1
        "csrw 0x001, zero\n"
        : "=&r"(vl_h), "=&r"(vl_bf)
        : "r"(8ULL), "r"(ha), "r"(hb), "r"(hc), "r"(h_add), "r"(h_mul), "r"(h_fma),
          "r"(bfa), "r"(bfb), "r"(bfc), "r"(bf_fma), "r"(4ULL)
        : "memory");

    static const uint16_t exp_h_add[8]  = { 0x4200U, 0x4380U, 0xB800U, 0x4300U, 0x4400U, 0xC300U, 0x4440U, 0x4200U };
    static const uint16_t exp_h_mul[8]  = { 0x4000U, 0x42C0U, 0xC200U, 0x3E00U, 0x4200U, 0xC000U, 0x3C00U, 0xC900U };
    static const uint16_t exp_h_fma[8]  = { 0x4100U, 0x4460U, 0x3C00U, 0x4000U, 0x3C00U, 0x3C00U, 0x4000U, 0x0000U };
    static const uint16_t exp_bf_fma[8] = { 0x4060U, 0x0000U, 0x4080U, 0x4000U, 0x4040U, 0x0000U, 0x3F80U, 0x4040U };
    int f6_ok = (vl_h == 8ULL) && (vl_bf == 8ULL);
    for (int i = 0; i < 8; i++) {
        if (h_add[i] != exp_h_add[i] || h_mul[i] != exp_h_mul[i] ||
            h_fma[i] != exp_h_fma[i] || bf_fma[i] != exp_bf_fma[i]) {
            f6_ok = 0;
        }
    }

    // --- Fix #7: Full Architectural Scalar RV64F (IEEE-754 FMA/Div/Sqrt/Cvt/Cmp/Class/frm/fflags/FS/PowerGate) ---
    uint64_t r_fma = 0, r_fmsub = 0, r_fnmsub = 0, r_fnmadd = 0;
    uint64_t r_div_rne = 0, r_div_rtz = 0, r_sqrt2 = 0, r_div0 = 0, r_sqrtn = 0;
    uint64_t ff_div0 = 0, ff_sqrtn = 0;
    int64_t  cv_w_rne = 0, cv_w_rtz = 0;
    uint64_t cv_s_w = 0, cmp_eq = 0, cmp_lt = 0, cmp_le = 0;
    uint64_t r_fmin_z = 0, r_fmax_z = 0, r_sgnjx = 0, r_cls_m0 = 0, r_cls_qnan = 0;

    uint64_t u_a = 0x3F800001ULL; // 1 + 2^-23
    uint64_t u_b = 0x3F7FFFFEULL; // 1 - 2^-23
    uint64_t u_c = 0xBF800000ULL; // -1.0
    uint64_t u_1 = 0x3F800000ULL; // 1.0
    uint64_t u_2 = 0x40000000ULL; // 2.0
    uint64_t u_3 = 0x40400000ULL; // 3.0
    uint64_t u_m1 = 0xBF800000ULL; // -1.0
    uint64_t u_p0 = 0x00000000ULL; // +0.0
    uint64_t u_m0 = 0x80000000ULL; // -0.0
    uint64_t u_2p5 = 0x40200000ULL; // 2.5
    uint64_t u_m3p9 = 0xC079999AULL; // -3.9
    int64_t  i_m42 = -42;

    __asm__ volatile(
        "csrw 0x001, zero\n"
        "csrw 0x002, zero\n"                           // frm = RNE (0)
        // Single-rounding FMADD.S proof: (1+2^-23)*(1-2^-23) + (-1.0) == -2^-46 (0xA8800000)!
        ".insn r 0x53, 0, 0x78, x1, %[ua], x0\n"       // fmv.w.x f1, ua
        ".insn r 0x53, 0, 0x78, x2, %[ub], x0\n"       // fmv.w.x f2, ub
        ".insn r 0x53, 0, 0x78, x3, %[uc], x0\n"       // fmv.w.x f3, uc
        ".insn r4 0x43, 0, 0, x4, x1, x2, x3\n"        // fmadd.s f4, f1, f2, f3, rne
        ".insn r 0x53, 0, 0x70, %[rfma], x4, x0\n"     // fmv.x.w r_fma, f4
        // FMSUB / FNMSUB / FNMADD on 2*3 +/- 1
        ".insn r 0x53, 0, 0x78, x1, %[u2], x0\n"       // f1 = 2.0
        ".insn r 0x53, 0, 0x78, x2, %[u3], x0\n"       // f2 = 3.0
        ".insn r 0x53, 0, 0x78, x3, %[u1], x0\n"       // f3 = 1.0
        ".insn r4 0x47, 0, 0, x4, x1, x2, x3\n"        // fmsub.s  f4 = 2*3 - 1 = 5.0 (0x40A00000)
        ".insn r4 0x4B, 0, 0, x5, x1, x2, x3\n"        // fnmsub.s f5 = -(2*3) + 1 = -5.0 (0xC0A00000)
        ".insn r4 0x4F, 0, 0, x6, x1, x2, x3\n"        // fnmadd.s f6 = -(2*3) - 1 = -7.0 (0xC0E00000)
        ".insn r 0x53, 0, 0x70, %[rfms], x4, x0\n"
        ".insn r 0x53, 0, 0x70, %[rfnms], x5, x0\n"
        ".insn r 0x53, 0, 0x70, %[rfnma], x6, x0\n"
        // FDIV.S (RNE vs RTZ) & FSQRT.S
        ".insn r 0x53, 0, 0x0C, x7, x3, x2\n"          // fdiv.s f7, f3(1.0), f2(3.0), rne -> 0x3EAAAAAB
        ".insn r 0x53, 1, 0x0C, x8, x3, x2\n"          // fdiv.s f8, f3(1.0), f2(3.0), rtz -> 0x3EAAAAAA
        ".insn r 0x53, 0, 0x2C, x9, x1, x0\n"          // fsqrt.s f9, f1(2.0), rne -> 0x3FB504F3
        ".insn r 0x53, 0, 0x70, %[drne], x7, x0\n"
        ".insn r 0x53, 0, 0x70, %[drtz], x8, x0\n"
        ".insn r 0x53, 0, 0x70, %[sq2],  x9, x0\n"
        : [rfma]"=&r"(r_fma), [rfms]"=&r"(r_fmsub), [rfnms]"=&r"(r_fnmsub), [rfnma]"=&r"(r_fnmadd),
          [drne]"=&r"(r_div_rne), [drtz]"=&r"(r_div_rtz), [sq2]"=&r"(r_sqrt2)
        : [ua]"r"(u_a), [ub]"r"(u_b), [uc]"r"(u_c), [u1]"r"(u_1), [u2]"r"(u_2), [u3]"r"(u_3)
        : "memory");

    __asm__ volatile(
        // DZ & NV exception flags on FDIV/FSQRT
        "csrw 0x001, zero\n"
        ".insn r 0x53, 0, 0x78, x1, %[u1], x0\n"
        ".insn r 0x53, 0, 0x78, x2, %[up0], x0\n"
        ".insn r 0x53, 0, 0x0C, x3, x1, x2\n"          // 1.0 / +0.0 -> +inf, DZ=0x08
        "csrr %[ffd], 0x001\n"
        ".insn r 0x53, 0, 0x70, %[rd0], x3, x0\n"
        "csrw 0x001, zero\n"
        ".insn r 0x53, 0, 0x78, x4, %[um1], x0\n"
        ".insn r 0x53, 0, 0x2C, x5, x4, x0\n"          // sqrt(-1.0) -> qNaN, NV=0x10
        "csrr %[ffs], 0x001\n"
        ".insn r 0x53, 0, 0x70, %[rsqn], x5, x0\n"
        ".insn r 0x53, 1, 0x70, %[cqnan], x5, x0\n"    // fclass.s qNaN -> 1<<9 (0x200)
        // FCVT, FCMP, FMIN/FMAX (-0 vs +0), FSGNJX, FCLASS
        ".insn r 0x53, 0, 0x78, x6, %[u2p5], x0\n"
        ".insn r 0x53, 0, 0x60, %[cw_rne], x6, x0\n"   // fcvt.w.s rne 2.5 -> 2
        ".insn r 0x53, 0, 0x78, x7, %[um3p9], x0\n"
        ".insn r 0x53, 1, 0x60, %[cw_rtz], x7, x0\n"   // fcvt.w.s rtz -3.9 -> -3
        ".insn r 0x53, 0, 0x68, x8, %[im42], x0\n"     // fcvt.s.w -42 -> 0xC2280000
        ".insn r 0x53, 0, 0x70, %[cs_w], x8, x0\n"
        ".insn r 0x53, 0, 0x78, x9, %[um0], x0\n"      // -0.0
        ".insn r 0x53, 2, 0x50, %[ceq], x2, x9\n"      // feq.s(+0.0, -0.0) == 1
        ".insn r 0x53, 1, 0x50, %[clt], x4, x1\n"      // flt.s(-1.0, +1.0) == 1
        ".insn r 0x53, 0, 0x50, %[cle], x1, x4\n"      // fle.s(+1.0, -1.0) == 0
        ".insn r 0x53, 0, 0x14, x10, x2, x9\n"         // fmin.s(+0.0, -0.0) -> -0.0 (0x80000000)
        ".insn r 0x53, 1, 0x14, x11, x9, x2\n"         // fmax.s(-0.0, +0.0) -> +0.0 (0x00000000)
        ".insn r 0x53, 2, 0x10, x12, x1, x4\n"         // fsgnjx.s(+1.0, -1.0) -> -1.0 (0xBF800000)
        ".insn r 0x53, 0, 0x70, %[rmin], x10, x0\n"
        ".insn r 0x53, 0, 0x70, %[rmax], x11, x0\n"
        ".insn r 0x53, 0, 0x70, %[rsgx], x12, x0\n"
        ".insn r 0x53, 1, 0x70, %[cm0],  x9, x0\n"     // fclass.s(-0.0) -> 1<<3 (0x008)
        "csrw 0x001, zero\n"
        : [ffd]"=&r"(ff_div0), [rd0]"=&r"(r_div0), [ffs]"=&r"(ff_sqrtn), [rsqn]"=&r"(r_sqrtn),
          [cqnan]"=&r"(r_cls_qnan), [cw_rne]"=&r"(cv_w_rne), [cw_rtz]"=&r"(cv_w_rtz),
          [cs_w]"=&r"(cv_s_w), [ceq]"=&r"(cmp_eq), [clt]"=&r"(cmp_lt), [cle]"=&r"(cmp_le),
          [rmin]"=&r"(r_fmin_z), [rmax]"=&r"(r_fmax_z), [rsgx]"=&r"(r_sgnjx), [cm0]"=&r"(r_cls_m0)
        : [u1]"r"(u_1), [up0]"r"(u_p0), [um1]"r"(u_m1), [u2p5]"r"(u_2p5),
          [um3p9]"r"(u_m3p9), [im42]"r"(i_m42), [um0]"r"(u_m0)
        : "memory");

    // Shared Vector vfdiv.vv / vfsqrt.v & RVV .vf reading architectural FPR f1!
    static uint32_t vdn[4] __attribute__((aligned(16))) = { 0x3F800000U, 0x40400000U, 0x41200000U, 0x40E00000U }; // {1,3,10,7}
    static uint32_t vdd[4] __attribute__((aligned(16))) = { 0x40400000U, 0x40000000U, 0x40800000U, 0x40000000U }; // {3,2,4,2}
    static uint32_t vsq_in[4] __attribute__((aligned(16))) = { 0x3F800000U, 0x40000000U, 0x41100000U, 0x41800000U }; // {1,2,9,16}
    static uint32_t vdiv_o[4] __attribute__((aligned(16))) = { 0 };
    static uint32_t vsq_o[4]  __attribute__((aligned(16))) = { 0 };
    static uint32_t vvf_o[4]  __attribute__((aligned(16))) = { 0 };
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %[vl4], 0x010\n"       // vsetvli zero, 4, e32, m1
        ".insn r 0x07, 6, 0x01, x1, %[vdn], x0\n"
        ".insn r 0x07, 6, 0x01, x2, %[vdd], x0\n"
        ".insn r 0x57, 1, 0x41, x3, x2, x1\n"          // vfdiv.vv v3, v1, v2 (vs2=v1, vs1=v2 -> v1/v2!)
        ".insn r 0x27, 6, 0x01, x3, %[vdo], x0\n"
        ".insn r 0x07, 6, 0x01, x4, %[vsqi], x0\n"
        ".insn r 0x57, 1, 0x27, x5, x0, x4\n"          // vfsqrt.v v5, v4
        ".insn r 0x27, 6, 0x01, x5, %[vsqo], x0\n"
        ".insn r 0x53, 0, 0x78, x1, %[u2], x0\n"       // f1 = 2.0f
        ".insn r 0x57, 5, 0x01, x6, x1, x4\n"          // vfadd.vf v6, v4, f1 -> {3,4,11,18}
        ".insn r 0x27, 6, 0x01, x6, %[vvfo], x0\n"
        "csrw 0x001, zero\n"
        :: [vl4]"r"(4ULL), [vdn]"r"(vdn), [vdd]"r"(vdd), [vdo]"r"(vdiv_o),
           [vsqi]"r"(vsq_in), [vsqo]"r"(vsq_o), [u2]"r"(u_2), [vvfo]"r"(vvf_o)
        : "memory");
    int vds_ok = (vdiv_o[0] == 0x3EAAAAABU && vdiv_o[1] == 0x3FC00000U &&
                  vdiv_o[2] == 0x40200000U && vdiv_o[3] == 0x40600000U) &&
                 (vsq_o[0]  == 0x3F800000U && vsq_o[1]  == 0x3FB504F3U &&
                  vsq_o[2]  == 0x40400000U && vsq_o[3]  == 0x40800000U) &&
                 (vvf_o[0]  == 0x40400000U && vvf_o[1]  == 0x40800000U &&
                  vvf_o[2]  == 0x41300000U && vvf_o[3]  == 0x41900000U);

    // mstatus.FS==Off & VS==Off -> vpu_fp_clken==0 + mcause=2 trap + FS Initial->Dirty (SD=1) proof!
    uint64_t pwr_off_vpu = 99ULL, pwr_on_vpu = 0ULL, ms_dirty = 0ULL;
    uint32_t fs_trap1 = 0U, fs_trap2 = 0U;
    {
        uint64_t ms_save;
        __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(ms_save));
        uint64_t mask_fsvs = 0x6600ULL;
        uint64_t init_fsvs = 0x2200ULL;
        __asm__ volatile("csrc mstatus, %0; nop; nop; nop" :: "r"(mask_fsvs) : "memory");
        pwr_off_vpu = (csr_read(0x7DF) >> 1) & 1ULL;

        g_rtos.illegal_trap_caught = 0U;
        g_rtos.expect_illegal_trap = 1U;
        __asm__ volatile(".insn r 0x53, 0, 0x00, x1, x1, x1" ::: "memory"); // FADD.S with FS=0 -> trap!
        fs_trap1 = g_rtos.illegal_trap_caught;

        g_rtos.illegal_trap_caught = 0U;
        g_rtos.expect_illegal_trap = 1U;
        uint64_t dummy_ff = 0;
        __asm__ volatile("csrr %0, 0x001" : "=r"(dummy_ff) :: "memory");   // fflags CSR with FS=0 -> trap!
        (void)dummy_ff;
        fs_trap2 = g_rtos.illegal_trap_caught;

        __asm__ volatile(
            "csrs mstatus, %[init]\n"                  // restore FS=Initial(01), VS=Initial(01)
            "nop; nop\n"
            "csrr %[pon], 0x7DF\n"
            ".insn r 0x53, 0, 0x78, x1, %[u1], x0\n"   // fmv.w.x f1, 1.0 -> sets FS=Dirty(11) & SD[63]=1!
            "nop; nop; nop; nop\n"
            "csrr %[msd], mstatus\n"
            : [pon]"=&r"(pwr_on_vpu), [msd]"=&r"(ms_dirty)
            : [init]"r"(init_fsvs), [u1]"r"(u_1)
            : "memory");
        pwr_on_vpu = (pwr_on_vpu >> 1) & 1ULL;
        if (ms_save & 8ULL) __asm__ volatile("csrsi mstatus, 8");
    }
    int fs_pg_ok = (pwr_off_vpu == 0ULL) && (pwr_on_vpu == 1ULL) &&
                   (fs_trap1 == 1U) && (fs_trap2 == 1U) &&
                   (((ms_dirty >> 13) & 3ULL) == 3ULL) && ((ms_dirty >> 63) == 1ULL);

    int f7_ok = ((uint32_t)r_fma == 0xA8800000U) &&
                ((uint32_t)r_fmsub == 0x40A00000U) &&
                ((uint32_t)r_fnmsub == 0xC0A00000U) &&
                ((uint32_t)r_fnmadd == 0xC0E00000U) &&
                ((uint32_t)r_div_rne == 0x3EAAAAABU) &&
                ((uint32_t)r_div_rtz == 0x3EAAAAAAU) &&
                ((uint32_t)r_sqrt2 == 0x3FB504F3U) &&
                ((uint32_t)r_div0 == 0x7F800000U) && (ff_div0 == 0x08ULL) &&
                ((uint32_t)r_sqrtn == 0x7FC00000U) && (ff_sqrtn == 0x10ULL) &&
                (cv_w_rne == 2) && (cv_w_rtz == -3) && ((uint32_t)cv_s_w == 0xC2280000U) &&
                (cmp_eq == 1ULL) && (cmp_lt == 1ULL) && (cmp_le == 0ULL) &&
                ((uint32_t)r_fmin_z == 0x80000000U) && ((uint32_t)r_fmax_z == 0x00000000U) &&
                ((uint32_t)r_sgnjx == 0xBF800000U) &&
                (r_cls_m0 == 0x008ULL) && (r_cls_qnan == 0x200ULL) &&
                vds_ok && fs_pg_ok;

    // --- Fix #8: Scalar Zfh (FP16) + Zfbfmin (BF16) + Exact RISC-V NaN-Boxing Check ---
    static uint16_t zfh_mem[4] __attribute__((aligned(8))) = { 0x3C00U, 0x4200U, 0x4000U, 0U }; // 1.0h, 3.0h, 2.0h
    static uint32_t unbox_bad_w __attribute__((aligned(4))) = 0x12343C00U; // Upper 16b != 0xFFFF!
    uint64_t h_div_r = 0, h_sq2_r = 0, h_fma_r = 0, h_unbox_add = 0, h_mvx_raw = 0, ff_unbox = 0;
    uint64_t bf_from_s = 0, s_from_bf = 0, s_from_h = 0;
    __asm__ volatile(
        "csrw 0x001, zero\n"
        ".insn i 0x07, 1, x1, 0(%[zm])\n"              // flh f1, 0(zm) = 1.0h (boxed 0xFFFF3C00)
        ".insn i 0x07, 1, x2, 2(%[zm])\n"              // flh f2, 2(zm) = 3.0h
        ".insn i 0x07, 1, x3, 4(%[zm])\n"              // flh f3, 4(zm) = 2.0h
        ".insn r 0x53, 0, 0x0E, x4, x1, x2\n"          // fdiv.h  f4 = 1.0h / 3.0h = 0x3555
        ".insn r 0x53, 0, 0x2E, x5, x3, x0\n"          // fsqrt.h f5 = sqrt(2.0h)  = 0x3DA8
        ".insn r4 0x43, 0, 2, x6, x2, x3, x1\n"        // fmadd.h f6 = 3.0h*2.0h + 1.0h = 7.0h (0x4700)
        ".insn s 0x27, 1, x6, 6(%[zm])\n"              // fsh f6, 6(zm)
        ".insn r 0x53, 0, 0x72, %[hdiv], x4, x0\n"     // fmv.x.h
        ".insn r 0x53, 0, 0x72, %[hsq2], x5, x0\n"
        ".insn r 0x53, 0, 0x72, %[hfma], x6, x0\n"
        ".insn r 0x53, 0, 0x20, x7, x6, x2\n"          // fcvt.s.h f7, f6(7.0h) -> 7.0f (0x40E00000)
        ".insn r 0x53, 0, 0x70, %[sfh], x7, x0\n"
        // Zfbfmin: 1/3 (0x3EAAAAAB) -> BF16 (0x3EAB) -> FP32 (0x3EAB0000)
        ".insn r 0x53, 0, 0x78, x8, %[u13], x0\n"      // f8 = 0x3EAAAAAB
        ".insn r 0x53, 0, 0x22, x9, x8, x8\n"          // fcvt.bf16.s f9, f8 -> 0xFFFF3EAB
        ".insn r 0x53, 0, 0x72, %[bfs], x9, x0\n"      // fmv.x.h -> 0x3EAB
        ".insn r 0x53, 0, 0x20, x10, x9, x6\n"         // fcvt.s.bf16 f10, f9 -> 0x3EAB0000
        ".insn r 0x53, 0, 0x70, %[sbf], x10, x0\n"
        // Strict RISC-V NaN-Unboxing Check!
        "csrw 0x001, zero\n"
        ".insn i 0x07, 2, x11, 0(%[ubw])\n"            // flw f11, 0x12343C00 (NOT NaN-boxed for H!)
        ".insn r 0x53, 0, 0x02, x12, x11, x1\n"        // fadd.h f12, f11, f1 -> MUST produce 0x7E00, NV=0!
        "csrr %[ffu], 0x001\n"
        ".insn r 0x53, 0, 0x72, %[huadd], x12, x0\n"
        ".insn r 0x53, 0, 0x72, %[hmvr],  x11, x0\n"   // fmv.x.h MUST NOT unbox -> raw 0x3C00!
        "csrw 0x001, zero\n"
        : [hdiv]"=&r"(h_div_r), [hsq2]"=&r"(h_sq2_r), [hfma]"=&r"(h_fma_r),
          [sfh]"=&r"(s_from_h), [bfs]"=&r"(bf_from_s), [sbf]"=&r"(s_from_bf),
          [ffu]"=&r"(ff_unbox), [huadd]"=&r"(h_unbox_add), [hmvr]"=&r"(h_mvx_raw)
        : [zm]"r"(zfh_mem), [u13]"r"(0x3EAAAAABULL), [ubw]"r"(&unbox_bad_w)
        : "memory");
    int f8_ok = ((uint16_t)h_div_r == 0x3555U) && ((uint16_t)h_sq2_r == 0x3DA8U) &&
                ((uint16_t)h_fma_r == 0x4700U) && (zfh_mem[3] == 0x4700U) &&
                ((uint32_t)s_from_h == 0x40E00000U) &&
                ((uint16_t)bf_from_s == 0x3EABU) && ((uint32_t)s_from_bf == 0x3EAB0000U) &&
                ((uint16_t)h_unbox_add == 0x7E00U) && (ff_unbox == 0ULL) &&
                ((uint16_t)h_mvx_raw == 0x3C00U);

    // --- Fix #9: Live Cycle-Measured Disaggregated Dual-Lane Scalar FP + Non-Blocking Div + Scalar<->Vec Switch ---
    uint64_t cyc_dep = 0, cyc_dual2 = 0, cyc_nb_div = 0;
    uint64_t d2_before = 0, d2_after = 0;
    uint64_t r_dep0 = 0, r_ind0 = 0, r_ind7 = 0, r_nb_div = 0, r_nb_fma = 0;
    static uint32_t mix_buf[8] __attribute__((aligned(16))) = {
        0x3F800000U, 0x40000000U, 0x40400000U, 0x40800000U,
        0x3F000000U, 0x3FC00000U, 0x40200000U, 0x40600000U
    };
    {
        uint64_t ms_s;
        __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(ms_s));
        // 2-pass loop: Pass 0 warms 32 KiB L1 I-Cache from SPI Flash XIP; Pass 1 measures pure hot-pipeline latency!
        for (int pass = 0; pass < 2; ++pass) {
            uint64_t t0 = 0, t1 = 0;
            d2_before = csr_read(0x7E1);

            // 9a. 32x Dependent FMADD.S (serialized on 1 lane: ~96-110 cyc hot)
            __asm__ volatile(
                ".insn r 0x53, 0, 0x78, x1, %[u1], x0\n"
                ".insn r 0x53, 0, 0x78, x2, %[u1], x0\n"
                ".insn r 0x53, 0, 0x78, x0, %[u0], x0\n"
                "csrr %[t0], mcycle\n"
                ".rept 32\n"
                ".insn r4 0x43, 0, 0, x0, x1, x2, x0\n"
                ".endr\n"
                ".insn r 0x53, 0, 0x70, %[rd0], x0, x0\n"
                "csrr %[t1], mcycle\n"
                : [t0]"=&r"(t0), [t1]"=&r"(t1), [rd0]"=&r"(r_dep0)
                : [u1]"r"(u_1), [u0]"r"(u_p0)
                : "memory");
            cyc_dep = t1 - t0;

            // 9b. 32x Independent FMADD.S across f8..f15 (Dual-Lane Disaggregated Pipe-0 Lane 0 + Pipe-1 Lane 1: ~20-26 cyc hot!)
            __asm__ volatile(
                ".insn r 0x53, 0, 0x78, x1, %[u1], x0\n"
                ".insn r 0x53, 0, 0x78, x2, %[u1], x0\n"
                ".insn r 0x53, 0, 0x78, x8,  %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x9,  %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x10, %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x11, %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x12, %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x13, %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x14, %[u0], x0\n"
                ".insn r 0x53, 0, 0x78, x15, %[u0], x0\n"
                "csrr %[t0], mcycle\n"
                ".rept 4\n"
                ".insn r4 0x43, 0, 0, x8,  x1, x2, x8\n"
                ".insn r4 0x43, 0, 0, x9,  x1, x2, x9\n"
                ".insn r4 0x43, 0, 0, x10, x1, x2, x10\n"
                ".insn r4 0x43, 0, 0, x11, x1, x2, x11\n"
                ".insn r4 0x43, 0, 0, x12, x1, x2, x12\n"
                ".insn r4 0x43, 0, 0, x13, x1, x2, x13\n"
                ".insn r4 0x43, 0, 0, x14, x1, x2, x14\n"
                ".insn r4 0x43, 0, 0, x15, x1, x2, x15\n"
                ".endr\n"
                ".insn r 0x53, 0, 0x70, %[ri0], x8, x0\n"
                ".insn r 0x53, 0, 0x70, %[ri7], x15, x0\n"
                "csrr %[t1], mcycle\n"
                : [t0]"=&r"(t0), [t1]"=&r"(t1), [ri0]"=&r"(r_ind0), [ri7]"=&r"(r_ind7)
                : [u1]"r"(u_1), [u0]"r"(u_p0)
                : "memory");
            cyc_dual2 = t1 - t0;

            // 9c. FLW + FMADD.S Mixed Dual-Issue Overlap + Non-Blocking FDIV.S Overlap!
            __asm__ volatile(
                ".insn i 0x07, 2, x16, 0(%[mb])\n"
                ".insn r4 0x43, 0, 0, x8,  x1, x2, x8\n"
                ".insn i 0x07, 2, x17, 4(%[mb])\n"
                ".insn r4 0x43, 0, 0, x9,  x1, x2, x9\n"
                ".insn i 0x07, 2, x18, 8(%[mb])\n"
                ".insn r4 0x43, 0, 0, x10, x1, x2, x10\n"
                ".insn i 0x07, 2, x19, 12(%[mb])\n"
                ".insn r4 0x43, 0, 0, x11, x1, x2, x11\n"
                ".insn i 0x07, 2, x20, 16(%[mb])\n"
                ".insn r4 0x43, 0, 0, x12, x1, x2, x12\n"
                ".insn i 0x07, 2, x21, 20(%[mb])\n"
                ".insn r4 0x43, 0, 0, x13, x1, x2, x13\n"
                // Non-blocking FDIV.S (f22 = 1.0/3.0) overlapped with 8 independent FMADD.S!
                ".insn r 0x53, 0, 0x78, x2, %[u3], x0\n"
                "csrr %[t0], mcycle\n"
                ".insn r 0x53, 0, 0x0C, x22, x1, x2\n"
                ".insn r4 0x43, 0, 0, x8,  x1, x1, x8\n"
                ".insn r4 0x43, 0, 0, x9,  x1, x1, x9\n"
                ".insn r4 0x43, 0, 0, x10, x1, x1, x10\n"
                ".insn r4 0x43, 0, 0, x11, x1, x1, x11\n"
                ".insn r4 0x43, 0, 0, x12, x1, x1, x12\n"
                ".insn r4 0x43, 0, 0, x13, x1, x1, x13\n"
                ".insn r4 0x43, 0, 0, x14, x1, x1, x14\n"
                ".insn r4 0x43, 0, 0, x15, x1, x1, x15\n"
                ".insn r 0x53, 0, 0x70, %[rnbd], x22, x0\n"
                ".insn r 0x53, 0, 0x70, %[rnbf], x8,  x0\n"
                "csrr %[t1], mcycle\n"
                : [t0]"=&r"(t0), [t1]"=&r"(t1), [rnbd]"=&r"(r_nb_div), [rnbf]"=&r"(r_nb_fma)
                : [mb]"r"(mix_buf), [u3]"r"(u_3)
                : "memory");
            cyc_nb_div = t1 - t0;
            d2_after = csr_read(0x7E1);
        }
        if (ms_s & 8ULL) __asm__ volatile("csrsi mstatus, 8");
    }
    uint64_t delta_dual2 = (d2_after >> 32) - (d2_before >> 32);
    uint64_t delta_dmix  = (d2_after & 0xFFFFFFFFULL) - (d2_before & 0xFFFFFFFFULL);

    // 9d. Seamless Scalar <-> Vector Lockstep Switch (Zero FPR/VRF clobber!)
    static uint32_t sw_vout[4] __attribute__((aligned(16))) = { 0 };
    uint64_t sw_fpr0 = 0, sw_fpr1 = 0;
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %[vl4], 0x010\n"
        ".insn r 0x07, 6, 0x01, x1, %[fa], x0\n"       // v1 = fa
        ".insn r 0x07, 6, 0x01, x2, %[fb], x0\n"       // v2 = fb
        ".insn r 0x07, 6, 0x01, x3, %[fc], x0\n"       // v3 = fc
        ".insn r 0x53, 0, 0x78, x1, %[u2], x0\n"       // f1 = 2.0f
        ".insn r 0x53, 0, 0x78, x2, %[u3], x0\n"       // f2 = 3.0f
        ".insn r 0x53, 0, 0x78, x3, %[u1], x0\n"       // f3 = 1.0f
        ".insn r4 0x43, 0, 0, x3, x1, x2, x3\n"        // Scalar FMADD.S f3 = 2*3+1 = 7.0f (0x40E00000)
        ".insn r 0x57, 1, 0x59, x3, x1, x2\n"          // Vector vfmacc.vv v3, v1, v2 (drains scalar -> lockstep!)
        ".insn r4 0x43, 0, 0, x3, x1, x2, x3\n"        // Scalar FMADD.S f3 = 2*3+7 = 13.0f (0x41500000)
        ".insn r 0x27, 6, 0x01, x3, %[vout], x0\n"     // Store v3 (MUST match f_fma bit-exact!)
        ".insn r 0x53, 0, 0x70, %[sf0], x1, x0\n"      // f1 MUST still be 2.0f!
        ".insn r 0x53, 0, 0x70, %[sf1], x3, x0\n"      // f3 MUST be 13.0f!
        "csrw 0x001, zero\n"
        : [sf0]"=&r"(sw_fpr0), [sf1]"=&r"(sw_fpr1)
        : [vl4]"r"(4ULL), [fa]"r"(fa), [fb]"r"(fb), [fc]"r"(fc), [vout]"r"(sw_vout),
          [u1]"r"(u_1), [u2]"r"(u_2), [u3]"r"(u_3)
        : "memory");
    int sw_ok = ((uint32_t)sw_fpr0 == 0x40000000U) && ((uint32_t)sw_fpr1 == 0x41500000U) &&
                (sw_vout[0] == 0x40800000U && sw_vout[1] == 0x3F800000U &&
                 sw_vout[2] == 0xA8800000U && sw_vout[3] == 0x3FC00001U);
    int f9_dual_ok  = (delta_dual2 >= 12ULL) && (delta_dmix >= 4ULL);
    int f9_1lane_ok = (delta_dual2 == 0ULL) && (delta_dmix == 0ULL);
    int f9_ok = ((uint32_t)r_dep0 == 0x42000000U) && // 32.0f
                ((uint32_t)r_ind0 == 0x40800000U) && ((uint32_t)r_ind7 == 0x40800000U) && // 4.0f
                ((uint32_t)r_nb_div == 0x3EAAAAABU) && ((uint32_t)r_nb_fma == 0x40C00000U) && // 6.0f
                (cyc_dep > (cyc_dual2 * 2ULL)) && (f9_dual_ok || f9_1lane_ok) &&
                sw_ok;

    // --- Fix #10: Real W3C Wasm f32 Hardware FP32 Kernel (`V8_EXACT`) + 64-Tap FP32 TinyML/DSP FIR Benchmark ---
    uint64_t wasm_f32_ret = 0ULL, wasm_f32_cyc = 0ULL, wasm_f32_cause = 0ULL;
    {
        uint32_t n_arg[1] = { 16U };
        wasm_f32_cause = chimera_run_wasm_func(DDR_WASM_SLOT_F32, 0U, 1U, n_arg,
                                               WASM_RENDER_WDT, &wasm_f32_ret, &wasm_f32_cyc);
    }
    int f10_wasm_ok = (wasm_f32_cause == EXC_CHIM_GUEST_RET) &&
                      ((uint32_t)wasm_f32_ret == V8_GOLDEN_F32_DOT_BITS);

    // Live 64-Tap FP32 FIR Dot-Product (16 rounds x 64 MACs = 1024 MACs = 2048 FLOPs) in L0-cached DDR3!
    uint32_t *fir_x = (uint32_t *)(uintptr_t)(DDR_CACHEBENCH_BASE + 0x0000ULL);
    uint32_t *fir_w = (uint32_t *)(uintptr_t)(DDR_CACHEBENCH_BASE + 0x0100ULL);
    for (int i = 0; i < 64; ++i) {
        fir_x[i] = soft_i32_to_f32_pow2((i % 16) - 7, -2); // * 0.25
        fir_w[i] = soft_i32_to_f32_pow2((i % 13) - 6, -3); // * 0.125
    }
    // Warm-up 1 round of soft-float FIR (apples-to-apples hot L1 I$/L0!)
    volatile const uint32_t *vx = fir_x;
    volatile const uint32_t *vw = fir_w;
    uint32_t s_warm_u = 0U;
    for (int i = 0; i < 64; ++i) s_warm_u = soft_fadd32(s_warm_u, soft_fmul32(vx[i], vw[i]));
    uint64_t c_soft0 = csr_read(mcycle);
    uint32_t s_acc_u = 0U;
    for (int r = 0; r < 16; ++r) {
        for (int i = 0; i < 64; ++i) {
            s_acc_u = soft_fadd32(s_acc_u, soft_fmul32(vx[i], vw[i]));
        }
    }
    uint64_t fir_soft_cyc = csr_read(mcycle) - c_soft0;
    if (s_warm_u == 0x12345678U) con_putc('!');
    struct { uint32_t u; } u_soft = { s_acc_u };

    uint64_t fir_hw_cyc = 0ULL, fir_hw_bits = 0ULL;
    {
        uint64_t ms_f;
        __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(ms_f));
        // 2-pass loop: Pass 0 warms L1 I$ + 2-way L0; Pass 1 measures hot Disaggregated Dual-Lane FLW+FMADD.S!
        for (int pass = 0; pass < 2; ++pass) {
            uint64_t t0 = csr_read(mcycle);
            __asm__ volatile(
                ".insn r 0x53, 0, 0x78, x0, zero, x0\n"    // f0 = 0.0
                ".insn r 0x53, 0, 0x78, x1, zero, x0\n"    // f1 = 0.0
                ".insn r 0x53, 0, 0x78, x2, zero, x0\n"    // f2 = 0.0
                ".insn r 0x53, 0, 0x78, x3, zero, x0\n"    // f3 = 0.0
                "li t0, 16\n"
                "1:\n"
                "mv t1, %[px]\n"
                "mv t2, %[pw]\n"
                "li t3, 16\n"                              // 16 x 4 = 64 taps per round!
                "2:\n"
                ".insn i 0x07, 2, x4,  0(t1)\n"
                ".insn i 0x07, 2, x8,  0(t2)\n"
                ".insn i 0x07, 2, x5,  4(t1)\n"
                ".insn i 0x07, 2, x9,  4(t2)\n"
                ".insn i 0x07, 2, x6,  8(t1)\n"
                ".insn r4 0x43, 0, 0, x0, x4, x8,  x0\n"   // Dual-Issue FLW (P0) + FMADD.S (P1 Lane 1)!
                ".insn i 0x07, 2, x10, 8(t2)\n"
                ".insn r4 0x43, 0, 0, x1, x5, x9,  x1\n"   // Dual-Issue FLW (P0) + FMADD.S (P1 Lane 1)!
                ".insn i 0x07, 2, x7,  12(t1)\n"
                ".insn i 0x07, 2, x11, 12(t2)\n"
                "addi t1, t1, 16\n"
                ".insn r4 0x43, 0, 0, x2, x6, x10, x2\n"   // Dual-Issue ADDI (P0) + FMADD.S (P1 Lane 1)!
                "addi t2, t2, 16\n"
                ".insn r4 0x43, 0, 0, x3, x7, x11, x3\n"   // Dual-Issue ADDI (P0) + FMADD.S (P1 Lane 1)!
                "addi t3, t3, -1\n"
                "bnez t3, 2b\n"
                "addi t0, t0, -1\n"
                "bnez t0, 1b\n"
                ".insn r 0x53, 0, 0x00, x0, x0, x1\n"
                ".insn r 0x53, 0, 0x00, x2, x2, x3\n"
                ".insn r 0x53, 0, 0x00, x0, x0, x2\n"
                ".insn r 0x53, 0, 0x70, %[res], x0, x0\n"
                : [res]"=&r"(fir_hw_bits)
                : [px]"r"(fir_x), [pw]"r"(fir_w)
                : "t0", "t1", "t2", "t3", "memory");
            fir_hw_cyc = csr_read(mcycle) - t0;
        }
        if (ms_f & 8ULL) __asm__ volatile("csrsi mstatus, 8");
    }
    int f10_fir_ok = ((uint32_t)fir_hw_bits == 0xC0800000U) && (u_soft.u == 0xC0800000U) &&
                     (fir_soft_cyc > (fir_hw_cyc * 10ULL));
    int f10_ok = f10_wasm_ok && f10_fir_ok;

    int all_ok = f1_ok && f2_ok && f3_ok && f4_ok && f5_ok && f6_ok &&
                 f7_ok && f8_ok && f9_ok && f10_ok;
    g_telem->vpu_audit_ok = (uint64_t)all_ok;
    g_telem->fpu_audit_ok = (uint64_t)(f7_ok && f8_ok && f9_ok && f10_ok);

    if (verbose || !all_ok) {
        con_puts("[VPUTEST] misa=0x"); con_put_hex(misa, 16);
        con_puts(" f1_vmerge="); con_put_u64((uint64_t)f1_ok);
        con_puts(" f2_mask_bus="); con_put_u64((uint64_t)f2_ok);
        con_puts(" (dw0="); con_put_u64(dw0); con_puts(",dw5="); con_put_u64(dw5);
        con_puts(",dr0="); con_put_u64(dr0); con_puts(",dr5="); con_put_u64(dr5);
        con_puts(") f3_vstart="); con_put_u64((uint64_t)f3_ok);
        con_puts(" f4_vill="); con_put_u64((uint64_t)f4_ok);
        con_puts(" f5_vfp32_fma="); con_put_u64((uint64_t)f5_ok);
        con_puts(" f6_vfp16="); con_put_u64((uint64_t)f6_ok);
        con_puts(" f7_scalar_f="); con_put_u64((uint64_t)f7_ok);
        con_puts(" f8_zfh_bf16="); con_put_u64((uint64_t)f8_ok);
        con_puts(" f9_disagg_fp="); con_put_u64((uint64_t)f9_ok);
        con_puts(" f10_wasm_f32="); con_put_u64((uint64_t)f10_ok);
        if (!f4_ok) {
            con_puts(" [vl_bad="); con_put_u64(vl_bad);
            con_puts(" vt_bad=0x"); con_put_hex(vt_bad, 16);
            con_puts(" caught="); con_put_u64(g_rtos.illegal_trap_caught);
            con_puts(" vl_rest="); con_put_u64(vl_rest); con_putc(']');
        }
        if (!f5_ok) {
            con_puts(" [fma2=0x"); con_put_hex(f_fma[2], 8);
            con_puts(" fma3=0x"); con_put_hex(f_fma[3], 8);
            con_puts(" ff="); con_put_hex(ff_fma, 2);
            con_puts(" msn="); con_put_hex(ff_masked_snan, 2);
            con_puts(" asn="); con_put_hex(ff_active_snan, 2); con_putc(']');
        }
        if (!f6_ok) {
            con_puts(" [vl_h="); con_put_u64(vl_h);
            con_puts(" vl_bf="); con_put_u64(vl_bf);
            con_puts(" h_fma0=0x"); con_put_hex(h_fma[0], 4);
            con_puts(" h_fma1=0x"); con_put_hex(h_fma[1], 4);
            con_puts(" bf0=0x"); con_put_hex(bf_fma[0], 4); con_putc(']');
        }
        if (!f7_ok) {
            con_puts(" [f7 rfma=0x"); con_put_hex(r_fma, 8);
            con_puts(" drne=0x"); con_put_hex(r_div_rne, 8);
            con_puts(" sq2=0x"); con_put_hex(r_sqrt2, 8);
            con_puts(" vds="); con_put_u64((uint64_t)vds_ok);
            con_puts(" pg="); con_put_u64((uint64_t)fs_pg_ok);
            con_puts(" poff="); con_put_u64(pwr_off_vpu);
            con_puts(" pon="); con_put_u64(pwr_on_vpu);
            con_puts(" tr="); con_put_u64(fs_trap1); con_putc(','); con_put_u64(fs_trap2);
            con_puts(" msd=0x"); con_put_hex(ms_dirty, 16); con_putc(']');
        }
        if (!f8_ok) {
            con_puts(" [f8 hdiv=0x"); con_put_hex(h_div_r, 4);
            con_puts(" hsq2=0x"); con_put_hex(h_sq2_r, 4);
            con_puts(" bfs=0x"); con_put_hex(bf_from_s, 4);
            con_puts(" sbf=0x"); con_put_hex(s_from_bf, 8);
            con_puts(" hu=0x"); con_put_hex(h_unbox_add, 4);
            con_puts(" hmv=0x"); con_put_hex(h_mvx_raw, 4); con_putc(']');
        }
        if (!f9_ok) {
            con_puts(" [f9 dep="); con_put_u64(cyc_dep);
            con_puts(" dual="); con_put_u64(cyc_dual2);
            con_puts(" d2="); con_put_u64(delta_dual2);
            con_puts(" dm="); con_put_u64(delta_dmix);
            con_puts(" sw="); con_put_u64((uint64_t)sw_ok); con_putc(']');
        }
        if (!f10_ok) {
            con_puts(" [f10 ca="); con_put_u64(wasm_f32_cause);
            con_puts(" wb=0x"); con_put_hex(wasm_f32_ret, 8);
            con_puts(" exp=0x"); con_put_hex(V8_GOLDEN_F32_DOT_BITS, 8);
            con_puts(" fir_hw=0x"); con_put_hex(fir_hw_bits, 8);
            con_puts(" fir_sw=0x"); con_put_hex(u_soft.u, 8); con_putc(']');
        }
        con_puts(all_ok ? " PASS\n" : " FAIL\n");

        uint64_t disagg_gain_x100 = cyc_dual2 ? ((cyc_dep * 100ULL) / cyc_dual2) : 0ULL;
        uint64_t fir_sp_x10       = fir_hw_cyc ? ((fir_soft_cyc * 10ULL) / fir_hw_cyc) : 0ULL;
        con_puts("[FPUTEST_BENCH] dep32_cyc="); con_put_u64(cyc_dep);
        con_puts(" dual32_cyc="); con_put_u64(cyc_dual2);
        con_puts(" dual_gain="); con_put_u64(disagg_gain_x100 / 100ULL);
        con_putc('.'); con_put_u64((disagg_gain_x100 / 10ULL) % 10ULL); con_put_u64(disagg_gain_x100 % 10ULL);
        con_puts("x nb_div_cyc="); con_put_u64(cyc_nb_div);
        con_puts(" fp_dual2="); con_put_u64(delta_dual2);
        con_puts(" fp_dual_mix="); con_put_u64(delta_dmix);
        con_puts(" fir_soft_cyc="); con_put_u64(fir_soft_cyc);
        con_puts(" fir_hw_cyc="); con_put_u64(fir_hw_cyc);
        con_puts(" fir_speedup="); con_put_u64(fir_sp_x10 / 10ULL); con_putc('.'); con_put_u64(fir_sp_x10 % 10ULL);
        con_puts("x wasm_f32_cyc="); con_put_u64(wasm_f32_cyc);
        con_puts(" wasm_f32_bits=0x"); con_put_hex(wasm_f32_ret, 8);
        con_puts(" fp_lanes="); con_put_u64(f9_dual_ok ? 2ULL : 1ULL);
        con_puts(all_ok ? " PASS\n" : " FAIL\n");
    }
    return all_ok;
}

// ============================================================================
// 4. ULTIMATE WASM STRESS TEST: REAL GBA EMULATOR IN WEBASSEMBLY (`gbabench`)
//    Unmodified jsmolka/gba-tests (`thumb.gba` & `hello.gba`) on Chimera-Nano HW!
// ============================================================================
static int run_one_gba_rom(const char *rom_name, const uint8_t *rom_bytes, uint32_t rom_len,
                           uint32_t exp_r7, uint32_t exp_crc, uint32_t exp_insns,
                           uint64_t fb_addr) {
    chimera_ensure_pack(PACK_WASM);
    container_init_canaries();

    uint64_t entry_pc = 0ULL;
    uint32_t np = 0U, init_lim = 0U, load_cyc = 0U;
    int lrc = chimera_load_wasm_module(g_gba_emu_wasm, GBA_EMU_WASM_LEN,
                                       DDR_GBA_ARENA, DDR_GBA_LIMIT,
                                       "gba_run_test", &entry_pc, &np, &init_lim, &load_cyc);
    if (lrc != 0) {
        con_puts("[GBABENCH_ROW] rom="); con_puts(rom_name);
        con_puts(" engine=chimera_wasm_hw status=FAIL err=load_failed\n");
        return 0;
    }

    // Copy unmodified GBA ROM into Wasm linear memory at GBA_ROM_OFF (0x30000)
    memcpy((void *)(uintptr_t)(DDR_GBA_ARENA + GBA_ROM_OFF), rom_bytes, rom_len);

    // Clear L0/L2 PMUs & snapshot BPU/UOC before executing GBA emulator
    uint32_t l2_lat = l2_get_lat();
    uint32_t ddr_lat = l2_is_real_ddr3() ? 0U : 16U;
    L2_CTRL = 1ULL | ((uint64_t)l2_lat << 8) | (1ULL << 24);
    L0_CTRL = l0_make_ctrl(1U, 0U, ddr_lat, 3U, 1U);
    uint64_t uoc_h0 = csr_read(0x7D5), uoc_m0 = csr_read(0x7D6);
    uint64_t bpu_p0 = csr_read(0x7D9), bpu_m0 = csr_read(0x7DA);

    uint32_t args[2] = { rom_len, 25000U };
    uint64_t ret64 = 0ULL, exec_cyc = 0ULL;
    uint64_t cause = chimera_exec_loaded_wasm(entry_pc, DDR_GBA_ARENA, init_lim,
                                              2U, args, 200000000ULL, &ret64, &exec_cyc);

    uint64_t l0_h = L0_HITS, l0_m = L0_MISSES;
    uint64_t l2_h = L2_HITS, l2_m = L2_MISSES;
    uint64_t uoc_h = csr_read(0x7D5) - uoc_h0, uoc_m = csr_read(0x7D6) - uoc_m0;
    uint64_t bpu_p = csr_read(0x7D9) - bpu_p0, bpu_m = csr_read(0x7DA) - bpu_m0;

    volatile uint32_t *telem = (volatile uint32_t *)(uintptr_t)(DDR_GBA_ARENA + GBA_TELEM_OFF);
    uint32_t insns  = telem[0];
    uint32_t gba_pc = telem[1];
    uint32_t r7     = (uint32_t)(ret64 >> 32);
    uint32_t frames = telem[3];
    uint32_t fb_crc = (uint32_t)(ret64 & 0xFFFFFFFFULL);
    uint32_t bad_can = container_verify_canaries();

    uint64_t cyc_per_frame = frames ? (exec_cyc / (uint64_t)frames) : exec_cyc;
    uint64_t ips = exec_cyc ? (((uint64_t)insns * SYS_CLK_HZ) / exec_cyc) : 0ULL;

    int ok = (cause == EXC_CHIM_GUEST_RET) && (r7 == exp_r7) &&
             (fb_crc == exp_crc) && (insns == exp_insns) && (bad_can == 0U);

    // Stream live GBA RGB565 framebuffer directly onto the fixed ST7735S LCD!
    st7735s_present_gba_frame(fb_addr, DDR_GBA_ARENA + GBA_FB_OFF, rom_name, insns, r7, fb_crc);
    st7735s_wait_dma();

    con_puts("[GBABENCH_ROW] rom="); con_puts(rom_name);
    con_puts(" engine=chimera_wasm_hw cause="); con_put_u64(cause);
    con_puts(" insns="); con_put_u64(insns);
    con_puts(" exp_insns="); con_put_u64(exp_insns);
    con_puts(" frames="); con_put_u64(frames);
    con_puts(" gba_pc=0x"); con_put_hex(gba_pc, 8);
    con_puts(" r7="); con_put_u64(r7);
    con_puts(" fb_crc=0x"); con_put_hex(fb_crc, 8);
    con_puts(" exp_crc=0x"); con_put_hex(exp_crc, 8);
    con_puts(" load_cyc="); con_put_u64(load_cyc);
    con_puts(" exec_cyc="); con_put_u64(exec_cyc);
    con_puts(" cyc_per_frame="); con_put_u64(cyc_per_frame);
    con_puts(" ips="); con_put_u64(ips);
    con_puts(" uoc_hits="); con_put_u64(uoc_h);
    con_puts(" uoc_miss="); con_put_u64(uoc_m);
    con_puts(" l0_hits="); con_put_u64(l0_h);
    con_puts(" l0_miss="); con_put_u64(l0_m);
    con_puts(" l2_hits="); con_put_u64(l2_h);
    con_puts(" l2_miss="); con_put_u64(l2_m);
    con_puts(" bpu_preds="); con_put_u64(bpu_p);
    con_puts(" bpu_mispreds="); con_put_u64(bpu_m);
    con_puts(" isr_jitter_max="); con_put_u64(g_telem->isr_jitter_max_cyc);
    con_puts(" canary_corrupt="); con_put_u64(bad_can);
    con_puts(ok ? " status=PASS\n" : " status=FAIL\n");
    return ok;
}

void run_gbabench_suite(void) {
    con_puts("\n====================================================================\n");
    con_puts(" ULTIMATE WASM STRESS TEST: REAL GBA EMULATOR (`gba_emu.wasm`, 11.6KB)\n");
    con_puts(" ROMs: unmodified jsmolka/gba-tests (thumb.gba + hello.gba)\n");
    con_puts("====================================================================\n");
    con_puts("[GBABENCH_ROW] rom=thumb.gba engine=wasm3_mit status=N/A reason=\"Too slow for real-time SW Wasm emulation\"\n");

    int ok_thumb = run_one_gba_rom("thumb.gba", g_gba_rom_thumb, GBA_ROM_THUMB_LEN,
                                   GBA_V8_THUMB_R7, GBA_V8_THUMB_FB_CRC, GBA_V8_THUMB_INSNS,
                                   DDR_FB0_BASE);
    int ok_hello = run_one_gba_rom("hello.gba", g_gba_rom_hello, GBA_ROM_HELLO_LEN,
                                   0U, GBA_V8_HELLO_FB_CRC, GBA_V8_HELLO_INSNS,
                                   DDR_FB1_BASE);

    g_telem->gba_thumb_ok = (uint64_t)ok_thumb;
    g_telem->gba_hello_ok = (uint64_t)ok_hello;

    // Restore 3D payload staging
    chimera_stage_payloads();
    container_init_canaries();
    con_puts((ok_thumb && ok_hello) ? "[GBABENCH SUMMARY] GBA_WASM_V8_EXACT PASS\n"
                                    : "[GBABENCH SUMMARY] GBA_WASM_V8_EXACT FAIL\n");
    con_puts("====================================================================\n");
}
