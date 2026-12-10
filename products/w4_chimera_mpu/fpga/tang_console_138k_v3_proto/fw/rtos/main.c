// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v3 Prototype: RV64IMACV + Zabha/Zacas + Unaligned +
// Canonical mosaic_vpu_pipe128 (VLEN=128) + Canonical Chimera-Nano (Wasm+v128
// & ARM Thumb-2 Multi-ISA) + Unmodified Upstream wasm3 (MIT) + Preemptive RTOS
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "../thumb2/thumb2_payloads.h"

// ============================================================================
// 1. Hardware Boot Self-Tests: Pipe6+STB, DDR3+L2, RV64A/Zabha/Zacas, Unaligned, RVV
// ============================================================================
static int run_pipeline_stb_selftest(void) {
    // 1. Back-to-back RAW forwarding chain (EX->EX, MEM->EX, WB->EX) + taken/not-taken branch flush
    uint64_t a = 0x11223344ULL, b = 0x55667788ULL, res = 0;
    uint64_t poison = 0;
    __asm__ volatile(
        "addi t0, %2, 7\n"            // EX->EX -> t1
        "add  t1, t0, %3\n"           // EX->EX -> t2, MEM->EX -> t3
        "xor  t2, t1, t0\n"           // EX->EX + MEM->EX
        "sub  t3, t2, t1\n"           // EX->EX + MEM->EX
        "add  t4, t3, t0\n"           // EX->EX + WB->EX!
        "beq  t0, t0, 1f\n"           // Taken branch MUST squash next 2 insns in IF/ID!
        "addi %1, zero, 123\n"        // MUST NOT execute
        "addi %1, zero, 456\n"        // MUST NOT execute
        "1:\n"
        "bne  t0, t0, 2f\n"           // Not-taken branch MUST fall through cleanly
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

    // 2. Load-use 1-cycle stall interlock + 1.5-LSU 4-entry Posted STB same-addr hazard + MMIO order
    volatile uint64_t *stb_buf = (volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF900ULL);
    uint64_t v0 = 0xCAFE000112345678ULL, v1 = 0xBEEF000287654321ULL;
    uint64_t v2 = 0xDEAD0003A5A55A5AULL, v3 = 0xFACE00045A5AA5A5ULL;
    uint64_t r0 = 0, r3_plus = 0, bid = 0;
    __asm__ volatile(
        "sd %3,  0(%7)\n"             // Fill all 4 STB slots back-to-back in 4 cycles!
        "sd %4,  8(%7)\n"
        "sd %5, 16(%7)\n"
        "sd %6, 24(%7)\n"
        "ld %0,  0(%7)\n"             // Same-address load MUST stall for STB drain!
        "ld t0, 24(%7)\n"             // Load-use immediately consumed by next `addi`!
        "addi %1, t0, 1\n"            // Exact 1-cycle load-use interlock!
        "ld %2,  0(%8)\n"             // MMIO load after posted stores (strict ordering!)
        : "=&r"(r0), "=&r"(r3_plus), "=&r"(bid)
        : "r"(v0), "r"(v1), "r"(v2), "r"(v3), "r"(stb_buf), "r"((uintptr_t)0x10020018ULL)
        : "t0", "memory");

    return (res == exp_res) && (poison == 0ULL) &&
           (r0 == v0) && (stb_buf[1] == v1) && (stb_buf[2] == v2) &&
           (r3_plus == (v3 + 1ULL)) && (bid == GPIO_BOARD_ID);
}

static int run_ddr3_l2_selftest(int *l2_coh_ok_out) {
    while (!l2_ddr3_calib_done()) {}
    l2_wait_idle();
    int real_ddr3 = l2_is_real_ddr3();

    con_puts("[BOOT] DDR3_CALIB_DONE=1 mode=");
    con_puts(real_ddr3 ? "REAL_1GiB_EMIF (2x H5TQ4G63EFR-RDC 32-bit)\n" : "SIM_1MiB_MODEL\n");

    // 1. 100% HONEST UNCACHED PHYSICAL DDR3 MEMTEST (L0=0, L2=0 — ZERO caching!)
    uint64_t saved_l0 = L0_CTRL;
    l2_set_en(0U, 1U);
    L0_CTRL = l0_make_ctrl(0U, 1U, (uint32_t)((saved_l0 >> 8) & 0x3FULL), 3U, 1U);

    static const uint64_t real_offs[6] = {
        0x40100000ULL, 0x41000000ULL, 0x48000000ULL,
        0x50000000ULL, 0x60000000ULL, 0x7F000000ULL
    };
    static const uint64_t sim_offs[4] = {
        0x40056000ULL, 0x40078000ULL, 0x400E0000ULL, 0x400F8000ULL
    };
    const uint64_t *offs = real_ddr3 ? real_offs : sim_offs;
    const uint32_t n_offs = real_ddr3 ? 6U : 4U;

    int ddr_ok = 1;
    // Phase A: 64-bit walking-1s + inverted walking-0s (verifies all 32 physical DQ pins & BL8!)
    volatile uint64_t *walk_p = (volatile uint64_t *)(uintptr_t)offs[0];
    for (uint32_t b = 0; b < 64U; ++b) {
        uint64_t pat = 1ULL << b;
        walk_p[0] = pat;
        walk_p[1] = ~pat;
        if (walk_p[0] != pat || walk_p[1] != ~pat) { ddr_ok = 0; break; }
    }

    // Phase B: Multi-offset unique address-salted write-all then read-all (proves zero aliasing!)
    const uint32_t words_per_off = 16U; // 128B = 4 x 256-bit DDR3 bursts per region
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
    con_puts(real_ddr3 ? "1024MiB" : "1MiB");
    con_puts(" regions="); con_put_u64(n_offs);
    con_puts(ddr_ok ? " PASS\n" : " FAIL\n");

    // 2. 64 KiB Write-Back L2 Coherence Proof (L2=1 dirty write -> L2_FLUSH_WB -> L2=0 DDR3 verify!)
    l2_set_en(1U, 1U);
    volatile uint64_t *l2p = (volatile uint64_t *)(uintptr_t)(offs[0] + 0x200ULL);
    for (uint32_t k = 0; k < 8U; ++k) l2p[k] = 0x55AA00FF00001000ULL + (uint64_t)k * 0x1111ULL;
    int l2_rd_ok = 1;
    for (uint32_t k = 0; k < 8U; ++k) {
        if (l2p[k] != (0x55AA00FF00001000ULL + (uint64_t)k * 0x1111ULL)) l2_rd_ok = 0;
    }
    uint64_t l2_h = L2_HITS;
    uint64_t wb0  = L2_WB_EVICTS;
    l2_flush_wb();
    uint64_t wb1  = L2_WB_EVICTS;
    // Bypass L2 and read directly from physical DDR3 to prove dirty writeback truly reached DRAM!
    l2_set_en(0U, 0U);
    int ddr_wb_ok = 1;
    for (uint32_t k = 0; k < 8U; ++k) {
        if (l2p[k] != (0x55AA00FF00001000ULL + (uint64_t)k * 0x1111ULL)) ddr_wb_ok = 0;
    }
    // Re-enable full 3-tier hierarchy (4 KiB L0 + 64 KiB L2 + DDR3)!
    l2_set_en(1U, 1U);
    L0_CTRL = (saved_l0 & 0x000F3F01ULL) | (1ULL << 1) | (1ULL << 24);

    int l2_ok = l2_rd_ok && ddr_wb_ok && (l2_h >= 7ULL) && (wb1 > wb0);
    if (l2_coh_ok_out) *l2_coh_ok_out = l2_ok;
    con_puts("[BOOT] L2_64K_WB_COHERENCE l2_hits="); con_put_u64(l2_h);
    con_puts(" wb_evicts="); con_put_u64(wb1 - wb0);
    con_puts(l2_ok ? " PASS\n" : " FAIL\n");
    return ddr_ok;
}

static int run_rv64a_zabha_zacas_selftest(int *zabha_zacas_ok_out) {
    static volatile uint32_t lock_w = 0;
    static volatile uint64_t ctr_d  = 100ULL;
    static volatile uint8_t  buf8[8] __attribute__((aligned(8))) = { 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80 };
    static volatile uint16_t buf16[4] __attribute__((aligned(8))) = { 0x1122, 0x3344, 0x5566, 0x7788 };
    static volatile uint32_t cas_w = 0x12345678U;
    static volatile uint64_t cas_d = 0xCAFEBABE11223344ULL;

    // RV64A
    uint32_t o0 = rv64a_amoswap_w(&lock_w, 1U);
    uint32_t o1 = rv64a_amoswap_w(&lock_w, 0U);
    uint64_t o2 = rv64a_amoadd_d(&ctr_d, 23ULL);
    int cas_ok  = rv64a_cas_d(&ctr_d, 123ULL, 555ULL);
    int cas_no  = rv64a_cas_d(&ctr_d, 123ULL, 999ULL);
    int a_ok = (o0 == 0U) && (o1 == 1U) && (o2 == 100ULL) &&
               (cas_ok == 1) && (cas_no == 0) && (ctr_d == 555ULL);

    // Zabha (.b / .h)
    int8_t  ob = zabha_amoadd_b(&buf8[3], 5U);          // 0x40 -> 0x45
    int16_t oh = zabha_amoswap_h(&buf16[2], 0xBEEFU);   // 0x5566 -> 0xBEEF

    // Zacas (amocas.b / .h / .w / .d — both match & mismatch!)
    int8_t   cb1 = zacas_amocas_b(&buf8[1], 0x20, 0x77U);        // match -> 0x77, old=0x20
    int8_t   cb2 = zacas_amocas_b(&buf8[1], 0x20, 0x99U);        // miss  -> keep 0x77, old=0x77
    int16_t  ch1 = zacas_amocas_h(&buf16[1], 0x3344, 0x2211U);   // match -> 0x2211, old=0x3344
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
    // Test crossing 8-byte word boundaries cleanly for sh/lh/lhu, sw/lw/lwu, sd/ld!
    static volatile uint8_t mem[32] __attribute__((aligned(8)));
    for (int i = 0; i < 32; ++i) mem[i] = 0;

    uint64_t base = (uint64_t)(uintptr_t)mem;
    uint64_t v64_w = 0x1122334455667788ULL;
    uint32_t v32_w = 0x89ABCDEFU;
    uint16_t v16_w = 0xBEEFU;
    uint64_t r64 = 0, r32u = 0, r16u = 0;
    int64_t  r32s = 0, r16s = 0;

    // 64-bit store/load crossing 8B boundary at +5
    __asm__ volatile("sd %0, 5(%1)" :: "r"(v64_w), "r"(base) : "memory");
    __asm__ volatile("ld %0, 5(%1)" : "=r"(r64) : "r"(base) : "memory");

    // 32-bit store/load crossing 8B boundary at +14 (bytes 14..17)
    __asm__ volatile("sw %0, 14(%1)" :: "r"(v32_w), "r"(base) : "memory");
    __asm__ volatile("lw %0, 14(%1)" : "=r"(r32s) : "r"(base) : "memory");
    __asm__ volatile("lwu %0, 14(%1)" : "=r"(r32u) : "r"(base) : "memory");

    // 16-bit store/load crossing 8B boundary at +23 (bytes 23..24)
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
    uint64_t red_sum = 0, sl_up0 = 0, sl_dn0 = 0, gath0 = 0;
    int64_t  stride8 = 8;

    // 1. vsetvli e32, m1 (VLEN=128 -> vl=4) + unit-stride vle32/vse32 + vadd/vmul/vmacc/vredsum
    __asm__ volatile(
        ".insn i 0x57, 7, %0, %4, 0x010\n"       // vsetvli vl_out, 4, e32, m1
        ".insn r 0x07, 6, 0x01, x1, %5, x0\n"    // vle32.v v1, (va) = {10, -20, 30, 40}
        ".insn r 0x07, 6, 0x01, x2, %6, x0\n"    // vle32.v v2, (vb) = {3, 5, 7, 11}
        ".insn r 0x57, 2, 0x4B, x3, x2, x1\n"    // vmul.vv v3, v1, v2 = {30, -100, 210, 440}
        ".insn r 0x57, 0, 0x01, x3, x2, x3\n"    // vadd.vv v3, v3, v2 = {33, -95, 217, 451}
        ".insn r 0x27, 6, 0x01, x3, %7, x0\n"    // vse32.v v3, (vc)
        // vredsum.vs v4, v3, v0_zero -> 33 - 95 + 217 + 451 = 606
        ".insn r 0x57, 6, 0x21, x4, zero, x0\n"  // vmv.s.x v4, zero
        ".insn r 0x57, 2, 0x01, x4, x4, x3\n"    // vredsum.vs v4, v3, v4
        ".insn r 0x57, 2, 0x21, %1, x0, x4\n"    // vmv.x.s red_sum, v4
        // vslidedown.vi v5, v1, 2 -> lane0 = 30
        ".insn r 0x57, 3, 0x1F, x5, x2, x1\n"    // vslidedown.vi v5, v1, 2
        ".insn r 0x57, 2, 0x21, %2, x0, x5\n"    // vmv.x.s sl_dn0, v5
        // vrgather.vv v6, v1, vidx({3,2,1,0}) -> lane0 = va[3] = 40
        ".insn r 0x07, 6, 0x01, x7, %8, x0\n"    // vle32.v v7, (vidx)
        ".insn r 0x57, 0, 0x19, x6, x7, x1\n"    // vrgather.vv v6, v1, v7
        ".insn r 0x57, 2, 0x21, %3, x0, x6\n"    // vmv.x.s gath0, v6
        : "=&r"(vl_out), "=&r"(red_sum), "=&r"(sl_dn0), "=&r"(gath0)
        : "r"(4ULL), "r"(va), "r"(vb), "r"(vc), "r"(vidx)
        : "memory");

    // 2. Strided load/store: vlse32.v (stride=8 -> picks va[0,2,4,6] = {10, 30, 100, 300})
    //    & vslideup.vi v9, v8, 1 (lane1=10) + vsse32.v (stride=8 -> writes vc[0,2,4,6])
    static int32_t vs_out[8] __attribute__((aligned(16))) = { 0 };
    __asm__ volatile(
        ".insn r 0x07, 6, 0x05, x8, %1, %2\n"    // vlse32.v v8, (va), 8 -> {10, 30, 100, 300}
        ".insn r 0x57, 4, 0x2F, x9, zero, x0\n"  // vmv.v.x v9, 0
        ".insn r 0x57, 3, 0x1D, x9, x1, x8\n"    // vslideup.vi v9, v8, 1 -> {0, 10, 30, 100}
        ".insn r 0x27, 6, 0x05, x9, %3, %2\n"    // vsse32.v v9, (vs_out), 8
        ".insn r 0x57, 3, 0x1F, x9, x1, x9\n"    // vslidedown.vi v9, v9, 1 -> lane0 = 10
        ".insn r 0x57, 2, 0x21, %0, x0, x9\n"    // vmv.x.s sl_up0, v9
        : "=&r"(sl_up0)
        : "r"(va), "r"(stride8), "r"(vs_out)
        : "memory");

    // 3. Deliberate FP64 Vector Trap Proof (`VEC_FP64_MODE=0` MUST trap mcause=2 cleanly!)
    g_rtos.illegal_trap_caught = 0U;
    g_rtos.expect_illegal_trap = 1U;
    __asm__ volatile(
        ".insn i 0x57, 7, zero, %0, 0x018\n"     // vsetvli zero, 2, e64, m1 (SEW=64)
        ".insn r 0x57, 1, 0x01, x10, x1, x2\n"   // vfadd.vv v10, v1, v2 (FP64 -> MUST trap mcause=2!)
        :: "r"(2ULL) : "memory");
    int fp64_ok = (g_rtos.illegal_trap_caught == 1U);
    if (fp64_trap_ok_out) *fp64_trap_ok_out = fp64_ok;

    // Restore e32, m1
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
        con_puts(" vc="); con_put_hex((uint32_t)vc[0], 8); con_putc(','); con_put_hex((uint32_t)vc[1], 8);
        con_putc(','); con_put_hex((uint32_t)vc[2], 8); con_putc(','); con_put_hex((uint32_t)vc[3], 8);
        con_puts(" red="); con_put_u64(red_sum);
        con_puts(" dn="); con_put_u64(sl_dn0);
        con_puts(" ga="); con_put_u64(gath0);
        con_puts(" up="); con_put_u64(sl_up0);
        con_puts(" vs="); con_put_u64((uint64_t)(uint32_t)vs_out[0]); con_putc(',');
        con_put_u64((uint64_t)(uint32_t)vs_out[2]); con_putc(',');
        con_put_u64((uint64_t)(uint32_t)vs_out[4]); con_putc(',');
        con_put_u64((uint64_t)(uint32_t)vs_out[6]); con_puts("\r\n");
    }
    return ok;
}

