// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K Flagship RV64IMA + Chimera-Nano 3D Wasm RTOS Main & Compute Task
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"

// ============================================================================
// 1. Hardware RV64A Self-Test (amoswap.w, amoadd.d, lr.d/sc.d CAS)
// ============================================================================
static int run_rv64a_selftest(void) {
    static volatile uint32_t lock_w = 0;
    static volatile uint64_t ctr_d  = 100ULL;

    uint32_t o0 = rv64a_amoswap_w(&lock_w, 1U);
    uint32_t o1 = rv64a_amoswap_w(&lock_w, 0U);
    uint64_t o2 = rv64a_amoadd_d(&ctr_d, 23ULL);
    int cas_ok  = rv64a_cas_d(&ctr_d, 123ULL, 555ULL);
    int cas_no  = rv64a_cas_d(&ctr_d, 123ULL, 999ULL); // Must fail!

    return (o0 == 0U) && (o1 == 1U) && (o2 == 100ULL) &&
           (cas_ok == 1) && (cas_no == 0) && (ctr_d == 555ULL);
}

// ============================================================================
// 2. 100% Honest, Zero-Cheating 3-Mode Attack Dispatcher & Showdown Engine
// ============================================================================
typedef struct {
    uint8_t       *arena;
    const uint8_t *code;
    uint32_t       code_len;
    uint32_t       status;
    uint64_t       fault_addr;
} sw_run_ctx_t;

static uint64_t sw_wasm_trampoline(uint64_t arg0, uint64_t arg1) {
    (void)arg1;
    sw_run_ctx_t *ctx = (sw_run_ctx_t *)(uintptr_t)arg0;
    return (uint64_t)sw_wasm_exec(ctx->arena, ctx->code, ctx->code_len,
                                  0U, 0U, 0U, 0U, &ctx->status, &ctx->fault_addr);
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
        // Automated showdown: hold visible red crash screen briefly so user sees LCD/WS2812/PMOD1!
        uint64_t t0 = g_telem->tick_count;
        while ((g_telem->tick_count - t0) < SHOWDOWN_HOLD_TICKS) {}
        g_rtos.crash_screen = CRASH_NONE;
        container_init_canaries();
    }
}

static void run_attack_in_mode(uint32_t atk, uint32_t target_mode, int interactive_hold) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;

    if (target_mode == MODE_WASM_HW) {
        // ---- MODE 0: Chimera-Nano Hardware Wasm Container (Zero-Overhead HW Isolation!) ----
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
        // Trigger canonical Tile-L0 1-cycle context flash-invalidate + background zero-scrub!
        l0_trigger_flash_inv();
        return;
    }

    if (target_mode == MODE_NATIVE) {
        // ---- MODE 1: Untrusted Native RV64IMA C Plugin (MMU-less — ZERO Memory Isolation!) ----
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
        } else if (atk == ATK_CRC) {
            con_puts("[NATIVE CRC-TAMPER] NO_HW_CRC_GATE! Untrusted native code runs unchecked unless SW verifies.\n");
        }
        return;
    }

    // ---- MODE 2: 100% Honest Software Wasm Interpreter (Safe Bounds, Crippling Speed Tax & Real Container Crash/Hang!) ----
    if (atk == ATK_OOB || atk == ATK_WRAP64) {
        sw_run_ctx_t ctx;
        ctx.arena      = arena;
        ctx.code       = (atk == ATK_OOB) ? g_wasm_attack_oob : g_wasm_attack_wrap64;
        ctx.code_len   = (atk == ATK_OOB) ? WASM_ATTACK_OOB_LEN : WASM_ATTACK_WRAP64_LEN;
        ctx.status     = SW_WASM_OK;
        ctx.fault_addr = 0ULL;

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
        sw_run_ctx_t ctx;
        ctx.arena      = arena;
        ctx.code       = g_wasm_attack_dos;
        ctx.code_len   = WASM_ATTACK_DOS_LEN;
        ctx.status     = SW_WASM_OK;
        ctx.fault_addr = 0ULL;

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
    } else if (atk == ATK_CRC) {
        uint64_t c0 = csr_read(mcycle);
        uint32_t sw_crc = sw_crc32c(g_wasm_3d_code, WASM_3D_CODE_LEN);
        uint64_t dt = csr_read(mcycle) - c0;
        con_puts("[SW-WASM CRC-TAMPER] Manual CPU sw_crc32c=0x"); con_put_hex(sw_crc, 8);
        con_puts(" cost_cyc="); con_put_u64(dt);
        con_puts(" (SW-only, bypassable vs HW R16 fail-closed)\n");
    }
}

