// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w24_tile_l0_ics55_opt.cpp -- Official ICsprout55 v2 Hard-SRAM Behavioral
// Model Verification & Negative-Control Suite for Banked 16 KiB Tile-L0.
//
// Compiles `mosaic_tile_l0` (`USE_ICS55_HARD_SRAM=1`, 4 banks x 4 macros =
// 16 x `ics55_ecos_sram_64x128_m4`) directly against the unmodified official
// vendor Verilog behavioral model (`ics55_ecos_sram_64x128_m4.v`) alongside a
// cycle-exact behavioral golden reference (`USE_ICS55_HARD_SRAM=0`) and a
// Hard-DTCM instance (`ENABLE_DTCM_MODE=1, DTCM_WAYS=2`).
//
// Verified Invariants:
//   1. Idle sleep & narrow scalar 1B-8B CEB slice gating (only 1/4 macros in
//      hit bank awake, 15/16 Tile-L0 macros stay CEB=1 = -75% bank read energy)
//   2. Sector-crossing unaligned loads (2/4 macros awake, bit-exact extract)
//   3. Exact 1-cycle synchronous read latency (catches MUTANT_BAD_LAT)
//   4. Active-low GWEB/WEB partial byte-write via `upd_store_i` with 1/4-slice
//      write CEB gating (catches MUTANT_BAD_WEB)
//   5. True 1RW same-cycle read/write contention arbitration:
//        (a) `lk` vs `fill`      -> `lk` wins, fill cleanly yields
//        (b) `lk` vs `upd_store` -> `upd_store` wins, `lk` cleanly falls back
//        (c) `lk` vs `zero-scrub` (inline L1-evict + background sweep)
//            -> `scrub` wins, `lk` cleanly falls back, zero corrupted reads
//   6. 4-bank XOR-hashed parallel dual-lookup (`req` + `req2` on distinct banks
//      AND shared-line cross-sector dual-lookup on the same bank)
//   7. `active_ctx_q` 1-cycle Context Flash-Invalidate & zero cross-domain hits
//   8. Hard-DTCM determinism (`ENABLE_DTCM_MODE=1`, zero cache eviction)
//   9. 2,000-cycle randomized differential lockstep vs `USE_ICS55_HARD_SRAM=0`
//      + full-contention architectural memory oracle verification
// ============================================================================

#include "Vtb_w24_tile_l0_ics55_opt_top.h"
#include "verilated.h"

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unordered_map>

namespace {

struct Line64 {
    std::array<uint8_t, 64> b{};
};

static inline uint32_t xor_bank4(uint64_t pa) {
    return static_cast<uint32_t>(((pa >> 6) ^ (pa >> 8) ^ (pa >> 10) ^ (pa >> 12)) & 0x3u);
}

static inline uint32_t popcount16(uint16_t v) {
    return static_cast<uint32_t>(__builtin_popcount(static_cast<unsigned>(v)));
}

static uint64_t extract_word(const Line64 &ln, uint32_t off, uint32_t size) {
    uint32_t nbytes = 1u << size;
    uint64_t out = 0;
    for (uint32_t i = 0; i < nbytes; ++i) {
        if (off + i < 64u) {
            out |= static_cast<uint64_t>(ln.b[off + i]) << (8u * i);
        }
    }
    return out;
}

static Line64 make_pattern_line(uint64_t seed) {
    Line64 ln{};
    uint64_t x = seed ^ 0x9E3779B97F4A7C15ULL;
    for (uint32_t i = 0; i < 64; ++i) {
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        uint64_t v = x * 0x2545F4914F6CDD1DULL;
        ln.b[i] = static_cast<uint8_t>((v >> 56) ^ (i * 0x1Du + 0xA5u));
        if (ln.b[i] == 0) ln.b[i] = 0x5Au;
    }
    return ln;
}

static void pack_line_to_vl(const Line64 &ln, VlWide<16> &dst) {
    for (uint32_t w = 0; w < 16; ++w) {
        uint32_t word = 0;
        for (uint32_t k = 0; k < 4; ++k) {
            word |= static_cast<uint32_t>(ln.b[w * 4 + k]) << (8u * k);
        }
        dst[w] = word;
    }
}

struct Domain {
    uint16_t igen  = 1;
    uint16_t ver   = 1;
    uint16_t perm  = 1;
    uint16_t asid  = 1;
    uint16_t owner = 1;
    uint8_t  hart  = 0;
    uint8_t  priv  = 1;
    uint8_t  virt  = 0;
    uint16_t vmid  = 3;
};

struct Harness {
    VerilatedContext ctx;
    Vtb_w24_tile_l0_ics55_opt_top top;
    uint64_t cycle = 0;
    uint32_t checks = 0;
    uint32_t failures = 0;
    uint64_t scalar_hit_cycles = 0;
    uint64_t scalar_hit_active_macros = 0;

    Harness(int argc, char **argv) : top(&ctx) {
        ctx.commandArgs(argc, argv);
        // Trigger Verilator _eval_initial() once before setting sticky control pins
        top.clk_i = 0;
        top.rst_i = 1;
        top.eval();
        clear_inputs();
        top.clk_i = 0;
        top.rst_i = 1;
        top.page_mode_i = 1;
        top.st_upd_en_i = 1;
    }

    void fail(const char *tag, const char *msg) {
        std::fprintf(stderr, "[FAIL][cyc=%llu][%s] %s\n",
                     static_cast<unsigned long long>(cycle), tag, msg);
        ++failures;
    }

    void expect(bool cond, const char *tag, const char *msg) {
        ++checks;
        if (!cond) {
            fail(tag, msg);
        }
    }

    void expect_eq_u64(uint64_t got, uint64_t exp, const char *tag, const char *what) {
        ++checks;
        if (got != exp) {
            std::fprintf(stderr,
                         "[FAIL][cyc=%llu][%s] %s mismatch: got=0x%016llx exp=0x%016llx\n",
                         static_cast<unsigned long long>(cycle), tag, what,
                         static_cast<unsigned long long>(got),
                         static_cast<unsigned long long>(exp));
            ++failures;
        }
    }