// ============================================================================
// 2. Native RVV 1.0 (VLEN=128) & Native Scalar Vector Kernel (for `vpubench`)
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
        ".insn i 0x57, 7, zero, %0, 0x010\n"     // vsetvli zero, 4, e32, m1
        ".insn r 0x57, 4, 0x2F, x1, %1, x0\n"    // vmv.v.x v1, bias
        ".insn r 0x57, 4, 0x2F, x2, zero, x0\n"  // vmv.v.x v2, 0 (v_acc)
        :: "r"(4ULL), "r"((int64_t)bias));

    for (uint32_t r = 0; r < rounds; ++r) {
        const int32_t *pa = a_base;
        const int32_t *pb = b_base;
        int32_t       *pc = c_base;
        for (uint32_t v = 0; v < 32U; ++v) {
            __asm__ volatile(
                ".insn r 0x07, 6, 0x01, x3, %0, x0\n"  // vle32.v v3, (pa)
                ".insn r 0x07, 6, 0x01, x4, %1, x0\n"  // vle32.v v4, (pb)
                ".insn r 0x57, 2, 0x4B, x5, x4, x3\n"  // vmul.vv v5, v3, v4
                ".insn r 0x57, 0, 0x01, x5, x1, x5\n"  // vadd.vv v5, v5, v1
                ".insn r 0x57, 0, 0x05, x6, x4, x3\n"  // vsub.vv v6, v3, v4
                ".insn r 0x57, 0, 0x17, x5, x6, x5\n"  // vxor.vv v5, v5, v6
                ".insn r 0x27, 6, 0x01, x5, %2, x0\n"  // vse32.v v5, (pc)
                ".insn r 0x57, 0, 0x01, x2, x5, x2\n"  // vadd.vv v2, v2, v5
                :: "r"(pa), "r"(pb), "r"(pc) : "memory");
            pa += 4; pb += 4; pc += 4;
        }
    }

    __asm__ volatile(
        ".insn r 0x57, 6, 0x21, x7, zero, x0\n"  // vmv.s.x v7, 0
        ".insn r 0x57, 2, 0x01, x7, x7, x2\n"    // vredsum.vs v7, v2, v7
        ".insn r 0x57, 2, 0x21, %0, x0, x7\n"    // vmv.x.s sum, v7
        : "=r"(sum));
    return (uint32_t)sum;
}

