// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Benchmark Suite:
//   - Modular 6-Stage RV64IMAC Base Core + Experimental RVV 1.0 Integer/SIMD Subset
//     (VLEN=128, LMUL<=1, FP32/FP64 omitted & cleanly trapped) + Wasm v128 Accelerator
//   - 2 KiB Canonical mosaic_tile_l0 (2-cyc hit) + 64 KiB Configurable 5-cyc WB L2 + 1 GiB DDR3
//   - Branch Prediction Unit (128-BTB + 256-GShare + 4-RAS) + 64-Bit PMU Counters
//   - Unmodified Upstream FreeRTOS-Kernel (MIT) + Unmodified Upstream wasm3 (MIT)
//   - Canonical Chimera-Nano Multi-ISA (Wasm+v128 + ARM Thumb-2, R01==0) + GBA Wasm Emulator
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"
#include "bare_include/string.h"

// ============================================================================
// 1. Hardware Boot Self-Tests: Pipe6+STB, DDR3 (Multi-Region + 1 MiB Contig) + L2,
//    RV64A/Zabha/Zacas, Unaligned, RVV + VPU Audit Fixes #1-#4
// ============================================================================
static int run_pipeline_stb_selftest(void) {
    uint64_t a = 0x11223344ULL, b = 0x55667788ULL, res = 0;
    uint64_t poison = 0;
    __asm__ volatile(
        "addi t0, %2, 7\n"
        "add  t1, t0, %3\n"
        "xor  t2, t1, t0\n"
        "sub  t3, t2, t1\n"
        "add  t4, t3, t0\n"
        "beq  t0, t0, 1f\n"
        "addi %1, zero, 123\n"
        "addi %1, zero, 456\n"
        "1:\n"
        "bne  t0, t0, 2f\n"
        "addi t4, t4, 99\n"
        "2:\n"
        "mv   %0, t4\n"
        : "=&r"(res), "+r"(poison)
        : "r"(a), "r"(b)
        : "t0", "t1", "t2", "t3", "t4");

    uint64_t t0_e = a + 7ULL;
    uint64_t t1_e = t0_e + b;
    uint64_t t2_e = t1_e ^ t0_e;
    uint64_t t3_e = t2_e - t1_e;
    uint64_t exp_res = t3_e + t0_e + 99ULL;

    volatile uint64_t *stb_buf = (volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF900ULL);
    uint64_t v0 = 0xCAFE000112345678ULL, v1 = 0xBEEF000287654321ULL;
    uint64_t v2 = 0xDEAD0003A5A55A5AULL, v3 = 0xFACE00045A5AA5A5ULL;
    uint64_t r0 = 0, r3_plus = 0, bid = 0;
    __asm__ volatile(
        "sd %3,  0(%7)\n"
        "sd %4,  8(%7)\n"
        "sd %5, 16(%7)\n"
        "sd %6, 24(%7)\n"
        "ld %0,  0(%7)\n"
        "ld t0, 24(%7)\n"
        "addi %1, t0, 1\n"
        "ld %2,  0(%8)\n"
        : "=&r"(r0), "=&r"(r3_plus), "=&r"(bid)
        : "r"(v0), "r"(v1), "r"(v2), "r"(v3), "r"(stb_buf), "r"((uintptr_t)0x10020018ULL)
        : "t0", "memory");

    return (res == exp_res) && (poison == 0ULL) &&
           (r0 == v0) && (stb_buf[1] == v1) && (stb_buf[2] == v2) &&
           (r3_plus == (v3 + 1ULL)) && (bid == GPIO_BOARD_ID);
}

static int run_ddr3_l2_selftest(int *l2_coh_ok_out, int *contig_1m_ok_out) {
    while (!l2_ddr3_calib_done()) {}
    l2_wait_idle();
    int real_ddr3 = l2_is_real_ddr3();

    con_puts("[BOOT] DDR3_CALIB_DONE=1 mode=");
    con_puts(real_ddr3 ? "REAL_1GiB_EMIF (2x H5TQ4G63EFR-RDC 32-bit)\n" : "SIM_4MiB_MODEL\n");

    // 1. 100% HONEST UNCACHED PHYSICAL DDR3 MEMTEST (L0=0, L2=0 — ZERO caching!)
    uint64_t saved_l0 = L0_CTRL;
    uint32_t saved_l2_lat = l2_get_lat();
    l2_set_cfg(0U, saved_l2_lat, 1U);
    L0_CTRL = l0_make_ctrl(0U, 1U, (uint32_t)((saved_l0 >> 8) & 0x3FULL), 3U, 1U);

    static const uint64_t real_offs[6] = {
        0x40100000ULL, 0x41000000ULL, 0x48000000ULL,
        0x50000000ULL, 0x60000000ULL, 0x7F000000ULL
    };
    static const uint64_t sim_offs[4] = {
        0x40100000ULL, 0x40180000ULL, 0x40280000ULL, 0x403E0000ULL
    };
    const uint64_t *offs = real_ddr3 ? real_offs : sim_offs;
    const uint32_t n_offs = real_ddr3 ? 6U : 4U;

    int ddr_ok = 1;
    volatile uint64_t *walk_p = (volatile uint64_t *)(uintptr_t)offs[0];
    for (uint32_t b = 0; b < 64U; ++b) {
        uint64_t pat = 1ULL << b;
        walk_p[0] = pat;
        walk_p[1] = ~pat;
        if (walk_p[0] != pat || walk_p[1] != ~pat) { ddr_ok = 0; break; }
    }

    const uint32_t words_per_off = 16U;
    for (uint32_t r = 0; r < n_offs; ++r) {
        volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)offs[r];
        for (uint32_t k = 0; k < words_per_off; ++k) {
            p[k] = (offs[r] + (uint64_t)k * 8ULL) ^ 0xA55A5AA51337C0DEULL ^ ((uint64_t)k * 0x0101010101010101ULL);
        }
    }
    for (uint32_t r = 0; r < n_offs && ddr_ok; ++r) {
        volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)offs[r];
        for (uint32_t k = 0; k < words_per_off; ++k) {
            uint64_t exp = (offs[r] + (uint64_t)k * 8ULL) ^ 0xA55A5AA51337C0DEULL ^ ((uint64_t)k * 0x0101010101010101ULL);
            if (p[k] != exp) { ddr_ok = 0; break; }
        }
    }
    con_puts("[BOOT] DDR3_UNCACHED_MEMTEST (L0=0,L2=0) span=");
    con_puts(real_ddr3 ? "1024MiB" : "4MiB");
    con_puts(" regions="); con_put_u64(n_offs);
    con_puts(ddr_ok ? " PASS\n" : " FAIL\n");

    // 1B. Audit Fix #7: Full Contiguous Uncached DDR3 Memtest at 0x4010_0000..0x401F_FFFF!
    //     Silicon: FULL 1 MiB (131,072 x 64-bit words = 1,048,576 B)
    //     Sim:     64 KiB contiguous (8,192 x 64-bit words) to keep Verilator runtime crisp
    volatile uint64_t *cp = (volatile uint64_t *)(uintptr_t)DDR_CACHEBENCH_BASE;
#ifdef SIM_FAST_TIMING
    const uint32_t contig_words = 8192U;
#else
    const uint32_t contig_words = 131072U; // Full 1 MiB contiguous!
#endif
    uint64_t c_t0 = csr_read(mcycle);
    for (uint32_t i = 0; i < contig_words; ++i) {
        cp[i] = ((uint64_t)i * 0x9E3779B97F4A7C15ULL) ^ 0x55AA5AA5A55A0FF0ULL;
    }
    int c1m_ok = 1;
    uint32_t c1m_err_idx = 0U;
    for (uint32_t i = 0; i < contig_words; ++i) {
        uint64_t exp = ((uint64_t)i * 0x9E3779B97F4A7C15ULL) ^ 0x55AA5AA5A55A0FF0ULL;
        if (cp[i] != exp) { c1m_ok = 0; c1m_err_idx = i; break; }
    }
    uint64_t c_dt = csr_read(mcycle) - c_t0;
    if (contig_1m_ok_out) *contig_1m_ok_out = c1m_ok;
    con_puts("[BOOT] DDR3_CONTIG_MEMTEST (L0=0,L2=0) bytes="); con_put_u64((uint64_t)contig_words * 8ULL);
    con_puts(" cyc="); con_put_u64(c_dt);
    if (!c1m_ok) { con_puts(" err_idx="); con_put_u64(c1m_err_idx); }
    con_puts(c1m_ok ? " PASS\n" : " FAIL\n");

    // 2. 64 KiB Write-Back L2 + WBB Coherence Proof (L2=1 dirty write + alias eviction + WBB fwd -> L2_FLUSH_WB -> L2=0 DDR3 verify!)
    l2_set_cfg(1U, saved_l2_lat, 1U);
    volatile uint64_t *l2p  = (volatile uint64_t *)(uintptr_t)(offs[0] + 0x200ULL);
    volatile uint64_t *l2p1 = (volatile uint64_t *)(uintptr_t)(offs[0] + 0x10200ULL); // +64 KiB direct-mapped alias
    volatile uint64_t *l2p2 = (volatile uint64_t *)(uintptr_t)(offs[0] + 0x20200ULL); // +128 KiB direct-mapped alias
    for (uint32_t k = 0; k < 8U; ++k) l2p[k] = 0x55AA00FF00001000ULL + (uint64_t)k * 0x1111ULL;
    int l2_rd_ok = 1;
    for (uint32_t k = 0; k < 8U; ++k) {
        if (l2p[k] != (0x55AA00FF00001000ULL + (uint64_t)k * 0x1111ULL)) l2_rd_ok = 0;
    }
    uint64_t l2_h = L2_HITS;
    uint64_t wb0  = L2_WB_EVICTS;
    // Dirty alias stress: evict l2p -> WBB, immediately read back l2p (WBB hazard), then double-dirty evict l2p2!
    l2p1[0] = 0xAABBCCDD00002222ULL;
    if (l2p[0]  != 0x55AA00FF00001000ULL) l2_rd_ok = 0;
    l2p2[0] = 0x1122334400003333ULL;
    if (l2p1[0] != 0xAABBCCDD00002222ULL) l2_rd_ok = 0;
    l2_flush_wb();
    uint64_t wb1  = L2_WB_EVICTS;
    l2_set_cfg(0U, saved_l2_lat, 0U);
    int ddr_wb_ok = 1;
    for (uint32_t k = 0; k < 8U; ++k) {
        if (l2p[k] != (0x55AA00FF00001000ULL + (uint64_t)k * 0x1111ULL)) ddr_wb_ok = 0;
    }
    if (l2p1[0] != 0xAABBCCDD00002222ULL) ddr_wb_ok = 0;
    if (l2p2[0] != 0x1122334400003333ULL) ddr_wb_ok = 0;
    // Re-enable full 3-tier hierarchy (2 KiB L0 + 64 KiB 5-cyc L2 + 1 GiB DDR3)!
    l2_set_cfg(1U, saved_l2_lat, 1U);
    L0_CTRL = (saved_l0 & 0x000F3F01ULL) | (1ULL << 1) | (1ULL << 24);

    int l2_ok = l2_rd_ok && ddr_wb_ok && (l2_h >= 7ULL) && (wb1 > wb0);
    if (l2_coh_ok_out) *l2_coh_ok_out = l2_ok;
    con_puts("[BOOT] L2_64K_WB_COHERENCE l2_lat="); con_put_u64(saved_l2_lat);
    con_puts(" l2_hits="); con_put_u64(l2_h);
    con_puts(" wb_evicts="); con_put_u64(wb1 - wb0);
    con_puts(l2_ok ? " PASS\n" : " FAIL\n");
    return ddr_ok && c1m_ok;
}