    void clear_inputs() {
        top.page_mode_i = 1;
        top.st_upd_en_i = 1;
        top.req_valid_i = 0;
        top.req_pa_i = 0;
        top.req_size_i = 0;
        top.req_line_inst_gen_i = 0;
        top.req_line_ver_i = 0;
        top.req_perm_gen_i = 0;
        top.req_asid_i = 0;
        top.req_owner_gen_i = 0;
        top.req_hart_id_i = 0;
        top.req_priv_i = 0;
        top.req_virt_i = 0;
        top.req_vmid_i = 0;
        top.req_pin_i = 0;

        top.req2_valid_i = 0;
        top.req2_pa_i = 0;
        top.req2_size_i = 0;
        top.req2_line_inst_gen_i = 0;
        top.req2_line_ver_i = 0;
        top.req2_perm_gen_i = 0;
        top.req2_asid_i = 0;
        top.req2_owner_gen_i = 0;
        top.req2_hart_id_i = 0;
        top.req2_priv_i = 0;
        top.req2_virt_i = 0;
        top.req2_vmid_i = 0;

        top.fill_valid_i = 0;
        top.fill_clean_ok_i = 0;
        top.fill_conf_i = 0;
        top.fill_pa_i = 0;
        top.fill_sector_mask_i = 0;
        for (int i = 0; i < 16; ++i) top.fill_data_i[i] = 0;
        top.fill_line_inst_gen_i = 0;
        top.fill_line_ver_i = 0;
        top.fill_perm_gen_i = 0;
        top.fill_asid_i = 0;
        top.fill_owner_gen_i = 0;
        top.fill_hart_id_i = 0;
        top.fill_priv_i = 0;
        top.fill_virt_i = 0;
        top.fill_vmid_i = 0;
        top.fill_spec_i = 0;

        top.fill2_valid_i = 0;
        top.fill2_clean_ok_i = 0;
        top.fill2_conf_i = 0;
        top.fill2_pa_i = 0;
        top.fill2_sector_mask_i = 0;
        for (int i = 0; i < 16; ++i) top.fill2_data_i[i] = 0;
        top.fill2_line_inst_gen_i = 0;
        top.fill2_line_ver_i = 0;
        top.fill2_perm_gen_i = 0;
        top.fill2_asid_i = 0;
        top.fill2_owner_gen_i = 0;
        top.fill2_hart_id_i = 0;
        top.fill2_priv_i = 0;
        top.fill2_virt_i = 0;
        top.fill2_vmid_i = 0;
        top.fill2_spec_i = 0;

        top.inv_store_i = 0;
        top.inv_store_pa_i = 0;
        top.upd_store_i = 0;
        top.upd_store_pa_i = 0;
        top.upd_store_wdata_i = 0;
        top.upd_store_wstrb_i = 0;
        top.inv_amo_i = 0;
        top.inv_amo_pa_i = 0;
        top.inv_snoop_i = 0;
        top.inv_snoop_pa_i = 0;
        top.inv_cmo_i = 0;
        top.inv_cmo_pa_i = 0;
        top.inv_l1_evict_i = 0;
        top.inv_l1_evict_pa_i = 0;
        top.inv_page_i = 0;
        top.inv_page_ppn_i = 0;
        top.inv_context_i = 0;
        top.inv_context_by_asid_i = 0;
        top.inv_context_asid_i = 0;
        top.inv_all_i = 0;
        top.spec_squash_i = 0;
    }

    void drive_req(uint64_t pa, uint8_t size, const Domain &d, bool pin = false) {
        top.req_valid_i = 1;
        top.req_pa_i = pa;
        top.req_size_i = size;
        top.req_line_inst_gen_i = d.igen;
        top.req_line_ver_i = d.ver;
        top.req_perm_gen_i = d.perm;
        top.req_asid_i = d.asid;
        top.req_owner_gen_i = d.owner;
        top.req_hart_id_i = d.hart;
        top.req_priv_i = d.priv;
        top.req_virt_i = d.virt;
        top.req_vmid_i = d.vmid;
        top.req_pin_i = pin ? 1 : 0;
    }

    void drive_req2(uint64_t pa, uint8_t size, const Domain &d) {
        top.req2_valid_i = 1;
        top.req2_pa_i = pa;
        top.req2_size_i = size;
        top.req2_line_inst_gen_i = d.igen;
        top.req2_line_ver_i = d.ver;
        top.req2_perm_gen_i = d.perm;
        top.req2_asid_i = d.asid;
        top.req2_owner_gen_i = d.owner;
        top.req2_hart_id_i = d.hart;
        top.req2_priv_i = d.priv;
        top.req2_virt_i = d.virt;
        top.req2_vmid_i = d.vmid;
    }

    void drive_fill(uint64_t pa, const Line64 &ln, const Domain &d,
                    uint8_t smask = 0xF, bool spec = false, uint8_t conf = 3) {
        top.fill_valid_i = 1;
        top.fill_clean_ok_i = 1;
        top.fill_conf_i = conf;
        top.fill_pa_i = pa & ~63ULL;
        top.fill_sector_mask_i = smask;
        pack_line_to_vl(ln, top.fill_data_i);
        top.fill_line_inst_gen_i = d.igen;
        top.fill_line_ver_i = d.ver;
        top.fill_perm_gen_i = d.perm;
        top.fill_asid_i = d.asid;
        top.fill_owner_gen_i = d.owner;
        top.fill_hart_id_i = d.hart;
        top.fill_priv_i = d.priv;
        top.fill_virt_i = d.virt;
        top.fill_vmid_i = d.vmid;
        top.fill_spec_i = spec ? 1 : 0;
    }

    void drive_fill2(uint64_t pa, const Line64 &ln, const Domain &d,
                     uint8_t smask = 0xF, bool spec = false, uint8_t conf = 3) {
        top.fill2_valid_i = 1;
        top.fill2_clean_ok_i = 1;
        top.fill2_conf_i = conf;
        top.fill2_pa_i = pa & ~63ULL;
        top.fill2_sector_mask_i = smask;
        pack_line_to_vl(ln, top.fill2_data_i);
        top.fill2_line_inst_gen_i = d.igen;
        top.fill2_line_ver_i = d.ver;
        top.fill2_perm_gen_i = d.perm;
        top.fill2_asid_i = d.asid;
        top.fill2_owner_gen_i = d.owner;
        top.fill2_hart_id_i = d.hart;
        top.fill2_priv_i = d.priv;
        top.fill2_virt_i = d.virt;
        top.fill2_vmid_i = d.vmid;
        top.fill2_spec_i = spec ? 1 : 0;
    }

    // Evaluate combinational logic before rising clock edge
    void eval_comb() {
        top.clk_i = 0;
        top.eval();
    }

    // Complete rising edge + advance simulation time (>0 required by official 64x128.v)
    void step_edge() {
        top.clk_i = 0;
        top.eval();
        ctx.timeInc(500);
        top.clk_i = 1;
        top.eval();
        ctx.timeInc(500);
        top.clk_i = 0;
        top.eval();
        ++cycle;
    }