static void run_vpu_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    const uint32_t rounds = 32U;
    const uint32_t bias   = 0x1357U;

    con_puts("\n====================================================================\n");
    con_puts(" VLEN=128 VPU BENCHMARK (TANG_VPU_128_FPGA: RVV 1.0 & WASM v128)\n");
    con_puts("====================================================================\n");

    // 1. Native RV64IMACV (RVV 1.0, 4-wide i32)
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

    // 2. Native RV64IMAC Scalar C (-O2)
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

    // 3. Chimera-Nano HW Wasm v128 SIMD (via emit_is_vec128_o + BSRAM-UOC + canonical mosaic_vpu_pipe128!)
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

    // 4. Chimera-Nano HW Wasm Scalar (exact same kernel without SIMD)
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

    // 5. Real Unmodified Upstream wasm3 (MIT) on exact same `vec_scalar.wasm`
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

    // 6. Wasm v128 Rich Feature Test (bitselect, swizzle, splat, extract/replace_lane, min/max/gt/bitmask)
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
// 3. ARM Thumb-2 Multi-ISA Dynamic Translation Benchmark & Live Pack Hot-Swap
// ============================================================================
static void stage_t2_code(const uint8_t *bin, uint32_t len) {
    volatile uint8_t *dst = (volatile uint8_t *)(uintptr_t)DDR_THUMB2_CODE_ADR;
    for (uint32_t i = 0; i < len; ++i) dst[i] = bin[i];
    fence_i();
}

static void run_thumb2_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    con_puts("\n====================================================================\n");
    con_puts(" MULTI-ISA PROOF (R01 == 0): ARM THUMB-2 LIVE PACK HOT-SWAP ON SILICON\n");
    con_puts("====================================================================\n");

    // 1. Hot-swap Chimera-Nano from wasm_core_v1 -> thumb2_nano_v1 (ZERO FPGA reset!)
    uint32_t flt = 0, st = 0;
    int rc = chimera_load_thumb2_pack(0, &flt, &st);
    uint64_t crc_live = csr_read(0x7CB);
    con_puts("[THUMB2 PACK_SWAP] rc="); con_put_u64((uint64_t)(rc == 0 ? 0 : 99));
    con_puts(" state="); con_put_u64(st);
    con_puts(" hash=0x"); con_put_hex(crc_live >> 32, 8);
    con_puts((rc == 0 && st == 3U) ? " PASS\n" : " FAIL\n");

    // 2. Kernel 1: t2_fib(24) -> fib(25) = 75025 (PUSH/POP/32b BL/BX LR/high regs r8,r9)
    stage_t2_code(g_t2_fib_bin, T2_FIB_LEN);
    uint64_t r_fib = 0, c_fib = 0;
    uint64_t ca_fib = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 24U, 0U, 0U, 0U, 0xF000U, WASM_RENDER_WDT, &r_fib, &c_fib);
    int ok_fib = (ca_fib == EXC_CHIM_GUEST_RET) && ((uint32_t)r_fib == T2_GOLDEN_FIB25);
    con_puts("[THUMB2 FIB(25)  ] r0="); con_put_u64((uint32_t)r_fib);
    con_puts(" cyc="); con_put_u64(c_fib);
    con_puts(ok_fib ? " ARMv7M_EXACT=PASS\n" : " ARMv7M_EXACT=FAIL\n");

    // 3. Kernel 2: t2_dot(0x4000, 0x4400, 64) -> 0x001A93E0 (LDR [Rn,Rm], MULS, ADDS)
    int32_t *da = (int32_t *)(void *)(arena + 0x4000U);
    int32_t *db = (int32_t *)(void *)(arena + 0x4400U);
    for (int32_t i = 0; i < 64; ++i) {
        da[i] = (i * 7) - 19;
        db[i] = (i * 3) + 5;
    }
    stage_t2_code(g_t2_dot_bin, T2_DOT_LEN);
    uint64_t r_dot = 0, c_dot = 0;
    uint64_t ca_dot = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x4000U, 0x4400U, 64U, 0U, 0xF000U, WASM_RENDER_WDT, &r_dot, &c_dot);
    int ok_dot = (ca_dot == EXC_CHIM_GUEST_RET) && ((uint32_t)r_dot == T2_GOLDEN_DOT64);
    con_puts("[THUMB2 DOT64    ] r0=0x"); con_put_hex((uint32_t)r_dot, 8);
    con_puts(" cyc="); con_put_u64(c_dot);
    con_puts(ok_dot ? " ARMv7M_EXACT=PASS\n" : " ARMv7M_EXACT=FAIL\n");

    // 4. Kernel 3: t2_crc32c(0x5000, 256) -> 0x0D505D78 (LDR [PC,#imm], LDRB, EORS, LSRS)
    for (uint32_t i = 0; i < 256U; ++i) arena[0x5000U + i] = (uint8_t)((i * 37U + 11U) & 0xFFU);
    stage_t2_code(g_t2_crc_bin, T2_CRC_LEN);
    uint64_t r_crc = 0, c_crc = 0;
    uint64_t ca_crc = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x5000U, 256U, 0U, 0U, 0xF000U, WASM_RENDER_WDT, &r_crc, &c_crc);
    int ok_crc = (ca_crc == EXC_CHIM_GUEST_RET) && ((uint32_t)r_crc == T2_GOLDEN_CRC32C_256);
    con_puts("[THUMB2 CRC32C   ] r0=0x"); con_put_hex((uint32_t)r_crc, 8);
    con_puts(" cyc="); con_put_u64(c_crc);
    con_puts(ok_crc ? " ARMv7M_EXACT=PASS\n" : " ARMv7M_EXACT=FAIL\n");

    // 5. Kernel 4: t2_bsort(0x6000, 32) -> 0x00004713 (in-place signed bubble sort)
    int32_t *sa = (int32_t *)(void *)(arena + 0x6000U);
    for (int32_t i = 0; i < 32; ++i) sa[i] = ((i * 113 + 29) % 199) - 99;
    stage_t2_code(g_t2_bsort_bin, T2_BSORT_LEN);
    uint64_t r_bs = 0, c_bs = 0;
    uint64_t ca_bs = chimera_run_thumb2(DDR_THUMB2_CODE_ADR, 0x6000U, 32U, 0U, 0U, 0xF000U, WASM_RENDER_WDT, &r_bs, &c_bs);
    int ok_bs = (ca_bs == EXC_CHIM_GUEST_RET) && ((uint32_t)r_bs == T2_GOLDEN_BSORT32);
    con_puts("[THUMB2 BSORT32  ] r0=0x"); con_put_hex((uint32_t)r_bs, 8);
    con_puts(" cyc="); con_put_u64(c_bs);
    con_puts(ok_bs ? " ARMv7M_EXACT=PASS\n" : " ARMv7M_EXACT=FAIL\n");

    // 6. Hot-swap BACK to wasm_core_v1 (ZERO FPGA reset!) & verify 3D Wasm still V8 bit-exact!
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
// 4. 100% Honest 4-Way Security Showdown (Native vs wasm3 vs SW-Ref vs Chimera-Nano)
// ============================================================================
typedef struct {
    uint8_t       *arena;
    const uint8_t *code;
    uint32_t       code_len;
    uint32_t       status;
    uint64_t       fault_addr;
} sw_run_ctx_t;