static int run_rv64a_zabha_zacas_selftest(int *zabha_zacas_ok_out) {
    static volatile uint32_t lock_w = 0;
    static volatile uint64_t ctr_d  = 100ULL;
    static volatile uint8_t  buf8[8] __attribute__((aligned(8))) = { 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80 };
    static volatile uint16_t buf16[4] __attribute__((aligned(8))) = { 0x1122, 0x3344, 0x5566, 0x7788 };
    static volatile uint32_t cas_w = 0x12345678U;
    static volatile uint64_t cas_d = 0xCAFEBABE11223344ULL;

    uint32_t o0 = rv64a_amoswap_w(&lock_w, 1U);
    uint32_t o1 = rv64a_amoswap_w(&lock_w, 0U);
    uint64_t o2 = rv64a_amoadd_d(&ctr_d, 23ULL);
    int cas_ok  = rv64a_cas_d(&ctr_d, 123ULL, 555ULL);
    int cas_no  = rv64a_cas_d(&ctr_d, 123ULL, 999ULL);
    int a_ok = (o0 == 0U) && (o1 == 1U) && (o2 == 100ULL) &&
               (cas_ok == 1) && (cas_no == 0) && (ctr_d == 555ULL);

    int8_t  ob = zabha_amoadd_b(&buf8[3], 5U);
    int16_t oh = zabha_amoswap_h(&buf16[2], 0xBEEFU);
    int8_t   cb1 = zacas_amocas_b(&buf8[1], 0x20, 0x77U);
    int8_t   cb2 = zacas_amocas_b(&buf8[1], 0x20, 0x99U);
    int16_t  ch1 = zacas_amocas_h(&buf16[1], 0x3344, 0x2211U);
    int32_t  cw1 = zacas_amocas_w(&cas_w, 0x12345678, 0xA5A55A5AU);
    int32_t  cw2 = zacas_amocas_w(&cas_w, 0x12345678, 0x00000000U);
    uint64_t cd1 = zacas_amocas_d(&cas_d, 0xCAFEBABE11223344ULL, 0xDEADC0DE87654321ULL);
    uint64_t cd2 = zacas_amocas_d(&cas_d, 0xCAFEBABE11223344ULL, 0ULL);

    int zz_ok = (ob == 0x40) && (buf8[3] == 0x45U) &&
                (oh == 0x5566) && (buf16[2] == 0xBEEFU) &&
                (cb1 == 0x20) && (cb2 == 0x77) && (buf8[1] == 0x77U) &&
                (ch1 == 0x3344) && (buf16[1] == 0x2211U) &&
                (cw1 == 0x12345678) && ((uint32_t)cw2 == 0xA5A55A5AU) && (cas_w == 0xA5A55A5AU) &&
                (cd1 == 0xCAFEBABE11223344ULL) && (cd2 == 0xDEADC0DE87654321ULL) &&
                (cas_d == 0xDEADC0DE87654321ULL);
    if (zabha_zacas_ok_out) *zabha_zacas_ok_out = zz_ok;
    return a_ok;
}

static int run_unaligned_mem_selftest(void) {
    static volatile uint8_t mem[32] __attribute__((aligned(8)));
    for (int i = 0; i < 32; ++i) mem[i] = 0;

    uint64_t base = (uint64_t)(uintptr_t)mem;
    uint64_t v64_w = 0x1122334455667788ULL;
    uint32_t v32_w = 0x89ABCDEFU;
    uint16_t v16_w = 0xBEEFU;
    uint64_t r64 = 0, r32u = 0, r16u = 0;
    int64_t  r32s = 0, r16s = 0;

    __asm__ volatile("sd %0, 5(%1)" :: "r"(v64_w), "r"(base) : "memory");
    __asm__ volatile("ld %0, 5(%1)" : "=r"(r64) : "r"(base) : "memory");
    __asm__ volatile("sw %0, 14(%1)" :: "r"(v32_w), "r"(base) : "memory");
    __asm__ volatile("lw %0, 14(%1)" : "=r"(r32s) : "r"(base) : "memory");
    __asm__ volatile("lwu %0, 14(%1)" : "=r"(r32u) : "r"(base) : "memory");
    __asm__ volatile("sh %0, 23(%1)" :: "r"(v16_w), "r"(base) : "memory");
    __asm__ volatile("lh %0, 23(%1)" : "=r"(r16s) : "r"(base) : "memory");
    __asm__ volatile("lhu %0, 23(%1)" : "=r"(r16u) : "r"(base) : "memory");

    return (r64 == v64_w) &&
           (r32u == 0x0000000089ABCDEFULL) &&
           (r32s == (int64_t)(int32_t)0x89ABCDEFU) &&
           (r16u == 0xBEEFULL) &&
           (r16s == (int64_t)(int16_t)0xBEEFU) &&
           (mem[5] == 0x88U) && (mem[12] == 0x11U);
}

static int run_rvv_selftest(int *fp64_trap_ok_out) {
    static int32_t va[8] __attribute__((aligned(16))) = { 10, -20, 30, 40, 100, 200, 300, 400 };
    static int32_t vb[8] __attribute__((aligned(16))) = { 3, 5, 7, 11, 1, 2, 3, 4 };
    static int32_t vc[8] __attribute__((aligned(16))) = { 0 };
    static int32_t vidx[4] __attribute__((aligned(16))) = { 3, 2, 1, 0 };

    uint64_t vl_out = 0;
    uint64_t red_sum = 0, sl_dn0 = 0, sl_up0 = 0, gath0 = 0;
    int64_t  stride8 = 8;

    __asm__ volatile(
        ".insn i 0x57, 7, %0, %4, 0x010\n"
        ".insn r 0x07, 6, 0x01, x1, %5, x0\n"
        ".insn r 0x07, 6, 0x01, x2, %6, x0\n"
        ".insn r 0x57, 2, 0x4B, x3, x2, x1\n"
        ".insn r 0x57, 0, 0x01, x3, x2, x3\n"
        ".insn r 0x27, 6, 0x01, x3, %7, x0\n"
        ".insn r 0x57, 6, 0x21, x4, zero, x0\n"
        ".insn r 0x57, 2, 0x01, x4, x4, x3\n"
        ".insn r 0x57, 2, 0x21, %1, x0, x4\n"
        ".insn r 0x57, 3, 0x1F, x5, x2, x1\n"
        ".insn r 0x57, 2, 0x21, %2, x0, x5\n"
        ".insn r 0x07, 6, 0x01, x7, %8, x0\n"
        ".insn r 0x57, 0, 0x19, x6, x7, x1\n"
        ".insn r 0x57, 2, 0x21, %3, x0, x6\n"
        : "=&r"(vl_out), "=&r"(red_sum), "=&r"(sl_dn0), "=&r"(gath0)
        : "r"(4ULL), "r"(va), "r"(vb), "r"(vc), "r"(vidx)
        : "memory");

    static int32_t vs_out[8] __attribute__((aligned(16))) = { 0 };
    __asm__ volatile(
        ".insn r 0x07, 6, 0x05, x8, %1, %2\n"
        ".insn r 0x57, 4, 0x2F, x9, zero, x0\n"
        ".insn r 0x57, 3, 0x1D, x9, x1, x8\n"
        ".insn r 0x27, 6, 0x05, x9, %3, %2\n"
        ".insn r 0x57, 3, 0x1F, x9, x1, x9\n"
        ".insn r 0x57, 2, 0x21, %0, x0, x9\n"
        : "=&r"(sl_up0)
        : "r"(va), "r"(stride8), "r"(vs_out)
        : "memory");

    g_rtos.illegal_trap_caught = 0U;
    g_rtos.expect_illegal_trap = 1U;
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %0, 0x018\n"
        ".insn r 0x57, 1, 0x01, x10, x1, x2\n"
        :: "r"(2ULL) : "memory");
    int fp64_ok = (g_rtos.illegal_trap_caught == 1U);
    if (fp64_trap_ok_out) *fp64_trap_ok_out = fp64_ok;

    __asm__ volatile(".insn i 0x57, 7, zero, %0, 0x010" :: "r"(4ULL));

    int ok = (vl_out == 4ULL) &&
             (vc[0] == 33 && vc[1] == -95 && vc[2] == 217 && vc[3] == 451) &&
             ((int32_t)red_sum == 606) &&
             ((int32_t)sl_dn0 == 30) &&
             ((int32_t)gath0 == 40) &&
             ((int32_t)sl_up0 == 10) &&
             (vs_out[0] == 0 && vs_out[2] == 10 && vs_out[4] == 30 && vs_out[6] == 100) &&
             fp64_ok;
    if (!ok) {
        con_puts("[RVV_DBG] vl="); con_put_u64(vl_out);
        con_puts(" vc="); con_put_u64((uint32_t)vc[0]); con_putc(','); con_put_u64((uint32_t)vc[1]);
        con_putc(','); con_put_u64((uint32_t)vc[2]); con_putc(','); con_put_u64((uint32_t)vc[3]);
        con_puts(" red="); con_put_u64(red_sum);
        con_puts(" dn="); con_put_u64(sl_dn0);
        con_puts(" ga="); con_put_u64(gath0);
        con_puts(" up="); con_put_u64(sl_up0);
        con_puts(" vs="); con_put_u64((uint32_t)vs_out[0]); con_putc(','); con_put_u64((uint32_t)vs_out[2]);
        con_putc(','); con_put_u64((uint32_t)vs_out[4]); con_putc(','); con_put_u64((uint32_t)vs_out[6]);
        con_puts("\n");
    }
    return ok;
}

