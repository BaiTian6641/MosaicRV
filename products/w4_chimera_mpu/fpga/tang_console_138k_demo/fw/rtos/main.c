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
// 2. Execute Requested Container Security Attack & Verify 0-Byte Corruption
// ============================================================================
static void run_security_attack(uint32_t atk) {
    uint64_t tval = 0;
    uint64_t cause = 0;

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
        // Reload clean signed pack so 3D rendering auto-recovers!
        uint32_t ok_f = 0, ok_s = 0;
        int ok = chimera_load_pack(0, &ok_f, &ok_s);
        con_puts("[ATTACK CRC-TAMPER] rej="); con_put_u64((uint64_t)(rej < 0 ? 1 : 0));
        con_puts(" fault="); con_put_u64(flt);
        con_puts(" fail_state="); con_put_u64(pst);
        con_puts(" recovered="); con_put_u64((uint64_t)(ok == 0 ? 1 : 0));
        con_puts((rej < 0 && flt == 17U && pst == 0U && ok == 0) ? " PASS\n" : " FAIL\n");
    }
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
    while (1) {
        // Service pending container security attack (from AA13 button or shell)
        if (g_rtos.pending_attack != ATK_NONE) {
            uint32_t atk = g_rtos.pending_attack;
            g_rtos.pending_attack = ATK_NONE;
            run_security_attack(atk);
        }

        if (g_rtos.req_bench) {
            g_rtos.req_bench = 0U;
            run_3d_benchmark();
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

        // Service any queued security attack immediately before DMA presentation!
        if (g_rtos.pending_attack != ATK_NONE) {
            uint32_t atk = g_rtos.pending_attack;
            g_rtos.pending_attack = ATK_NONE;
            run_security_attack(atk);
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
    g_telem->traps_contained     = 0ULL;
    g_telem->canary_corrupt_bytes = 0ULL;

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