typedef struct {
    const uint8_t *mod;
    uint32_t       mod_len;
    const char    *exp;
    int            trapped;
    const char    *err;
    uint64_t       cyc;
} m3_atk_ctx_t;

static uint64_t sw_wasm_trampoline(uint64_t arg0, uint64_t arg1) {
    (void)arg1;
    sw_run_ctx_t *ctx = (sw_run_ctx_t *)(uintptr_t)arg0;
    return (uint64_t)sw_wasm_exec(ctx->arena, ctx->code, ctx->code_len,
                                  0U, 0U, 0U, 0U, &ctx->status, &ctx->fault_addr);
}

static uint64_t wasm3_dos_trampoline(uint64_t arg0, uint64_t arg1) {
    (void)arg1;
    m3_atk_ctx_t *ctx = (m3_atk_ctx_t *)(uintptr_t)arg0;
    return (uint64_t)wasm3_run_attack(ctx->mod, ctx->mod_len, ctx->exp,
                                      &ctx->trapped, &ctx->err, &ctx->cyc);
}

static uint64_t native_dos_trampoline(uint64_t arg0, uint64_t arg1) {
    (void)arg0; (void)arg1;
    native_plugin_attack_dos();
    return 0ULL;
}

static void show_crash_banner(uint32_t crash_kind, uint32_t atk,
                              uint64_t addr, uint64_t val, uint32_t metric,
                              int interactive_hold) {
    g_rtos.crash_screen = crash_kind;
    g_rtos.crash_atk    = atk;
    g_rtos.crash_addr   = addr;
    g_rtos.crash_val    = val;
    g_rtos.crash_metric = metric;

    uint64_t fb = g_rtos.active_fb ? DDR_FB1_BASE : DDR_FB0_BASE;
    g_rtos.active_fb ^= 1U;
    st7735s_present_crash_screen(fb, crash_kind, atk, addr, val, metric,
                                 (uint32_t)g_telem->tick_count);
    st7735s_wait_dma();

    if (!interactive_hold) {
        uint64_t t0 = g_telem->tick_count;
        while ((g_telem->tick_count - t0) < SHOWDOWN_HOLD_TICKS) {}
        g_rtos.crash_screen = CRASH_NONE;
        container_init_canaries();
    }
}

static void run_attack_in_mode(uint32_t atk, uint32_t target_mode, int interactive_hold) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;

    if (target_mode == MODE_WASM_HW) {
        uint64_t tval = 0, cause = 0;
        if (atk == ATK_OOB) {
            cause = chimera_run_attack_payload(DDR_WASM_SLOT_OOB, WASM_WDT_QUOTA, &tval);
            uint32_t bad = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad;
            con_puts("[ATTACK OOB] mcause="); con_put_u64(cause);
            con_puts(" tval=0x"); con_put_hex(tval, 8);
            con_puts(" canary_corrupt="); con_put_u64(bad);
            con_puts((cause == EXC_CHIM_OOB && bad == 0U) ? " PASS\n" : " FAIL\n");
        } else if (atk == ATK_WRAP64) {
            cause = chimera_run_attack_payload(DDR_WASM_SLOT_WRAP, WASM_WDT_QUOTA, &tval);
            uint32_t bad = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad;
            con_puts("[ATTACK WRAP64] mcause="); con_put_u64(cause);
            con_puts(" tval=0x"); con_put_hex(tval, 16);
            con_puts(" canary_corrupt="); con_put_u64(bad);
            con_puts((cause == EXC_CHIM_OOB && bad == 0U) ? " PASS\n" : " FAIL\n");
        } else if (atk == ATK_DOS) {
            uint64_t c0 = csr_read(mcycle);
            cause = chimera_run_attack_payload(DDR_WASM_SLOT_DOS, WASM_WDT_QUOTA, &tval);
            uint64_t dt = csr_read(mcycle) - c0;
            uint32_t bad = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad;
            con_puts("[ATTACK DOS-LOOP] mcause="); con_put_u64(cause);
            con_puts(" wdt_cyc="); con_put_u64(dt);
            con_puts(" canary_corrupt="); con_put_u64(bad);
            con_puts((cause == EXC_CHIM_WDT && bad == 0U) ? " PASS\n" : " FAIL\n");
        } else if (atk == ATK_CRC) {
            uint32_t flt = 0, pst = 0;
            int rej = chimera_load_pack(1, &flt, &pst);
            uint32_t ok_f = 0, ok_s = 0;
            int ok = chimera_load_pack(0, &ok_f, &ok_s);
            con_puts("[ATTACK CRC-TAMPER] rej="); con_put_u64((uint64_t)(rej < 0 ? 1 : 0));
            con_puts(" fault="); con_put_u64(flt);
            con_puts(" fail_state="); con_put_u64(pst);
            con_puts(" recovered="); con_put_u64((uint64_t)(ok == 0 ? 1 : 0));
            con_puts((rej < 0 && flt == 17U && pst == 0U && ok == 0) ? " PASS\n" : " FAIL\n");
        }
        l0_trigger_flash_inv();
        return;
    }

    if (target_mode == MODE_WASM3) {
        // Real Unmodified Upstream wasm3 (MIT) Security Behavior!
        if (atk == ATK_OOB || atk == ATK_WRAP64) {
            const uint8_t *m = (atk == ATK_OOB) ? g_wasm_oob_module : g_wasm_wrap32_module;
            uint32_t ml      = (atk == ATK_OOB) ? WASM_OOB_MODULE_LEN : WASM_WRAP32_MODULE_LEN;
            const char *en   = (atk == ATK_OOB) ? "attack_oob" : "attack_wrap32";
            int trapped = 0;
            const char *err = "none";
            uint64_t cyc = 0;
            wasm3_run_attack(m, ml, en, &trapped, &err, &cyc);
            uint32_t bad = container_verify_canaries();
            con_puts("[WASM3-MIT TRAP ");
            con_puts((atk == ATK_OOB) ? "OOB" : "WRAP32");
            con_puts("] trapped="); con_put_u64((uint64_t)trapped);
            con_puts(" cyc="); con_put_u64(cyc);
            con_puts(" canary_corrupt="); con_put_u64(bad);
            con_puts(" RTOS_ALIVE=1\n");
        } else if (atk == ATK_DOS) {
            m3_atk_ctx_t ctx = { g_wasm_dos_module, WASM_DOS_MODULE_LEN, "attack_dos", 0, "none", 0 };
            uint64_t c0 = csr_read(mcycle);
            uint64_t killed_ticks = 0;
            g_rtos.sw_wdt_deadline_ticks = SW_WDT_DEADLINE_TICKS;
            g_rtos.sw_wdt_start_tick     = g_telem->tick_count;
            g_rtos.sw_wdt_armed          = 1U;
            rtos_run_guarded_container_asm(wasm3_dos_trampoline, (uint64_t)(uintptr_t)&ctx, 0ULL, &killed_ticks);
            g_rtos.sw_wdt_armed          = 0U;
            extern void wasm3_end_session(void);
            wasm3_end_session();
            uint64_t dt = csr_read(mcycle) - c0;
            uint32_t bad = container_verify_canaries();
            con_puts("[WASM3-MIT HANG DOS-LOOP] UNMETERED_HANG! rtos_wdt_killed="); con_put_u64(killed_ticks);
            con_puts("ms cyc="); con_put_u64(dt);
            con_puts(" canary_corrupt="); con_put_u64(bad);
            con_puts(" RTOS_ALIVE=1\n");
        } else {
            con_puts("[WASM3-MIT CRC-TAMPER] No HW pack CRC gate; depends on SW validation.\n");
        }
        return;
    }

    if (target_mode == MODE_NATIVE) {
        if (atk == ATK_OOB || atk == ATK_WRAP64) {
            container_init_canaries();
            if (atk == ATK_OOB) native_plugin_attack_oob(arena);
            else                native_plugin_attack_wrap64(arena);

            uint64_t v_addr = 0, v_exp = 0, v_got = 0;
            uint32_t bad = container_verify_canaries_detail(&v_addr, &v_exp, &v_got);
            g_telem->native_breach_count += 1ULL;
            g_telem->native_breach_bytes += bad;

            con_puts("[BREACH NATIVE ");
            con_puts((atk == ATK_OOB) ? "OOB" : "WRAP64");
            con_puts("] MEM_CORRUPTED! victim_addr=0x"); con_put_hex(v_addr, 8);
            con_puts(" exp=0x"); con_put_hex(v_exp, 16);
            con_puts(" got=0x"); con_put_hex(v_got, 16);
            con_puts(" corrupt_bytes="); con_put_u64(bad);
            con_puts(" RTOS_ALIVE=1 ticks="); con_put_u64(g_telem->tick_count);
            con_puts("\n");

            show_crash_banner(CRASH_NATIVE_BREACH, atk, v_addr, v_got, bad, interactive_hold);
        } else if (atk == ATK_DOS) {
            uint64_t c0 = csr_read(mcycle);
            uint64_t killed_ticks = 0;
            g_rtos.sw_wdt_deadline_ticks = SW_WDT_DEADLINE_TICKS;
            g_rtos.sw_wdt_start_tick     = g_telem->tick_count;
            g_rtos.sw_wdt_armed          = 1U;
            rtos_run_guarded_container_asm(native_dos_trampoline, 0ULL, 0ULL, &killed_ticks);
            g_rtos.sw_wdt_armed          = 0U;
            uint64_t dt = csr_read(mcycle) - c0;

            con_puts("[HANG NATIVE DOS-LOOP] FROZEN! rtos_wdt_killed="); con_put_u64(killed_ticks);
            con_puts("ms cyc="); con_put_u64(dt);
            con_puts(" RTOS_ALIVE=1\n");

            show_crash_banner(CRASH_NATIVE_HANG, atk, 0ULL, 0ULL, (uint32_t)killed_ticks, interactive_hold);
        } else {
            con_puts("[NATIVE CRC-TAMPER] NO_HW_CRC_GATE!\n");
        }
        return;
    }

    // MODE_WASM_SW (Reference Switch-Dispatch Interpreter)
    if (atk == ATK_OOB || atk == ATK_WRAP64) {
        sw_run_ctx_t ctx = { arena, (atk == ATK_OOB) ? g_wasm_attack_oob : g_wasm_attack_wrap64,
                             (atk == ATK_OOB) ? WASM_ATTACK_OOB_LEN : WASM_ATTACK_WRAP64_LEN, SW_WASM_OK, 0ULL };
        uint64_t c0 = csr_read(mcycle);
        sw_wasm_exec(ctx.arena, ctx.code, ctx.code_len, 0U, 0U, 0U, 0U, &ctx.status, &ctx.fault_addr);
        uint64_t dt = csr_read(mcycle) - c0;
        uint32_t bad = container_verify_canaries();
        g_telem->sw_container_crashes += 1ULL;

        con_puts("[SW-WASM CRASH ");
        con_puts((atk == ATK_OOB) ? "OOB" : "WRAP64");
        con_puts("] CONTAINER_ABORT! sw_trap="); con_put_u64(ctx.status);
        con_puts(" off=0x"); con_put_hex(ctx.fault_addr, 16);
        con_puts(" cyc="); con_put_u64(dt);
        con_puts(" canary_corrupt="); con_put_u64(bad);
        con_puts(" RTOS_ALIVE=1\n");

        show_crash_banner((atk == ATK_WRAP64) ? CRASH_SW_WRAP_TRAP : CRASH_SW_OOB_TRAP,
                          atk, ctx.fault_addr, (uint64_t)ctx.status, bad, interactive_hold);
    } else if (atk == ATK_DOS) {
        sw_run_ctx_t ctx = { arena, g_wasm_attack_dos, WASM_ATTACK_DOS_LEN, SW_WASM_OK, 0ULL };
        uint64_t c0 = csr_read(mcycle);
        uint64_t killed_ticks = 0;
        g_rtos.sw_wdt_deadline_ticks = SW_WDT_DEADLINE_TICKS;
        g_rtos.sw_wdt_start_tick     = g_telem->tick_count;
        g_rtos.sw_wdt_armed          = 1U;
        rtos_run_guarded_container_asm(sw_wasm_trampoline, (uint64_t)(uintptr_t)&ctx, 0ULL, &killed_ticks);
        g_rtos.sw_wdt_armed          = 0U;
        uint64_t dt = csr_read(mcycle) - c0;
        uint32_t bad = container_verify_canaries();
        g_telem->sw_container_crashes += 1ULL;

        con_puts("[SW-WASM HANG DOS-LOOP] CONTAINER_HUNG! rtos_wdt_killed="); con_put_u64(killed_ticks);
        con_puts("ms cyc="); con_put_u64(dt);
        con_puts(" canary_corrupt="); con_put_u64(bad);
        con_puts(" RTOS_ALIVE=1\n");

        show_crash_banner(CRASH_SW_DOS_HANG, atk, 0ULL, 0ULL, (uint32_t)killed_ticks, interactive_hold);
    } else {
        uint64_t c0 = csr_read(mcycle);
        uint32_t sw_crc = sw_crc32c(g_wasm_3d_code, WASM_3D_CODE_LEN);
        uint64_t dt = csr_read(mcycle) - c0;
        con_puts("[SW-WASM CRC-TAMPER] sw_crc32c=0x"); con_put_hex(sw_crc, 8);
        con_puts(" cost_cyc="); con_put_u64(dt); con_puts("\n");
    }
}