// ============================================================================
// 2. VLEN=128 VPU Benchmark (`vpubench`: RVV 1.0 Subset + Wasm v128 + wasm3)
// ============================================================================
static void init_arena_vec_arrays(uint8_t *arena) {
    int32_t *a = (int32_t *)(void *)(arena + 0xB000U);
    int32_t *b = (int32_t *)(void *)(arena + 0xB200U);
    int32_t *c = (int32_t *)(void *)(arena + 0xB400U);
    for (int32_t i = 0; i < 128; ++i) {
        a[i] = (i * 37) - 911;
        b[i] = (i * 19) + 53;
        c[i] = 0;
    }
}

static uint32_t __attribute__((optimize("O2"))) vec_bench_native_scalar(uint8_t *arena, uint32_t rounds, int32_t bias) {
    const int32_t *a = (const int32_t *)(const void *)(arena + 0xB000U);
    const int32_t *b = (const int32_t *)(const void *)(arena + 0xB200U);
    int32_t       *c = (int32_t *)(void *)(arena + 0xB400U);
    uint32_t acc = 0;
    for (uint32_t r = 0; r < rounds; ++r) {
        for (uint32_t i = 0; i < 128U; ++i) {
            int32_t av = a[i];
            int32_t bv = b[i];
            int32_t cv = ((av * bv) + bias) ^ (av - bv);
            c[i] = cv;
            acc += (uint32_t)cv;
        }
    }
    return acc;
}

static uint32_t vec_bench_native_rvv(uint8_t *arena, uint32_t rounds, int32_t bias) {
    const int32_t *a_base = (const int32_t *)(const void *)(arena + 0xB000U);
    const int32_t *b_base = (const int32_t *)(const void *)(arena + 0xB200U);
    int32_t       *c_base = (int32_t *)(void *)(arena + 0xB400U);
    uint64_t sum = 0;

    __asm__ volatile(
        ".insn i 0x57, 7, zero, %0, 0x010\n"
        ".insn r 0x57, 4, 0x2F, x1, %1, x0\n"
        ".insn r 0x57, 4, 0x2F, x2, zero, x0\n"
        :: "r"(4ULL), "r"((int64_t)bias));

    for (uint32_t r = 0; r < rounds; ++r) {
        const int32_t *pa = a_base;
        const int32_t *pb = b_base;
        int32_t       *pc = c_base;
        for (uint32_t v = 0; v < 32U; ++v) {
            __asm__ volatile(
                ".insn r 0x07, 6, 0x01, x3, %0, x0\n"
                ".insn r 0x07, 6, 0x01, x4, %1, x0\n"
                ".insn r 0x57, 2, 0x4B, x5, x4, x3\n"
                ".insn r 0x57, 0, 0x01, x5, x1, x5\n"
                ".insn r 0x57, 0, 0x05, x6, x4, x3\n"
                ".insn r 0x57, 0, 0x17, x5, x6, x5\n"
                ".insn r 0x27, 6, 0x01, x5, %2, x0\n"
                ".insn r 0x57, 0, 0x01, x2, x5, x2\n"
                :: "r"(pa), "r"(pb), "r"(pc) : "memory");
            pa += 4; pb += 4; pc += 4;
        }
    }

    __asm__ volatile(
        ".insn r 0x57, 6, 0x21, x7, zero, x0\n"
        ".insn r 0x57, 2, 0x01, x7, x7, x2\n"
        ".insn r 0x57, 2, 0x21, %0, x0, x7\n"
        : "=r"(sum));
    return (uint32_t)sum;
}

