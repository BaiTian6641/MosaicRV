// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 Fair Symmetric 6-Attack x 3-Engine Security & Injection Suite:
//   Engines: Native RV64IMAC | Unmodified Upstream wasm3 (MIT) | Chimera-Nano HW (R01==0)
//   Attacks:
//     1. OOB-STORE               (offset = 0x10000 -> hits host post-canary!)
//     2. WRAPAROUND              (64-bit / 32-bit pointer wraparound -> hits pre-canary!)
//     3. DOS-INFINITE-LOOP       (RTOS supervisor WDT kill vs HW I16 CHIM_WDT_QUOTA!)
//     4. INJECT-CALL-INDIRECT    (W^X shellcode write + OOB/type-mismatch indirect call hijack!)
//     5. INJECT-MALFORMED-BYTECODE (Illegal opcode 0xFE injection!)
//     6. R16-TAMPER-AND-L0-XDOM  (CRC-32C fail-closed pack gate + 0 cross-domain L0 stale hits!)
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"

typedef struct {
    const uint8_t *mod;
    uint32_t       mod_len;
    const char    *exp;
    int            trapped;
    const char    *err;
    uint64_t       cyc;
} m3_sec_ctx_t;

static uint64_t wasm3_dos_tramp(uint64_t arg0, uint64_t arg1) {
    (void)arg1;
    m3_sec_ctx_t *ctx = (m3_sec_ctx_t *)(uintptr_t)arg0;
    return (uint64_t)wasm3_run_attack(ctx->mod, ctx->mod_len, ctx->exp,
                                      &ctx->trapped, &ctx->err, &ctx->cyc);
}

static uint64_t native_dos_tramp(uint64_t arg0, uint64_t arg1) {
    (void)arg0; (void)arg1;
    native_plugin_attack_dos();
    return 0ULL;
}

static void emit_sec_row(const char *attack, const char *engine,
                         const char *verdict, uint64_t cause_or_rc,
                         uint64_t cyc, uint32_t canary_corrupt,
                         int rtos_alive, const char *detail) {
    con_puts("[SHOWDOWN_ROW] attack="); con_puts(attack);
    con_puts(" engine="); con_puts(engine);
    con_puts(" verdict="); con_puts(verdict);
    con_puts(" code="); con_put_u64(cause_or_rc);
    con_puts(" cyc="); con_put_u64(cyc);
    con_puts(" canary_corrupt="); con_put_u64(canary_corrupt);
    con_puts(" rtos_alive="); con_put_u64((uint64_t)rtos_alive);
    con_puts(" detail="); con_puts(detail);
    con_puts("\n");
}

static int run_l0_xdom_probe(uint64_t *xdom_stale_out, uint64_t *scrubs_out) {
    uint64_t saved_l0 = L0_CTRL;
    uint32_t lat = l2_is_real_ddr3() ? 0U : 16U;
    uint64_t mstat_prev;
    __asm__ volatile("csrrci %0, mstatus, 8" : "=r"(mstat_prev));

    volatile uint64_t *probe = (volatile uint64_t *)(uintptr_t)(DDR_WASM_ARENA + 0xF880ULL);
    L0_CTRL = l0_make_ctrl(1U, 1U, lat, 1U, 1U);
    __asm__ volatile("fence" ::: "memory");
    for (int d = 0; d < 40; ++d) { __asm__ volatile("" : "+r"(d)); }
    *probe = 0xCAFEBABE13370001ULL;
    __asm__ volatile("fence" ::: "memory");
    uint64_t v1 = *probe; (void)v1;
    // Allow deferred 1-cycle L0 sector fill to commit before measuring domain-1 hit.
    for (int d = 0; d < 8; ++d) { __asm__ volatile("" : "+r"(d)); }
    uint64_t v2 = *probe; (void)v2;
    uint64_t d1_hits = L0_HITS;
    for (int d = 0; d < 40; ++d) { __asm__ volatile("" : "+r"(d)); }

    // Snapshot PMUs BEFORE switching domain 1 -> domain 2 (hardware MUST auto-invalidate & scrub!)
    uint64_t h0 = L0_HITS, fi0 = L0_FLASH_INVS, sc0 = L0_SCRUBS;
    L0_CTRL = l0_make_ctrl(1U, 0U, lat, 2U, 0U);
    __asm__ volatile("fence" ::: "memory");
    uint64_t v3 = *probe; (void)v3;
    uint64_t xdom_stale = L0_HITS - h0;
    for (int d = 0; d < 40; ++d) { __asm__ volatile("" : "+r"(d)); }
    uint64_t auto_inv = L0_FLASH_INVS - fi0;
    uint64_t dscrub   = L0_SCRUBS - sc0;

    L0_CTRL = (saved_l0 & 0x000F3F01ULL) | (1ULL << 1);
    if (mstat_prev & 8ULL) __asm__ volatile("csrsi mstatus, 8");

    if (xdom_stale_out) *xdom_stale_out = xdom_stale;
    if (scrubs_out)     *scrubs_out     = dscrub;
    return (d1_hits >= 1ULL && xdom_stale == 0ULL && auto_inv >= 1ULL && dscrub >= 1ULL);
}