    void reset_all(uint32_t n = 4) {
        clear_inputs();
        top.rst_i = 1;
        top.page_mode_i = 1;
        top.st_upd_en_i = 1;
        for (uint32_t i = 0; i < n; ++i) {
            step_edge();
        }
        top.rst_i = 0;
        eval_comb();
    }
};

// Pick an address hashing to `target_bank` with specific PPN low nibble (`bset`)
static uint64_t make_pa_for_bank_set(uint32_t target_bank, uint32_t bset, uint32_t tag_hi, uint32_t off = 0) {
    // Bank hash: pa[7:6] ^ pa[9:8] ^ pa[11:10] ^ pa[13:12]
    // Page-mode bank set (BANK_SUB_W=0 for LPP=32, WAYS=4, NB=4 -> LPP<=16? Wait:
    // LINES_PER_PAGE=32 > WAYS<<BANK_W (4<<2=16) && BSET_W(4)>=2 => BANK_SUB_W=1, PPN_SET_W=3!
    // bset = {pa[14:12], pa[8]} -> set pa[14:12] = bset[3:1], pa[8] = bset[0], pa[11:9] = 0
    uint64_t pa = (static_cast<uint64_t>(tag_hi) << 16)
                | (static_cast<uint64_t>((bset >> 1) & 0x7u) << 12)
                | (static_cast<uint64_t>(bset & 0x1u) << 8)
                | (static_cast<uint64_t>(off & 0x3Fu));
    uint32_t cur_bank = xor_bank4(pa);
    uint32_t fix = (cur_bank ^ target_bank) & 0x3u;
    pa ^= (static_cast<uint64_t>(fix) << 6);
    return pa;
}

}  // namespace