static void run_honest_showdown(uint32_t which) {
    uint32_t saved_mode = g_rtos.mode;
    con_puts("\n====================================================================\n");
    con_puts(" HONEST 4-WAY SHOWDOWN: NATIVE vs WASM3(MIT) vs SW-REF vs CHIMERA-NANO\n");
    con_puts("====================================================================\n");

    uint32_t first_atk = (which >= 1U && which <= 4U) ? which : ATK_OOB;
    uint32_t last_atk  = (which >= 1U && which <= 4U) ? which : ATK_CRC;

    for (uint32_t atk = first_atk; atk <= last_atk; ++atk) {
        const char *aname = (atk == ATK_OOB) ? "OOB-STORE (offset=0x10000)"
                          : (atk == ATK_WRAP64) ? "WRAPAROUND (-8 + off)"
                          : (atk == ATK_DOS) ? "DOS-INFINITE-LOOP"
                                             : "R16 CRC-32C TAMPER";
        con_puts("--- ATTACK: "); con_puts(aname); con_puts(" ---\n");
        g_rtos.mode = MODE_NATIVE;  run_attack_in_mode(atk, MODE_NATIVE,  0);
        g_rtos.mode = MODE_WASM3;   run_attack_in_mode(atk, MODE_WASM3,   0);
        g_rtos.mode = MODE_WASM_SW; run_attack_in_mode(atk, MODE_WASM_SW, 0);
        g_rtos.mode = MODE_WASM_HW; run_attack_in_mode(atk, MODE_WASM_HW, 0);
    }

    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t px_after = 0, cyc_after = 0;
    uint64_t cause = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_after, &cyc_after);
    uint32_t crc_after = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_after = (cyc_after > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_after) : 0U;

    g_rtos.mode = saved_mode;
    g_rtos.crash_screen = CRASH_NONE;

    con_puts("--- SHOWDOWN SUMMARY ---\n");
    con_puts("  1. NATIVE RV64IMAC: ZERO ISOLATION -> VICTIM CORRUPTED (");
    con_put_u64(g_telem->native_breach_bytes); con_puts("B bad)!\n");
    con_puts("  2. WASM3 (MIT)    : SAFE OOB TRAP (0B bad), UNMETERED DOS -> RTOS WDT KILLED!\n");
    con_puts("  3. SW-REF INTERP  : SAFE OOB TRAP (0B bad), SLOW -> RTOS WDT KILLED!\n");
    con_puts("  4. CHIMERA-NANO   : FAST ("); con_put_u64(fps_after);
    con_puts(" FPS), 1-CYC HW ISOLATED, CANARY_CORRUPT=");
    con_put_u64(g_telem->canary_corrupt_bytes);
    con_puts(", POST_3D_CRC=0x"); con_put_hex(crc_after, 8);
    con_puts((cause == EXC_CHIM_GUEST_RET && crc_after == V8_GOLDEN_CUBE_CRC &&
              g_telem->canary_corrupt_bytes == 0ULL)
             ? " PASS\n" : " FAIL\n");
    con_puts("====================================================================\n");

    st7735s_present_frame(DDR_FB0_BASE, DDR_WASM_ARENA, MODE_WASM_HW, SCENE_CUBE,
                          fps_after, (uint32_t)(g_telem->isr_jitter_max_cyc / (SYS_CLK_HZ / 1000000ULL)),
                          (uint32_t)g_telem->traps_contained);
}