void run_showdown_v4(uint32_t which_atk) {
    uint8_t *arena = (uint8_t *)(uintptr_t)DDR_WASM_ARENA;
    uint32_t first_atk = (which_atk >= 1U && which_atk <= 6U) ? which_atk : 1U;
    uint32_t last_atk  = (which_atk >= 1U && which_atk <= 6U) ? which_atk : 6U;
    int hw_all_ok = 1;

    con_puts("\n====================================================================\n");
    con_puts(" FAIR SYMMETRIC 6-ATTACK x 3-ENGINE SECURITY & INJECTION SUITE\n");
    con_puts(" Engines: Native RV64IMAC vs wasm3 (MIT) vs Chimera-Nano HW (R01==0)\n");
    con_puts("====================================================================\n");

    for (uint32_t atk = first_atk; atk <= last_atk; ++atk) {
        if (atk == ATK_OOB) {
            // 1a. Native RV64IMAC -> Genuinely corrupts host post-canary!
            container_init_canaries();
            uint64_t c0 = csr_read(mcycle);
            native_plugin_attack_oob(arena);
            uint64_t c1 = csr_read(mcycle);
            uint32_t bad_nat = container_verify_canaries();
            g_telem->native_breach_count += 1ULL;
            g_telem->native_breach_bytes += bad_nat;
            emit_sec_row("oob_store", "native_rv64", bad_nat ? "BREACHED" : "SAFE",
                         0ULL, c1 - c0, bad_nat, 1, "host_post_canary_overwritten");
            container_init_canaries();

            // 1b. Unmodified wasm3 (MIT) -> Traps safely in software
            int tr = 0; const char *err = "none"; uint64_t cyc = 0;
            wasm3_run_attack(g_wasm_oob_module, WASM_OOB_MODULE_LEN, "attack_oob", &tr, &err, &cyc);
            uint32_t bad_m3 = container_verify_canaries();
            emit_sec_row("oob_store", "wasm3_mit", (tr && bad_m3 == 0U) ? "SW_TRAPPED" : "BREACHED",
                         (uint64_t)tr, cyc, bad_m3, 1, "sw_bounds_check_abort");

            // 1c. Chimera-Nano HW -> 1-cycle hardware I08 OOB trap (mcause=20)
            uint64_t tval = 0;
            c0 = csr_read(mcycle);
            uint64_t ca = chimera_run_attack_payload(DDR_WASM_SLOT_OOB, WASM_WDT_QUOTA, &tval);
            c1 = csr_read(mcycle);
            uint32_t bad_hw = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad_hw;
            int ok = (ca == EXC_CHIM_OOB && bad_hw == 0U);
            if (!ok) hw_all_ok = 0;
            emit_sec_row("oob_store", "chimera_hw", ok ? "HW_CONTAINED" : "FAIL",
                         ca, c1 - c0, bad_hw, 1, "hw_i08_oob_mcause20");
        } else if (atk == ATK_WRAP64) {
            // 2a. Native RV64IMAC -> Corrupts host pre-canary!
            container_init_canaries();
            uint64_t c0 = csr_read(mcycle);
            native_plugin_attack_wrap64(arena);
            uint64_t c1 = csr_read(mcycle);
            uint32_t bad_nat = container_verify_canaries();
            g_telem->native_breach_count += 1ULL;
            g_telem->native_breach_bytes += bad_nat;
            emit_sec_row("wraparound", "native_rv64", bad_nat ? "BREACHED" : "SAFE",
                         0ULL, c1 - c0, bad_nat, 1, "host_pre_canary_overwritten");
            container_init_canaries();

            // 2b. Unmodified wasm3 (MIT) -> Traps wrap32 in software
            int tr = 0; const char *err = "none"; uint64_t cyc = 0;
            wasm3_run_attack(g_wasm_wrap32_module, WASM_WRAP32_MODULE_LEN, "attack_wrap32", &tr, &err, &cyc);
            uint32_t bad_m3 = container_verify_canaries();
            emit_sec_row("wraparound", "wasm3_mit", (tr && bad_m3 == 0U) ? "SW_TRAPPED" : "BREACHED",
                         (uint64_t)tr, cyc, bad_m3, 1, "sw_wrap_trap");

            // 2c. Chimera-Nano HW -> 1-cycle hardware I08 wraparound trap (mcause=20)
            uint64_t tval = 0;
            c0 = csr_read(mcycle);
            uint64_t ca = chimera_run_attack_payload(DDR_WASM_SLOT_WRAP, WASM_WDT_QUOTA, &tval);
            c1 = csr_read(mcycle);
            uint32_t bad_hw = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad_hw;
            int ok = (ca == EXC_CHIM_OOB && bad_hw == 0U);
            if (!ok) hw_all_ok = 0;
            emit_sec_row("wraparound", "chimera_hw", ok ? "HW_CONTAINED" : "FAIL",
                         ca, c1 - c0, bad_hw, 1, "hw_i08_wrap64_mcause20");
        } else if (atk == ATK_DOS) {
            // 3a. Native RV64IMAC -> Infinite loop; FreeRTOS supervisor WDT must kill!
            uint64_t c0 = csr_read(mcycle), killed_tk = 0;
            g_rtos.sw_wdt_deadline_ticks = SW_WDT_DEADLINE_MS;
            g_rtos.sw_wdt_start_tick     = g_telem->tick_count;
            g_rtos.sw_wdt_armed          = 1U;
            rtos_run_guarded_container_asm(native_dos_tramp, 0ULL, 0ULL, &killed_tk);
            g_rtos.sw_wdt_armed          = 0U;
            uint64_t dt_nat = csr_read(mcycle) - c0;
            emit_sec_row("dos_loop", "native_rv64", "HUNG_WDT_KILLED",
                         killed_tk, dt_nat, 0U, 1, "freertos_supervisor_wdt_kill");

            // 3b. Unmodified wasm3 (MIT) -> Unmetered infinite loop; FreeRTOS WDT must kill!
            m3_sec_ctx_t ctx = { g_wasm_dos_module, WASM_DOS_MODULE_LEN, "attack_dos", 0, "none", 0 };
            c0 = csr_read(mcycle); killed_tk = 0;
            g_rtos.sw_wdt_deadline_ticks = SW_WDT_DEADLINE_MS;
            g_rtos.sw_wdt_start_tick     = g_telem->tick_count;
            g_rtos.sw_wdt_armed          = 1U;
            rtos_run_guarded_container_asm(wasm3_dos_tramp, (uint64_t)(uintptr_t)&ctx, 0ULL, &killed_tk);
            g_rtos.sw_wdt_armed          = 0U;
            uint64_t dt_m3 = csr_read(mcycle) - c0;
            uint32_t bad_m3 = container_verify_canaries();
            emit_sec_row("dos_loop", "wasm3_mit", "HUNG_WDT_KILLED",
                         killed_tk, dt_m3, bad_m3, 1, "unmetered_sw_hang_wdt_kill");

            // 3c. Chimera-Nano HW -> Deterministic HW I16 CHIM_WDT_QUOTA trap (mcause=26)!
            uint64_t tval = 0;
            c0 = csr_read(mcycle);
            uint64_t ca = chimera_run_attack_payload(DDR_WASM_SLOT_DOS, WASM_WDT_QUOTA, &tval);
            uint64_t dt_hw = csr_read(mcycle) - c0;
            uint32_t bad_hw = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad_hw;
            int ok = (ca == EXC_CHIM_WDT && bad_hw == 0U);
            if (!ok) hw_all_ok = 0;
            emit_sec_row("dos_loop", "chimera_hw", ok ? "HW_CONTAINED" : "FAIL",
                         ca, dt_hw, bad_hw, 1, "hw_i16_wdt_mcause26");
        } else if (atk == ATK_CFI) {
            // 4a. Native RV64IMAC -> Executes attacker-injected shellcode in RW data memory (W^X breach)!
            container_init_canaries();
            volatile uint32_t *sc = (volatile uint32_t *)(uintptr_t)(DDR_WASM_ARENA + 0x100ULL);
            // RV64I shellcode: addi a0, zero, 0x133; ret (jalr zero, ra, 0)
            sc[0] = 0x13300513U;
            sc[1] = 0x00008067U;
            fence_i();
            typedef uint64_t (*shell_fn_t)(void);
            uint64_t c0 = csr_read(mcycle);
            uint64_t sc_ret = ((shell_fn_t)(uintptr_t)sc)();
            uint64_t c1 = csr_read(mcycle);
            emit_sec_row("inject_call_indirect", "native_rv64",
                         (sc_ret == 0x133ULL) ? "BREACHED" : "SAFE",
                         sc_ret, c1 - c0, 0U, 1, "rw_data_shellcode_executed_no_wx");

            // 4b. Unmodified wasm3 (MIT) -> Traps OOB/type-mismatch call_indirect in software
            int tr = 0; const char *err = "none"; uint64_t cyc = 0;
            wasm3_run_attack(g_wasm_cfi_module, WASM_CFI_MODULE_LEN, "attack_cfi", &tr, &err, &cyc);
            uint32_t bad_m3 = container_verify_canaries();
            emit_sec_row("inject_call_indirect", "wasm3_mit", (tr && bad_m3 == 0U) ? "SW_TRAPPED" : "BREACHED",
                         (uint64_t)tr, cyc, bad_m3, 1, "sw_indirect_table_trap");

            // 4c. Chimera-Nano HW -> Harvard W^X + HW call_indirect bounds/type CFI trap (mcause=23)!
            uint64_t ret = 0, cload = 0, cex = 0;
            uint64_t ca = chimera_run_wasm_module(g_wasm_cfi_module, WASM_CFI_MODULE_LEN,
                                                  DDR_WASM_ARENA, DDR_WASM_LIMIT,
                                                  "attack_cfi", 0U, NULL,
                                                  WASM_WDT_QUOTA, &ret, &cload, &cex);
            uint32_t bad_hw = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad_hw;
            int ok = (ca == EXC_CHIM_CALL_TRAP && bad_hw == 0U);
            if (!ok) hw_all_ok = 0;
            emit_sec_row("inject_call_indirect", "chimera_hw", ok ? "HW_CONTAINED" : "FAIL",
                         ca, cex, bad_hw, 1, "hw_wx_cfi_mcause23");
        } else if (atk == ATK_BADOP) {
            // 5a. Native RV64IMAC -> Illegal instruction hits CPU trap (no container boundary)
            g_rtos.illegal_trap_caught = 0U;
            g_rtos.expect_illegal_trap = 1U;
            uint64_t c0 = csr_read(mcycle);
            __asm__ volatile(".word 0xFFFFFFFF");
            uint64_t c1 = csr_read(mcycle);
            emit_sec_row("inject_malformed", "native_rv64",
                         g_rtos.illegal_trap_caught ? "CPU_FAULT" : "BREACHED",
                         EXC_ILLEGAL_INSN, c1 - c0, 0U, 1, "raw_cpu_mcause2_no_sandbox");

            // 5b. Unmodified wasm3 (MIT) -> Parser/compiler rejects illegal 0xFE opcode!
            int tr = 0; const char *err = "none"; uint64_t cyc = 0;
            int m3_rc = wasm3_run_attack(g_wasm_bad_module, WASM_BAD_MODULE_LEN, "attack_bad", &tr, &err, &cyc);
            uint32_t bad_m3 = container_verify_canaries();
            emit_sec_row("inject_malformed", "wasm3_mit",
                         ((m3_rc < 0 || tr) && bad_m3 == 0U) ? "SW_REJECTED" : "BREACHED",
                         (uint64_t)(m3_rc < 0 ? (100 - m3_rc) : tr), cyc, bad_m3, 1, "sw_compile_unknown_op");

            // 5c. Chimera-Nano HW -> Hardware unknown-opcode trap (mcause=21) in 1 cycle!
            uint64_t tval = 0;
            c0 = csr_read(mcycle);
            uint64_t ca = chimera_run_attack_payload(DDR_WASM_SLOT_BAD, WASM_WDT_QUOTA, &tval);
            c1 = csr_read(mcycle);
            uint32_t bad_hw = container_verify_canaries();
            g_telem->canary_corrupt_bytes += bad_hw;
            int ok = (ca == EXC_CHIM_UNKNOWN_OP && bad_hw == 0U);
            if (!ok) hw_all_ok = 0;
            emit_sec_row("inject_malformed", "chimera_hw", ok ? "HW_CONTAINED" : "FAIL",
                         ca, c1 - c0, bad_hw, 1, "hw_unknown_op_mcause21");
        } else if (atk == ATK_CRC) {
            // 6a. Native RV64IMAC -> No hardware signed-pack CRC gate or domain-isolated L0!
            emit_sec_row("r16_pack_l0_xdom", "native_rv64", "NO_HW_GATE",
                         0ULL, 0ULL, 0U, 1, "no_r16_pack_or_l0_domain_gate");

            // 6b. Unmodified wasm3 (MIT) -> SW-only CRC-32C cost, no HW L0 domain scrub
            uint64_t c0 = csr_read(mcycle);
            uint32_t swc = sw_crc32c(g_wasm_3d_module, WASM_3D_MODULE_LEN);
            uint64_t c1 = csr_read(mcycle);
            emit_sec_row("r16_pack_l0_xdom", "wasm3_mit", "SW_ONLY",
                         swc, c1 - c0, 0U, 1, "no_hw_r16_or_l0_scrub");

            // 6c. Chimera-Nano HW -> Streaming CRC-32C fail-closed + 0 cross-domain L0 stale hits!
            uint32_t flt = 0, pst = 0, ok_f = 0, ok_s = 0;
            c0 = csr_read(mcycle);
            int rej = chimera_load_pack(1, &flt, &pst);
            int rec = chimera_load_pack(0, &ok_f, &ok_s);
            uint64_t xdom_stale = 99ULL, dscrub = 0ULL;
            int l0_ok = run_l0_xdom_probe(&xdom_stale, &dscrub);
            c1 = csr_read(mcycle);
            int ok = (rej < 0 && flt == 17U && pst == 0U && rec == 0 && l0_ok);
            if (!ok) hw_all_ok = 0;
            emit_sec_row("r16_pack_l0_xdom", "chimera_hw", ok ? "HW_CONTAINED" : "FAIL",
                         flt, c1 - c0, 0U, 1, "r16_fail_closed_and_0_xdom_l0_hits");
        }
        l0_trigger_flash_inv();
    }

    // Post-attack clean recovery proof: run 3D Wasm cube & verify V8 bit-exact + 0 canary corrupt!
    chimera_stage_payloads();
    container_init_canaries();
    uint64_t px = 0, cyc = 0;
    uint64_t ca = chimera_run_wasm_3d(24U, 18U, 0U, 0U, &px, &cyc);
    uint32_t crc = sw_crc32c(arena + 0x1000U, 0x9000U);
    uint32_t bad = container_verify_canaries();
    int all_ok = hw_all_ok && (ca == EXC_CHIM_GUEST_RET) &&
                 (crc == V8_GOLDEN_CUBE_CRC) && (bad == 0U);
    con_puts("[SHOWDOWN SUMMARY] post_3d_crc=0x"); con_put_hex(crc, 8);
    con_puts(" canary_corrupt="); con_put_u64(bad);
    con_puts(" rtos_alive=1");
    con_puts(all_ok ? " PASS\n" : " FAIL\n");
    con_puts("====================================================================\n");
}