static void run_vpu_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    const uint32_t rounds = 32U;
    const uint32_t bias   = 0x1357U;

    con_puts("\n====================================================================\n");
    con_puts(" VLEN=128 VPU BENCHMARK (MCU_VPU_128: RVV SUBSET & WASM v128)\n");
    con_puts("====================================================================\n");

    init_arena_vec_arrays(arena);
    uint64_t c0 = csr_read(mcycle);
    uint32_t sum_rvv = vec_bench_native_rvv(arena, rounds, (int32_t)bias);
    uint64_t cyc_rvv = csr_read(mcycle) - c0;
    uint32_t crc_rvv = sw_crc32c(arena + 0xB400U, 512U);
    g_telem->vpu_rvv_cycles = cyc_rvv;
    con_puts("[VPUBENCH NATIVE-RVV128] sum=0x"); con_put_hex(sum_rvv, 8);
    con_puts(" crc=0x"); con_put_hex(crc_rvv, 8);
    con_puts(" cyc="); con_put_u64(cyc_rvv);
    con_puts((sum_rvv == V8_GOLDEN_VEC_SUM && crc_rvv == V8_GOLDEN_VEC_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    init_arena_vec_arrays(arena);
    c0 = csr_read(mcycle);
    uint32_t sum_nsca = vec_bench_native_scalar(arena, rounds, (int32_t)bias);
    uint64_t cyc_nsca = csr_read(mcycle) - c0;
    uint32_t crc_nsca = sw_crc32c(arena + 0xB400U, 512U);
    uint64_t rvv_gain_x100 = cyc_rvv ? ((cyc_nsca * 100ULL) / cyc_rvv) : 0ULL;
    con_puts("[VPUBENCH NATIVE-SCALAR] sum=0x"); con_put_hex(sum_nsca, 8);
    con_puts(" crc=0x"); con_put_hex(crc_nsca, 8);
    con_puts(" cyc="); con_put_u64(cyc_nsca);
    con_puts(" rvv_speedup="); con_put_u64(rvv_gain_x100 / 100ULL);
    con_putc('.'); con_put_u64((rvv_gain_x100 / 10ULL) % 10ULL); con_put_u64(rvv_gain_x100 % 10ULL);
    con_puts((sum_nsca == V8_GOLDEN_VEC_SUM && crc_nsca == V8_GOLDEN_VEC_CRC) ? "x V8_EXACT=PASS\n" : "x V8_EXACT=FAIL\n");

    init_arena_vec_arrays(arena);
    uint32_t vargs[2] = { rounds, bias };
    uint64_t ret_v128 = 0, cyc_v128 = 0;
    uint64_t cause_v128 = chimera_run_wasm_func(DDR_WASM_SLOT_V128, WASM_VEC_V128_VLOC_MASK,
                                                2U, vargs, WASM_RENDER_WDT, &ret_v128, &cyc_v128);
    uint32_t crc_v128 = sw_crc32c(arena + 0xB400U, 512U);
    g_telem->vpu_v128_cycles = cyc_v128;
    con_puts("[VPUBENCH CHIM-WASM-V128] cause="); con_put_u64(cause_v128);
    con_puts(" sum=0x"); con_put_hex(ret_v128, 8);
    con_puts(" crc=0x"); con_put_hex(crc_v128, 8);
    con_puts(" cyc="); con_put_u64(cyc_v128);
    con_puts((cause_v128 == EXC_CHIM_GUEST_RET && (uint32_t)ret_v128 == V8_GOLDEN_VEC_SUM && crc_v128 == V8_GOLDEN_VEC_CRC)
             ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    init_arena_vec_arrays(arena);
    uint64_t ret_wsca = 0, cyc_wsca = 0;
    uint64_t cause_wsca = chimera_run_wasm_func(DDR_WASM_SLOT_VSCA, 0U,
                                                2U, vargs, WASM_RENDER_WDT, &ret_wsca, &cyc_wsca);
    uint32_t crc_wsca = sw_crc32c(arena + 0xB400U, 512U);
    g_telem->vpu_wsca_cycles = cyc_wsca;
    uint64_t v128_gain_x100 = cyc_v128 ? ((cyc_wsca * 100ULL) / cyc_v128) : 0ULL;
    con_puts("[VPUBENCH CHIM-WASM-SCA ] cause="); con_put_u64(cause_wsca);
    con_puts(" sum=0x"); con_put_hex(ret_wsca, 8);
    con_puts(" crc=0x"); con_put_hex(crc_wsca, 8);
    con_puts(" cyc="); con_put_u64(cyc_wsca);
    con_puts(" v128_speedup="); con_put_u64(v128_gain_x100 / 100ULL);
    con_putc('.'); con_put_u64((v128_gain_x100 / 10ULL) % 10ULL); con_put_u64(v128_gain_x100 % 10ULL);
    con_puts((cause_wsca == EXC_CHIM_GUEST_RET && (uint32_t)ret_wsca == V8_GOLDEN_VEC_SUM && crc_wsca == V8_GOLDEN_VEC_CRC)
             ? "x V8_EXACT=PASS\n" : "x V8_EXACT=FAIL\n");

    uint32_t sum_m3 = 0, crc_m3 = 0;
    uint64_t cyc_m3 = 0;
    int rc_m3 = wasm3_run_vec_scalar(rounds, bias, &sum_m3, &crc_m3, &cyc_m3);
    g_telem->vpu_wasm3_cycles = cyc_m3;
    uint64_t m3_gain_x100 = cyc_v128 ? ((cyc_m3 * 100ULL) / cyc_v128) : 0ULL;
    con_puts("[VPUBENCH WASM3-MIT     ] rc="); con_put_u64((uint64_t)(rc_m3 == 0 ? 0 : 99));
    con_puts(" sum=0x"); con_put_hex(sum_m3, 8);
    con_puts(" crc=0x"); con_put_hex(crc_m3, 8);
    con_puts(" cyc="); con_put_u64(cyc_m3);
    con_puts(" v128_vs_wasm3="); con_put_u64(m3_gain_x100 / 100ULL);
    con_putc('.'); con_put_u64((m3_gain_x100 / 10ULL) % 10ULL); con_put_u64(m3_gain_x100 % 10ULL);
    con_puts((rc_m3 == 0 && sum_m3 == V8_GOLDEN_VEC_SUM && crc_m3 == V8_GOLDEN_VEC_CRC)
             ? "x V8_EXACT=PASS\n" : "x V8_EXACT=FAIL\n");

    init_arena_vec_arrays(arena);
    uint32_t seed_arg[1] = { 1234U };
    uint64_t ret_ops = 0, cyc_ops = 0;
    uint64_t cause_ops = chimera_run_wasm_func(DDR_WASM_SLOT_VOPS, WASM_VOPS_VLOC_MASK,
                                               1U, seed_arg, WASM_RENDER_WDT, &ret_ops, &cyc_ops);
    con_puts("[VPUBENCH V128-OPS-TEST ] cause="); con_put_u64(cause_ops);
    con_puts(" digest=0x"); con_put_hex(ret_ops, 8);
    con_puts(" exp=0x"); con_put_hex(V8_GOLDEN_VOPS_DIGEST, 8);
    con_puts(" cyc="); con_put_u64(cyc_ops);
    con_puts((cause_ops == EXC_CHIM_GUEST_RET && (uint32_t)ret_ops == V8_GOLDEN_VOPS_DIGEST)
             ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");
    con_puts("====================================================================\n");
}

// ============================================================================
// 3. ARM Thumb-2 Multi-ISA Benchmark + Native RV64IMAC Baselines (Chart #3!)
// ============================================================================
static void stage_t2_code(const uint8_t *bin, uint32_t len) {
    volatile uint8_t *dst = (volatile uint8_t *)(uintptr_t)DDR_THUMB2_CODE_ADR;
    for (uint32_t i = 0; i < len; ++i) dst[i] = bin[i];
    fence_i();
}

static uint32_t __attribute__((noinline, optimize("O2"))) native_fib_iter(uint32_t n) {
    if (n <= 1U) return n;
    uint32_t a = 0U, b = 1U;
    for (uint32_t i = 1U; i < n; ++i) { uint32_t t = a + b; a = b; b = t; }
    return b;
}
static uint32_t __attribute__((noinline, optimize("O2"))) native_fib25(uint32_t n) {
    return native_fib_iter(n) + native_fib_iter(n - 1U);
}
static uint32_t __attribute__((noinline, optimize("O2"))) native_dot64(const int32_t *a, const int32_t *b, uint32_t n) {
    int32_t s = 0;
    for (uint32_t i = 0; i < n; ++i) s += a[i] * b[i];
    return (uint32_t)s;
}
static uint32_t __attribute__((noinline, optimize("O2"))) native_bsort32(int32_t *a, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) {
        for (uint32_t j = 0; j + 1U < n - i; ++j) {
            if (a[j] > a[j + 1U]) { int32_t t = a[j]; a[j] = a[j + 1U]; a[j + 1U] = t; }
        }
    }
    uint32_t chk = 0;
    for (uint32_t i = 0; i < n; ++i) chk += (i + 1U) * (uint32_t)a[i];
    return chk;
}

static void emit_multi_isa_row(const char *kernel, const char *engine,
                               uint32_t res, uint32_t exp, uint64_t cyc, int ok) {
    con_puts("[MULTI_ISA_ROW] kernel="); con_puts(kernel);
    con_puts(" engine="); con_puts(engine);
    con_puts(" res=0x"); con_put_hex(res, 8);
    con_puts(" exp=0x"); con_put_hex(exp, 8);
    con_puts(" cyc="); con_put_u64(cyc);
    con_puts(ok ? " status=PASS\n" : " status=FAIL\n");
}

static void run_thumb2_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    con_puts("\n====================================================================\n");
    con_puts(" MULTI-ISA PROOF (R01 == 0): ARM THUMB-2 LIVE PACK HOT-SWAP ON SILICON\n");
    con_puts("====================================================================\n");

    uint32_t flt = 0, st = 0;
    int rc = chimera_load_thumb2_pack(0, &flt, &st);
    uint64_t crc_live = csr_read(0x7CB);
    con_puts("[THUMB2 PACK_SWAP] rc="); con_put_u64((uint64_t)(rc == 0 ? 0 : 99));
    con_puts(" state="); con_put_u64(st);
    con_puts(" hash=0x"); con_put_hex(crc_live >> 32, 8);
    con_puts((rc == 0 && st == 3U) ? " PASS\n" : " FAIL\n");

    // 1. Fib(25)
    uint64_t c0 = csr_read(mcycle);
    volatile uint32_t arg_fib = 24U;
    uint32_t nf = native_fib25(arg_fib);
    uint64_t c_nf = csr_read(mcycle) - c0;
    emit_multi_isa_row("fib25", "native_rv64", nf, T2_GOLDEN_FIB25, c_nf, nf == T2_GOLDEN_FIB25);

    stage_t2_code(g_t2_fib_bin, T2_FIB_LEN);
    uint64_t r_fib = 0, c_fib = 0;
    uint64_t ca_fib = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 24U, 0U, 0U, 0U, 0xF000U, WASM_RENDER_WDT, &r_fib, &c_fib);
    int ok_fib = (ca_fib == EXC_CHIM_GUEST_RET) && ((uint32_t)r_fib == T2_GOLDEN_FIB25);
    emit_multi_isa_row("fib25", "chimera_thumb2_hw", (uint32_t)r_fib, T2_GOLDEN_FIB25, c_fib, ok_fib);

    // 2. Dot64
    int32_t *da = (int32_t *)(void *)(arena + 0x4000U);
    int32_t *db = (int32_t *)(void *)(arena + 0x4400U);
    for (int32_t i = 0; i < 64; ++i) { da[i] = (i * 7) - 19; db[i] = (i * 3) + 5; }
    c0 = csr_read(mcycle);
    uint32_t nd = native_dot64(da, db, 64U);
    uint64_t c_nd = csr_read(mcycle) - c0;
    emit_multi_isa_row("dot64", "native_rv64", nd, T2_GOLDEN_DOT64, c_nd, nd == T2_GOLDEN_DOT64);

    stage_t2_code(g_t2_dot_bin, T2_DOT_LEN);
    uint64_t r_dot = 0, c_dot = 0;
    uint64_t ca_dot = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x4000U, 0x4400U, 64U, 0U, 0xF000U, WASM_RENDER_WDT, &r_dot, &c_dot);
    int ok_dot = (ca_dot == EXC_CHIM_GUEST_RET) && ((uint32_t)r_dot == T2_GOLDEN_DOT64);
    emit_multi_isa_row("dot64", "chimera_thumb2_hw", (uint32_t)r_dot, T2_GOLDEN_DOT64, c_dot, ok_dot);

    // 3. CRC32C(256B)
    for (uint32_t i = 0; i < 256U; ++i) arena[0x5000U + i] = (uint8_t)((i * 37U + 11U) & 0xFFU);
    c0 = csr_read(mcycle);
    uint32_t nc = sw_crc32c(arena + 0x5000U, 256U);
    uint64_t c_nc = csr_read(mcycle) - c0;
    emit_multi_isa_row("crc32c", "native_rv64", nc, T2_GOLDEN_CRC32C_256, c_nc, nc == T2_GOLDEN_CRC32C_256);

    stage_t2_code(g_t2_crc_bin, T2_CRC_LEN);
    uint64_t r_crc = 0, c_crc = 0;
    uint64_t ca_crc = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x5000U, 256U, 0U, 0U, 0xF000U, WASM_RENDER_WDT, &r_crc, &c_crc);
    int ok_crc = (ca_crc == EXC_CHIM_GUEST_RET) && ((uint32_t)r_crc == T2_GOLDEN_CRC32C_256);
    emit_multi_isa_row("crc32c", "chimera_thumb2_hw", (uint32_t)r_crc, T2_GOLDEN_CRC32C_256, c_crc, ok_crc);

    // 4. BSort32
    int32_t *sa = (int32_t *)(void *)(arena + 0x6000U);
    for (int32_t i = 0; i < 32; ++i) sa[i] = ((i * 113 + 29) % 199) - 99;
    c0 = csr_read(mcycle);
    uint32_t nb = native_bsort32(sa, 32U);
    uint64_t c_nb = csr_read(mcycle) - c0;
    emit_multi_isa_row("bsort32", "native_rv64", nb, T2_GOLDEN_BSORT32, c_nb, nb == T2_GOLDEN_BSORT32);

    for (int32_t i = 0; i < 32; ++i) sa[i] = ((i * 113 + 29) % 199) - 99;
    stage_t2_code(g_t2_bsort_bin, T2_BSORT_LEN);
    uint64_t r_bs = 0, c_bs = 0;
    uint64_t ca_bs = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x6000U, 32U, 0U, 0U, 0xF000U, WASM_RENDER_WDT, &r_bs, &c_bs);
    int ok_bs = (ca_bs == EXC_CHIM_GUEST_RET) && ((uint32_t)r_bs == T2_GOLDEN_BSORT32);
    emit_multi_isa_row("bsort32", "chimera_thumb2_hw", (uint32_t)r_bs, T2_GOLDEN_BSORT32, c_bs, ok_bs);

    // 5. Hot-swap BACK to wasm_core_v1 & verify 3D Wasm still V8 bit-exact!
    uint32_t wflt = 0, wst = 0;
    int wrc = chimera_load_pack(0, &wflt, &wst);
    uint64_t px_back = 0, cyc_back = 0;
    uint64_t ca_back = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_back, &cyc_back);
    uint32_t crc_back = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t bad_can = container_verify_canaries();
    int ok_back = (wrc == 0) && (ca_back == EXC_CHIM_GUEST_RET) &&
                  (crc_back == V8_GOLDEN_CUBE_CRC) && (bad_can == 0U);
    con_puts("[THUMB2->WASM SWAP] pack_ok="); con_put_u64((uint64_t)(wrc == 0 ? 1 : 0));
    con_puts(" post_3d_crc=0x"); con_put_hex(crc_back, 8);
    con_puts(" canary_corrupt="); con_put_u64(bad_can);
    con_puts(ok_back ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    int all_ok = (rc == 0) && ok_fib && ok_dot && ok_crc && ok_bs && ok_back;
    g_telem->thumb2_ok = (uint64_t)all_ok;
    con_puts(all_ok ? "[THUMB2 SUMMARY] MULTI_ISA_HOTSWAP PASS\n" : "[THUMB2 SUMMARY] MULTI_ISA_HOTSWAP FAIL\n");
    con_puts("====================================================================\n");
}