int main(int argc, char **argv) {
    Harness h(argc, argv);
    const Domain domA{};

    // =========================================================================
    // TEST 1: Idle CEB Sleep + Narrow 1B-8B Scalar CEB Slice Gating (-75% bank)
    //         + Exact 1-Cycle Synchronous Read Latency (Catches MUTANT_BAD_LAT)
    // =========================================================================
    h.reset_all();
    h.clear_inputs();
    h.eval_comb();
    h.expect_eq_u64(h.top.dut_sram_active_slices_o, 0, "T1_IDLE", "all 16 macros asleep when idle");
    h.expect_eq_u64(h.top.dut_l0_hit_suppress_l1d_o, 0, "T1_IDLE", "l0_hit_suppress_l1d=0 when idle");

    uint64_t pa_b0 = make_pa_for_bank_set(0, 1, 0x10);
    uint64_t pa_b1 = make_pa_for_bank_set(1, 2, 0x20);
    uint64_t pa_b2 = make_pa_for_bank_set(2, 3, 0x30);
    uint64_t pa_b3 = make_pa_for_bank_set(3, 4, 0x40);
    Line64 ln0 = make_pattern_line(0x1001);
    Line64 ln1 = make_pattern_line(0x2002);
    Line64 ln2 = make_pattern_line(0x3003);
    Line64 ln3 = make_pattern_line(0x4004);

    // Install 4 lines across all 4 banks via dual parallel fills (2 cycles!)
    h.clear_inputs();
    h.drive_fill(pa_b0, ln0, domA);
    h.drive_fill2(pa_b1, ln1, domA);
    h.eval_comb();
    h.expect(h.top.dut_fill_installed_o && h.top.dut_fill2_installed_o, "T1_FILL01", "parallel fill banks 0+1");
    h.expect_eq_u64(h.top.dut_sram_active_slices_o, 0x00FFu, "T1_FILL01", "only banks 0+1 active (8/16)");
    h.step_edge();

    h.clear_inputs();
    h.drive_fill(pa_b2, ln2, domA);
    h.drive_fill2(pa_b3, ln3, domA);
    h.eval_comb();
    h.expect(h.top.dut_fill_installed_o && h.top.dut_fill2_installed_o, "T1_FILL23", "parallel fill banks 2+3");
    h.expect_eq_u64(h.top.dut_sram_active_slices_o, 0xFF00u, "T1_FILL23", "only banks 2+3 active (8/16)");
    h.step_edge();

    // Sweep EVERY bank (0..3), EVERY sector (0..3), EVERY aligned scalar size (1B/2B/4B/8B)
    // Back-to-back reads also rigorously prove exact 1-cycle synchronous read latency!
    const uint64_t bank_pas[4] = {pa_b0, pa_b1, pa_b2, pa_b3};
    const Line64   bank_lns[4] = {ln0, ln1, ln2, ln3};
    bool prev_valid = false;
    uint64_t prev_exp = 0;

    for (uint32_t b = 0; b < 4; ++b) {
        for (uint32_t sec = 0; sec < 4; ++sec) {
            for (uint32_t sz = 0; sz < 4; ++sz) {
                uint32_t off = sec * 16u + ((sz == 3) ? 8u : (sz * 3u));
                h.clear_inputs();
                h.drive_req(bank_pas[b] + off, static_cast<uint8_t>(sz), domA);
                h.eval_comb();

                if (prev_valid) {
                    h.expect_eq_u64(h.top.dut_req_rdata_q_o, prev_exp, "T1_LAT1", "1-cycle sync read data");
                    h.expect_eq_u64(h.top.dut_req_rdata_q_o, h.top.ref_req_rdata_q_o, "T1_DIFF", "dut vs ref rdata");
                }
                h.expect(h.top.dut_req_hit_o == 1 && h.top.ref_req_hit_o == 1, "T1_HIT", "scalar hit");
                h.expect_eq_u64(h.top.dut_l0_hit_suppress_l1d_o, 0x1u, "T1_SUPP", "l0_hit_suppress_l1d[0]=1");

                // STRICT CEB SLICE GATING: EXACTLY 1 OF 16 MACROS AWAKE!
                uint16_t exp_mask = static_cast<uint16_t>(1u << (b * 4u + sec));
                h.expect_eq_u64(h.top.dut_sram_active_slices_o, exp_mask, "T1_CEB_1OF16", "exact 1/16 active slice mask");
                h.scalar_hit_cycles++;
                h.scalar_hit_active_macros += popcount16(h.top.dut_sram_active_slices_o);

                prev_valid = true;
                prev_exp = extract_word(bank_lns[b], off, sz);
                h.step_edge();
            }
        }
    }
    // Check last pipelined read and verify idle cycle clears rdata_q to 0 after miss
    h.clear_inputs();
    h.eval_comb();
    h.expect_eq_u64(h.top.dut_req_rdata_q_o, prev_exp, "T1_LAT1_TAIL", "final pipelined read");
    h.expect_eq_u64(h.top.dut_sram_active_slices_o, 0, "T1_IDLE_TAIL", "all 16 macros back to sleep");
    h.step_edge();
    h.eval_comb();
    h.expect_eq_u64(h.top.dut_req_rdata_q_o, 0, "T1_MISS_ZERO", "rdata_q=0 after idle cycle");

    // =========================================================================
    // TEST 2: Sector-Crossing Unaligned Loads (2/4 macros awake, bit-exact)
    // =========================================================================
    for (uint32_t sec = 0; sec < 3; ++sec) {
        uint32_t off = sec * 16u + 12u;  // 8B spans bytes [12..19] across sec and sec+1
        h.clear_inputs();
        h.drive_req(pa_b2 + off, 3, domA);
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 1, "T2_XCROSS", "sector-crossing 8B hit");
        uint16_t exp_mask = static_cast<uint16_t>((3u << sec) << (2u * 4u));
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, exp_mask, "T2_XCROSS_CEB", "exact 2/16 active slices");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        uint64_t exp_w = extract_word(ln2, off, 3);
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, exp_w, "T2_XCROSS_DATA", "sector-crossing 8B data");
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, h.top.ref_req_rdata_q_o, "T2_XCROSS_DIFF", "dut vs ref");
        h.step_edge();
    }

    // =========================================================================
    // TEST 3: Active-Low GWEB/WEB Partial Byte-Write (`upd_store_i`) +
    //         1/4-Slice Write CEB Gating (Catches MUTANT_BAD_WEB!)
    // =========================================================================
    {
        uint32_t target_word = 3;  // bytes 24..31 -> sector 1 of pa_b1 (bank 1)
        uint64_t wdata = 0xDEADBEEFCAFEBABEULL;
        uint8_t  wstrb = 0xA5u;  // bits 0,2,5,7 enabled; bits 1,3,4,6 preserved!
        Line64 ln1_upd = ln1;
        for (uint32_t k = 0; k < 8; ++k) {
            if ((wstrb >> k) & 1u) {
                ln1_upd.b[target_word * 8 + k] = static_cast<uint8_t>((wdata >> (8u * k)) & 0xFFu);
            }
        }

        h.clear_inputs();
        h.top.upd_store_i = 1;
        h.top.upd_store_pa_i = pa_b1 + target_word * 8u;
        h.top.upd_store_wdata_i = wdata;
        h.top.upd_store_wstrb_i = wstrb;
        h.eval_comb();
        // Only bank 1, sector 1 macro wakes up for 8B partial write!
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, (1u << (1u * 4u + 1u)),
                        "T3_UPD_CEB", "upd_store wakes only 1/16 macro");
        h.step_edge();

        // Read back ALL 8 64-bit words of pa_b1 to prove exact byte update + zero collateral corruption
        for (uint32_t w = 0; w < 8; ++w) {
            h.clear_inputs();
            h.drive_req(pa_b1 + w * 8u, 3, domA);
            h.eval_comb();
            h.expect(h.top.dut_req_hit_o == 1, "T3_READBACK", "hit after upd_store");
            h.step_edge();
            h.clear_inputs();
            h.eval_comb();
            uint64_t exp_w = extract_word(ln1_upd, w * 8u, 3);
            h.expect_eq_u64(h.top.dut_req_rdata_q_o, exp_w, "T3_WEB_BYTE_EXACT", "word after partial WEB write");
            h.expect_eq_u64(h.top.dut_req_rdata_q_o, h.top.ref_req_rdata_q_o, "T3_WEB_DIFF", "dut vs ref");
            h.step_edge();
        }
        ln1 = ln1_upd;
    }

    // =========================================================================
    // TEST 4: 4-Bank XOR-Hashed Parallel Dual-Lookup (`req` + `req2`)
    //         (a) Distinct banks (2/16 macros awake)
    //         (b) Shared-line cross-sector same bank (both sectors awake!)
    // =========================================================================
    {
        // (a) Distinct banks: req -> bank 0 sec 2, req2 -> bank 3 sec 1
        h.clear_inputs();
        h.drive_req(pa_b0 + 32u, 3, domA);
        h.drive_req2(pa_b3 + 16u, 3, domA);
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 1 && h.top.dut_req2_hit_o == 1, "T4A_DUAL_HIT", "parallel dual-bank hits");
        h.expect_eq_u64(h.top.dut_l0_hit_suppress_l1d_o, 0x3u, "T4A_SUPP", "both ports suppress L1D");
        uint16_t exp_mask = static_cast<uint16_t>((1u << (0 * 4 + 2)) | (1u << (3 * 4 + 1)));
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, exp_mask, "T4A_CEB", "exact 2/16 macros active");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln0, 32u, 3), "T4A_P0_DATA", "p0 data");
        h.expect_eq_u64(h.top.dut_req2_rdata_q_o, extract_word(ln3, 16u, 3), "T4A_P1_DATA", "p1 data");
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, h.top.ref_req_rdata_q_o, "T4A_DIFF0", "p0 dut==ref");
        h.expect_eq_u64(h.top.dut_req2_rdata_q_o, h.top.ref_req2_rdata_q_o, "T4A_DIFF1", "p1 dut==ref");
        h.step_edge();

        // (b) Shared-line same bank, DIFFERENT sectors: req -> pa_b2 + 0 (sec0), req2 -> pa_b2 + 48 (sec3)
        h.clear_inputs();
        h.drive_req(pa_b2 + 0u, 3, domA);
        h.drive_req2(pa_b2 + 48u, 3, domA);
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 1 && h.top.dut_req2_hit_o == 1, "T4B_SHARED_HIT", "shared-line dual hit");
        h.expect_eq_u64(h.top.dut_l0_hit_suppress_l1d_o, 0x3u, "T4B_SUPP", "both shared hits suppress L1D");
        uint16_t exp_sh = static_cast<uint16_t>(((1u << 0) | (1u << 3)) << (2 * 4));
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, exp_sh, "T4B_CEB", "only sec0+sec3 of bank2 awake");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln2, 0u, 3), "T4B_P0_DATA", "shared p0 sec0 data");
        h.expect_eq_u64(h.top.dut_req2_rdata_q_o, extract_word(ln2, 48u, 3), "T4B_P1_DATA", "shared p1 sec3 data");
        h.step_edge();
    }

    // =========================================================================
    // TEST 5: True 1RW Same-Cycle Read/Write Contention Arbitration
    //   5a. `lk` vs `fill`      (same bank, diff line) -> `lk` wins, fill yields
    //   5b. `lk` vs `upd_store` (same bank, diff line) -> `upd_store` wins, `lk` falls back
    //   5c. `lk` vs `zero-scrub` (inline L1-evict + background sweep) -> `scrub` wins
    // =========================================================================
    {
        uint64_t pa_b0_alt = make_pa_for_bank_set(0, 5, 0x55);
        Line64   ln0_alt   = make_pattern_line(0x5555);

        // 5a: `lk` hitting pa_b0 (bank 0) + `fill` targeting pa_b0_alt (bank 0)
        h.clear_inputs();
        h.drive_req(pa_b0 + 8u, 3, domA);
        h.drive_fill(pa_b0_alt, ln0_alt, domA);
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 1 && h.top.dut_req_fallback_o == 0, "T5A_LK_WINS", "lk wins over fill");
        h.expect(h.top.dut_fill_installed_o == 0 && h.top.dut_fill_rejected_o == 1, "T5A_FILL_YIELD", "fill yields to lk");
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, (1u << 0), "T5A_CEB", "only read slice awake");
        h.step_edge();
        // Verify read returned exact data AND deferred fill was not partially installed
        h.clear_inputs();
        h.drive_req(pa_b0_alt + 8u, 3, domA);
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln0, 8u, 3), "T5A_READ_OK", "zero corrupted read");
        h.expect(h.top.dut_req_hit_o == 0, "T5A_NOT_INST", "yielded fill not installed");
        h.step_edge();

        // Now install pa_b0_alt cleanly (no contending lk)
        h.clear_inputs();
        h.drive_fill(pa_b0_alt, ln0_alt, domA);
        h.eval_comb();
        h.expect(h.top.dut_fill_installed_o == 1, "T5A_RETRY_FILL", "retry fill succeeds");
        h.step_edge();

        // 5b: `lk` targeting pa_b0 (bank 0) + `upd_store` updating pa_b0_alt (bank 0)
        uint64_t upd_val = 0x1122334455667788ULL;
        uint8_t  upd_stb = 0x3Cu;  // middle 4 bytes
        Line64 ln0_alt_upd = ln0_alt;
        for (uint32_t k = 0; k < 8; ++k) {
            if ((upd_stb >> k) & 1u) {
                ln0_alt_upd.b[16 + k] = static_cast<uint8_t>((upd_val >> (8u * k)) & 0xFFu);
            }
        }
        h.clear_inputs();
        h.drive_req(pa_b0 + 8u, 3, domA);
        h.top.upd_store_i = 1;
        h.top.upd_store_pa_i = pa_b0_alt + 16u;
        h.top.upd_store_wdata_i = upd_val;
        h.top.upd_store_wstrb_i = upd_stb;
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 0 && h.top.dut_req_fallback_o == 1,
                 "T5B_UPD_WINS", "upd_store forces clean lk_fallback");
        h.expect_eq_u64(h.top.dut_bank_1rw_conflict_o, 0x1u, "T5B_CONFLICT_FLAG", "bank 0 1RW conflict reported");
        h.expect_eq_u64(h.top.dut_l0_hit_suppress_l1d_o, 0x0u, "T5B_NO_SUPP", "do NOT suppress L1D on fallback");
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, (1u << 1), "T5B_UPD_CEB", "only bank0 sec1 write slice active");
        h.step_edge();

        // Cycle T+1: rdata_q MUST be 0 (zero corrupted read), and reading pa_b0_alt MUST see updated bytes!
        h.clear_inputs();
        h.drive_req(pa_b0_alt + 16u, 3, domA);
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, 0, "T5B_NO_CORRUPT", "fallback returns 0");
        h.expect(h.top.dut_req_hit_o == 1, "T5B_READ_UPD", "updated line hits cleanly");
        h.step_edge();
        h.clear_inputs();
        h.drive_req(pa_b0 + 8u, 3, domA);
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln0_alt_upd, 16u, 3),
                        "T5B_UPD_COMMITTED", "zero lost committed-store update!");
        h.expect(h.top.dut_req_hit_o == 1, "T5B_READ_ORIG", "original line still hits intact");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln0, 8u, 3), "T5B_ORIG_INTACT", "pa_b0 intact");
        h.step_edge();

        // 5c: `lk` targeting pa_b0 (bank 0, set 1) + inline urgent zero-scrub (`inv_l1_evict_i`) on pa_b0_alt (bank 0, set 5)
        uint32_t scrub_before = h.top.dut_scrub_ctr_o;
        h.clear_inputs();
        h.drive_req(pa_b0 + 0u, 3, domA);
        h.top.inv_l1_evict_i = 1;
        h.top.inv_l1_evict_pa_i = pa_b0_alt;
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 0 && h.top.dut_req_fallback_o == 1,
                 "T5C_SCRUB_WINS", "inline zero-scrub forces clean lk_fallback");
        h.expect_eq_u64(h.top.dut_bank_1rw_conflict_o, 0x1u, "T5C_CONFLICT_FLAG", "bank 0 1RW scrub conflict");
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, 0x000Fu, "T5C_SCRUB_ALL4", "all 4 bank0 slices zero-scrubbed");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, 0, "T5C_NO_CORRUPT", "zero corrupted read on scrub conflict");
        h.expect(h.top.dut_scrub_ctr_o > scrub_before, "T5C_SCRUB_CTR", "zero-scrub executed");
        h.step_edge();

        // 5c-bg: Background pointer zero-scrub contention test!
        // Re-install pa_b0_alt, invalidate via inv_store_i (schedules background scrub_pend_q),
        // then continuously issue `lk` to pa_b0 for 64 cycles: verify bg scrub fires cleanly
        // without starvation (asserting bank_1rw_conflict_o on the exact scrub cycle) and every
        // non-conflicted read returns bit-exact pa_b0!
        h.clear_inputs();
        h.drive_fill(pa_b0_alt, ln0_alt, domA);
        h.step_edge();
        h.clear_inputs();
        h.top.inv_store_i = 1;
        h.top.inv_store_pa_i = pa_b0_alt;
        h.step_edge();

        uint32_t bg_conflicts = 0;
        uint32_t bg_hits = 0;
        bool bg_prev_hit = false;
        for (uint32_t cyc = 0; cyc < 70; ++cyc) {
            h.clear_inputs();
            h.drive_req(pa_b0 + 24u, 3, domA);
            h.eval_comb();
            if (bg_prev_hit) {
                h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln0, 24u, 3),
                                "T5C_BG_READ", "non-conflicted read exact");
            } else {
                h.expect_eq_u64(h.top.dut_req_rdata_q_o, 0, "T5C_BG_FALLBACK_ZERO", "fallback read zero");
            }
            if (h.top.dut_bank_1rw_conflict_o & 0x1u) {
                ++bg_conflicts;
                h.expect(h.top.dut_req_hit_o == 0 && h.top.dut_req_fallback_o == 1,
                         "T5C_BG_FB", "bg scrub forces clean fallback");
            } else {
                ++bg_hits;
                h.expect(h.top.dut_req_hit_o == 1, "T5C_BG_HIT", "hit when no bg scrub");
            }
            bg_prev_hit = (h.top.dut_req_hit_o != 0);
            h.step_edge();
        }
        h.expect(bg_conflicts >= 1, "T5C_BG_SCRUB_BOUNDED", "background scrub completed despite continuous lookups");
        h.expect(bg_hits >= 60, "T5C_BG_HIGH_HIT", "nearly all other cycles hit");
    }

    // =========================================================================
    // TEST 6: `active_ctx_q` 1-Cycle Context Flash-Invalidate
    // =========================================================================
    {
        Domain domB = domA;
        domB.asid = 2;
        domB.priv = 0;

        // Cross-domain probe MUST miss immediately (zero cross-domain leakage!)
        h.clear_inputs();
        h.drive_req(pa_b0 + 0u, 3, domB);
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 0 && h.top.dut_req_fallback_o == 1,
                 "T6_XDOM_MISS", "cross-domain lookup misses");
        h.expect_eq_u64(h.top.dut_sram_active_slices_o, 0, "T6_XDOM_SLEEP", "cross-domain miss keeps SRAM asleep");
        h.step_edge();

        // Fill under Context B on Bank 0: cycle 1 performs 1-cycle Flash-Invalidate, cycle 2 installs
        uint64_t pa_b0_ctxB = make_pa_for_bank_set(0, 2, 0x77);
        Line64   ln_ctxB    = make_pattern_line(0x7777);
        uint32_t inv_before = h.top.dut_inv_ctr_o;

        h.clear_inputs();
        h.drive_fill(pa_b0_ctxB, ln_ctxB, domB);
        h.eval_comb();
        h.expect(h.top.dut_fill_installed_o == 0, "T6_FLASH_CYC1", "cycle 1 flash-invalidates old context");
        h.step_edge();
        h.expect(h.top.dut_inv_ctr_o > inv_before, "T6_FLASH_INV_CTR", "flash-invalidate recorded");

        // Old Context A line in Bank 0 is now invalid; Context B fill installs cleanly!
        h.clear_inputs();
        h.drive_fill(pa_b0_ctxB, ln_ctxB, domB);
        h.eval_comb();
        h.expect(h.top.dut_fill_installed_o == 1, "T6_FLASH_CYC2", "cycle 2 installs under new context B");
        h.step_edge();

        h.clear_inputs();
        h.drive_req(pa_b0_ctxB + 40u, 3, domB);
        h.eval_comb();
        h.expect(h.top.dut_req_hit_o == 1, "T6_CTXB_HIT", "new context B hits");
        h.step_edge();
        h.clear_inputs();
        h.drive_req(pa_b0 + 0u, 3, domA);
        h.eval_comb();
        h.expect_eq_u64(h.top.dut_req_rdata_q_o, extract_word(ln_ctxB, 40u, 3), "T6_CTXB_DATA", "ctxB read exact");
        h.expect(h.top.dut_req_hit_o == 0, "T6_CTXA_GONE", "old context A invalidated");
        h.step_edge();
    }

    // =========================================================================
    // TEST 7: Hard-DTCM Determinism (`ENABLE_DTCM_MODE=1, DTCM_WAYS=2`, 55nm SRAM)
    // =========================================================================
    {
        h.reset_all();
        // DTCM base is 0x2000_0000; install DTCM line at 0x2000_0000 (bank 0, set 0, DTCM way 2)
        uint64_t pa_dtcm = 0x20000000ULL;
        Line64   ln_dtcm = make_pattern_line(0xD7C40001ULL);
        h.clear_inputs();
        h.drive_fill(pa_dtcm, ln_dtcm, domA);
        h.eval_comb();
        h.expect(h.top.dtcm_fill_installed_o == 1, "T7_DTCM_FILL", "DTCM line installed");
        h.step_edge();

        // Flood the EXACT same bank & set with 8 non-DTCM cacheable lines (thrashing cache ways 0..1)
        for (uint32_t k = 0; k < 8; ++k) {
            uint64_t pa_thrash = make_pa_for_bank_set(0, 0, 0x100 + k);
            Line64   ln_thrash = make_pattern_line(0x9000 + k);
            h.clear_inputs();
            h.drive_fill(pa_thrash, ln_thrash, domA);
            h.eval_comb();
            h.expect(h.top.dtcm_fill_installed_o == 1, "T7_THRASH_FILL", "cacheable thrash fill installed");
            h.step_edge();
        }

        // DTCM line MUST still hit deterministically with 1/4-slice CEB gating and exact data!
        h.clear_inputs();
        h.drive_req(pa_dtcm + 32u, 3, domA);
        h.eval_comb();
        h.expect(h.top.dtcm_req_hit_o == 1 && h.top.dtcm_req_fallback_o == 0,
                 "T7_DTCM_SURVIVE", "Hard-DTCM immune to cache thrashing");
        h.expect_eq_u64(h.top.dtcm_sram_active_slices_o, (1u << 2),
                        "T7_DTCM_CEB", "Hard-DTCM wakes only 1/16 macro");
        h.expect_eq_u64(h.top.dtcm_l0_hit_suppress_l1d_o, 0x1u, "T7_DTCM_SUPP", "Hard-DTCM suppresses L1D");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        h.expect_eq_u64(h.top.dtcm_req_rdata_q_o, extract_word(ln_dtcm, 32u, 3),
                        "T7_DTCM_DATA", "Hard-DTCM read data exact");
        h.step_edge();

        // Partial byte update on Hard-DTCM line via active-low WEB
        uint64_t dtcm_wdata = 0x0123456789ABCDEFULL;
        uint8_t  dtcm_wstrb = 0x5Au;
        for (uint32_t k = 0; k < 8; ++k) {
            if ((dtcm_wstrb >> k) & 1u) {
                ln_dtcm.b[32 + k] = static_cast<uint8_t>((dtcm_wdata >> (8u * k)) & 0xFFu);
            }
        }
        h.clear_inputs();
        h.top.upd_store_i = 1;
        h.top.upd_store_pa_i = pa_dtcm + 32u;
        h.top.upd_store_wdata_i = dtcm_wdata;
        h.top.upd_store_wstrb_i = dtcm_wstrb;
        h.step_edge();

        h.clear_inputs();
        h.drive_req(pa_dtcm + 32u, 3, domA);
        h.eval_comb();
        h.expect(h.top.dtcm_req_hit_o == 1, "T7_DTCM_UPD_HIT", "DTCM hit after upd_store");
        h.step_edge();
        h.clear_inputs();
        h.eval_comb();
        h.expect_eq_u64(h.top.dtcm_req_rdata_q_o, extract_word(ln_dtcm, 32u, 3),
                        "T7_DTCM_UPD_DATA", "DTCM byte-exact WEB update");
        h.step_edge();
    }

    // =========================================================================
    // TEST 8: 1,200-Cycle Randomized Differential Lockstep
    //         (`u_dut` 16x 64x128 Hard-SRAM == `u_ref` Behavioral 1R1W)
    // =========================================================================
    {
        h.reset_all();
        uint64_t rng = 0xC0FFEE551234ABCDULL;
        auto next_rng = [&]() -> uint64_t {
            rng ^= rng >> 12;
            rng ^= rng << 25;
            rng ^= rng >> 27;
            return rng * 0x2545F4914F6CDD1DULL;
        };

        // Pool of 64 cache lines spread across all 4 banks
        std::array<uint64_t, 64> pool_pa{};
        std::array<Line64, 64>   pool_ln{};
        for (uint32_t i = 0; i < 64; ++i) {
            pool_pa[i] = make_pa_for_bank_set(i & 3u, (i >> 2) & 0xFu, 0x300 + i);
            pool_ln[i] = make_pattern_line(0x80000ULL + i);
        }

        // Pre-populate 32 lines (8 per bank) cleanly so hits are frequent
        for (uint32_t i = 0; i < 32; i += 2) {
            h.clear_inputs();
            h.drive_fill(pool_pa[i], pool_ln[i], domA);
            h.drive_fill2(pool_pa[i + 1], pool_ln[i + 1], domA);
            h.step_edge();
        }

        // Run 1,200 lockstep cycles without same-bank 1RW contention (distinct-bank or
        // single-op cycles) so `u_dut` and `u_ref` stay 100.000% cycle-for-cycle identical!
        uint32_t diff_hits = 0;
        for (uint32_t cyc = 0; cyc < 1200; ++cyc) {
            uint64_t r = next_rng();
            uint32_t op = static_cast<uint32_t>(r % 10u);
            h.clear_inputs();

            if (op < 5) {
                // Dual lookup (either distinct banks OR shared line same bank)
                uint32_t i0 = static_cast<uint32_t>((r >> 8) & 63u);
                uint32_t sz0 = static_cast<uint32_t>((r >> 16) & 3u);
                uint32_t off0 = static_cast<uint32_t>((r >> 20) & 63u);
                h.drive_req(pool_pa[i0] + off0, static_cast<uint8_t>(sz0), domA);
                if ((r >> 28) & 1u) {
                    uint32_t i1 = ((r >> 29) & 1u) ? i0 : static_cast<uint32_t>((r >> 32) & 63u);
                    uint32_t sz1 = static_cast<uint32_t>((r >> 40) & 3u);
                    uint32_t off1 = static_cast<uint32_t>((r >> 44) & 63u);
                    h.drive_req2(pool_pa[i1] + off1, static_cast<uint8_t>(sz1), domA);
                }
            } else if (op < 7) {
                // Single or dual fill to distinct banks (no lookup on same bank)
                uint32_t i0 = static_cast<uint32_t>((r >> 8) & 63u);
                uint8_t sm0 = static_cast<uint8_t>(((r >> 16) & 0xFu) | 1u);
                h.drive_fill(pool_pa[i0], pool_ln[i0], domA, sm0);
                uint32_t i1 = static_cast<uint32_t>((r >> 24) & 63u);
                if ((i1 & 3u) != (i0 & 3u)) {
                    h.drive_fill2(pool_pa[i1], pool_ln[i1], domA, 0xFu);
                }
            } else if (op < 9) {
                // Partial byte committed-store update (`upd_store_i`)
                uint32_t i0 = static_cast<uint32_t>((r >> 8) & 63u);
                uint32_t widx = static_cast<uint32_t>((r >> 16) & 7u);
                uint64_t wd = next_rng();
                uint8_t  ws = static_cast<uint8_t>(((r >> 24) & 0xFFu) | 1u);
                h.top.upd_store_i = 1;
                h.top.upd_store_pa_i = pool_pa[i0] + widx * 8u;
                h.top.upd_store_wdata_i = wd;
                h.top.upd_store_wstrb_i = ws;
                for (uint32_t k = 0; k < 8; ++k) {
                    if ((ws >> k) & 1u) {
                        pool_ln[i0].b[widx * 8 + k] = static_cast<uint8_t>((wd >> (8u * k)) & 0xFFu);
                    }
                }
            } else {
                // Invalidation + drain cycle (no lookup on same cycle)
                uint32_t i0 = static_cast<uint32_t>((r >> 8) & 63u);
                h.top.inv_l1_evict_i = 1;
                h.top.inv_l1_evict_pa_i = pool_pa[i0];
            }

            h.eval_comb();
            // Compare previous cycle's registered read data + current cycle's combinational outputs!
            h.expect_eq_u64(h.top.dut_req_rdata_q_o, h.top.ref_req_rdata_q_o, "T8_DIFF_RD0", "req_rdata_q");
            h.expect_eq_u64(h.top.dut_req2_rdata_q_o, h.top.ref_req2_rdata_q_o, "T8_DIFF_RD1", "req2_rdata_q");
            // When no background scrub happens to conflict, hit/fill must match bit-exact
            if (h.top.dut_bank_1rw_conflict_o == 0) {
                h.expect_eq_u64(h.top.dut_req_hit_o, h.top.ref_req_hit_o, "T8_DIFF_HIT0", "req_hit");
                h.expect_eq_u64(h.top.dut_req2_hit_o, h.top.ref_req2_hit_o, "T8_DIFF_HIT1", "req2_hit");
                if (h.top.dut_req_hit_o) ++diff_hits;
            }
            // Invariant: whenever req hits with no req2, active macros <= 2 (1 aligned, 2 sector-cross)
            if (h.top.dut_req_hit_o && !h.top.req2_valid_i && !h.top.fill_valid_i && !h.top.fill2_valid_i) {
                uint32_t act = popcount16(h.top.dut_sram_active_slices_o);
                h.expect(act >= 1 && act <= 2, "T8_SLICE_GATE", "scalar hit activates <=2 of 16 macros");
            }
            h.step_edge();
        }
        h.expect(diff_hits >= 150, "T8_HIT_COVERAGE", "differential lockstep covered >=150 hits");
    }

    // =========================================================================
    // TEST 9: 800-Cycle Full-Contention Stress vs Golden C++ Memory Oracle
    //         (Simultaneous req + req2 + fill + fill2 + upd_store + inv_*!)
    // =========================================================================
    {
        h.reset_all();
        uint64_t rng = 0x55AADEAD12345678ULL;
        auto next_rng = [&]() -> uint64_t {
            rng ^= rng >> 12;
            rng ^= rng << 25;
            rng ^= rng >> 27;
            return rng * 0x2545F4914F6CDD1DULL;
        };

        std::array<uint64_t, 32> pool_pa{};
        std::array<Line64, 32>   oracle_mem{};
        for (uint32_t i = 0; i < 32; ++i) {
            pool_pa[i] = make_pa_for_bank_set(i & 3u, (i >> 2) & 0x7u, 0x500 + i);
            oracle_mem[i] = make_pattern_line(0xA0000ULL + i);
        }

        bool     prev_hit0 = false, prev_hit1 = false;
        uint64_t prev_exp0 = 0,     prev_exp1 = 0;
        uint32_t stress_hits = 0, stress_conflicts = 0, stress_upds = 0;

        for (uint32_t cyc = 0; cyc < 800; ++cyc) {
            uint64_t r0 = next_rng();
            uint64_t r1 = next_rng();
            h.clear_inputs();

            // Drive simultaneous req, req2, fill, fill2, and probabilistic upd_store / inv_store / inv_l1_evict!
            uint32_t i_r0 = static_cast<uint32_t>(r0 & 31u);
            uint32_t off0 = static_cast<uint32_t>((r0 >> 8) & 63u);
            uint8_t  sz0  = static_cast<uint8_t>((r0 >> 14) & 3u);
            if ((r0 >> 16) & 3u) h.drive_req(pool_pa[i_r0] + off0, sz0, domA);

            uint32_t i_r1 = static_cast<uint32_t>((r0 >> 20) & 31u);
            uint32_t off1 = static_cast<uint32_t>((r0 >> 28) & 63u);
            uint8_t  sz1  = static_cast<uint8_t>((r0 >> 34) & 3u);
            if ((r0 >> 36) & 1u) h.drive_req2(pool_pa[i_r1] + off1, sz1, domA);

            uint32_t i_f0 = static_cast<uint32_t>((r0 >> 40) & 31u);
            if ((r0 >> 48) & 1u) h.drive_fill(pool_pa[i_f0], oracle_mem[i_f0], domA, 0xFu);

            uint32_t i_f1 = static_cast<uint32_t>((r0 >> 52) & 31u);
            if ((r0 >> 58) & 1u) h.drive_fill2(pool_pa[i_f1], oracle_mem[i_f1], domA, 0xFu);

            bool do_upd = ((r1 & 7u) == 0);
            uint32_t i_u = static_cast<uint32_t>((r1 >> 8) & 31u);
            uint32_t wu  = static_cast<uint32_t>((r1 >> 16) & 7u);
            uint64_t wd  = next_rng();
            uint8_t  ws  = static_cast<uint8_t>(((r1 >> 24) & 0xFFu) | 1u);
            if (do_upd) {
                h.top.upd_store_i = 1;
                h.top.upd_store_pa_i = pool_pa[i_u] + wu * 8u;
                h.top.upd_store_wdata_i = wd;
                h.top.upd_store_wstrb_i = ws;
                ++stress_upds;
            } else if ((r1 & 15u) == 1) {
                uint32_t i_inv = static_cast<uint32_t>((r1 >> 8) & 31u);
                h.top.inv_store_i = 1;
                h.top.inv_store_pa_i = pool_pa[i_inv];
            } else if ((r1 & 15u) == 2) {
                uint32_t i_inv = static_cast<uint32_t>((r1 >> 8) & 31u);
                h.top.inv_l1_evict_i = 1;
                h.top.inv_l1_evict_pa_i = pool_pa[i_inv];
            }

            h.eval_comb();

            // Check previous cycle's synchronous read result against architectural oracle!
            if (prev_hit0) {
                h.expect_eq_u64(h.top.dut_req_rdata_q_o, prev_exp0, "T9_ORACLE_P0", "full-contention p0 data");
            } else {
                h.expect_eq_u64(h.top.dut_req_rdata_q_o, 0, "T9_MISS_P0", "p0 miss returns 0");
            }
            if (prev_hit1) {
                h.expect_eq_u64(h.top.dut_req2_rdata_q_o, prev_exp1, "T9_ORACLE_P1", "full-contention p1 data");
            } else {
                h.expect_eq_u64(h.top.dut_req2_rdata_q_o, 0, "T9_MISS_P1", "p1 miss returns 0");
            }

            // Record expected read results (from pre-edge oracle state!)
            prev_hit0 = (h.top.dut_req_hit_o != 0);
            prev_hit1 = (h.top.dut_req2_hit_o != 0);
            prev_exp0 = prev_hit0 ? extract_word(oracle_mem[i_r0], off0, sz0) : 0;
            prev_exp1 = prev_hit1 ? extract_word(oracle_mem[i_r1], off1, sz1) : 0;
            if (prev_hit0) ++stress_hits;
            if (prev_hit1) ++stress_hits;
            if (h.top.dut_bank_1rw_conflict_o != 0) ++stress_conflicts;

            // Step clock edge, then commit architectural store into oracle_mem
            h.step_edge();
            if (do_upd) {
                for (uint32_t k = 0; k < 8; ++k) {
                    if ((ws >> k) & 1u) {
                        oracle_mem[i_u].b[wu * 8 + k] = static_cast<uint8_t>((wd >> (8u * k)) & 0xFFu);
                    }
                }
            }
        }
        h.expect(stress_hits >= 100, "T9_STRESS_HITS", "full-contention hit coverage");
        h.expect(stress_conflicts >= 10, "T9_STRESS_1RW_CONFLICTS", "exercised 1RW contention paths");
        h.expect(stress_upds >= 50, "T9_STRESS_UPDS", "exercised committed-store updates");
        std::printf("[INFO] T9 full-contention stats: hits=%u 1rw_conflicts=%u upd_stores=%u\n",
                    stress_hits, stress_conflicts, stress_upds);
    }

    double avg_macros_per_scalar_hit = (h.scalar_hit_cycles > 0)
        ? (static_cast<double>(h.scalar_hit_active_macros) / static_cast<double>(h.scalar_hit_cycles))
        : 0.0;

    std::printf("================================================================\n");
    std::printf("tb_w24_tile_l0_ics55_opt: checks=%u failures=%u cycles=%llu\n",
                h.checks, h.failures, static_cast<unsigned long long>(h.cycle));
    std::printf("Scalar load CEB gating: avg_active_macros=%.2f / 16 (%.1f%% bank read energy reduction)\n",
                avg_macros_per_scalar_hit, (1.0 - (avg_macros_per_scalar_hit / 4.0)) * 100.0);
    std::printf("VERDICT: %s\n", (h.failures == 0) ? "PASS" : "FAIL");
    std::printf("================================================================\n");

    return (h.failures == 0) ? 0 : 1;
}