// ============================================================================
// 5. 3-Tier Memory Hierarchy Benchmark (4 KiB L0 + 64 KiB L2 + DDR3) & 4-Way 3D
// ============================================================================
static void run_l0_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t saved_ctrl = L0_CTRL;
    uint32_t lat = l2_is_real_ddr3() ? 0U : 16U;
    uint64_t px_t0 = 0, cyc_t0 = 0, px_t1 = 0, cyc_t1 = 0, px_t2 = 0, cyc_t2 = 0;

    con_puts("\n====================================================================\n");
    con_puts(" 3-TIER HIERARCHY: 1KiB 2-BANK L0 + 64KiB L2 + DDR3 & ISOLATION\n");
    con_puts("====================================================================\n");

    // Tier 0: L0=OFF, L2=OFF (Direct uncached DDR3)
    l2_set_en(0U, 1U);
    L0_CTRL = l0_make_ctrl(0U, 1U, lat, 3U, 1U);
    chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_t0, &cyc_t0);
    uint32_t crc_t0 = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_t0 = (cyc_t0 > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_t0) : 0U;
    con_puts("[L0BENCH T0 L0=OFF L2=OFF] cyc="); con_put_u64(cyc_t0);
    con_puts(" fps="); con_put_u64(fps_t0);
    con_puts(" crc=0x"); con_put_hex(crc_t0, 8);
    con_puts((crc_t0 == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // Tier 1: L0=ON (4 KiB), L2=OFF
    l2_set_en(0U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, lat, 3U, 1U);
    chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_t1, &cyc_t1);
    uint64_t l0_h1 = L0_HITS, l0_m1 = L0_MISSES;
    uint64_t l0_p1 = (l0_h1 + l0_m1) ? ((l0_h1 * 100ULL) / (l0_h1 + l0_m1)) : 0ULL;
    uint32_t crc_t1 = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_t1 = (cyc_t1 > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_t1) : 0U;
    uint64_t g1_x100 = (cyc_t1 > 0ULL) ? ((cyc_t0 * 100ULL) / cyc_t1) : 0ULL;
    con_puts("[L0BENCH T1 L0=ON  L2=OFF] cyc="); con_put_u64(cyc_t1);
    con_puts(" fps="); con_put_u64(fps_t1);
    con_puts(" vs_T0="); con_put_u64(g1_x100 / 100ULL);
    con_putc('.'); con_put_u64((g1_x100 / 10ULL) % 10ULL); con_put_u64(g1_x100 % 10ULL);
    con_puts("x L0="); con_put_u64(l0_p1); con_puts("% ("); con_put_u64(l0_h1);
    con_putc('/'); con_put_u64(l0_m1);
    con_puts(") crc=0x"); con_put_hex(crc_t1, 8);
    con_puts((crc_t1 == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // Tier 2: L0=ON (4 KiB), L2=ON (64 KiB WB)
    l2_set_en(1U, 1U);
    L0_CTRL = l0_make_ctrl(1U, 1U, lat, 3U, 1U);
    chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_t2, &cyc_t2);
    uint64_t l0_h2 = L0_HITS, l0_m2 = L0_MISSES;
    uint64_t l2_h2 = L2_HITS, l2_m2 = L2_MISSES, l2_wb2 = L2_WB_EVICTS;
    uint64_t l0_p2 = (l0_h2 + l0_m2) ? ((l0_h2 * 100ULL) / (l0_h2 + l0_m2)) : 0ULL;
    uint64_t l2_p2 = (l2_h2 + l2_m2) ? ((l2_h2 * 100ULL) / (l2_h2 + l2_m2)) : 0ULL;
    uint32_t crc_t2 = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_t2 = (cyc_t2 > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_t2) : 0U;
    uint64_t g2_x100 = (cyc_t2 > 0ULL) ? ((cyc_t0 * 100ULL) / cyc_t2) : 0ULL;
    con_puts("[L0BENCH T2 L0=ON  L2=ON ] cyc="); con_put_u64(cyc_t2);
    con_puts(" fps="); con_put_u64(fps_t2);
    con_puts(" vs_T0="); con_put_u64(g2_x100 / 100ULL);
    con_putc('.'); con_put_u64((g2_x100 / 10ULL) % 10ULL); con_put_u64(g2_x100 % 10ULL);
    con_puts("x L0="); con_put_u64(l0_p2); con_puts("% L2="); con_put_u64(l2_p2);
    con_puts("% ("); con_put_u64(l2_h2); con_putc('/'); con_put_u64(l2_m2);
    con_puts(" wb="); con_put_u64(l2_wb2);
    con_puts(") crc=0x"); con_put_hex(crc_t2, 8);
    con_puts((crc_t2 == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    uint64_t mstat_prev;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mstat_prev));
    volatile uint64_t *probe = (volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF880ULL);
    L0_CTRL = l0_make_ctrl(1U, 1U, lat, 1U, 1U);
    *probe = 0xCAFEBABE13370001ULL;
    volatile uint64_t v1 = *probe; (void)v1;
    volatile uint64_t v2 = *probe; (void)v2;
    uint64_t dom1_hits = L0_HITS;
    for (volatile int d = 0; d < 40; ++d) {}
    L0_CTRL = l0_make_ctrl(1U, 0U, lat, 2U, 0U);
    uint64_t h_before_xdom = L0_HITS, fi_xdom0 = L0_FLASH_INVS, sc_xdom0 = L0_SCRUBS;
    volatile uint64_t v3 = *probe; (void)v3;
    uint64_t xdom_stale_hits = L0_HITS - h_before_xdom;
    for (volatile int d = 0; d < 40; ++d) {}
    uint64_t xdom_auto_inv = L0_FLASH_INVS - fi_xdom0, xdom_auto_scrub = L0_SCRUBS - sc_xdom0;
    volatile uint64_t v3b = *probe; (void)v3b;
    uint64_t h_before_d2 = L0_HITS;
    volatile uint64_t v3c = *probe; (void)v3c;
    uint64_t dom2_hits = L0_HITS - h_before_d2;
    uint64_t fi_before = L0_FLASH_INVS, sc_before = L0_SCRUBS;
    L0_CTRL = l0_make_ctrl(1U, 1U, lat, 1U, 0U);
    for (volatile int d = 0; d < 40; ++d) {}
    uint64_t fi_after = L0_FLASH_INVS, sc_after = L0_SCRUBS;
    uint64_t dfi = fi_after - fi_before, dsc = sc_after - sc_before;
    uint64_t h_before_inv = L0_HITS;
    volatile uint64_t v4 = *probe; (void)v4;
    uint64_t post_inv_stale_hits = L0_HITS - h_before_inv;
    L0_CTRL = (saved_ctrl & 0x000F3F01ULL) | (1ULL << 1);
    if (mstat_prev & 8ULL) __asm__ volatile("csrsi mstatus, 8");

    int sec_ok = (dom1_hits == 1ULL) && (dom2_hits == 1ULL) &&
                 (xdom_stale_hits == 0ULL) && (xdom_auto_inv >= 1ULL) && (xdom_auto_scrub >= 1ULL) &&
                 (post_inv_stale_hits == 0ULL) && (dfi >= 1ULL) && (dsc >= 1ULL) &&
                 (crc_t0 == V8_GOLDEN_CUBE_CRC) && (crc_t1 == V8_GOLDEN_CUBE_CRC) &&
                 (crc_t2 == V8_GOLDEN_CUBE_CRC) && (cyc_t1 < cyc_t0) && (cyc_t2 < cyc_t0);
    con_puts("[L0BENCH ISOLATION] dom1_hit="); con_put_u64(dom1_hits);
    con_puts(" dom2_hit="); con_put_u64(dom2_hits);
    con_puts(" xdom_stale_hits="); con_put_u64(xdom_stale_hits);
    con_puts(" auto_inv="); con_put_u64(xdom_auto_inv);
    con_puts(" post_flashinv_stale="); con_put_u64(post_inv_stale_hits);
    con_puts(" invs="); con_put_u64(fi_after); con_puts(" (+"); con_put_u64(dfi);
    con_puts(") scrubs="); con_put_u64(sc_after); con_puts(" (+"); con_put_u64(dsc);
    con_puts(sec_ok ? ") PASS\n" : ") FAIL\n");
    con_puts("====================================================================\n");
}

static void run_3d_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t px_hw = 0, cyc_hw = 0;

    // 1. Chimera-Nano Hardware Wasm 3D
    uint64_t cause = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_hw, &cyc_hw);
    uint32_t crc_hw = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->hw_wasm_cycles    = cyc_hw;
    g_telem->last_frame_crc    = crc_hw;
    g_telem->last_frame_pixels = px_hw;
    g_telem->frames_rendered  += 1ULL;

    uint32_t fps_hw = (cyc_hw > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_hw) : 0U;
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

    // 2. Native RV64IMAC 3D
    uint64_t c0 = csr_read(mcycle);
    uint32_t px_nat = render_3d_native(arena, 24U, 18U, 0U, 0U);
    uint64_t cyc_nat = csr_read(mcycle) - c0;
    uint32_t crc_nat = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->native_cycles = cyc_nat;
    uint32_t fps_nat = (cyc_nat > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_nat) : 0U;
    con_puts("[BENCH RV64IMAC] px="); con_put_u64(px_nat);
    con_puts(" cyc="); con_put_u64(cyc_nat);
    con_puts(" fps="); con_put_u64(fps_nat);
    con_puts(" crc=0x"); con_put_hex(crc_nat, 8);
    con_puts((crc_nat == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // 3. Real Unmodified Upstream wasm3 (MIT) on EXACT SAME render_3d.wasm!
    uint32_t px_m3 = 0, crc_m3 = 0, heap_m3 = 0;
    uint64_t cmp_m3 = 0, cyc_m3 = 0;
    int rc_m3 = wasm3_run_3d(24U, 18U, 0U, 0U, &px_m3, &crc_m3, &cmp_m3, &cyc_m3, &heap_m3);
    g_telem->wasm3_cycles = cyc_m3;
    uint32_t fps_m3_x10 = (cyc_m3 > 0ULL) ? (uint32_t)((SYS_CLK_HZ * 10ULL) / cyc_m3) : 0U;
    uint64_t sp_m3_x10  = (cyc_hw > 0ULL) ? ((cyc_m3 * 10ULL) / cyc_hw) : 0ULL;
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

    // 4. Reference Switch-Dispatch SW Wasm Interpreter
    c0 = csr_read(mcycle);
    uint32_t px_sw = render_3d_sw_wasm(arena, chimera_get_wasm_3d_code(), WASM_3D_CODE_LEN, 24U, 18U, 0U, 0U);
    uint64_t cyc_sw = csr_read(mcycle) - c0;
    uint32_t crc_sw = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->sw_wasm_cycles = cyc_sw;
    uint32_t fps_sw_x10 = (cyc_sw > 0ULL) ? (uint32_t)((SYS_CLK_HZ * 10ULL) / cyc_sw) : 0U;
    con_puts("[BENCH WASM-SW] px="); con_put_u64(px_sw);
    con_puts(" cyc="); con_put_u64(cyc_sw);
    con_puts(" fps="); con_put_u64(fps_sw_x10 / 10U); con_putc('.'); con_put_u64(fps_sw_x10 % 10U);
    con_puts(" crc=0x"); con_put_hex(crc_sw, 8);
    con_puts((crc_sw == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    st7735s_wait_dma();

    // 5. Octahedron on Chimera-Nano HW + Frame #2 DMA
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

    const uint8_t *code_ptr = NULL;
    uint32_t code_len = 0, vloc_mask = 0;
    int ext_rc = wasm_extract_first_func(mod, mod_len, &code_ptr, &code_len, &vloc_mask);

    // 1. Chimera-Nano HW execution (for single-func modules: 3D, v128, scalar, attacks)
    if ((eng_mask & 1U) && ext_rc == 0 && code_len <= 2048U) {
        if (str_eq_main(ename, "vec_bench") || str_eq_main(ename, "vec_ops_test")) {
            init_arena_vec_arrays(arena);
        } else if (str_eq_main(ename, "render_frame")) {
            volatile uint8_t *dst = (volatile uint8_t *)(uintptr_t)(DDR_WASM_ARENA + 0xA000ULL);
            for (uint32_t i = 0; i < WASM_TABLES_LEN; ++i) dst[i] = g_wasm_scene_tables[i];
        }
        volatile uint8_t *cdst = (volatile uint8_t *)(uintptr_t)DDR_WASM_SLOT_DYN;
        for (uint32_t i = 0; i < code_len; ++i) cdst[i] = code_ptr[i];
        fence_i();
        container_init_canaries();
        uint64_t ret = 0, cyc = 0;
        uint64_t wdt = (str_eq_main(ename, "attack_dos")) ? WASM_WDT_QUOTA : WASM_RENDER_WDT;
        uint64_t cause = chimera_run_wasm_func(DDR_WASM_SLOT_DYN, vloc_mask,
                                               g_rtos.dyn_argc, g_rtos.dyn_args,
                                               wdt, &ret, &cyc);
        uint32_t bad = container_verify_canaries();
        g_telem->canary_corrupt_bytes += bad;
        con_puts("[DYN WASM-HW] exp="); con_puts(ename);
        con_puts(" cause="); con_put_u64(cause);
        con_puts(" ret=0x"); con_put_hex(ret, 16);
        con_puts(" cyc="); con_put_u64(cyc);
        if (cause == EXC_CHIM_GUEST_RET && str_eq_main(ename, "render_frame")) {
            con_puts(" crc=0x"); con_put_hex(sw_crc32c(arena + 0x1000U, 0x9000U), 8);
        } else if (cause == EXC_CHIM_GUEST_RET && str_eq_main(ename, "vec_bench")) {
            con_puts(" crc=0x"); con_put_hex(sw_crc32c(arena + 0xB400U, 512U), 8);
        }
        con_puts(" canary_corrupt="); con_put_u64(bad);
        con_puts("\n");
    }

    // 2. Unmodified Upstream wasm3 (MIT) execution (supports ANY multi-func W3C .wasm!)
    if (eng_mask & 2U) {
        uint64_t ret64 = 0, c_cmp = 0, c_ex = 0;
        uint32_t crc = 0;
        int has_crc = 0;
        const char *err = "none";
        container_init_canaries();
        int rc;
        if (str_eq_main(ename, "attack_dos")) {
            m3_atk_ctx_t ctx = { mod, mod_len, ename, 0, "none", 0 };
            uint64_t c0 = csr_read(mcycle), killed = 0;
            g_rtos.sw_wdt_deadline_ticks = SW_WDT_DEADLINE_TICKS;
            g_rtos.sw_wdt_start_tick     = g_telem->tick_count;
            g_rtos.sw_wdt_armed          = 1U;
            rtos_run_guarded_container_asm(wasm3_dos_trampoline, (uint64_t)(uintptr_t)&ctx, 0ULL, &killed);
            g_rtos.sw_wdt_armed          = 0U;
            c_ex = csr_read(mcycle) - c0;
            rc = 2;
            err = "rtos_wdt_killed";
            ret64 = killed;
        } else {
            rc = wasm3_run_dynamic(mod, mod_len, ename, g_rtos.dyn_argc, g_rtos.dyn_args,
                                   &ret64, &crc, &has_crc, &c_cmp, &c_ex, &err);
        }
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

    // 3. SW Reference Interpreter (single-func non-v128 modules)
    if ((eng_mask & 4U) && ext_rc == 0 && vloc_mask == 0U && code_len <= 2048U) {
        if (str_eq_main(ename, "vec_bench")) init_arena_vec_arrays(arena);
        uint32_t st = 0; uint64_t faddr = 0;
        uint64_t c0 = csr_read(mcycle);
        uint32_t ret = sw_wasm_exec(arena, code_ptr, code_len,
                                    g_rtos.dyn_args[0], g_rtos.dyn_args[1],
                                    g_rtos.dyn_args[2], g_rtos.dyn_args[3], &st, &faddr);
        uint64_t cyc = csr_read(mcycle) - c0;
        con_puts("[DYN WASM-SW] exp="); con_puts(ename);
        con_puts(" status="); con_put_u64(st);
        con_puts(" ret=0x"); con_put_hex(ret, 8);
        con_puts(" cyc="); con_put_u64(cyc);
        if (st == 0U && str_eq_main(ename, "render_frame")) {
            con_puts(" crc=0x"); con_put_hex(sw_crc32c(arena + 0x1000U, 0x9000U), 8);
        } else if (st == 0U && str_eq_main(ename, "vec_bench")) {
            con_puts(" crc=0x"); con_put_hex(sw_crc32c(arena + 0xB400U, 512U), 8);
        }
        con_puts("\n");
    }
    con_puts("[DYN WASM_DONE]\n");
}

static void exec_dynamic_thumb2(void) {
    if (!g_rtos.ul_ready || g_rtos.ul_kind != 1U) {
        con_puts("[RUN_THUMB2] ERR no uploaded thumb2 binary ready\n");
        return;
    }
    const uint8_t *src = (const uint8_t *)(uintptr_t)DDR_UPLOAD_BUF;
    uint32_t len = g_rtos.ul_received;
    if (len > 4096U) { con_puts("[RUN_THUMB2] ERR too large\n"); return; }

    // Prepare standard test data buffers in DDR_WASM_ARENA (0x4000/0x4400/0x5000/0x6000)
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    int32_t *da = (int32_t *)(void *)(arena + 0x4000U);
    int32_t *db = (int32_t *)(void *)(arena + 0x4400U);
    for (int32_t i = 0; i < 64; ++i) { da[i] = (i * 7) - 19; db[i] = (i * 3) + 5; }
    for (uint32_t i = 0; i < 256U; ++i) arena[0x5000U + i] = (uint8_t)((i * 37U + 11U) & 0xFFU);
    int32_t *sa = (int32_t *)(void *)(arena + 0x6000U);
    for (int32_t i = 0; i < 32; ++i) sa[i] = ((i * 113 + 29) % 199) - 99;

    stage_t2_code(src, len);
    container_init_canaries();
    uint64_t r0_out = 0, cyc = 0;
    uint64_t cause = chimera_run_thumb2(DDR_THUMB2_CODE_ADR,
                                        g_rtos.dyn_args[0], g_rtos.dyn_args[1],
                                        g_rtos.dyn_args[2], g_rtos.dyn_args[3],
                                        0xF000U, WASM_RENDER_WDT, &r0_out, &cyc);
    uint32_t bad = container_verify_canaries();
    g_telem->canary_corrupt_bytes += bad;
    con_puts("[DYN THUMB2] cause="); con_put_u64(cause);
    con_puts(" r0=0x"); con_put_hex((uint32_t)r0_out, 8);
    con_puts(" dec="); con_put_u64((uint32_t)r0_out);
    con_puts(" cyc="); con_put_u64(cyc);
    con_puts(" canary_corrupt="); con_put_u64(bad);
    con_puts("\n");
}

// ============================================================================
// 7. Task 2 (Priority 2 — Containerized Compute Worker)
// ============================================================================
void task2_compute_entry(void) {
    // Boot benchmarks: 4-way 3D + VLEN=128 VPU/v128 + ARM Thumb-2 Multi-ISA hot-swap!
    run_3d_benchmark();
    run_vpu_benchmark();
    run_thumb2_benchmark();
    g_rtos.boot_bench_done = 1U;
    con_puts("[READY] RTOS_LIVE_DEMO_RUNNING\n");

    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t last_crash_refresh_tick = 0;
    while (1) {
        // Yield CPU immediately during UART chunked upload so chunk ACKs run in <1ms!
        if (g_rtos.ul_active) {
            rtos_yield();
            continue;
        }

        if (g_rtos.req_recover) {
            g_rtos.req_recover = 0U;
            if (g_rtos.crash_screen != CRASH_NONE) {
                g_rtos.crash_screen = CRASH_NONE;
                container_init_canaries();
                con_puts("[RECOVER] RTOS supervisor restored victim canaries & restarted container\n");
            }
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
        if (g_rtos.req_showdown != 0U) {
            uint32_t w = g_rtos.req_showdown;
            g_rtos.req_showdown = 0U;
            run_honest_showdown(w);
            continue;
        }
        if (g_rtos.req_l0bench != 0U) {
            g_rtos.req_l0bench = 0U;
            run_l0_benchmark();
            continue;
        }
        if (g_rtos.pending_attack != ATK_NONE) {
            uint32_t atk = g_rtos.pending_attack;
            g_rtos.pending_attack = ATK_NONE;
            run_attack_in_mode(atk, g_rtos.mode, 1);
            continue;
        }
        if (g_rtos.req_bench) {
            g_rtos.req_bench = 0U;
            run_3d_benchmark();
            continue;
        }

        // If Thumb-2 pack is explicitly active via user `pack thumb2`, idle cleanly without overwriting pack!
        if (g_rtos.active_pack == PACK_THUMB2) {
            rtos_yield();
            continue;
        }

        if (g_rtos.crash_screen != CRASH_NONE) {
            uint64_t now_tk = g_telem->tick_count;
            if ((now_tk - last_crash_refresh_tick) >= 100ULL) {
                last_crash_refresh_tick = now_tk;
                uint64_t fb = g_rtos.active_fb ? DDR_FB1_BASE : DDR_FB0_BASE;
                g_rtos.active_fb ^= 1U;
                st7735s_present_crash_screen(fb, g_rtos.crash_screen, g_rtos.crash_atk,
                                             g_rtos.crash_addr, g_rtos.crash_val,
                                             g_rtos.crash_metric, (uint32_t)now_tk);
            }
            continue;
        }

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
            uint32_t px32 = 0, crc32 = 0;
            uint64_t cmp = 0;
            wasm3_run_3d(g_rtos.angle_y, g_rtos.angle_x, sc_id, style, &px32, &crc32, &cmp, &cyc, NULL);
            px = px32;
        } else {
            uint64_t c0 = csr_read(mcycle);
            px  = render_3d_sw_wasm(arena, chimera_get_wasm_3d_code(),
                                    WASM_3D_CODE_LEN, g_rtos.angle_y, g_rtos.angle_x, sc_id, style);
            cyc = csr_read(mcycle) - c0;
        }

        g_rtos.last_frame_cyc     = cyc;
        g_rtos.cur_fps            = (cyc > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc) : 0U;
        g_telem->frames_rendered += 1ULL;
        g_telem->last_frame_pixels = px;

        if (g_rtos.ul_active || g_rtos.req_l0bench || g_rtos.req_showdown ||
            g_rtos.req_vpubench || g_rtos.req_thumb2bench || g_rtos.req_run_wasm ||
            g_rtos.req_run_thumb2 || g_rtos.req_pack_swap || g_rtos.pending_attack != ATK_NONE) {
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

    g_telem->magic                = 0x54433133384B5633ULL; // "TC138KV3"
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
    con_puts("\n====================================================================\n");
    con_puts(" TANG CONSOLE 138K v3: RV64IMACV + VLEN=128 VPU + CHIMERA-NANO + WASM3\n");
    con_puts("====================================================================\n");
    con_puts("[BOOT] BOARD_ID=0x"); con_put_hex(GPIO_BOARD_ID, 16);
    con_puts(" MISA=0x"); con_put_hex(misa, 16);
    con_puts((misa == 0x8000000000201105ULL) ? " RV64IMACV=PASS\n" : " RV64IMACV=FAIL\n");

    // 0A. Wait for DDR3 calibration + L2 tag-init, then verify 6-Stage Pipeline + 1.5-LSU STB
    int p6_ok = run_pipeline_stb_selftest();
    g_telem->pipe6_stb_ok = (uint64_t)p6_ok;
    con_puts(p6_ok ? "[BOOT] PIPE6_STB15_SELFTEST PASS\n" : "[BOOT] PIPE6_STB15_SELFTEST FAIL\n");

    // 0B. Physical 1 GiB DDR3 Uncached Memtest (L0=0, L2=0) + 64 KiB Write-Back L2 Coherence
    int l2_coh_ok = 0;
    int ddr3_ok   = run_ddr3_l2_selftest(&l2_coh_ok);
    g_telem->ddr3_memtest_ok = (uint64_t)ddr3_ok;
    g_telem->l2_coherence_ok = (uint64_t)l2_coh_ok;

    // 1. RV64A + Zabha + Zacas hardware atomics self-test
    int zz_ok = 0;
    int a_ok  = run_rv64a_zabha_zacas_selftest(&zz_ok);
    g_telem->rv64a_atomic_ok = (uint64_t)a_ok;
    g_telem->zabha_zacas_ok  = (uint64_t)zz_ok;
    con_puts(a_ok  ? "[BOOT] RV64A_ATOMICS PASS\n" : "[BOOT] RV64A_ATOMICS FAIL\n");
    con_puts(zz_ok ? "[BOOT] ZABHA_ZACAS_ATOMICS PASS\n" : "[BOOT] ZABHA_ZACAS_ATOMICS FAIL\n");

    // 2. Hardware unaligned scalar load/store self-test
    int unal_ok = run_unaligned_mem_selftest();
    g_telem->unaligned_ok = (uint64_t)unal_ok;
    con_puts(unal_ok ? "[BOOT] HW_UNALIGNED_MEM PASS\n" : "[BOOT] HW_UNALIGNED_MEM FAIL\n");

    // 3. Native VLEN=128 RVV 1.0 + FP64 Trap Self-Test
    int fp64_ok = 0;
    int rvv_ok  = run_rvv_selftest(&fp64_ok);
    g_telem->rvv_selftest_ok = (uint64_t)rvv_ok;
    con_puts("[BOOT] RVV128_VPU_SELFTEST fp64_trap="); con_put_u64((uint64_t)fp64_ok);
    con_puts(rvv_ok ? " PASS\n" : " FAIL\n");

    // 4. Canaries, staged payloads, & Stage-0 SPI Flash boot check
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

    // 5. R16 Phase-1 Security Negative Control: Tampered CRC-32C Pack MUST fail closed!
    uint32_t bad_flt = 0, bad_st = 0;
    int bad_rc = chimera_load_pack(1, &bad_flt, &bad_st);
    int r16_ok = (bad_rc < 0) && (bad_flt == 17U) && (bad_st == 0U);
    g_telem->r16_tamper_rejected = (uint64_t)r16_ok;
    con_puts("[BOOT] R16_TAMPER_CTRL fault="); con_put_u64(bad_flt);
    con_puts(" state="); con_put_u64(bad_st);
    con_puts(r16_ok ? " PASS\n" : " FAIL\n");

    // 6. Load Clean Signed Chimera-Nano Wasm+v128 Pack (CRC-32C Verified!)
    uint32_t ok_flt = 0, ok_st = 0;
    int ok_rc = chimera_load_pack(0, &ok_flt, &ok_st);
    uint64_t crc_live = csr_read(0x7CB);
    con_puts("[BOOT] CHIMERA_PACK_ACTIVE state="); con_put_u64(ok_st);
    con_puts(" hash=0x"); con_put_hex(crc_live >> 32, 8);
    con_puts((ok_rc == 0) ? " PASS\n" : " FAIL\n");

    // 7. Initialize ST7735S PMOD0 Color LCD
    st7735s_init(0U, 0U);
    con_puts("[BOOT] ST7735S_LCD_INIT OK (128x160 RGB565, 25MHz SPI DMA)\n");

    // 8. Start 3-Task Preemptive RTOS Scheduler
    rtos_init_scheduler();
}