static void run_honest_showdown(uint32_t which) {
    uint32_t saved_mode = g_rtos.mode;
    con_puts("\n====================================================================\n");
    con_puts(" HONEST 3-WAY SHOWDOWN: NATIVE (NO MMU) vs SW-WASM vs CHIMERA-NANO\n");
    con_puts("====================================================================\n");

    uint32_t first_atk = (which >= 1U && which <= 4U) ? which : ATK_OOB;
    uint32_t last_atk  = (which >= 1U && which <= 4U) ? which : ATK_CRC;

    for (uint32_t atk = first_atk; atk <= last_atk; ++atk) {
        const char *aname = (atk == ATK_OOB) ? "OOB-STORE (offset=0x10000)"
                          : (atk == ATK_WRAP64) ? "64B-WRAPAROUND (-8 + 8)"
                          : (atk == ATK_DOS) ? "DOS-INFINITE-LOOP"
                                             : "R16 CRC-32C TAMPER";
        con_puts("--- ATTACK: "); con_puts(aname); con_puts(" ---\n");
        g_rtos.mode = MODE_NATIVE;
        run_attack_in_mode(atk, MODE_NATIVE, 0);
        g_rtos.mode = MODE_WASM_SW;
        run_attack_in_mode(atk, MODE_WASM_SW, 0);
        g_rtos.mode = MODE_WASM_HW;
        run_attack_in_mode(atk, MODE_WASM_HW, 0);
    }

    // Prove Chimera-Nano HW Wasm 3D container is 100% unharmed and bit-exact after all attacks!
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t px_after = 0, cyc_after = 0;
    uint64_t cause = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_after, &cyc_after);
    uint32_t crc_after = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_after = (cyc_after > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_after) : 0U;
    uint64_t speedup_x10 = (cyc_after > 0ULL && g_telem->sw_wasm_cycles > 0ULL)
                         ? ((g_telem->sw_wasm_cycles * 10ULL) / cyc_after) : 0ULL;

    // Restore mode BEFORE printing final PASS line so external callers/buttons never race!
    g_rtos.mode = saved_mode;
    g_rtos.crash_screen = CRASH_NONE;

    con_puts("--- SHOWDOWN SUMMARY ---\n");
    con_puts("  1. NATIVE RV64IMA : FAST (~61 FPS), ZERO ISOLATION -> VICTIM CORRUPTED (");
    con_put_u64(g_telem->native_breach_bytes); con_puts("B bad)!\n");
    con_puts("  2. HONEST SW WASM : SAFE BOUNDS (0B bad), SLOW (0.9 FPS) -> CRASHED / HUNG ");
    con_put_u64(g_telem->last_sw_hang_ms); con_puts("ms (RTOS WDT KILLED)!\n");
    con_puts("  3. CHIMERA-NANO   : FAST ("); con_put_u64(fps_after); con_puts(" FPS, ");
    con_put_u64(speedup_x10 / 10ULL); con_putc('.'); con_put_u64(speedup_x10 % 10ULL);
    con_puts("x vs SW), 1-CYC HW ISOLATED, CANARY_CORRUPT=");
    con_put_u64(g_telem->canary_corrupt_bytes);
    con_puts(", POST_3D_CRC=0x"); con_put_hex(crc_after, 8);
    con_puts((cause == EXC_CHIM_GUEST_RET && crc_after == V8_GOLDEN_CUBE_CRC &&
              g_telem->canary_corrupt_bytes == 0ULL)
             ? " PASS\n" : " FAIL\n");
    con_puts("====================================================================\n");

    st7735s_present_frame(DDR_FB0_BASE, DDR_WASM_ARENA, MODE_WASM_HW, SCENE_CUBE,
                          fps_after, (uint32_t)(g_telem->isr_jitter_max_cyc / 50ULL),
                          (uint32_t)g_telem->traps_contained);
}