// ============================================================================
// 4. 4-Combo 3D Hierarchy Benchmark (`l0bench`: T0/T1/T2/T3 + Domain Isolation)
// ============================================================================
static void run_l0_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    chimera_stage_payloads();
    uint64_t saved_ctrl = L0_CTRL;
    uint32_t saved_l2_lat = l2_get_lat();
    uint32_t lat = l2_is_real_ddr3() ? 0U : 16U;

    static const char *tn[4] = { "T0 L0=OFF L2=OFF", "T1 L0=ON  L2=OFF", "T2 L0=OFF L2=ON ", "T3 L0=ON  L2=ON " };
    static const uint8_t tl0[4] = { 0, 1, 0, 1 };
    static const uint8_t tl2[4] = { 0, 0, 1, 1 };
    uint64_t cycs[4] = {0};
    int all_crc_ok = 1;

    con_puts("\n====================================================================\n");
    con_puts(" 4-COMBO 3D HIERARCHY: 2KiB L0 (2-CYC) + 64KiB L2 (");
    con_put_u64(saved_l2_lat);
    con_puts("-CYC) + 1GiB DDR3\n====================================================================\n");

    for (int t = 0; t < 4; ++t) {
        l2_set_cfg(tl2[t], saved_l2_lat, 1U);
        L0_CTRL = l0_make_ctrl(tl0[t], 1U, lat, 3U, 1U);
        uint64_t px = 0;
        chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px, &cycs[t]);
        uint32_t crc = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
        if (crc != V8_GOLDEN_CUBE_CRC) all_crc_ok = 0;
        uint32_t fps = cycs[t] ? (uint32_t)(SYS_CLK_HZ / cycs[t]) : 0U;
        uint64_t g_x100 = cycs[t] ? ((cycs[0] * 100ULL) / cycs[t]) : 0ULL;
        con_puts("[L0BENCH "); con_puts(tn[t]);
        con_puts("] cyc="); con_put_u64(cycs[t]);
        con_puts(" fps="); con_put_u64(fps);
        con_puts(" vs_T0="); con_put_u64(g_x100 / 100ULL);
        con_putc('.'); con_put_u64((g_x100 / 10ULL) % 10ULL); con_put_u64(g_x100 % 10ULL);
        con_puts("x l0_h="); con_put_u64(L0_HITS); con_puts(" l0_m="); con_put_u64(L0_MISSES);
        con_puts(" l2_h="); con_put_u64(L2_HITS); con_puts(" l2_m="); con_put_u64(L2_MISSES);
        con_puts(" ddr_r="); con_put_u64(DDR3_RD_BURSTS);
        con_puts(" crc=0x"); con_put_hex(crc, 8);
        con_puts((crc == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");
    }

    // Cross-domain L0 hardware isolation & zero-scrub check
    uint64_t mstat_prev;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mstat_prev));
    volatile uint64_t *probe = (volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF880ULL);
    L0_CTRL = l0_make_ctrl(1U, 1U, lat, 1U, 1U);
    for (volatile int d = 0; d < 32; ++d) {}
    *probe = 0xCAFEBABE13370001ULL;
    __asm__ volatile("fence rw, rw" ::: "memory");
    volatile uint64_t v1 = *probe; (void)v1;
    volatile uint64_t v2 = *probe; (void)v2;
    uint64_t dom1_hits = L0_HITS;
    for (volatile int d = 0; d < 40; ++d) {}
    uint64_t h_before = L0_HITS, fi0 = L0_FLASH_INVS, sc0 = L0_SCRUBS;
    L0_CTRL = l0_make_ctrl(1U, 0U, lat, 2U, 0U);
    volatile uint64_t v3 = *probe; (void)v3;
    uint64_t xdom_stale = L0_HITS - h_before;
    for (volatile int d = 0; d < 40; ++d) {}
    uint64_t auto_inv = L0_FLASH_INVS - fi0, auto_scrub = L0_SCRUBS - sc0;
    L0_CTRL = (saved_ctrl & 0x000F3F01ULL) | (1ULL << 1);
    l2_set_cfg(1U, saved_l2_lat, 0U);
    if (mstat_prev & 8ULL) __asm__ volatile("csrsi mstatus, 8");

    int sec_ok = all_crc_ok && (dom1_hits >= 1ULL) && (xdom_stale == 0ULL) &&
                 (auto_inv >= 1ULL) && (auto_scrub >= 1ULL) && (cycs[3] < cycs[0]);
    con_puts("[L0BENCH ISOLATION] dom1_hit="); con_put_u64(dom1_hits);
    con_puts(" xdom_stale_hits="); con_put_u64(xdom_stale);
    con_puts(" auto_inv="); con_put_u64(auto_inv);
    con_puts(" scrubs="); con_put_u64(auto_scrub);
    con_puts(sec_ok ? " PASS\n" : " FAIL\n");

    // Hybrid Canonical mosaic_tile_l0 Hard-RT DTCM Determinism Proof (Way 1 = 2 KiB DTCM @ 0x4003_F000, Way 0 = Cache!)
    {
        uint64_t ms_dtcm;
        __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(ms_dtcm));
        L0_CTRL = l0_make_ctrl_dtcm(1U, 1U, 1U, lat, 3U, 1U);
        for (volatile int d = 0; d < 24; ++d) {}
        uint64_t pwr_on = (csr_read(0x7DF) >> 3) & 1ULL;

        volatile uint64_t *dtcm = (volatile uint64_t *)(uintptr_t)DDR_L0_DTCM_BASE;
        volatile uint64_t *thr  = (volatile uint64_t *)(uintptr_t)DDR_CACHEBENCH_BASE;
        // 1. Write & preload all 32 x 64B lines (both 32B sectors = 256 words = 2 KiB) in DTCM Ways 2..3
        for (uint32_t i = 0; i < 256U; ++i) {
            dtcm[i] = 0xD7C0000012340000ULL ^ ((uint64_t)i * 0x9E3779B97F4A7C15ULL);
        }
        __asm__ volatile("fence rw, rw" ::: "memory");
        uint64_t warm_xor = 0ULL;
        for (uint32_t i = 0; i < 256U; i += 4U) warm_xor ^= dtcm[i];

        // 2. Actively thrash Cache Way 0 with 16 KiB (256 x 64B lines = 8x Way-0 capacity!)
        L0_CTRL = l0_make_ctrl_dtcm(1U, 0U, 1U, lat, 3U, 1U);
        uint64_t thr_xor = 0ULL;
        for (uint32_t ln = 0; ln < 256U; ++ln) {
            thr_xor ^= thr[ln << 3];
        }
        uint64_t thr_miss = L0_MISSES;

        // 3. Measure all 256 DTCM reads after heavy Way-0 thrashing: MUST have 0 misses & 100% hits!
        L0_CTRL = l0_make_ctrl_dtcm(1U, 0U, 1U, lat, 3U, 1U);
        int dtcm_data_ok = 1;
        uint64_t c0 = csr_read(mcycle);
        for (uint32_t i = 0; i < 256U; ++i) {
            uint64_t exp = 0xD7C0000012340000ULL ^ ((uint64_t)i * 0x9E3779B97F4A7C15ULL);
            if (dtcm[i] != exp) dtcm_data_ok = 0;
        }
        uint64_t dtcm_cyc  = csr_read(mcycle) - c0;
        uint64_t dtcm_hits = L0_HITS;
        uint64_t dtcm_miss = L0_MISSES;

        // 4. Cleanly restore DTCM_EN = 0 (full 2-way cache mode)
        L0_CTRL = l0_make_ctrl_dtcm(1U, 1U, 0U, lat, 3U, 0U);
        for (volatile int d = 0; d < 24; ++d) {}
        uint64_t pwr_off = (csr_read(0x7DF) >> 3) & 1ULL;
        L0_CTRL = (saved_ctrl & 0x000F3F01ULL) | (1ULL << 1);
        l2_set_cfg(1U, saved_l2_lat, 0U);
        if (ms_dtcm & 8ULL) __asm__ volatile("csrsi mstatus, 8");

        if ((warm_xor ^ thr_xor) == 0x1122334455667788ULL) con_putc('!');
        int dtcm_ok = (pwr_on == 1ULL) && (pwr_off == 0ULL) && dtcm_data_ok &&
                      (thr_miss >= 200ULL) && (dtcm_hits >= 256ULL) && (dtcm_miss == 0ULL);
        g_telem->dtcm_selftest_ok = (uint64_t)dtcm_ok;
        con_puts("[L0BENCH DTCM] pwr_on="); con_put_u64(pwr_on);
        con_puts(" pwr_off="); con_put_u64(pwr_off);
        con_puts(" way0_thrash_miss="); con_put_u64(thr_miss);
        con_puts(" dtcm_hits="); con_put_u64(dtcm_hits);
        con_puts(" dtcm_miss="); con_put_u64(dtcm_miss);
        con_puts(" cyc_256w="); con_put_u64(dtcm_cyc);
        con_puts(" data_ok="); con_put_u64((uint64_t)dtcm_data_ok);
        con_puts(dtcm_ok ? " PASS\n" : " FAIL\n");
    }
    con_puts("====================================================================\n");
}