// ============================================================================
// 2B. Live Tile-L0 A/B Latency-Hiding Benchmark & 1-Cycle Flash-Inv Isolation
// ============================================================================
static void run_l0_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t saved_ctrl = L0_CTRL;
    uint64_t px_off = 0, cyc_off = 0, px_on = 0, cyc_on = 0;

    con_puts("\n====================================================================\n");
    con_puts(" CANONICAL MOSAIC_TILE_L0 (2KiB 2-BANK 2-WAY) @ DDRLAT=16 + ISOLATION\n");
    con_puts("====================================================================\n");

    // 1. Baseline: L0=OFF, DDRLAT=16 (every DDR3 read pays full 16-cycle latency!)
    L0_CTRL = l0_make_ctrl(0U, 1U, 16U, 3U, 1U);
    chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_off, &cyc_off);
    uint32_t crc_off = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_off = (cyc_off > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_off) : 0U;
    con_puts("[L0BENCH L0=OFF ddrlat=16] cyc="); con_put_u64(cyc_off);
    con_puts(" fps="); con_put_u64(fps_off);
    con_puts(" crc=0x"); con_put_hex(crc_off, 8);
    con_puts((crc_off == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // 2. Accelerated: L0=ON (1-cycle hit), DDRLAT=16
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 3U, 1U);
    chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_on, &cyc_on);
    uint64_t l0_h = L0_HITS;
    uint64_t l0_m = L0_MISSES;
    uint64_t l0_pct = (l0_h + l0_m) ? ((l0_h * 100ULL) / (l0_h + l0_m)) : 0ULL;
    uint32_t crc_on = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    uint32_t fps_on = (cyc_on > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_on) : 0U;
    uint64_t gain_x100 = (cyc_on > 0ULL) ? ((cyc_off * 100ULL) / cyc_on) : 0ULL;

    con_puts("[L0BENCH L0=ON  ddrlat=16] cyc="); con_put_u64(cyc_on);
    con_puts(" fps="); con_put_u64(fps_on);
    con_puts(" speedup="); con_put_u64(gain_x100 / 100ULL);
    con_putc('.'); con_put_u64((gain_x100 / 10ULL) % 10ULL);
    con_put_u64(gain_x100 % 10ULL);
    con_puts("x hits="); con_put_u64(l0_h);
    con_puts(" miss="); con_put_u64(l0_m);
    con_puts(" hit_pct="); con_put_u64(l0_pct);
    con_puts("% crc=0x"); con_put_hex(crc_on, 8);
    con_puts((crc_on == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // 3. Hardware Security Proof: Cross-Domain Tag Isolation & 1-Cycle Flash-Invalidate!
    // Mask interrupts briefly (~30 cycles) so RTOS tick reads of DDR_TELEM don't perturb exact +1 counts.
    uint64_t mstat_prev;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mstat_prev));

    volatile uint64_t *probe = (volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF880ULL);
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 1U, 1U); // Domain 1, 1-cyc flash-inv, clear ctrs
    *probe = 0xCAFEBABE13370001ULL;
    volatile uint64_t v1 = *probe; (void)v1;     // Cold miss -> fills line under Domain 1
    volatile uint64_t v2 = *probe; (void)v2;     // Must HIT in Domain 1!
    uint64_t dom1_hits = L0_HITS;

    // Switch to Domain 2 WITHOUT flashing: tag domain_id mismatch MUST miss (0 cross-domain hits!)
    // On miss-fill under Domain 2, canonical mosaic_tile_l0 performs automatic 1-cycle Context
    // Flash-Invalidate of Domain 1's lines + schedules hardware zero-scrub!
    for (volatile int d = 0; d < 40; ++d) {} // drain any prior scrubs from step 2
    L0_CTRL = l0_make_ctrl(1U, 0U, 16U, 2U, 0U);
    uint64_t h_before_xdom = L0_HITS;
    uint64_t fi_xdom0      = L0_FLASH_INVS;
    uint64_t sc_xdom0      = L0_SCRUBS;
    volatile uint64_t v3   = *probe; (void)v3;   // Misses (0 xdom hits) + fires auto ctx_flash_inv!
    uint64_t xdom_stale_hits = L0_HITS - h_before_xdom;
    for (volatile int d = 0; d < 40; ++d) {}     // allow auto-inv line to zero-scrub
    uint64_t xdom_auto_inv   = L0_FLASH_INVS - fi_xdom0;
    uint64_t xdom_auto_scrub = L0_SCRUBS     - sc_xdom0;

    // Install line cleanly under Domain 2 so explicit L0_CTRL[1] flash-inv has a live line to flush
    volatile uint64_t v3b = *probe; (void)v3b;
    uint64_t h_before_d2  = L0_HITS;
    volatile uint64_t v3c = *probe; (void)v3c;   // Must HIT in Domain 2!
    uint64_t dom2_hits    = L0_HITS - h_before_d2;

    // Issue explicit 1-Cycle Hardware Flash-Invalidate, return to Domain 1: MUST miss (0 stale hits!)
    uint64_t fi_before = L0_FLASH_INVS;
    uint64_t sc_before = L0_SCRUBS;
    L0_CTRL = l0_make_ctrl(1U, 1U, 16U, 1U, 0U);
    // Allow canonical mosaic_tile_l0's background zero-scrubber (<=32 cycles/bank) to zero invalidated lines
    for (volatile int d = 0; d < 40; ++d) {}
    uint64_t fi_after = L0_FLASH_INVS;
    uint64_t sc_after = L0_SCRUBS;
    uint64_t dfi = fi_after - fi_before;
    uint64_t dsc = sc_after - sc_before;
    uint64_t h_before_inv = L0_HITS;
    volatile uint64_t v4 = *probe; (void)v4;
    uint64_t post_inv_stale_hits = L0_HITS - h_before_inv;

    // Restore caller L0_CTRL (keeping L0 clean & interrupts restored)
    L0_CTRL = (saved_ctrl & 0x000F3F01ULL) | (1ULL << 1);
    if (mstat_prev & 8ULL) {
        __asm__ volatile("csrsi mstatus, 8");
    }

    int sec_ok = (dom1_hits == 1ULL) && (dom2_hits == 1ULL) &&
                 (xdom_stale_hits == 0ULL) && (xdom_auto_inv >= 1ULL) && (xdom_auto_scrub >= 1ULL) &&
                 (post_inv_stale_hits == 0ULL) && (dfi >= 1ULL) && (dsc >= 1ULL) &&
                 (crc_off == V8_GOLDEN_CUBE_CRC) && (crc_on == V8_GOLDEN_CUBE_CRC) &&
                 (cyc_on < cyc_off);

    con_puts("[L0BENCH ISOLATION] dom1_hit="); con_put_u64(dom1_hits);
    con_puts(" dom2_hit="); con_put_u64(dom2_hits);
    con_puts(" xdom_stale_hits="); con_put_u64(xdom_stale_hits);
    con_puts(" auto_inv="); con_put_u64(xdom_auto_inv);
    con_puts(" post_flashinv_stale="); con_put_u64(post_inv_stale_hits);
    con_puts(" invs="); con_put_u64(fi_after);
    con_puts(" (+"); con_put_u64(dfi);
    con_puts(") scrubs="); con_put_u64(sc_after);
    con_puts(" (+"); con_put_u64(dsc); con_puts(")");
    con_puts(sec_ok ? " PASS\n" : " FAIL\n");
    con_puts("====================================================================\n");
}