// ============================================================================
// 5. 4-Way 3D WebAssembly Benchmark (`bench`)
// ============================================================================
static void run_3d_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    chimera_stage_payloads();
    uint64_t px_hw = 0, cyc_hw = 0;

    uint64_t cause = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_hw, &cyc_hw);
    uint32_t crc_hw = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->hw_wasm_cycles    = cyc_hw;
    g_telem->last_frame_crc    = crc_hw;
    g_telem->last_frame_pixels = px_hw;
    g_telem->frames_rendered  += 1ULL;

    uint32_t fps_hw = cyc_hw ? (uint32_t)(SYS_CLK_HZ / cyc_hw) : 0U;
    g_rtos.cur_fps = fps_hw;
    uint32_t jit_us = (uint32_t)(g_telem->isr_jitter_max_cyc / (SYS_CLK_HZ / 1000000ULL));
    st7735s_present_frame(DDR_FB0_BASE, DDR_WASM_ARENA, MODE_WASM_HW, SCENE_CUBE,
                          fps_hw, jit_us, (uint32_t)g_telem->traps_contained);

    con_puts("[BENCH WASM-HW] cause="); con_put_u64(cause);
    con_puts(" px="); con_put_u64(px_hw);
    con_puts(" cyc="); con_put_u64(cyc_hw);
    con_puts(" fps="); con_put_u64(fps_hw);
    con_puts(" crc=0x"); con_put_hex(crc_hw, 8);
    con_puts((crc_hw == V8_GOLDEN_CUBE_CRC && px_hw == V8_GOLDEN_CUBE_PIXELS)
             ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    uint64_t c0 = csr_read(mcycle);
    uint32_t px_nat = render_3d_native(arena, 24U, 18U, 0U, 0U);
    uint64_t cyc_nat = csr_read(mcycle) - c0;
    uint32_t crc_nat = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->native_cycles = cyc_nat;
    uint32_t fps_nat = cyc_nat ? (uint32_t)(SYS_CLK_HZ / cyc_nat) : 0U;
    con_puts("[BENCH RV64IMAC] px="); con_put_u64(px_nat);
    con_puts(" cyc="); con_put_u64(cyc_nat);
    con_puts(" fps="); con_put_u64(fps_nat);
    con_puts(" crc=0x"); con_put_hex(crc_nat, 8);
    con_puts((crc_nat == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    uint32_t px_m3 = 0, crc_m3 = 0, heap_m3 = 0;
    uint64_t cmp_m3 = 0, cyc_m3 = 0;
    int rc_m3 = wasm3_run_3d(24U, 18U, 0U, 0U, &px_m3, &crc_m3, &cmp_m3, &cyc_m3, &heap_m3);
    g_telem->wasm3_cycles = cyc_m3;
    uint32_t fps_m3_x10 = cyc_m3 ? (uint32_t)((SYS_CLK_HZ * 10ULL) / cyc_m3) : 0U;
    uint64_t sp_m3_x10  = cyc_hw ? ((cyc_m3 * 10ULL) / cyc_hw) : 0ULL;
    con_puts("[BENCH WASM3-MIT] rc="); con_put_u64((uint64_t)(rc_m3 == 0 ? 0 : 99));
    con_puts(" px="); con_put_u64(px_m3);
    con_puts(" compile_cyc="); con_put_u64(cmp_m3);
    con_puts(" exec_cyc="); con_put_u64(cyc_m3);
    con_puts(" fps="); con_put_u64(fps_m3_x10 / 10U); con_putc('.'); con_put_u64(fps_m3_x10 % 10U);
    con_puts(" hw_vs_wasm3="); con_put_u64(sp_m3_x10 / 10ULL); con_putc('.'); con_put_u64(sp_m3_x10 % 10ULL);
    con_puts("x heap_peak="); con_put_u64(heap_m3);
    con_puts(" crc=0x"); con_put_hex(crc_m3, 8);
    con_puts((rc_m3 == 0 && crc_m3 == V8_GOLDEN_CUBE_CRC && px_m3 == V8_GOLDEN_CUBE_PIXELS)
             ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    c0 = csr_read(mcycle);
    uint32_t px_sw = render_3d_sw_wasm(arena, (const uint8_t *)(uintptr_t)DDR_WASM_SLOT_3D, WASM_3D_CODE_LEN, 24U, 18U, 0U, 0U);
    uint64_t cyc_sw = csr_read(mcycle) - c0;
    uint32_t crc_sw = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->sw_wasm_cycles = cyc_sw;
    uint32_t fps_sw_x10 = cyc_sw ? (uint32_t)((SYS_CLK_HZ * 10ULL) / cyc_sw) : 0U;
    con_puts("[BENCH WASM-SW] px="); con_put_u64(px_sw);
    con_puts(" cyc="); con_put_u64(cyc_sw);
    con_puts(" fps="); con_put_u64(fps_sw_x10 / 10U); con_putc('.'); con_put_u64(fps_sw_x10 % 10U);
    con_puts(" crc=0x"); con_put_hex(crc_sw, 8);
    con_puts((crc_sw == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    st7735s_wait_dma();

    uint64_t px_octa = 0, cyc_octa = 0;
    chimera_run_wasm_3d(40U, 22U, 1U, 0U, &px_octa, &cyc_octa);
    uint32_t crc_octa = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->frames_rendered += 1ULL;
    g_telem->last_frame_crc   = crc_octa;
    st7735s_present_frame(DDR_FB1_BASE, DDR_WASM_ARENA, MODE_WASM_HW, SCENE_OCTA,
                          (uint32_t)(SYS_CLK_HZ / (cyc_octa ? cyc_octa : 1ULL)),
                          (uint32_t)(g_telem->isr_jitter_max_cyc / (SYS_CLK_HZ / 1000000ULL)),
                          (uint32_t)g_telem->traps_contained);
    con_puts("[SCENE OCTA] px="); con_put_u64(px_octa);
    con_puts(" cyc="); con_put_u64(cyc_octa);
    con_puts(" crc=0x"); con_put_hex(crc_octa, 8);
    con_puts((crc_octa == V8_GOLDEN_OCTA_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");
    st7735s_wait_dma();
}

// ============================================================================
// 6. Dynamic Uploaded Workload Executors (`run_wasm` & `run_thumb2`)
// ============================================================================
static int str_eq_main(const char *a, const char *b) {
    while (*a && *b) { if (*a != *b) return 0; ++a; ++b; }
    return (*a == '\0' && *b == '\0');
}

static void exec_dynamic_wasm(uint32_t eng_mask) {
    if (!g_rtos.ul_ready || g_rtos.ul_kind != 0U) {
        con_puts("[RUN_WASM] ERR no uploaded .wasm ready\n");
        return;
    }
    const uint8_t *mod = (const uint8_t *)(uintptr_t)DDR_UPLOAD_BUF;
    uint32_t mod_len   = g_rtos.ul_received;
    const char *ename  = g_rtos.dyn_export[0] ? g_rtos.dyn_export : "render_frame";
    uint8_t *arena     = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;

    if (eng_mask & 1U) {
        container_init_canaries();
        uint64_t ret = 0, cload = 0, cex = 0;
        uint64_t wdt = (str_eq_main(ename, "attack_dos")) ? WASM_WDT_QUOTA : 100000000ULL;
        uint64_t cause = chimera_run_wasm_module(mod, mod_len, DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                                 ename, g_rtos.dyn_argc, g_rtos.dyn_args,
                                                 wdt, &ret, &cload, &cex);
        uint32_t bad = container_verify_canaries();
        g_telem->canary_corrupt_bytes += bad;
        con_puts("[DYN WASM-HW] exp="); con_puts(ename);
        con_puts(" cause="); con_put_u64(cause);
        con_puts(" ret=0x"); con_put_hex(ret, 16);
        con_puts(" load_cyc="); con_put_u64(cload);
        con_puts(" exec_cyc="); con_put_u64(cex);
        con_puts(" canary_corrupt="); con_put_u64(bad);
        con_puts("\n");
    }
    if (eng_mask & 2U) {
        uint64_t ret64 = 0, c_cmp = 0, c_ex = 0;
        uint32_t crc = 0; int has_crc = 0;
        const char *err = "none";
        container_init_canaries();
        int rc = wasm3_run_dynamic(mod, mod_len, ename, g_rtos.dyn_argc, g_rtos.dyn_args,
                                   &ret64, &crc, &has_crc, &c_cmp, &c_ex, &err);
        uint32_t bad = container_verify_canaries();
        con_puts("[DYN WASM3] exp="); con_puts(ename);
        con_puts(" rc="); con_put_u64((uint64_t)(rc < 0 ? (100 - rc) : rc));
        con_puts(" ret=0x"); con_put_hex(ret64, 16);
        con_puts(" compile_cyc="); con_put_u64(c_cmp);
        con_puts(" exec_cyc="); con_put_u64(c_ex);
        if (has_crc) { con_puts(" crc=0x"); con_put_hex(crc, 8); }
        con_puts(" canary_corrupt="); con_put_u64(bad);
        con_puts("\n");
    }
    (void)arena;
    // Restore 3D WebAssembly demo code & geometry tables so FreeRTOS live cube resumes cleanly
    chimera_stage_payloads();
    con_puts("[DYN WASM_DONE]\n");
}

static void exec_dynamic_thumb2(void) {
    if (!g_rtos.ul_ready || g_rtos.ul_kind != 1U) {
        con_puts("[RUN_THUMB2] ERR no uploaded thumb2 binary ready\n");
        return;
    }
    const uint8_t *src = (const uint8_t *)(uintptr_t)DDR_UPLOAD_BUF;
    uint32_t len = g_rtos.ul_received;
    if (len > 32768U) { con_puts("[RUN_THUMB2] ERR too large\n"); return; }

    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    memset(arena, 0, DDR_WASM_LIMIT);
    stage_t2_code(src, len);
    container_init_canaries();
    uint64_t r0_out = 0, cyc = 0;
    uint64_t cause = chimera_run_thumb2(DDR_THUMB2_CODE_ADR,
                                        g_rtos.dyn_args[0], g_rtos.dyn_args[1],
                                        g_rtos.dyn_args[2], g_rtos.dyn_args[3],
                                        0xF800U, 100000000ULL, &r0_out, &cyc);
    uint32_t bad = container_verify_canaries();
    g_telem->canary_corrupt_bytes += bad;
    con_puts("[DYN THUMB2] cause="); con_put_u64(cause);
    con_puts(" r0=0x"); con_put_hex((uint32_t)r0_out, 8);
    con_puts(" cyc="); con_put_u64(cyc);
    con_puts(" canary_corrupt="); con_put_u64(bad);
    con_puts("\n");
    // Restore 3D WebAssembly demo code & geometry tables so FreeRTOS live cube resumes cleanly
    chimera_stage_payloads();
}

// ============================================================================
// 7. Task 2 (FreeRTOS Priority 1 — 64 KiB DDR3 Compute & Benchmark Worker)
// ============================================================================
void task2_compute_entry(void *arg) {
    (void)arg;
    // Boot verification benchmarks: Disaggregated VPU/FPU 10/10 + 3D Wasm + VPU + Thumb-2 Multi-ISA
    int vpu_aud_ok = run_vpu_audit_selftest(1);
    con_puts(vpu_aud_ok ? "[BOOT] VPU_FPU_DISAGG_AUDIT_10_10 PASS\n" : "[BOOT] VPU_FPU_DISAGG_AUDIT_10_10 FAIL\n");
    run_3d_benchmark();
    run_vpu_benchmark();
    run_thumb2_benchmark();
    g_rtos.boot_bench_done = 1U;
    con_puts("[READY] RTOS_LIVE_DEMO_RUNNING\n");

    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    while (1) {
        if (g_rtos.ul_active) {
            rtos_yield();
            continue;
        }
        if (g_rtos.req_recover) {
            g_rtos.req_recover = 0U;
            g_rtos.crash_screen = CRASH_NONE;
            container_init_canaries();
            con_puts("[RECOVER] FreeRTOS supervisor restored canaries\n");
        }
        if (g_rtos.req_pack_swap != 0U) {
            uint32_t wp = g_rtos.req_pack_swap;
            g_rtos.req_pack_swap = 0U;
            uint32_t flt = 0, st = 0;
            int rc = (wp == 2U) ? chimera_load_thumb2_pack(0, &flt, &st)
                                : chimera_load_pack(0, &flt, &st);
            uint64_t cl = csr_read(0x7CB);
            con_puts("[PACK_SWAP] active="); con_puts(wp == 2U ? "thumb2" : "wasm");
            con_puts(" state="); con_put_u64(st);
            con_puts(" hash=0x"); con_put_hex(cl >> 32, 8);
            con_puts((rc == 0 && st == 3U) ? " PASS\n" : " FAIL\n");
        }
        if (g_rtos.req_cmbench != 0U) {
            uint32_t m = g_rtos.req_cmbench;
            g_rtos.req_cmbench = 0U;
            extern void run_cmbench_suite_ex(int skip_wasm3);
            run_cmbench_suite_ex(m == 2U ? 1 : 0);
            chimera_stage_payloads();
            continue;
        }
        if (g_rtos.req_cachebench != 0U) {
            g_rtos.req_cachebench = 0U;
            run_cachebench_suite();
            continue;
        }
        if (g_rtos.req_rtbench != 0U) {
            g_rtos.req_rtbench = 0U;
            run_rtbench_suite();
            continue;
        }
        if (g_rtos.req_mmubench != 0U) {
            g_rtos.req_mmubench = 0U;
            run_mmubench_suite();
            continue;
        }
        if (g_rtos.req_vputest != 0U || g_rtos.req_fputest != 0U) {
            g_rtos.req_vputest = 0U;
            g_rtos.req_fputest = 0U;
            run_vpu_audit_selftest(1);
            continue;
        }
        if (g_rtos.req_gbabench != 0U) {
            g_rtos.req_gbabench = 0U;
            run_gbabench_suite();
            chimera_stage_payloads();
            continue;
        }
        if (g_rtos.req_showdown != 0U) {
            uint32_t w = g_rtos.req_showdown;
            g_rtos.req_showdown = 0U;
            run_showdown_v4(w == 0xFFU ? 0U : w);
            continue;
        }
        if (g_rtos.req_l0bench != 0U) {
            g_rtos.req_l0bench = 0U;
            run_l0_benchmark();
            continue;
        }
        if (g_rtos.req_vpubench != 0U) {
            g_rtos.req_vpubench = 0U;
            run_vpu_benchmark();
            continue;
        }
        if (g_rtos.req_thumb2bench != 0U) {
            g_rtos.req_thumb2bench = 0U;
            run_thumb2_benchmark();
            continue;
        }
        if (g_rtos.req_wasm3bench != 0U) {
            g_rtos.req_wasm3bench = 0U;
            uint32_t px = 0, crc = 0, hp = 0;
            uint64_t cmp = 0, ex = 0;
            int rc = wasm3_run_3d(24U, 18U, 0U, 0U, &px, &crc, &cmp, &ex, &hp);
            con_puts("[WASM3BENCH 3D] rc="); con_put_u64((uint64_t)(rc == 0 ? 0 : 99));
            con_puts(" px="); con_put_u64(px);
            con_puts(" compile_cyc="); con_put_u64(cmp);
            con_puts(" exec_cyc="); con_put_u64(ex);
            con_puts(" heap="); con_put_u64(hp);
            con_puts(" crc=0x"); con_put_hex(crc, 8);
            con_puts((rc == 0 && crc == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");
            continue;
        }
        if (g_rtos.req_run_wasm != 0U) {
            uint32_t m = g_rtos.req_run_wasm;
            g_rtos.req_run_wasm = 0U;
            exec_dynamic_wasm(m);
            continue;
        }
        if (g_rtos.req_run_thumb2 != 0U) {
            g_rtos.req_run_thumb2 = 0U;
            exec_dynamic_thumb2();
            continue;
        }
        if (g_rtos.pending_attack != ATK_NONE) {
            uint32_t atk = g_rtos.pending_attack;
            g_rtos.pending_attack = ATK_NONE;
            run_showdown_v4(atk);
            continue;
        }
        if (g_rtos.req_bench) {
            g_rtos.req_bench = 0U;
            run_3d_benchmark();
            continue;
        }
        if (g_rtos.active_pack == PACK_THUMB2) {
            rtos_yield();
            continue;
        }

        // Idle live 3D rotating render on fixed ST7735S LCD!
        g_rtos.angle_y = (g_rtos.angle_y + 5U) & 255U;
        g_rtos.angle_x = (g_rtos.angle_x + 3U) & 255U;
        uint32_t mode  = g_rtos.mode;
        uint32_t scene = g_rtos.scene;
        uint32_t sc_id = (scene == SCENE_WIRE) ? 0U : scene;
        uint32_t style = (scene == SCENE_WIRE) ? 1U : 0U;

        uint64_t cyc = 0, px = 0;
        if (mode == MODE_WASM_HW) {
            chimera_run_wasm_3d(g_rtos.angle_y, g_rtos.angle_x, sc_id, style, &px, &cyc);
        } else if (mode == MODE_NATIVE) {
            uint64_t c0 = csr_read(mcycle);
            px  = render_3d_native(arena, g_rtos.angle_y, g_rtos.angle_x, sc_id, style);
            cyc = csr_read(mcycle) - c0;
        } else if (mode == MODE_WASM3) {
            uint32_t px32 = 0, crc32 = 0; uint64_t cmp = 0;
            wasm3_run_3d(g_rtos.angle_y, g_rtos.angle_x, sc_id, style, &px32, &crc32, &cmp, &cyc, NULL);
            px = px32;
        } else {
            uint64_t c0 = csr_read(mcycle);
            px  = render_3d_sw_wasm(arena, (const uint8_t *)(uintptr_t)DDR_WASM_SLOT_3D,
                                    WASM_3D_CODE_LEN, g_rtos.angle_y, g_rtos.angle_x, sc_id, style);
            cyc = csr_read(mcycle) - c0;
        }

        g_rtos.last_frame_cyc     = cyc;
        g_rtos.cur_fps            = cyc ? (uint32_t)(SYS_CLK_HZ / cyc) : 0U;
        g_telem->frames_rendered += 1ULL;
        g_telem->last_frame_pixels = px;

        if (g_rtos.ul_active || g_rtos.req_cmbench || g_rtos.req_cachebench ||
            g_rtos.req_rtbench || g_rtos.req_mmubench || g_rtos.req_gbabench ||
            g_rtos.req_showdown || g_rtos.req_l0bench || g_rtos.req_vpubench ||
            g_rtos.req_vputest || g_rtos.req_fputest || g_rtos.req_thumb2bench ||
            g_rtos.req_bench || g_rtos.pending_attack != ATK_NONE) {
            continue;
        }

        uint64_t fb = g_rtos.active_fb ? DDR_FB1_BASE : DDR_FB0_BASE;
        g_rtos.active_fb ^= 1U;
        uint32_t jit_us = (uint32_t)(g_telem->isr_jitter_max_cyc / (SYS_CLK_HZ / 1000000ULL));
        st7735s_present_frame(fb, DDR_WASM_ARENA, mode, scene,
                              g_rtos.cur_fps, jit_us, (uint32_t)g_telem->traps_contained);
    }
}

// ============================================================================
// 8. Boot Sequence Entry (`rtos_main`)
// ============================================================================
void rtos_main(void) {
    while ((GPIO_BTN_STATUS & (1ULL << 2)) == 0ULL) {}

    g_telem->magic                = 0x54433133384B5634ULL; // "TC138KV4"
    g_telem->tick_count           = 0ULL;
    g_telem->ctx_switches         = 0ULL;
    g_telem->isr_jitter_min_cyc   = 0xFFFFFFFFFFFFFFFFULL;
    g_telem->isr_jitter_max_cyc   = 0ULL;
    g_telem->isr_jitter_sum_cyc   = 0ULL;
    g_telem->isr_jitter_samples   = 0ULL;
    g_telem->guest_preemptions    = 0ULL;
    g_telem->frames_rendered      = 0ULL;
    g_telem->traps_contained      = 0ULL;
    g_telem->canary_corrupt_bytes = 0ULL;
    g_telem->native_breach_count  = 0ULL;
    g_telem->native_breach_bytes  = 0ULL;
    g_telem->sw_container_crashes = 0ULL;
    g_telem->sw_wdt_kills         = 0ULL;
    g_telem->last_sw_hang_ms      = 0ULL;

    g_rtos.mode        = MODE_WASM_HW;
    g_rtos.scene       = SCENE_CUBE;
    g_rtos.active_pack = PACK_WASM;
    g_rtos.angle_y     = 24U;
    g_rtos.angle_x     = 18U;
    g_rtos.cur_fps     = 30U;

    uint64_t misa = csr_read(misa);
    uint64_t exp_misa = (SOC_MEM_CFG & 1ULL) ? 0x8000000000141127ULL : 0x8000000000001127ULL;
    con_puts("\n====================================================================\n");
    con_puts(" TANG CONSOLE 138K W1.5-v5.5 A0: CHIMERA-MCU RV64IMACBFSU + DISAGG VPU/FPU\n");
    con_puts("====================================================================\n");
    con_puts("[BOOT] BOARD_ID=0x"); con_put_hex(GPIO_BOARD_ID, 16);
    con_puts(" MISA=0x"); con_put_hex(misa, 16);
    con_puts((misa == exp_misa) ? " RV64IMACBF_HONEST_MISA=PASS\n" : " RV64IMACBF_HONEST_MISA=FAIL\n");

    int p6_ok = run_pipeline_stb_selftest();
    g_telem->pipe6_stb_ok = (uint64_t)p6_ok;
    con_puts(p6_ok ? "[BOOT] PIPE6_STB15_SELFTEST PASS\n" : "[BOOT] PIPE6_STB15_SELFTEST FAIL\n");

    int l2_coh_ok = 0, contig_ok = 0;
    int ddr3_ok   = run_ddr3_l2_selftest(&l2_coh_ok, &contig_ok);
    g_telem->ddr3_memtest_ok   = (uint64_t)ddr3_ok;
    g_telem->ddr3_contig_1m_ok = (uint64_t)contig_ok;
    g_telem->l2_coherence_ok   = (uint64_t)l2_coh_ok;

    int zz_ok = 0;
    int a_ok  = run_rv64a_zabha_zacas_selftest(&zz_ok);
    g_telem->rv64a_atomic_ok = (uint64_t)a_ok;
    g_telem->zabha_zacas_ok  = (uint64_t)zz_ok;
    con_puts(a_ok  ? "[BOOT] RV64A_ATOMICS PASS\n" : "[BOOT] RV64A_ATOMICS FAIL\n");
    con_puts(zz_ok ? "[BOOT] ZABHA_ZACAS_ATOMICS PASS\n" : "[BOOT] ZABHA_ZACAS_ATOMICS FAIL\n");

    int unal_ok = run_unaligned_mem_selftest();
    g_telem->unaligned_ok = (uint64_t)unal_ok;
    con_puts(unal_ok ? "[BOOT] HW_UNALIGNED_MEM PASS\n" : "[BOOT] HW_UNALIGNED_MEM FAIL\n");

    int fp64_ok = 0;
    int rvv_ok  = run_rvv_selftest(&fp64_ok);
    g_telem->rvv_selftest_ok = (uint64_t)rvv_ok;
    con_puts("[BOOT] RVV128_VPU_SELFTEST fp64_trap="); con_put_u64((uint64_t)fp64_ok);
    con_puts(rvv_ok ? " PASS\n" : " FAIL\n");

    container_init_canaries();
    chimera_stage_payloads();

    uint32_t jedec = 0, flen = 0, fcrc = 0;
    int fst = spi_flash_check_and_load(&jedec, &flen, &fcrc);
    g_telem->flash_boot_status = (uint64_t)(fst >= 0 ? fst : 2);
    g_telem->flash_jedec_id    = jedec;
    con_puts("[BOOT] SPI_FLASH JEDEC=0x"); con_put_hex(jedec, 6);
    if (fst == 1) {
        con_puts(" BOOT=FLASH_VERIFIED len="); con_put_u64(flen);
        con_puts(" crc=0x"); con_put_hex(fcrc, 8); con_puts("\n");
    } else {
        con_puts(" BOOT=BRAM_FALLBACK\n");
    }

    uint32_t bad_flt = 0, bad_st = 0;
    int bad_rc = chimera_load_pack(1, &bad_flt, &bad_st);
    int r16_ok = (bad_rc < 0) && (bad_flt == 17U) && (bad_st == 0U);
    g_telem->r16_tamper_rejected = (uint64_t)r16_ok;
    con_puts("[BOOT] R16_TAMPER_CTRL fault="); con_put_u64(bad_flt);
    con_puts(" state="); con_put_u64(bad_st);
    con_puts(r16_ok ? " PASS\n" : " FAIL\n");

    uint32_t ok_flt = 0, ok_st = 0;
    int ok_rc = chimera_load_pack(0, &ok_flt, &ok_st);
    uint64_t crc_live = csr_read(0x7CB);
    con_puts("[BOOT] CHIMERA_PACK_ACTIVE state="); con_put_u64(ok_st);
    con_puts(" hash=0x"); con_put_hex(crc_live >> 32, 8);
    con_puts((ok_rc == 0) ? " PASS\n" : " FAIL\n");

    // Initialize fixed ST7735S PMOD0 LCD (default col_off=2, row_off=1, safe x>=4!)
    st7735s_init(0U, 0U);
    con_puts("[BOOT] ST7735S_LCD_INIT OK (128x160 RGB565, col_off=2 row_off=1)\n");

    // Start unmodified upstream FreeRTOS-Kernel preemptive scheduler!
    rtos_init_scheduler();
}