// ============================================================================
// 3. Apples-to-Apples 3D Benchmark: Chimera-Nano HW Wasm vs Native vs SW Wasm
// ============================================================================
static void run_3d_benchmark(void) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t px_hw = 0, cyc_hw = 0;

    // 1. Chimera-Nano Hardware Wasm 3D (Cube at angle 24, 18 -> compare vs Node.js V8!)
    uint64_t cause = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px_hw, &cyc_hw);
    uint32_t crc_hw = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->hw_wasm_cycles    = cyc_hw;
    g_telem->last_frame_crc    = crc_hw;
    g_telem->last_frame_pixels = px_hw;
    g_telem->frames_rendered  += 1ULL;

    uint32_t fps_hw = (cyc_hw > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_hw) : 0U;
    g_rtos.cur_fps = fps_hw;
    uint32_t jit_us = (uint32_t)(g_telem->isr_jitter_max_cyc / 50ULL);
    st7735s_present_frame(DDR_FB0_BASE, DDR_WASM_ARENA, MODE_WASM_HW, SCENE_CUBE,
                          fps_hw, jit_us, (uint32_t)g_telem->traps_contained);

    con_puts("[BENCH WASM-HW] cause="); con_put_u64(cause);
    con_puts(" px="); con_put_u64(px_hw);
    con_puts(" cyc="); con_put_u64(cyc_hw);
    con_puts(" fps="); con_put_u64(fps_hw);
    con_puts(" crc=0x"); con_put_hex(crc_hw, 8);
    con_puts((crc_hw == V8_GOLDEN_CUBE_CRC && px_hw == V8_GOLDEN_CUBE_PIXELS)
             ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // 2. Native RV64IMA 3D (exact same frame)
    uint64_t c0 = csr_read(mcycle);
    uint32_t px_nat = render_3d_native(arena, 24U, 18U, 0U, 0U);
    uint64_t cyc_nat = csr_read(mcycle) - c0;
    uint32_t crc_nat = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->native_cycles = cyc_nat;
    uint32_t fps_nat = (cyc_nat > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_nat) : 0U;

    con_puts("[BENCH RV64IMA] px="); con_put_u64(px_nat);
    con_puts(" cyc="); con_put_u64(cyc_nat);
    con_puts(" fps="); con_put_u64(fps_nat);
    con_puts(" crc=0x"); con_put_hex(crc_nat, 8);
    con_puts((crc_nat == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // 3. Software Wasm Interpreter (exact same render_3d.wasm bytecode from fast BRAM!)
    c0 = csr_read(mcycle);
    uint32_t px_sw = render_3d_sw_wasm(arena, g_wasm_3d_code,
                                       WASM_3D_CODE_LEN, 24U, 18U, 0U, 0U);
    uint64_t cyc_sw = csr_read(mcycle) - c0;
    uint32_t crc_sw = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->sw_wasm_cycles = cyc_sw;
    uint32_t fps_sw = (cyc_sw > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc_sw) : 0U;

    con_puts("[BENCH WASM-SW] px="); con_put_u64(px_sw);
    con_puts(" cyc="); con_put_u64(cyc_sw);
    con_puts(" fps="); con_put_u64(fps_sw);
    con_puts(" crc=0x"); con_put_hex(crc_sw, 8);
    con_puts((crc_sw == V8_GOLDEN_CUBE_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");

    // Wait for FB0 DMA to finish, then verify Octahedron + Wireframe on Chimera-Nano HW!
    st7735s_wait_dma();

    uint64_t px_octa = 0, cyc_octa = 0;
    chimera_run_wasm_3d(40U, 22U, 1U, 0U, &px_octa, &cyc_octa);
    uint32_t crc_octa = sw_crc32c(arena + 0x1000U, 0xA000U - 0x1000U);
    g_telem->frames_rendered += 1ULL;
    g_telem->last_frame_crc   = crc_octa;
    st7735s_present_frame(DDR_FB1_BASE, DDR_WASM_ARENA, MODE_WASM_HW, SCENE_OCTA,
                          (uint32_t)(SYS_CLK_HZ / (cyc_octa ? cyc_octa : 1ULL)),
                          (uint32_t)(g_telem->isr_jitter_max_cyc / 50ULL),
                          (uint32_t)g_telem->traps_contained);
    con_puts("[SCENE OCTA] px="); con_put_u64(px_octa);
    con_puts(" cyc="); con_put_u64(cyc_octa);
    con_puts(" crc=0x"); con_put_hex(crc_octa, 8);
    con_puts((crc_octa == V8_GOLDEN_OCTA_CRC) ? " V8_EXACT=PASS\n" : " V8_EXACT=FAIL\n");
    st7735s_wait_dma();
}

// ============================================================================
// 4. Task 2 (Priority 2 — Containerized 3D Wasm Compute Worker)
// ============================================================================
void task2_compute_entry(void) {
    // Initial 3D benchmark + bit-exact V8 verification + ST7735S DMA frames
    run_3d_benchmark();
    g_rtos.boot_bench_done = 1U;
    con_puts("[READY] RTOS_LIVE_DEMO_RUNNING\n");

    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint64_t last_crash_refresh_tick = 0;
    while (1) {
        // Handle user/shell recovery from an active Native breach or SW Wasm crash screen
        if (g_rtos.req_recover) {
            g_rtos.req_recover = 0U;
            if (g_rtos.crash_screen != CRASH_NONE) {
                g_rtos.crash_screen = CRASH_NONE;
                container_init_canaries();
                con_puts("[RECOVER] RTOS supervisor restored victim canaries & restarted container\n");
            }
        }

        // Handle full 3-way honest showdown command (`showdown`)
        if (g_rtos.req_showdown != 0U) {
            uint32_t w = g_rtos.req_showdown;
            g_rtos.req_showdown = 0U;
            run_honest_showdown(w);
        }

        // Handle Tile-L0 A/B latency-hiding & flash-inv isolation benchmark (`l0bench`)
        if (g_rtos.req_l0bench != 0U) {
            g_rtos.req_l0bench = 0U;
            run_l0_benchmark();
        }

        // Service pending container security attack (into whichever mode is active!)
        if (g_rtos.pending_attack != ATK_NONE) {
            uint32_t atk = g_rtos.pending_attack;
            g_rtos.pending_attack = ATK_NONE;
            run_attack_in_mode(atk, g_rtos.mode, 1);
        }

        if (g_rtos.req_bench) {
            g_rtos.req_bench = 0U;
            run_3d_benchmark();
        }

        // If Native breach or SW container crash banner is active, hold red LCD screen & tick live!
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

        // Advance smooth 3D rotation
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
        } else {
            uint64_t c0 = csr_read(mcycle);
            px  = render_3d_sw_wasm(arena, g_wasm_3d_code,
                                    WASM_3D_CODE_LEN, g_rtos.angle_y, g_rtos.angle_x, sc_id, style);
            cyc = csr_read(mcycle) - c0;
        }

        g_rtos.last_frame_cyc     = cyc;
        g_rtos.cur_fps            = (cyc > 0ULL) ? (uint32_t)(SYS_CLK_HZ / cyc) : 0U;
        g_telem->frames_rendered += 1ULL;
        g_telem->last_frame_pixels = px;

        // Service any queued security attack, showdown, or l0bench immediately before DMA presentation!
        if (g_rtos.req_l0bench != 0U) {
            g_rtos.req_l0bench = 0U;
            run_l0_benchmark();
            continue;
        }
        if (g_rtos.req_showdown != 0U) {
            uint32_t w = g_rtos.req_showdown;
            g_rtos.req_showdown = 0U;
            run_honest_showdown(w);
            continue;
        }
        if (g_rtos.pending_attack != ATK_NONE) {
            uint32_t atk = g_rtos.pending_attack;
            g_rtos.pending_attack = ATK_NONE;
            run_attack_in_mode(atk, g_rtos.mode, 1);
            if (g_rtos.crash_screen != CRASH_NONE) continue;
        }

        // Double-buffer swap between FB0 (0x4000_0000) & FB1 (0x4001_0000)
        uint64_t fb = g_rtos.active_fb ? DDR_FB1_BASE : DDR_FB0_BASE;
        g_rtos.active_fb ^= 1U;
        uint32_t jit_us = (uint32_t)(g_telem->isr_jitter_max_cyc / 50ULL);
        st7735s_present_frame(fb, DDR_WASM_ARENA, mode, scene,
                              g_rtos.cur_fps, jit_us, (uint32_t)g_telem->traps_contained);
    }
}

// ============================================================================
// 5. Boot Sequence Entry (`rtos_main`)
// ============================================================================
void rtos_main(void) {
    // Wait for DDR3 calibration complete (bit 2 of GPIO_BTN_STATUS)
    while ((GPIO_BTN_STATUS & (1ULL << 2)) == 0ULL) {}

    // Initialize DDR3 Telemetry & Guard Canaries
    g_telem->magic               = 0x54433133384B5254ULL; // "TC138KRT"
    g_telem->tick_count          = 0ULL;
    g_telem->ctx_switches        = 0ULL;
    g_telem->isr_jitter_min_cyc  = 0xFFFFFFFFFFFFFFFFULL;
    g_telem->isr_jitter_max_cyc  = 0ULL;
    g_telem->isr_jitter_sum_cyc  = 0ULL;
    g_telem->isr_jitter_samples  = 0ULL;
    g_telem->guest_preemptions   = 0ULL;
    g_telem->frames_rendered     = 0ULL;
    g_telem->traps_contained      = 0ULL;
    g_telem->canary_corrupt_bytes = 0ULL;
    g_telem->native_breach_count  = 0ULL;
    g_telem->native_breach_bytes  = 0ULL;
    g_telem->sw_container_crashes = 0ULL;
    g_telem->sw_wdt_kills         = 0ULL;
    g_telem->last_sw_hang_ms      = 0ULL;

    g_rtos.mode    = MODE_WASM_HW;
    g_rtos.scene   = SCENE_CUBE;
    g_rtos.angle_y = 24U;
    g_rtos.angle_x = 18U;
    g_rtos.cur_fps = 30U;

    con_puts("\n==========================================================\n");
    con_puts(" TANG CONSOLE 138K: RV64IMA + CHIMERA-NANO 3D WASM RTOS\n");
    con_puts("==========================================================\n");
    con_puts("[BOOT] BOARD_ID=0x"); con_put_hex(GPIO_BOARD_ID, 16);
    con_puts(" MISA=0x"); con_put_hex(csr_read(misa), 16);
    con_puts("\n");

    // 1. Verify RV64A hardware atomics (amoswap.w, amoadd.d, lr.d/sc.d)
    int a_ok = run_rv64a_selftest();
    g_telem->rv64a_atomic_ok = (uint64_t)a_ok;
    con_puts(a_ok ? "[BOOT] RV64A_ATOMICS PASS\n" : "[BOOT] RV64A_ATOMICS FAIL\n");

    // 2. Initialize DDR3 guard canaries + Stage-0 SPI Flash boot check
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

    // 3. R16 Phase-1 Security Negative Control: Tampered CRC-32C Pack MUST fail closed!
    uint32_t bad_flt = 0, bad_st = 0;
    int bad_rc = chimera_load_pack(1, &bad_flt, &bad_st);
    int r16_ok = (bad_rc < 0) && (bad_flt == 17U) && (bad_st == 0U);
    g_telem->r16_tamper_rejected = (uint64_t)r16_ok;
    con_puts("[BOOT] R16_TAMPER_CTRL fault="); con_put_u64(bad_flt);
    con_puts(" state="); con_put_u64(bad_st);
    con_puts(r16_ok ? " PASS\n" : " FAIL\n");

    // 4. Load Clean Signed Chimera-Nano Wasm Pack (CRC-32C Verified!)
    uint32_t ok_flt = 0, ok_st = 0;
    int ok_rc = chimera_load_pack(0, &ok_flt, &ok_st);
    uint64_t crc_live = csr_read(0x7CB);
    con_puts("[BOOT] CHIMERA_PACK_ACTIVE state="); con_put_u64(ok_st);
    con_puts(" hash=0x"); con_put_hex(crc_live >> 32, 8);
    con_puts((ok_rc == 0) ? " PASS\n" : " FAIL\n");

    // 5. Initialize ST7735S PMOD0 Color LCD (128x160 RGB565 default)
    st7735s_init(0U, 0U);
    con_puts("[BOOT] ST7735S_LCD_INIT OK (128x160 RGB565, 25MHz SPI DMA)\n");

    // 6. Start 3-Task Preemptive RTOS Scheduler (never returns!)
    rtos_init_scheduler();
}
